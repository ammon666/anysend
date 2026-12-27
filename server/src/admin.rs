// ============================== 管理后台 ==============================
// /admin 静态页面 + /api/v1/admin/* 管理 API（统一使用 ADMIN_TOKEN Bearer 鉴权）

use crate::auth::{api_err, require_admin, ApiError};
use crate::config::AppConfig;
use crate::db;
use crate::models::{
    AdminDeviceRow, AdminMessageRow, AdminSettings, AdminStats, AdminUserRow,
    MessageListQuery, UpdateDeviceDisabledRequest, UpdateSettingsRequest,
};
use crate::AppState;
use axum::extract::{Path, Query, State};
use axum::http::{HeaderMap, StatusCode};
use axum::response::Html;
use axum::routing::{delete, get};
use axum::{Json, Router};
use rusqlite::{params, Connection};
use serde_json::json;
use std::sync::MutexGuard;

pub const SETTING_ALLOW_REGISTRATION: &str = "allow_registration";
pub const SETTING_RETENTION_DAYS: &str = "retention_days";

pub fn router() -> Router<AppState> {
    Router::new()
        .route("/admin", get(admin_page))
        .route("/api/v1/admin/stats", get(admin_stats))
        .route("/api/v1/admin/users", get(admin_list_users))
        .route("/api/v1/admin/users/{user_id}", delete(admin_delete_user))
        .route("/api/v1/admin/devices", get(admin_list_devices))
        .route(
            "/api/v1/admin/devices/{device_id}",
            delete(admin_delete_device).patch(admin_update_device),
        )
        .route(
            "/api/v1/admin/messages",
            get(admin_list_messages).delete(admin_delete_messages),
        )
        .route("/api/v1/admin/invites/{code}", delete(admin_delete_invite))
        .route(
            "/api/v1/admin/settings",
            get(admin_get_settings).put(admin_put_settings),
        )
}

fn lock_db(state: &AppState) -> Result<MutexGuard<'_, Connection>, ApiError> {
    state
        .db
        .lock()
        .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))
}

pub async fn admin_page() -> Html<&'static str> {
    Html(include_str!("admin.html"))
}

/// 管理后台是否已关闭新用户注册（默认开启；已有用户添加新设备不受影响）
pub fn registration_closed(conn: &Connection) -> bool {
    db::get_setting(conn, SETTING_ALLOW_REGISTRATION)
        .ok()
        .flatten()
        .map(|v| v != "1")
        .unwrap_or(false)
}

/// 当前生效的离线消息留存秒数（配置表覆盖 > 环境变量 EXPIRE_DAYS）
pub fn effective_retention_secs(conn: &Connection, cfg: &AppConfig) -> i64 {
    match db::get_setting(conn, SETTING_RETENTION_DAYS)
        .ok()
        .flatten()
        .and_then(|v| v.trim().parse::<i64>().ok())
    {
        Some(days) if days > 0 => days * 24 * 3600,
        _ => cfg.expire_secs,
    }
}

async fn admin_stats(
    headers: HeaderMap,
    State(state): State<AppState>,
) -> Result<Json<AdminStats>, ApiError> {
    require_admin(&headers, &state.config)?;
    let conn = lock_db(&state)?;
    let stats = conn
        .query_row(
            "SELECT (SELECT COUNT(*) FROM users),
                    (SELECT COUNT(*) FROM devices),
                    (SELECT COUNT(*) FROM groups),
                    (SELECT COUNT(*) FROM offline_messages),
                    (SELECT COUNT(*) FROM offline_blobs),
                    (SELECT COALESCE(SUM(file_size), 0) FROM offline_blobs),
                    (SELECT COUNT(*) FROM invite_codes),
                    (SELECT COUNT(*) FROM webhooks)
             WHERE 1 = 1",
            [],
            |r| {
                Ok(AdminStats {
                    users: r.get(0)?,
                    devices: r.get(1)?,
                    groups: r.get(2)?,
                    offline_messages: r.get(3)?,
                    offline_blobs: r.get(4)?,
                    blob_disk_bytes: r.get(5)?,
                    invites: r.get(6)?,
                    webhooks: r.get(7)?,
                })
            },
        )
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(stats))
}

async fn admin_list_users(
    headers: HeaderMap,
    State(state): State<AppState>,
) -> Result<Json<Vec<AdminUserRow>>, ApiError> {
    require_admin(&headers, &state.config)?;
    let conn = lock_db(&state)?;
    let mut stmt = conn
        .prepare(
            "SELECT u.user_id, u.username, u.display_name, u.role, u.created_at,
                    (SELECT COUNT(*) FROM devices d WHERE d.user_id = u.user_id),
                    (SELECT COUNT(*) FROM offline_messages m
                      WHERE m.to_user_id = u.user_id OR m.from_user_id = u.user_id)
             FROM users u ORDER BY u.created_at ASC",
        )
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    let mapped = stmt
        .query_map([], |r| {
            Ok(AdminUserRow {
                user_id: r.get(0)?,
                username: r.get(1)?,
                display_name: r.get(2)?,
                role: r.get(3)?,
                created_at: r.get(4)?,
                device_count: r.get(5)?,
                message_count: r.get(6)?,
            })
        })
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    let collected = mapped.collect::<Result<Vec<_>, _>>();
    let rows = collected.map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(rows))
}

async fn admin_delete_user(
    headers: HeaderMap,
    State(state): State<AppState>,
    Path(user_id): Path<String>,
) -> Result<Json<serde_json::Value>, ApiError> {
    require_admin(&headers, &state.config)?;
    let conn = lock_db(&state)?;

    // 先收集该用户设备拥有的离线文件，随后连库带盘一起清理
    let paths: Vec<String> = {
        let mut stmt = conn
            .prepare(
                "SELECT disk_path FROM offline_blobs
                 WHERE owner_device_id IN (SELECT device_id FROM devices WHERE user_id = ?1)",
            )
            .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
        let mapped = stmt
            .query_map(params![user_id], |r| r.get(0))
            .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
        let collected = mapped.collect::<Result<Vec<_>, _>>();
        collected.map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
    };

    let blobs = conn
        .execute(
            "DELETE FROM offline_blobs
             WHERE owner_device_id IN (SELECT device_id FROM devices WHERE user_id = ?1)",
            params![user_id],
        )
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    let msgs = conn
        .execute(
            "DELETE FROM offline_messages WHERE to_user_id = ?1 OR from_user_id = ?1",
            params![user_id],
        )
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    let users = conn
        .execute("DELETE FROM users WHERE user_id = ?1", params![user_id])
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    if users == 0 {
        return Err(api_err(StatusCode::NOT_FOUND, "用户不存在"));
    }
    // devices / group_members 由外键级联删除；磁盘文件尽力清理
    for p in &paths {
        let _ = std::fs::remove_file(p);
    }
    Ok(Json(json!({
        "deleted_users": users,
        "deleted_messages": msgs,
        "deleted_blobs": blobs,
    })))
}

async fn admin_list_devices(
    headers: HeaderMap,
    State(state): State<AppState>,
) -> Result<Json<Vec<AdminDeviceRow>>, ApiError> {
    require_admin(&headers, &state.config)?;
    let conn = lock_db(&state)?;
    let mut stmt = conn
        .prepare(
            "SELECT d.device_id, d.user_id, u.username, d.device_name, d.platform,
                    d.last_seen_at, d.disabled,
                    (SELECT COUNT(*) FROM offline_messages m WHERE m.to_device_id = d.device_id)
             FROM devices d JOIN users u ON d.user_id = u.user_id
             ORDER BY d.last_seen_at DESC",
        )
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    let mapped = stmt
        .query_map([], |r| {
            Ok(AdminDeviceRow {
                device_id: r.get(0)?,
                user_id: r.get(1)?,
                username: r.get(2)?,
                device_name: r.get(3)?,
                platform: r.get(4)?,
                last_seen_at: r.get(5)?,
                disabled: r.get::<_, i64>(6)? != 0,
                pending_messages: r.get(7)?,
            })
        })
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    let collected = mapped.collect::<Result<Vec<_>, _>>();
    let rows = collected.map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(rows))
}

async fn admin_delete_device(
    headers: HeaderMap,
    State(state): State<AppState>,
    Path(device_id): Path<String>,
) -> Result<Json<serde_json::Value>, ApiError> {
    require_admin(&headers, &state.config)?;
    let conn = lock_db(&state)?;

    let paths: Vec<String> = {
        let mut stmt = conn
            .prepare("SELECT disk_path FROM offline_blobs WHERE owner_device_id = ?1")
            .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
        let mapped = stmt
            .query_map(params![device_id], |r| r.get(0))
            .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
        let collected = mapped.collect::<Result<Vec<_>, _>>();
        collected.map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
    };

    let blobs = conn
        .execute(
            "DELETE FROM offline_blobs WHERE owner_device_id = ?1",
            params![device_id],
        )
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    let msgs = conn
        .execute(
            "DELETE FROM offline_messages WHERE to_device_id = ?1",
            params![device_id],
        )
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    let devs = conn
        .execute(
            "DELETE FROM devices WHERE device_id = ?1",
            params![device_id],
        )
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    if devs == 0 {
        return Err(api_err(StatusCode::NOT_FOUND, "设备不存在"));
    }
    for p in &paths {
        let _ = std::fs::remove_file(p);
    }
    Ok(Json(json!({
        "deleted_devices": devs,
        "deleted_messages": msgs,
        "deleted_blobs": blobs,
    })))
}

async fn admin_update_device(
    headers: HeaderMap,
    State(state): State<AppState>,
    Path(device_id): Path<String>,
    Json(req): Json<UpdateDeviceDisabledRequest>,
) -> Result<Json<serde_json::Value>, ApiError> {
    require_admin(&headers, &state.config)?;
    let conn = lock_db(&state)?;
    let n = conn
        .execute(
            "UPDATE devices SET disabled = ?1 WHERE device_id = ?2",
            params![req.disabled as i64, device_id],
        )
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    if n == 0 {
        return Err(api_err(StatusCode::NOT_FOUND, "设备不存在"));
    }
    Ok(Json(json!({ "device_id": device_id, "disabled": req.disabled })))
}

fn message_filter(q: &MessageListQuery) -> (String, Vec<String>) {
    let mut conds: Vec<String> = Vec::new();
    let mut args: Vec<String> = Vec::new();
    if let Some(d) = &q.device_id {
        if !d.trim().is_empty() {
            let idx = args.len() + 1;
            conds.push(format!("to_device_id = ?{}", idx));
            args.push(d.trim().to_string());
        }
    }
    if let Some(u) = &q.user_id {
        if !u.trim().is_empty() {
            let idx = args.len() + 1;
            conds.push(format!("(to_user_id = ?{0} OR from_user_id = ?{0})", idx));
            args.push(u.trim().to_string());
        }
    }
    let where_sql = if conds.is_empty() {
        String::new()
    } else {
        format!(" WHERE {}", conds.join(" AND "))
    };
    (where_sql, args)
}

async fn admin_list_messages(
    headers: HeaderMap,
    State(state): State<AppState>,
    Query(q): Query<MessageListQuery>,
) -> Result<Json<serde_json::Value>, ApiError> {
    require_admin(&headers, &state.config)?;
    let conn = lock_db(&state)?;
    let limit = q.limit.unwrap_or(100).clamp(1, 500);
    let (where_sql, mut args) = message_filter(&q);

    let total: i64 = conn
        .query_row(
            &format!("SELECT COUNT(*) FROM offline_messages{}", where_sql),
            rusqlite::params_from_iter(args.iter()),
            |r| r.get(0),
        )
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;

    args.push(limit.to_string());
    let sql = format!(
        "SELECT msg_id, to_device_id, from_user_id, to_user_id, group_id, msg_type, created_at, expire_at
         FROM offline_messages{} ORDER BY created_at DESC LIMIT ?{}",
        where_sql,
        args.len()
    );
    let mut stmt = conn
        .prepare(&sql)
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    let mapped = stmt
        .query_map(rusqlite::params_from_iter(args.iter()), |r| {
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
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    let collected = mapped.collect::<Result<Vec<_>, _>>();
    let rows = collected.map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(json!({ "total": total, "messages": rows })))
}

async fn admin_delete_messages(
    headers: HeaderMap,
    State(state): State<AppState>,
    Query(q): Query<MessageListQuery>,
) -> Result<Json<serde_json::Value>, ApiError> {
    require_admin(&headers, &state.config)?;
    let conn = lock_db(&state)?;
    let (where_sql, args) = message_filter(&q);
    let n = conn
        .execute(
            &format!("DELETE FROM offline_messages{}", where_sql),
            rusqlite::params_from_iter(args.iter()),
        )
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(json!({ "deleted_messages": n })))
}

async fn admin_delete_invite(
    headers: HeaderMap,
    State(state): State<AppState>,
    Path(code): Path<String>,
) -> Result<Json<serde_json::Value>, ApiError> {
    require_admin(&headers, &state.config)?;
    let conn = lock_db(&state)?;
    let n = conn
        .execute("DELETE FROM invite_codes WHERE code = ?1", params![code])
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    if n == 0 {
        return Err(api_err(StatusCode::NOT_FOUND, "邀请码不存在"));
    }
    Ok(Json(json!({ "deleted": n })))
}

fn read_settings(conn: &Connection, cfg: &AppConfig) -> AdminSettings {
    let allow = db::get_setting(conn, SETTING_ALLOW_REGISTRATION)
        .ok()
        .flatten()
        .map(|v| v == "1")
        .unwrap_or(true);
    let retention = db::get_setting(conn, SETTING_RETENTION_DAYS)
        .ok()
        .flatten()
        .and_then(|v| v.trim().parse::<i64>().ok())
        .unwrap_or_else(|| cfg.expire_secs / (24 * 3600));
    AdminSettings {
        allow_registration: allow,
        retention_days: retention,
    }
}

async fn admin_get_settings(
    headers: HeaderMap,
    State(state): State<AppState>,
) -> Result<Json<AdminSettings>, ApiError> {
    require_admin(&headers, &state.config)?;
    let conn = lock_db(&state)?;
    Ok(Json(read_settings(&conn, &state.config)))
}

async fn admin_put_settings(
    headers: HeaderMap,
    State(state): State<AppState>,
    Json(req): Json<UpdateSettingsRequest>,
) -> Result<Json<AdminSettings>, ApiError> {
    require_admin(&headers, &state.config)?;
    let conn = lock_db(&state)?;
    if let Some(a) = req.allow_registration {
        db::set_setting(&conn, SETTING_ALLOW_REGISTRATION, if a { "1" } else { "0" })
            .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    }
    if let Some(d) = req.retention_days {
        if !(1..=3650).contains(&d) {
            return Err(api_err(
                StatusCode::BAD_REQUEST,
                "retention_days 需在 1~3650 天之间",
            ));
        }
        db::set_setting(&conn, SETTING_RETENTION_DAYS, &d.to_string())
            .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    }
    Ok(Json(read_settings(&conn, &state.config)))
}