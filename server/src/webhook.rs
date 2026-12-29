use crate::auth::{api_err, require_admin_session, require_device, ApiError};
use crate::db;
use crate::models::{CreateWebhookRequest, EnvelopePayload, IncomingWebhookJson, WebhookInfo};
use crate::ntfy;
use crate::AppState;
use axum::body::Bytes;
use axum::extract::{Path, State};
use axum::http::{HeaderMap, StatusCode};
use axum::Json;
use chrono::Utc;
use hmac::{Hmac, Mac};
use rusqlite::{params, OptionalExtension};
use sha2::Sha256;
use uuid::Uuid;

type HmacSha256 = Hmac<Sha256>;

pub async fn create_webhook(
    headers: HeaderMap,
    State(state): State<AppState>,
    Json(req): Json<CreateWebhookRequest>,
) -> Result<Json<WebhookInfo>, ApiError> {
    require_admin_session(&headers, &state.config)?;

    let target_type = req.target_type.trim().to_lowercase();
    if !matches!(target_type.as_str(), "user" | "group" | "broadcast") {
        return Err(api_err(
            StatusCode::BAD_REQUEST,
            "target_type 必须是 user / group / broadcast",
        ));
    }

    let target_id = req.target_id.unwrap_or_default().trim().to_string();
    if target_type != "broadcast" && target_id.is_empty() {
        return Err(api_err(StatusCode::BAD_REQUEST, "请提供 target_id"));
    }

    let webhook_id = format!("wh_{}", &Uuid::new_v4().simple().to_string()[..12]);
    let secret = format!("whsec_{}", Uuid::new_v4().simple());
    let now = Utc::now().timestamp();

    let conn = state
        .db
        .lock()
        .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
    conn.execute(
        "INSERT INTO webhooks (webhook_id, name, secret, target_type, target_id, enabled, created_at)
         VALUES (?1, ?2, ?3, ?4, ?5, 1, ?6)",
        params![webhook_id, req.name.trim(), secret, target_type, target_id, now],
    )
    .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, format!("创建失败: {e}")))?;

    Ok(Json(WebhookInfo {
        invoke_url: format!("{}/api/v1/webhooks/{}", state.config.public_url, webhook_id),
        webhook_id,
        name: req.name.trim().to_string(),
        secret,
        target_type,
        target_id,
        enabled: true,
        created_at: now,
    }))
}

pub async fn list_webhooks(
    headers: HeaderMap,
    State(state): State<AppState>,
) -> Result<Json<Vec<WebhookInfo>>, ApiError> {
    require_admin_session(&headers, &state.config)?;
    let conn = state
        .db
        .lock()
        .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
    let list = db::list_webhooks(&conn, &state.config.public_url)
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, format!("查询失败: {e}")))?;
    Ok(Json(list))
}

pub async fn list_my_webhook_endpoints(
    headers: HeaderMap,
    State(state): State<AppState>,
) -> Result<Json<Vec<WebhookInfo>>, ApiError> {
    let (_dev, user) = require_device(&headers, &state)?;
    let conn = state
        .db
        .lock()
        .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
    let all = db::list_webhooks(&conn, &state.config.public_url)
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, format!("查询失败: {e}")))?;
    let filtered = all
        .into_iter()
        .filter(|w| w.target_type == "broadcast" || (w.target_type == "user" && w.target_id == user.user_id))
        .collect();
    Ok(Json(filtered))
}

pub async fn delete_webhook(
    headers: HeaderMap,
    Path(webhook_id): Path<String>,
    State(state): State<AppState>,
) -> Result<Json<serde_json::Value>, ApiError> {
    require_admin_session(&headers, &state.config)?;
    let conn = state
        .db
        .lock()
        .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
    conn.execute(
        "DELETE FROM webhooks WHERE webhook_id = ?1",
        params![webhook_id],
    )
    .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, format!("删除失败: {e}")))?;
    Ok(Json(serde_json::json!({ "ok": true })))
}

pub async fn receive_webhook(
    Path(webhook_id): Path<String>,
    headers: HeaderMap,
    State(state): State<AppState>,
    body: Bytes,
) -> Result<Json<serde_json::Value>, ApiError> {
    let (name, secret, target_type, target_id, enabled): (String, String, String, String, i64) = {
        let conn = state
            .db
            .lock()
            .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
        conn.query_row(
            "SELECT name, secret, target_type, target_id, enabled FROM webhooks WHERE webhook_id = ?1",
            params![webhook_id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
        )
        .optional()
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, format!("查询失败: {e}")))?
        .ok_or_else(|| api_err(StatusCode::NOT_FOUND, "Webhook 不存在"))?
    };

    if enabled == 0 {
        return Err(api_err(StatusCode::FORBIDDEN, "该 Webhook 已被禁用"));
    }

    // 支持 Bearer Secret 或 HMAC-SHA256 签名校验（二选一满足即可）
    let bearer_ok = crate::auth::extract_bearer(&headers)
        .map(|t| crate::jwt::constant_time_eq_digest(&t, &secret))
        .unwrap_or(false);
    let sig_ok = headers
        .get("X-Anysend-Signature")
        .and_then(|v| v.to_str().ok())
        .map(|sig| verify_hmac(&secret, &body, sig))
        .unwrap_or(false);

    if !bearer_ok && !sig_ok {
        return Err(api_err(StatusCode::UNAUTHORIZED, "Webhook 鉴权失败"));
    }

    let (title, message, level, click_url) = parse_webhook_payload(&name, &body);
    let display_json = serde_json::json!({
        "title": title,
        "message": message,
        "level": level,
        "url": click_url,
        "webhook_name": name,
    });

    // 解析目标用户和目标设备
    let targets: Vec<(String, String, String)> = {
        let conn = state
            .db
            .lock()
            .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;

        let target_users: Vec<String> = match target_type.as_str() {
            "user" => vec![target_id.clone()],
            "group" => {
                let mut stmt = conn
                    .prepare("SELECT user_id FROM group_members WHERE group_id = ?1")
                    .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
                let rows = stmt
                    .query_map(params![target_id], |r| r.get(0))
                    .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
                    .collect::<Result<Vec<_>, _>>()
                    .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
                rows
            }
            _ => db::list_users(&conn)
                .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
                .into_iter()
                .map(|u| u.user_id)
                .collect(),
        };

        let mut list = Vec::new();
        for uid in target_users {
            if let Ok(Some(u)) = db::get_user_by_id(&conn, &uid) {
                if let Ok(devs) = db::list_devices_for_user(&conn, &uid) {
                    for d in devs {
                        list.push((d.device_id, u.user_id.clone(), u.ntfy_topic.clone()));
                    }
                }
            }
        }
        list
    };

    let now = Utc::now().timestamp();
    let msg_id = Uuid::new_v4().to_string();
    let mut delivered_ws = 0usize;
    let mut stored_offline = 0usize;
    let mut ntfy_topics = std::collections::HashSet::new();

    for (device_id, user_id, topic) in &targets {
        let env = EnvelopePayload {
            msg_id: msg_id.clone(),
            from_user_id: "webhook".into(),
            from_device_id: webhook_id.clone(),
            from_display_name: format!("Webhook · {}", name),
            from_device_name: name.clone(),
            to_user_id: Some(user_id.clone()),
            group_id: if target_type == "group" {
                Some(target_id.clone())
            } else {
                None
            },
            envelope_mode: "plaintext_system".into(),
            msg_type: "webhook".into(),
            sender_pubkey: String::new(),
            wrapped_key: String::new(),
            nonce: String::new(),
            ciphertext: display_json.to_string(),
            created_at: now,
        };

        // 总是先入离线信箱确保不丢（在线 WS 收到后 ACK 即可删除）
        if let Ok(conn) = state.db.lock() {
            if db::store_offline_message(&conn, device_id, &env, state.config.expire_secs).is_ok() {
                stored_offline += 1;
            }
        }

        if state.presence.push_envelope(device_id, &env).await {
            delivered_ws += 1;
        }
        ntfy_topics.insert(topic.clone());
    }

    // 触发自建 ntfy 推送提醒（无 GMS）
    let ntfy_priority = match level.as_str() {
        "urgent" | "critical" | "error" => "urgent",
        "warning" | "warn" => "high",
        _ => "default",
    };
    for topic in ntfy_topics {
        ntfy::push_ntfy(
            &state.http,
            &state.config,
            &topic,
            &format!("[Webhook] {}", title),
            &message,
            click_url.as_deref(),
            Some(ntfy_priority),
        )
        .await;
    }

    Ok(Json(serde_json::json!({
        "ok": true,
        "msg_id": msg_id,
        "target_devices": targets.len(),
        "delivered_ws": delivered_ws,
        "stored_offline": stored_offline,
    })))
}

fn verify_hmac(secret: &str, body: &[u8], signature_header: &str) -> bool {
    let raw_hex = signature_header
        .trim()
        .strip_prefix("sha256=")
        .unwrap_or(signature_header.trim());
    let Ok(expected) = hex::decode(raw_hex) else {
        return false;
    };
    let Ok(mut mac) = HmacSha256::new_from_slice(secret.as_bytes()) else {
        return false;
    };
    mac.update(body);
    mac.verify_slice(&expected).is_ok()
}

fn parse_webhook_payload(name: &str, body: &[u8]) -> (String, String, String, Option<String>) {
    if let Ok(json) = serde_json::from_slice::<IncomingWebhookJson>(body) {
        let title = json.title.unwrap_or_else(|| name.to_string());
        let message = json
            .message
            .or(json.text)
            .unwrap_or_else(|| String::from_utf8_lossy(body).to_string());
        let level = json.level.unwrap_or_else(|| "info".into()).to_lowercase();
        (title, message, level, json.url)
    } else {
        let text = String::from_utf8_lossy(body).trim().to_string();
        (name.to_string(), text, "info".into(), None)
    }
}
