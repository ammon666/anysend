// ============================== 管理后台 ==============================
// ADMIN_TOKEN 只用于：POST /admin/login 换 HttpOnly 会话 Cookie（24h）。
// 管理页与管理 API 全部走会话校验；不再接受 Bearer ADMIN_TOKEN。
use crate::auth::{
    api_err, clear_cookie_header, cookie_header, issue_admin_session, require_admin_session,
    verify_admin_session, ADMIN_SESSION_COOKIE, ApiError,
};
use crate::config::AppConfig;
use crate::db;
use crate::models::{
    AdminDeviceRow, AdminMessageRow, AdminSettings, AdminStats, AdminUserRow, CreateInviteRequest,
    DeviceInfo, InviteInfo, MessageListQuery, UpdateDeviceDisabledRequest, UpdateSettingsRequest,
};
use crate::AppState;
use axum::extract::{Path, State};
use uuid::Uuid;
use axum::http::{header, HeaderMap, StatusCode};
use axum::response::{Html, IntoResponse, Redirect};
use axum::routing::{delete, get, patch, post};
use axum::{Json, Router};
use chrono::Utc;
use rusqlite::OptionalExtension;
use serde_json::json;

const SETTING_ALLOW_REGISTRATION: &str = "allow_registration";
const SETTING_RETENTION_DAYS: &str = "retention_days";

/// 注册开关是否关闭（供 /register 校验）
pub fn registration_closed(conn: &rusqlite::Connection) -> bool {
    match db::get_setting(conn, SETTING_ALLOW_REGISTRATION) {
        Ok(Some(v)) => v != "true",
        _ => true, // 默认关闭，需在管理页显式开启
    }
}

pub fn router() -> Router<AppState> {
    Router::new()
        .route(
            "/admin/login",
            get(admin_login_page).post(admin_login),
        )
        .route("/admin/logout", post(admin_logout))
        .route("/admin", get(admin_page))
        .route("/favicon.ico", get(favicon_ico))
        .route("/api/v1/admin/stats", get(admin_stats))
        .route("/api/v1/admin/users", get(admin_list_users))
        .route("/api/v1/admin/users/batch", post(admin_batch_users))
        .route(
            "/api/v1/admin/users/{user_id}/temp-password",
            get(admin_get_temp_password),
        )
        .route("/api/v1/admin/devices", get(admin_list_devices))
        .route(
            "/api/v1/admin/users/{user_id}",
            delete(admin_delete_user),
        )
        .route(
            "/api/v1/admin/devices/{device_id}",
            delete(admin_delete_device).patch(admin_update_device),
        )
        .route("/api/v1/admin/messages", get(admin_list_messages))
        .route("/api/v1/admin/messages/delete", post(admin_delete_messages))
        .route(
            "/api/v1/admin/invites",
            get(admin_list_invites).post(admin_create_invite),
        )
        .route(
            "/api/v1/admin/invites/{code}",
            delete(admin_delete_invite),
        )
        .route("/api/v1/admin/settings", get(admin_get_settings).put(admin_put_settings))
}

// ------------------------------ 登录 ------------------------------

async fn admin_login_page() -> Html<&'static str> {
    Html(include_str!("admin_login.html"))
}

#[derive(Debug, serde::Deserialize)]
pub struct AdminLoginRequest {
    pub token: String,
}

async fn admin_login(
    State(state): State<AppState>,
    Json(req): Json<AdminLoginRequest>,
) -> Result<impl IntoResponse, ApiError> {
    // 管理令牌只在这里比较（常量时间）；不记录到日志
    // 登录限速：15 分钟窗口内最多 10 次失败尝试之外的尝试直接拒绝
    if !state.limiter.check("admin-login", 10, 15 * 60) {
        tracing::warn!("管理后台登录被限速");
        return Err(api_err(
            StatusCode::TOO_MANY_REQUESTS,
            "尝试过于频繁，请稍后再试",
        ));
    }
    let token_ok = !state.config.admin_token.is_empty()
        && crate::jwt::constant_time_eq_digest(req.token.trim(), &state.config.admin_token);
    if !token_ok {
        tracing::warn!("管理后台登录失败（令牌不匹配）");
        return Err(api_err(StatusCode::UNAUTHORIZED, "管理令牌错误"));
    }
    let cookie = issue_admin_session(&state.config)?;
    let value = cookie_header(ADMIN_SESSION_COOKIE, &cookie, 24 * 3600);
    let mut resp = (StatusCode::OK, Json(json!({ "ok": true }))).into_response();
    if let Ok(v) = header::HeaderValue::from_str(&value) {
        resp.headers_mut().append(header::SET_COOKIE, v);
    }
    Ok(resp)
}

async fn admin_logout() -> impl IntoResponse {
    let value = clear_cookie_header(ADMIN_SESSION_COOKIE);
    let mut resp = (StatusCode::OK, Json(json!({ "ok": true }))).into_response();
    if let Ok(v) = header::HeaderValue::from_str(&value) {
        resp.headers_mut().append(header::SET_COOKIE, v);
    }
    resp
}

async fn admin_page(
    headers: HeaderMap,
    State(state): State<AppState>,
) -> Result<Html<&'static str>, Redirect> {
    if !verify_admin_session(&headers, &state.config) {
        return Err(Redirect::to("/admin/login"));
    }
    Ok(Html(include_str!("admin.html")))
}

// ------------------------------ 统计 / 用户 / 设备 ------------------------------

async fn admin_stats(
    headers: HeaderMap,
    State(state): State<AppState>,
) -> Result<Json<AdminStats>, ApiError> {
    require_admin_session(&headers, &state.config)?;
    let conn = state
        .db
        .lock()
        .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
    let count = |sql: &str| -> i64 {
        conn.query_row(sql, [], |r| r.get(0)).unwrap_or(0)
    };
    let stats = AdminStats {
        users: count("SELECT COUNT(*) FROM users"),
        devices: count("SELECT COUNT(*) FROM devices"),
        groups: count("SELECT COUNT(*) FROM groups"),
        offline_messages: count("SELECT COUNT(*) FROM offline_messages"),
        offline_blobs: count("SELECT COUNT(*) FROM offline_blobs"),
        blob_disk_bytes: count(
            "SELECT COALESCE(SUM(file_size), 0) FROM offline_blobs WHERE deleted = 0",
        ),
        invites: count("SELECT COUNT(*) FROM invite_codes WHERE expire_at > strftime('%s','now')"),
        webhooks: count("SELECT COUNT(*) FROM webhooks"),
    };
    Ok(Json(stats))
}

async fn admin_list_users(
    headers: HeaderMap,
    State(state): State<AppState>,
) -> Result<Json<Vec<AdminUserRow>>, ApiError> {
    require_admin_session(&headers, &state.config)?;
    let conn = state
        .db
        .lock()
        .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
    let mut stmt = conn
        .prepare(
            "SELECT u.user_id, u.username, u.created_at, u.disabled, u.must_change_password,
                    (SELECT COUNT(*) FROM devices d WHERE d.user_id = u.user_id) AS device_count,
                    (SELECT COUNT(*) FROM offline_messages m WHERE m.to_device_id IN
                        (SELECT device_id FROM devices WHERE user_id = u.user_id)) AS message_count,
                    COALESCE(u.avatar_version, 0),
                    u.temp_password IS NOT NULL AS has_temp_password
             FROM users u
             ORDER BY u.created_at ASC",
        )
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    let rows = stmt
        .query_map([], |r| {
            Ok(AdminUserRow {
                user_id: r.get(0)?,
                username: r.get(1)?,
                created_at: r.get(2)?,
                disabled: r.get(3)?,
                must_change_password: r.get(4)?,
                device_count: r.get(5)?,
                message_count: r.get(6)?,
                avatar_version: r.get(7)?,
                has_temp_password: r.get(8)?,
            })
        })
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .collect::<Result<Vec<_>, _>>()
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(rows))
}

async fn admin_delete_user(
    headers: HeaderMap,
    State(state): State<AppState>,
    Path(user_id): Path<String>,
) -> Result<Json<serde_json::Value>, ApiError> {
    require_admin_session(&headers, &state.config)?;
    let conn = state
        .db
        .lock()
        .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
    let devices: Vec<String> = {
        let mut stmt = conn
            .prepare("SELECT device_id FROM devices WHERE user_id = ?1")
            .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
        let mapped = stmt
            .query_map([&user_id], |r| r.get(0))
            .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
        mapped.filter_map(|r| r.ok()).collect()
    };
    let mut deleted_devices = 0;
    let mut purged_messages = 0;
    for device_id in &devices {
        purged_messages += db::purge_device_offline_messages(&conn, device_id)
            .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
        conn.execute(
            "DELETE FROM devices WHERE device_id = ?1",
            [&device_id],
        )
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
        deleted_devices += 1;
    }
    let _ = db::purge_user_webhooks(&conn, &user_id);
    let deleted_users = conn
        .execute("DELETE FROM users WHERE user_id = ?1", [&user_id])
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    drop(conn);
    crate::web::purge_avatar_history(&state, &user_id);
    Ok(Json(json!({
        "ok": true,
        "deleted_users": deleted_users,
        "deleted_devices": deleted_devices,
        "purged_messages": purged_messages
    })))
}

async fn admin_batch_users(
    headers: HeaderMap,
    State(state): State<AppState>,
    Json(req): Json<AdminUserBatchRequest>,
) -> Result<Json<serde_json::Value>, ApiError> {
    require_admin_session(&headers, &state.config)?;
    if req.user_ids.is_empty() {
        return Err(api_err(StatusCode::BAD_REQUEST, "未选择用户"));
    }
    let action = req.action.as_str();
    if !matches!(action, "reset_password" | "disable" | "enable" | "delete") {
        return Err(api_err(StatusCode::BAD_REQUEST, "未知操作"));
    }
    let mut affected = 0usize;
    let mut kick_device_ids: Vec<String> = Vec::new();
    // A1（阿蒙确认的妥协方案）：重置为随机临时密码；明文暂存 temp_password 供管理页
    // 查看/复制，用户重新改密成功后清除。日志只记动作，不落明文。
    let mut temp_passwords: Vec<serde_json::Value> = Vec::new();
    {
        let conn = state
            .db
            .lock()
            .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
    for id in &req.user_ids {
        let n = match action {
            "reset_password" => {
                let full = format!("{}{}", Uuid::new_v4().simple(), Uuid::new_v4().simple());
                let temp = full[..12].to_string();
                db::update_password(&conn, id, &db::hash_password(&temp))
                    .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
                db::set_temp_password(&conn, id, Some(&temp))
                    .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
                db::bump_pw_version(&conn, id)
                    .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
                db::admin_set_must_change_password(&conn, id, true)
                    .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
                if let Ok(Some(username)) = conn.query_row(
                    "SELECT username FROM users WHERE user_id = ?1",
                    rusqlite::params![id],
                    |r| r.get::<_, Option<String>>(0),
                ) {
                    temp_passwords.push(serde_json::json!({
                        "user_id": id, "username": username, "temp_password": temp
                    }));
                }
                1
            }
            "disable" => db::admin_set_user_disabled(&conn, id, true)
                .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?,
            "enable" => db::admin_set_user_disabled(&conn, id, false)
                .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?,
            _ => {
                let devices: Vec<String> = {
                    let mut stmt = conn
                        .prepare("SELECT device_id FROM devices WHERE user_id = ?1")
                        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
                    let mapped = stmt
                        .query_map([id], |r| r.get(0))
                        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
                    mapped.filter_map(|r| r.ok()).collect()
                };
                let mut n = 0usize;
                for d in devices {
                    let _ = db::purge_device_offline_messages(&conn, &d);
                    n += conn
                        .execute("DELETE FROM devices WHERE device_id = ?1", [&d])
                        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
                    kick_device_ids.push(d);
                }
                let _ = db::purge_user_webhooks(&conn, id);
                conn.execute("DELETE FROM users WHERE user_id = ?1", [id])
                    .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
            }
        };
        affected += n as usize;
    }
    }
    // 批量删除用户的设备：踢下线（锁释放后再 await）
    for d in kick_device_ids {
        let _ = state.presence.drop_connection(&d).await;
    }
    tracing::info!("管理后台批量操作: action={} 用户数={} affected={}", action, req.user_ids.len(), affected);
    Ok(Json(
        json!({ "ok": true, "affected": affected, "temp_passwords": temp_passwords }),
    ))
}

/// 管理页查看/复制重置后的临时明文密码。
/// 用户改密成功后 temp_password 已清除，这里返回 404；查看/复制动作记日志（不含明文）。
async fn admin_get_temp_password(
    headers: HeaderMap,
    State(state): State<AppState>,
    Path(user_id): Path<String>,
) -> Result<Json<serde_json::Value>, ApiError> {
    require_admin_session(&headers, &state.config)?;
    let conn = state
        .db
        .lock()
        .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
    let (username, temp) = conn
        .query_row(
            "SELECT username, temp_password FROM users WHERE user_id = ?1",
            rusqlite::params![user_id],
            |r| Ok((r.get::<_, String>(0)?, r.get::<_, Option<String>>(1)?)),
        )
        .map_err(|_| api_err(StatusCode::NOT_FOUND, "用户不存在"))?;
    match temp {
        Some(t) => {
            tracing::info!(
                "管理后台查看临时密码: user={}（查看/复制动作已记录，明文不写入日志）",
                username
            );
            Ok(Json(json!({
                "user_id": user_id,
                "username": username,
                "temp_password": t
            })))
        }
        None => Err(api_err(
            StatusCode::NOT_FOUND,
            "该用户当前没有待更换的临时密码（已改密或未重置）",
        )),
    }
}

async fn favicon_ico() -> impl IntoResponse {
    (
        [(header::CONTENT_TYPE, "image/x-icon")],
        include_bytes!("favicon.ico").as_slice(),
    )
}

#[derive(Debug, serde::Deserialize)]
pub struct AdminUserBatchRequest {
    pub action: String,
    pub user_ids: Vec<String>,
}

async fn admin_list_devices(
    headers: HeaderMap,
    State(state): State<AppState>,
) -> Result<Json<Vec<AdminDeviceRow>>, ApiError> {
    require_admin_session(&headers, &state.config)?;
    let conn = state
        .db
        .lock()
        .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
    let mut stmt = conn
        .prepare(
            "SELECT d.device_id, d.user_id, u.username, d.device_name, d.platform,
                    d.last_seen_at, d.disabled,
                    (SELECT COUNT(*) FROM offline_messages m WHERE m.to_device_id = d.device_id)
                        AS pending_messages,
                    COALESCE(u.avatar_version, 0)
             FROM devices d
             LEFT JOIN users u ON u.user_id = d.user_id
             ORDER BY d.last_seen_at DESC",
        )
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    let rows = stmt
        .query_map([], |r| {
            Ok(AdminDeviceRow {
                device_id: r.get(0)?,
                user_id: r.get(1)?,
                username: r.get::<_, Option<String>>(2)?.unwrap_or_default(),
                device_name: r.get(3)?,
                platform: r.get(4)?,
                last_seen_at: r.get(5)?,
                disabled: r.get::<_, i64>(6)? != 0,
                pending_messages: r.get(7)?,
                avatar_version: r.get(8)?,
            })
        })
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .collect::<Result<Vec<_>, _>>()
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(rows))
}

async fn admin_delete_device(
    headers: HeaderMap,
    State(state): State<AppState>,
    Path(device_id): Path<String>,
) -> Result<Json<serde_json::Value>, ApiError> {
    require_admin_session(&headers, &state.config)?;
    let (purged, deleted) = {
        let conn = state
            .db
            .lock()
            .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
        let purged = db::purge_device_offline_messages(&conn, &device_id)
            .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
        let deleted = conn
            .execute("DELETE FROM devices WHERE device_id = ?1", [&device_id])
            .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
        (purged, deleted)
    };
    // 删除设备同样踢下线
    let _ = state
        .presence
        .send_json(
            &device_id,
            &serde_json::json!({ "event": "device_revoked", "reason": "admin_deleted" }),
        )
        .await;
    let _ = state.presence.drop_connection(&device_id).await;
    Ok(Json(json!({ "ok": true, "deleted": deleted, "purged_messages": purged })))
}

async fn admin_update_device(
    headers: HeaderMap,
    State(state): State<AppState>,
    Path(device_id): Path<String>,
    Json(req): Json<UpdateDeviceDisabledRequest>,
) -> Result<Json<serde_json::Value>, ApiError> {
    require_admin_session(&headers, &state.config)?;
    let updated = {
        let conn = state
            .db
            .lock()
            .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
        conn.execute(
            "UPDATE devices SET disabled = ?1 WHERE device_id = ?2",
            rusqlite::params![if req.disabled { 1 } else { 0 }, device_id],
        )
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
    };
    if req.disabled {
        let _ = state.presence.drop_connection(&device_id).await;
    }
    Ok(Json(json!({ "ok": true, "updated": updated })))
}

// ------------------------------ 消息 ------------------------------

async fn admin_list_messages(
    headers: HeaderMap,
    State(state): State<AppState>,
    axum::extract::Query(query): axum::extract::Query<MessageListQuery>,
) -> Result<Json<Vec<AdminMessageRow>>, ApiError> {
    require_admin_session(&headers, &state.config)?;
    let conn = state
        .db
        .lock()
        .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;

    let mut sql = String::from(
        "SELECT m.msg_id, m.to_device_id, m.from_user_id, m.to_user_id, m.group_id,
                m.msg_type, m.created_at, m.expire_at
         FROM offline_messages m
         LEFT JOIN devices d ON d.device_id = m.to_device_id",
    );
    let mut where_clauses: Vec<String> = Vec::new();
    if let Some(device_id) = &query.device_id {
        where_clauses.push(format!("m.to_device_id = '{}'", device_id.replace('\'', "")));
    }
    if let Some(user_id) = &query.user_id {
        where_clauses.push(format!(
            "d.user_id = '{}'",
            user_id.replace('\'', "")
        ));
    }
    if !where_clauses.is_empty() {
        sql.push_str(" WHERE ");
        sql.push_str(&where_clauses.join(" AND "));
    }
    sql.push_str(" ORDER BY m.created_at DESC LIMIT ");
    let limit = query.limit.unwrap_or(100).clamp(1, 500);
    sql.push_str(&limit.to_string());

    let mut stmt = conn
        .prepare(&sql)
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    let rows = stmt
        .query_map([], |r| {
            Ok(AdminMessageRow {
                msg_id: r.get(0)?,
                to_device_id: r.get(1)?,
                from_user_id: r.get(2)?,
                to_user_id: r.get(3)?,
                group_id: r.get(4)?,
                msg_type: r.get(5)?,
                created_at: r.get(6)?,
                expire_at: r.get(7)?,
            })
        })
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .collect::<Result<Vec<_>, _>>()
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(rows))
}

#[derive(Debug, serde::Deserialize)]
pub struct DeleteMessagesRequest {
    pub msg_ids: Vec<String>,
}

async fn admin_delete_messages(
    headers: HeaderMap,
    State(state): State<AppState>,
    Json(req): Json<DeleteMessagesRequest>,
) -> Result<Json<serde_json::Value>, ApiError> {
    require_admin_session(&headers, &state.config)?;
    let conn = state
        .db
        .lock()
        .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
    let mut deleted = 0;
    for msg_id in &req.msg_ids {
        deleted += conn
            .execute("DELETE FROM offline_messages WHERE msg_id = ?1", [msg_id])
            .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    }
    Ok(Json(json!({ "ok": true, "deleted": deleted })))
}

// ------------------------------ 邀请码 ------------------------------

async fn admin_create_invite(
    headers: HeaderMap,
    State(state): State<AppState>,
    Json(req): Json<CreateInviteRequest>,
) -> Result<Json<InviteInfo>, ApiError> {
    require_admin_session(&headers, &state.config)?;
    let expire_hours = req.expire_hours.unwrap_or(24).clamp(1, 720);
    let note = req.note.unwrap_or_default().trim().to_string();
    let max_uses = req.max_uses.unwrap_or(1).clamp(1, 100);

    let conn = state
        .db
        .lock()
        .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
    let code = db::create_invite_code();
    let now = Utc::now().timestamp();
    let expire_at = now + expire_hours * 3600;
    db::insert_invite(&conn, &code, max_uses, &note, expire_at)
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

async fn admin_list_invites(
    headers: HeaderMap,
    State(state): State<AppState>,
) -> Result<Json<Vec<InviteInfo>>, ApiError> {
    require_admin_session(&headers, &state.config)?;
    let conn = state
        .db
        .lock()
        .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
    let invites = db::list_invites(&conn)
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(invites))
}

async fn admin_delete_invite(
    headers: HeaderMap,
    State(state): State<AppState>,
    Path(code): Path<String>,
) -> Result<Json<serde_json::Value>, ApiError> {
    require_admin_session(&headers, &state.config)?;
    let conn = state
        .db
        .lock()
        .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
    let deleted = conn
        .execute("DELETE FROM invite_codes WHERE code = ?1", [code])
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(json!({ "ok": true, "deleted": deleted })))
}

// ------------------------------ 设置 ------------------------------

async fn admin_get_settings(
    headers: HeaderMap,
    State(state): State<AppState>,
) -> Result<Json<AdminSettings>, ApiError> {
    require_admin_session(&headers, &state.config)?;
    let conn = state
        .db
        .lock()
        .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
    let allow = db::get_setting(&conn, SETTING_ALLOW_REGISTRATION)
        .ok()
        .flatten()
        .map(|v| v == "true")
        .unwrap_or(false);
    let retention = db::get_setting(&conn, SETTING_RETENTION_DAYS)
        .ok()
        .flatten()
        .and_then(|v| v.parse::<i64>().ok())
        .unwrap_or(7);
    Ok(Json(AdminSettings {
        allow_registration: allow,
        retention_days: retention,
    }))
}

async fn admin_put_settings(
    headers: HeaderMap,
    State(state): State<AppState>,
    Json(req): Json<UpdateSettingsRequest>,
) -> Result<Json<AdminSettings>, ApiError> {
    require_admin_session(&headers, &state.config)?;
    let conn = state
        .db
        .lock()
        .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
    if let Some(allow) = req.allow_registration {
        db::set_setting(&conn, SETTING_ALLOW_REGISTRATION, if allow { "true" } else { "false" })
            .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    }
    if let Some(days) = req.retention_days {
        let days = days.clamp(1, 365);
        db::set_setting(&conn, SETTING_RETENTION_DAYS, &days.to_string())
            .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    }
    let allow = db::get_setting(&conn, SETTING_ALLOW_REGISTRATION)
        .ok()
        .flatten()
        .map(|v| v == "true")
        .unwrap_or(false);
    let retention = db::get_setting(&conn, SETTING_RETENTION_DAYS)
        .ok()
        .flatten()
        .and_then(|v| v.parse::<i64>().ok())
        .unwrap_or(7);
    Ok(Json(AdminSettings {
        allow_registration: allow,
        retention_days: retention,
    }))
}

/// 离线消息/文件过期秒数（管理设置 retention_days，默认 7 天）
pub fn effective_retention_secs(conn: &rusqlite::Connection) -> i64 {
    let days = db::get_setting(conn, SETTING_RETENTION_DAYS)
        .ok()
        .flatten()
        .and_then(|v| v.parse::<i64>().ok())
        .filter(|d| (1..=365).contains(d))
        .unwrap_or(7);
    days * 24 * 3600
}
