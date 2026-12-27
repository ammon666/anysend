mod admin;
mod auth;
mod blobs;
mod config;
mod db;
mod models;
mod ntfy;
mod webhook;
mod ws;

use auth::{api_err, require_admin_or_admin_device, require_device, ApiError};
use axum::extract::{DefaultBodyLimit, Path, State};
use axum::http::{HeaderMap, StatusCode};
use axum::routing::{delete, get, patch, post, put};
use axum::{Json, Router};
use chrono::Utc;
use config::AppConfig;
use models::{
    AckMessagesRequest, CreateGroupRequest, CreateInviteRequest, DeviceInfo, DirectoryUser,
    EnvelopePayload, GroupInfo, InviteInfo, RegisterDeviceRequest, RegisterDeviceResponse,
    SendMessageRequest, ServerInfoResponse, UpdateEndpointRequest, UpdateGroupRequest,
};
use rusqlite::{params, Connection, OptionalExtension};
use std::collections::HashSet;
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tower_http::cors::CorsLayer;
use tower_http::trace::TraceLayer;
use uuid::Uuid;
use ws::PresenceHub;

#[derive(Clone)]
pub struct AppState {
    pub config: AppConfig,
    pub db: Arc<Mutex<Connection>>,
    pub presence: PresenceHub,
    pub http: reqwest::Client,
}

#[tokio::main]
async fn main() {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "info,anysend_hub=debug".into()),
        )
        .init();

    let cfg = AppConfig::from_env();
    let conn = db::init_db(&cfg).expect("初始化 SQLite 失败");

    let state = AppState {
        config: cfg.clone(),
        db: Arc::new(Mutex::new(conn)),
        presence: PresenceHub::new(),
        http: reqwest::Client::builder()
            .timeout(Duration::from_secs(10))
            .build()
            .expect("构建 HTTP 客户端失败"),
    };

    // 后台定时清理过期离线消息与文件（每 10 分钟执行一次）
    let cleanup_state = state.clone();
    tokio::spawn(async move {
        let mut interval = tokio::time::interval(Duration::from_secs(600));
        loop {
            interval.tick().await;
            if let Ok(conn) = cleanup_state.db.lock() {
                match db::cleanup_expired(&conn) {
                    Ok((m, b)) if m > 0 || b > 0 => {
                        tracing::info!("定时清理完成: 过期消息 {} 条, 过期文件 {} 个", m, b);
                    }
                    Ok(_) => {}
                    Err(e) => tracing::warn!("定时清理异常: {}", e),
                }
            }
        }
    });

    // 允许单次分块最大 64MB（整体文件按 4MB~16MB 分块上传）
    let app = Router::new()
        .route("/health", get(health))
        .route("/api/v1/info", get(server_info))
        // 管理员 / 邀请码 / 注册
        .route("/api/v1/admin/invites", post(create_invite).get(list_invites))
        .route("/api/v1/auth/register", post(register_device))
        .route("/api/v1/me", get(get_me))
        // 目录与群聊
        .route("/api/v1/directory", get(get_directory))
        .route("/api/v1/groups", post(create_group).get(list_groups))
            .route(
                "/api/v1/groups/{group_id}",
                patch(update_group).delete(delete_group),
            )
            .route(
                "/api/v1/groups/{group_id}/members/{user_id}",
                post(add_group_member).delete(remove_group_member),
            )
            .route("/api/v1/groups/{group_id}/leave", post(leave_group))
            .route("/api/v1/me/endpoint", put(update_my_endpoint))
        // 在线转发与离线信箱
        .route("/api/v1/messages/send", post(send_message))
        .route("/api/v1/messages/pending", get(pending_messages))
        .route("/api/v1/messages/ack", post(ack_messages))
        // 离线加密文件
        .route("/api/v1/blobs/init", post(blobs::init_blob))
        .route(
            "/api/v1/blobs/{blob_id}",
            put(blobs::upload_blob_chunk).get(blobs::download_blob),
        )
        .route("/api/v1/blobs/{blob_id}/status", get(blobs::blob_status))
        .route("/api/v1/blobs/{blob_id}/ack", post(blobs::ack_blob))
        // Webhook 管理与接收
        .route(
            "/api/v1/admin/webhooks",
            post(webhook::create_webhook).get(webhook::list_webhooks),
        )
        .route(
            "/api/v1/admin/webhooks/{webhook_id}",
            delete(webhook::delete_webhook),
        )
        .route("/api/v1/webhooks/mine", get(webhook::list_my_webhook_endpoints))
        .route("/api/v1/webhooks/{webhook_id}", post(webhook::receive_webhook))
        // WebSocket 实时通道
        .route("/ws", get(ws::ws_handler))
        // 管理后台（/admin 页面 + 管理 API）
        .merge(admin::router())
        .layer(DefaultBodyLimit::max(64 * 1024 * 1024))
        .layer(CorsLayer::permissive())
        .layer(TraceLayer::new_for_http())
        .with_state(state);

    let listener = tokio::net::TcpListener::bind(&cfg.bind_addr)
        .await
        .expect("绑定监听端口失败");
    tracing::info!("Anysend Hub 已启动: http://{}", cfg.bind_addr);
    axum::serve(listener, app).await.expect("服务运行异常");
}

async fn health() -> Json<serde_json::Value> {
    Json(serde_json::json!({ "status": "ok", "service": "anysend-hub" }))
}

async fn server_info(State(state): State<AppState>) -> Json<ServerInfoResponse> {
    Json(ServerInfoResponse {
        name: "Anysend Hub".into(),
        version: env!("CARGO_PKG_VERSION").into(),
        public_url: state.config.public_url.clone(),
        relay_url: state.config.relay_url.clone(),
        ntfy_enabled: state.config.ntfy_enabled,
        ntfy_public_url: state.config.ntfy_public_url.clone(),
        max_blob_size_mb: state.config.max_blob_size_bytes / 1024 / 1024,
        expire_days: state.config.expire_secs / (24 * 3600),
    })
}

async fn create_invite(
    headers: HeaderMap,
    State(state): State<AppState>,
    Json(req): Json<CreateInviteRequest>,
) -> Result<Json<InviteInfo>, ApiError> {
    require_admin_or_admin_device(&headers, &state)?;
    let now = Utc::now().timestamp();
    let max_uses = req.max_uses.unwrap_or(1).max(1);
    let expire_hours = req.expire_hours.unwrap_or(72).max(1);
    let expire_at = now + expire_hours * 3600;
    let note = req.note.unwrap_or_default();
    let code = format!("ANY-{}", &Uuid::new_v4().simple().to_string()[..8].to_uppercase());

    let conn = state
        .db
        .lock()
        .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
    conn.execute(
        "INSERT INTO invite_codes (code, max_uses, used_count, note, expire_at, created_at)
         VALUES (?1, ?2, 0, ?3, ?4, ?5)",
        params![code, max_uses, note, expire_at, now],
    )
    .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;

    Ok(Json(InviteInfo {
        code,
        max_uses,
        used_count: 0,
        note,
        expire_at,
        created_at: now,
    }))
}

async fn list_invites(
    headers: HeaderMap,
    State(state): State<AppState>,
) -> Result<Json<Vec<InviteInfo>>, ApiError> {
    require_admin_or_admin_device(&headers, &state)?;
    let conn = state
        .db
        .lock()
        .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
    let list = db::list_invites(&conn)
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(list))
}

async fn register_device(
    State(state): State<AppState>,
    Json(req): Json<RegisterDeviceRequest>,
) -> Result<Json<RegisterDeviceResponse>, ApiError> {
    let username = req.username.trim().to_lowercase();
    if username.is_empty() || username.len() > 32 {
        return Err(api_err(StatusCode::BAD_REQUEST, "用户名长度需在 1~32 之间"));
    }
    if req.public_key.trim().is_empty() {
        return Err(api_err(StatusCode::BAD_REQUEST, "缺少设备公钥"));
    }

    let now = Utc::now().timestamp();
    let device_id = req
        .device_id
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| format!("dev_{}", &Uuid::new_v4().simple().to_string()[..12]));
    let device_token = format!("ast_{}", Uuid::new_v4().simple());
    let token_hash = db::hash_token(&device_token);

    let (user, device) = {
        let conn = state
            .db
            .lock()
            .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;

        // 校验邀请码（也支持直接填入 ADMIN_TOKEN 作为超级邀请码绑定管理员设备）
        let is_admin_token = req.invite_code.trim() == state.config.admin_token;
        if !is_admin_token {
            let invite: Option<(i64, i64, i64)> = conn
                .query_row(
                    "SELECT max_uses, used_count, expire_at FROM invite_codes WHERE code = ?1",
                    params![req.invite_code.trim()],
                    |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
                )
                .optional()
                .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;

            match invite {
                Some((max_uses, used_count, expire_at)) => {
                    if expire_at <= now {
                        return Err(api_err(StatusCode::FORBIDDEN, "邀请码已过期"));
                    }
                    if used_count >= max_uses {
                        return Err(api_err(StatusCode::FORBIDDEN, "邀请码使用次数已满"));
                    }
                    conn.execute(
                        "UPDATE invite_codes SET used_count = used_count + 1 WHERE code = ?1",
                        params![req.invite_code.trim()],
                    )
                    .ok();
                }
                None => return Err(api_err(StatusCode::FORBIDDEN, "邀请码无效")),
            }
        }

        // 查找或创建用户
        let user = match db::get_user_by_username(&conn, &username)
            .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        {
            Some(u) => u,
            None => {
                // 管理后台可关闭新用户注册（已有用户添加新设备不受影响）
                if admin::registration_closed(&conn) {
                    return Err(api_err(StatusCode::FORBIDDEN, "服务器已关闭新用户注册"));
                }
                // 小规模实例限制：默认最多 50 人
                let user_count: i64 = conn
                    .query_row("SELECT COUNT(*) FROM users", [], |r| r.get(0))
                    .unwrap_or(0);
                if user_count >= 50 && !is_admin_token {
                    return Err(api_err(StatusCode::FORBIDDEN, "用户数已达上限 (50)"));
                }
                let user_id = Uuid::new_v4().to_string();
                let topic = format!("anysend-{}", &Uuid::new_v4().simple().to_string()[..16]);
                let display_name = req
                    .display_name
                    .clone()
                    .filter(|s| !s.trim().is_empty())
                    .unwrap_or_else(|| username.clone());
                let role = if is_admin_token { "admin" } else { "member" };
                conn.execute(
                    "INSERT INTO users (user_id, username, display_name, role, ntfy_topic, created_at)
                     VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
                    params![user_id, username, display_name, role, topic, now],
                )
                .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
                db::get_user_by_id(&conn, &user_id)
                    .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
                    .expect("刚创建的用户必然存在")
            }
        };

        // 注册/覆盖设备
        conn.execute(
            "INSERT INTO devices (device_id, user_id, device_name, platform, public_key, iroh_endpoint_id, token_hash, last_seen_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
             ON CONFLICT(device_id) DO UPDATE SET
                user_id = excluded.user_id,
                device_name = excluded.device_name,
                platform = excluded.platform,
                public_key = excluded.public_key,
                iroh_endpoint_id = excluded.iroh_endpoint_id,
                token_hash = excluded.token_hash,
                last_seen_at = excluded.last_seen_at",
            params![
                device_id,
                user.user_id,
                req.device_name.trim(),
                req.platform.trim().to_lowercase(),
                req.public_key.trim(),
                req.iroh_endpoint_id,
                token_hash,
                now
            ],
        )
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;

        let device = DeviceInfo {
            device_id,
            user_id: user.user_id.clone(),
            device_name: req.device_name.trim().to_string(),
            platform: req.platform.trim().to_lowercase(),
            public_key: req.public_key.trim().to_string(),
            iroh_endpoint_id: req.iroh_endpoint_id,
            last_seen_at: now,
            online: false,
        };
        (user, device)
    };

    Ok(Json(RegisterDeviceResponse {
        ntfy_topic: user.ntfy_topic.clone(),
        user,
        device,
        device_token,
        relay_url: state.config.relay_url.clone(),
        ntfy_public_url: state.config.ntfy_public_url.clone(),
    }))
}

async fn get_me(
    headers: HeaderMap,
    State(state): State<AppState>,
) -> Result<Json<serde_json::Value>, ApiError> {
    let (device, user) = require_device(&headers, &state)?;
    Ok(Json(serde_json::json!({
        "user": user,
        "device": device,
        "relay_url": state.config.relay_url,
        "ntfy_public_url": state.config.ntfy_public_url,
        "ntfy_enabled": state.config.ntfy_enabled,
    })))
}

async fn get_directory(
    headers: HeaderMap,
    State(state): State<AppState>,
) -> Result<Json<Vec<DirectoryUser>>, ApiError> {
    let (_device, _user) = require_device(&headers, &state)?;
    let online_set: HashSet<String> = state.presence.online_device_ids().await.into_iter().collect();

    let conn = state
        .db
        .lock()
        .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
    let users = db::list_users(&conn)
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    let devices = db::list_devices(&conn)
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;

    let result = users
        .into_iter()
        .map(|u| {
            let mut u_devs: Vec<DeviceInfo> = devices
                .iter()
                .filter(|d| d.user_id == u.user_id)
                .cloned()
                .map(|mut d| {
                    d.online = online_set.contains(&d.device_id);
                    d
                })
                .collect();
            u_devs.sort_by(|a, b| b.online.cmp(&a.online).then(b.last_seen_at.cmp(&a.last_seen_at)));
            let online = u_devs.iter().any(|d| d.online);
            DirectoryUser {
                user_id: u.user_id,
                username: u.username,
                display_name: u.display_name,
                role: u.role,
                online,
                devices: u_devs,
            }
        })
        .collect();

    Ok(Json(result))
}

async fn create_group(
    headers: HeaderMap,
    State(state): State<AppState>,
    Json(req): Json<CreateGroupRequest>,
) -> Result<Json<GroupInfo>, ApiError> {
    let (_dev, user) = require_device(&headers, &state)?;
    if req.name.trim().is_empty() {
        return Err(api_err(StatusCode::BAD_REQUEST, "群名称不能为空"));
    }

    let group_id = format!("grp_{}", &Uuid::new_v4().simple().to_string()[..12]);
    let now = Utc::now().timestamp();
    let mut members: HashSet<String> = req.member_user_ids.into_iter().collect();
    members.insert(user.user_id.clone());

    let conn = state
        .db
        .lock()
        .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
    conn.execute(
        "INSERT INTO groups (group_id, name, created_by, created_at) VALUES (?1, ?2, ?3, ?4)",
        params![group_id, req.name.trim(), user.user_id, now],
    )
    .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;

    let member_list: Vec<String> = members.into_iter().collect();
    for uid in &member_list {
        conn.execute(
            "INSERT OR IGNORE INTO group_members (group_id, user_id) VALUES (?1, ?2)",
            params![group_id, uid],
        )
        .ok();
    }

    Ok(Json(GroupInfo {
        group_id,
        name: req.name.trim().to_string(),
        created_by: user.user_id,
        member_user_ids: member_list,
        created_at: now,
    }))
}

async fn list_groups(
    headers: HeaderMap,
    State(state): State<AppState>,
) -> Result<Json<Vec<GroupInfo>>, ApiError> {
    let (_dev, user) = require_device(&headers, &state)?;
    let conn = state
        .db
        .lock()
        .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
    let groups = db::list_groups_for_user(&conn, &user.user_id)
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(groups))
}

async fn send_message(
    headers: HeaderMap,
    State(state): State<AppState>,
    Json(req): Json<SendMessageRequest>,
) -> Result<Json<serde_json::Value>, ApiError> {
    let (sender_device, sender_user) = require_device(&headers, &state)?;
    let now = Utc::now().timestamp();

    let env = EnvelopePayload {
        msg_id: req.msg_id,
        from_user_id: sender_user.user_id,
        from_device_id: sender_device.device_id,
        from_display_name: sender_user.display_name.clone(),
        to_user_id: req.to_user_id,
        group_id: req.group_id,
        envelope_mode: req.envelope_mode.unwrap_or_else(|| "e2ee".into()),
        msg_type: req.msg_type.unwrap_or_else(|| "text".into()),
        sender_pubkey: req.sender_pubkey,
        wrapped_key: req.wrapped_key,
        nonce: req.nonce,
        ciphertext: req.ciphertext,
        created_at: now,
    };

    // 查找接收方所属用户的 ntfy_topic，用于离线唤醒
    let target_topic: Option<String> = {
        let conn = state
            .db
            .lock()
            .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
        db::store_offline_message(
                    &conn,
                    &req.to_device_id,
                    &env,
                    admin::effective_retention_secs(&conn, &state.config),
                )
            .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;

        conn.query_row(
            "SELECT u.ntfy_topic FROM devices d JOIN users u ON d.user_id = u.user_id WHERE d.device_id = ?1",
            params![req.to_device_id],
            |r| r.get(0),
        )
        .optional()
        .unwrap_or(None)
    };

    // 若对方在线，实时通过 WebSocket 推送（收到后客户端 ACK 即可删除离线记录）
    let delivered_ws = state.presence.push_envelope(&req.to_device_id, &env).await;

    // 若对方不在线，使用自建 ntfy 推送无敏感正文的唤醒提醒
    if !delivered_ws {
        if let Some(topic) = target_topic {
            let hint = req.notify_hint.unwrap_or_else(|| {
                if env.msg_type == "file_offer" {
                    "发来一个加密文件，上线后即可接收".into()
                } else {
                    "发来一条加密消息，打开 Anysend 查看".into()
                }
            });
            ntfy::push_ntfy(
                &state.http,
                &state.config,
                &topic,
                &format!("来自 {} 的新消息", sender_user.display_name),
                &hint,
                None,
                Some("default"),
            )
            .await;
        }
    }

    Ok(Json(serde_json::json!({
        "ok": true,
        "msg_id": env.msg_id,
        "delivered_ws": delivered_ws,
        "status": if delivered_ws { "delivered_online" } else { "queued_offline" }
    })))
}

async fn pending_messages(
    headers: HeaderMap,
    State(state): State<AppState>,
) -> Result<Json<Vec<EnvelopePayload>>, ApiError> {
    let (device, _user) = require_device(&headers, &state)?;
    let conn = state
        .db
        .lock()
        .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
    let msgs = db::fetch_pending_messages(&conn, &device.device_id)
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(msgs))
}

async fn ack_messages(
    headers: HeaderMap,
    State(state): State<AppState>,
    Json(req): Json<AckMessagesRequest>,
) -> Result<Json<serde_json::Value>, ApiError> {
    let (device, _user) = require_device(&headers, &state)?;
    let conn = state
        .db
        .lock()
        .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
    let mut removed = 0usize;
    for msg_id in req.msg_ids {
        removed += conn
            .execute(
                "DELETE FROM offline_messages WHERE msg_id = ?1 AND to_device_id = ?2",
                params![msg_id, device.device_id],
            )
            .unwrap_or(0);
    }
    Ok(Json(serde_json::json!({ "ok": true, "removed": removed })))
}

// ------------------------- 群聊管理 / P2P 寻址上报（Phase 2） -------------------------

fn load_group_for_admin(
    conn: &Connection,
    group_id: &str,
    user_id: &str,
) -> Result<GroupInfo, ApiError> {
    let group = db::get_group(conn, group_id)
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .ok_or_else(|| api_err(StatusCode::NOT_FOUND, "群聊不存在"))?;
    if group.created_by != user_id {
        return Err(api_err(StatusCode::FORBIDDEN, "只有群主可以管理群聊"));
    }
    Ok(group)
}

/// PATCH /api/v1/groups/{group_id}：群主改名、整组替换成员（群主自动保留）。
async fn update_group(
    headers: HeaderMap,
    State(state): State<AppState>,
    Path(group_id): Path<String>,
    Json(req): Json<UpdateGroupRequest>,
) -> Result<Json<GroupInfo>, ApiError> {
    let (_dev, user) = require_device(&headers, &state)?;
    let conn = state
        .db
        .lock()
        .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
    load_group_for_admin(&conn, &group_id, &user.user_id)?;

    if let Some(name) = req.name.as_ref() {
        let trimmed = name.trim();
        if trimmed.is_empty() {
            return Err(api_err(StatusCode::BAD_REQUEST, "群名称不能为空"));
        }
        if trimmed.chars().count() > 40 {
            return Err(api_err(StatusCode::BAD_REQUEST, "群名称最多 40 个字"));
        }
        db::update_group_name(&conn, &group_id, trimmed)
            .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    }

    if let Some(ids) = req.member_user_ids.as_ref() {
        let mut valid: Vec<String> = Vec::new();
        for uid in ids {
            let exists: Option<i64> = conn
                .query_row(
                    "SELECT 1 FROM users WHERE user_id = ?1",
                    params![uid.as_str()],
                    |r| r.get(0),
                )
                .optional()
                .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
            if exists.is_some() {
                valid.push(uid.clone());
            }
        }
        db::set_group_members(&conn, &group_id, &user.user_id, &valid)
            .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    }

    let group = db::get_group(&conn, &group_id)
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .ok_or_else(|| api_err(StatusCode::NOT_FOUND, "群聊不存在"))?;
    Ok(Json(group))
}

/// DELETE /api/v1/groups/{group_id}：群主解散群聊。
async fn delete_group(
    headers: HeaderMap,
    State(state): State<AppState>,
    Path(group_id): Path<String>,
) -> Result<Json<serde_json::Value>, ApiError> {
    let (_dev, user) = require_device(&headers, &state)?;
    let conn = state
        .db
        .lock()
        .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
    load_group_for_admin(&conn, &group_id, &user.user_id)?;
    db::delete_group(&conn, &group_id)
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(serde_json::json!({ "ok": true })))
}

/// POST /api/v1/groups/{group_id}/members/{user_id}：群主直接拉人进群。
async fn add_group_member(
    headers: HeaderMap,
    State(state): State<AppState>,
    Path((group_id, user_id)): Path<(String, String)>,
) -> Result<Json<GroupInfo>, ApiError> {
    let (_dev, user) = require_device(&headers, &state)?;
    let conn = state
        .db
        .lock()
        .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
    load_group_for_admin(&conn, &group_id, &user.user_id)?;
    let exists: Option<i64> = conn
        .query_row(
            "SELECT 1 FROM users WHERE user_id = ?1",
            params![user_id.as_str()],
            |r| r.get(0),
        )
        .optional()
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    if exists.is_none() {
        return Err(api_err(StatusCode::NOT_FOUND, "要添加的用户不存在"));
    }
    db::add_group_member(&conn, &group_id, &user_id)
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    let group = db::get_group(&conn, &group_id)
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .ok_or_else(|| api_err(StatusCode::NOT_FOUND, "群聊不存在"))?;
    Ok(Json(group))
}

/// DELETE /api/v1/groups/{group_id}/members/{user_id}：群主移除成员（不能移出群主）。
async fn remove_group_member(
    headers: HeaderMap,
    State(state): State<AppState>,
    Path((group_id, user_id)): Path<(String, String)>,
) -> Result<Json<GroupInfo>, ApiError> {
    let (_dev, user) = require_device(&headers, &state)?;
    let conn = state
        .db
        .lock()
        .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
    let group = load_group_for_admin(&conn, &group_id, &user.user_id)?;
    if user_id == group.created_by {
        return Err(api_err(StatusCode::BAD_REQUEST, "不能把群主移出群聊"));
    }
    db::remove_group_member(&conn, &group_id, &user_id)
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    let group = db::get_group(&conn, &group_id)
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .ok_or_else(|| api_err(StatusCode::NOT_FOUND, "群聊不存在"))?;
    Ok(Json(group))
}

/// POST /api/v1/groups/{group_id}/leave：普通成员退群（群主需先解散）。
async fn leave_group(
    headers: HeaderMap,
    State(state): State<AppState>,
    Path(group_id): Path<String>,
) -> Result<Json<serde_json::Value>, ApiError> {
    let (_dev, user) = require_device(&headers, &state)?;
    let conn = state
        .db
        .lock()
        .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
    let group = db::get_group(&conn, &group_id)
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .ok_or_else(|| api_err(StatusCode::NOT_FOUND, "群聊不存在"))?;
    if group.created_by == user.user_id {
        return Err(api_err(
            StatusCode::BAD_REQUEST,
            "群主不能退出群聊，请直接解散群聊",
        ));
    }
    db::remove_group_member(&conn, &group_id, &user.user_id)
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(serde_json::json!({ "ok": true })))
}

/// PUT /api/v1/me/endpoint：当前设备上报 iroh endpoint id（P2P 寻址用，可在注册后任时更新）。
async fn update_my_endpoint(
    headers: HeaderMap,
    State(state): State<AppState>,
    Json(req): Json<UpdateEndpointRequest>,
) -> Result<Json<serde_json::Value>, ApiError> {
    let (device, _user) = require_device(&headers, &state)?;
    let endpoint_id = req.iroh_endpoint_id.trim();
    if endpoint_id.is_empty() {
        return Err(api_err(StatusCode::BAD_REQUEST, "iroh_endpoint_id 不能为空"));
    }
    if endpoint_id.len() > 256 {
        return Err(api_err(StatusCode::BAD_REQUEST, "iroh_endpoint_id 过长"));
    }
    let conn = state
        .db
        .lock()
        .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
    db::update_device_endpoint(&conn, &device.device_id, endpoint_id)
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(serde_json::json!({
        "ok": true,
        "device_id": device.device_id,
        "iroh_endpoint_id": endpoint_id,
    })))
}
