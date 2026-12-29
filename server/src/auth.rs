use crate::config::AppConfig;
use crate::db;
use crate::jwt;
use crate::models::{DeviceInfo, ErrorResponse, UserInfo};
use crate::AppState;
use axum::http::{header, HeaderMap, StatusCode};
use axum::Json;

pub type ApiError = (StatusCode, Json<ErrorResponse>);

pub const ADMIN_SESSION_COOKIE: &str = "anysend_admin_session";
pub const USER_SESSION_COOKIE: &str = "anysend_user_session";

pub fn api_err(code: StatusCode, msg: impl Into<String>) -> ApiError {
    (code, Json(ErrorResponse { error: msg.into() }))
}

pub fn extract_bearer(headers: &HeaderMap) -> Option<String> {
    headers
        .get(header::AUTHORIZATION)
        .and_then(|v| v.to_str().ok())
        .and_then(|s| s.strip_prefix("Bearer ").or_else(|| s.strip_prefix("bearer ")))
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
}

fn extract_cookie(headers: &HeaderMap, name: &str) -> Option<String> {
    let raw = headers.get(header::COOKIE)?.to_str().ok()?;
    for pair in raw.split(';') {
        let pair = pair.trim();
        if let Some(rest) = pair.strip_prefix(name) {
            if let Some(value) = rest.strip_prefix('=') {
                let v = value.trim();
                if !v.is_empty() {
                    return Some(v.to_string());
                }
            }
        }
    }
    None
}

pub fn cookie_header(name: &str, value: &str, max_age: i64) -> String {
    format!(
        "{}={}; Path=/; HttpOnly; SameSite=Lax; Max-Age={}",
        name, value, max_age
    )
}

pub fn clear_cookie_header(name: &str) -> String {
    format!("{}=deleted; Path=/; HttpOnly; SameSite=Lax; Max-Age=0", name)
}

/// 用 ADMIN_TOKEN 换取管理后台会话（HttpOnly Cookie，24h）
pub fn issue_admin_session(cfg: &AppConfig) -> Result<String, ApiError> {
    let secret = jwt::derive_secret(&cfg.admin_token, "admin-session");
    let now = chrono::Utc::now().timestamp();
    let payload = serde_json::json!({
        "v": 1,
        "purpose": "admin-session",
        "iat": now,
        "exp": now + 24 * 3600,
    });
    let token = jwt::sign_token(&secret, &payload);
    Ok(token)
}

pub fn verify_admin_session(headers: &HeaderMap, cfg: &AppConfig) -> bool {
    let Some(token) = extract_cookie(headers, ADMIN_SESSION_COOKIE) else {
        return false;
    };
    let secret = jwt::derive_secret(&cfg.admin_token, "admin-session");
    let Some(payload) = jwt::verify_token(&secret, &token) else {
        return false;
    };
    payload.get("purpose").and_then(|v| v.as_str()) == Some("admin-session")
}

/// 管理页 / 管理 API 专用：未登录一律 401（不再接受 Bearer ADMIN_TOKEN）
pub fn require_admin_session(headers: &HeaderMap, cfg: &AppConfig) -> Result<(), ApiError> {
    if verify_admin_session(headers, cfg) {
        Ok(())
    } else {
        Err(api_err(StatusCode::UNAUTHORIZED, "管理员会话无效或已过期"))
    }
}

/// /user 页面与用户 API 专用会话。`pw_version` 是用户的网页会话版本号：
/// 改密/重置密码后服务端递增，旧会话里的 `pw` 声明对不上即视为失效。
pub fn issue_user_session(cfg: &AppConfig, user_id: &str, pw_version: i64) -> Result<String, ApiError> {
    let secret = jwt::derive_secret(&cfg.session_secret, "user-session");
    let now = chrono::Utc::now().timestamp();
    let payload = serde_json::json!({
        "v": 1,
        "purpose": "user-session",
        "sub": user_id,
        "pw": pw_version,
        "iat": now,
        "exp": now + 24 * 3600,
    });
    let token = jwt::sign_token(&secret, &payload);
    Ok(token)
}

/// 返回 (user_id, pw_version)；无效/过期返回 None。
/// pw 声明缺失时按 0 处理（兼容旧会话），由 require_user_session 与库内版本比对。
pub fn verify_user_session(headers: &HeaderMap, cfg: &AppConfig) -> Option<(String, i64)> {
    let token = extract_cookie(headers, USER_SESSION_COOKIE)?;
    let secret = jwt::derive_secret(&cfg.session_secret, "user-session");
    let payload = jwt::verify_token(&secret, &token)?;
    if payload.get("purpose").and_then(|v| v.as_str()) != Some("user-session") {
        return None;
    }
    let user_id = payload.get("sub").and_then(|v| v.as_str())?.to_string();
    let pw = payload.get("pw").and_then(|v| v.as_i64()).unwrap_or(0);
    Some((user_id, pw))
}

pub fn require_user_session(
    headers: &HeaderMap,
    state: &AppState,
) -> Result<UserInfo, ApiError> {
    let (user_id, pw_claim) = verify_user_session(headers, &state.config)
        .ok_or_else(|| api_err(StatusCode::UNAUTHORIZED, "用户会话无效或已过期"))?;
    let conn = state
        .db
        .lock()
        .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
    let user = db::get_user_by_id(&conn, &user_id)
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .ok_or_else(|| api_err(StatusCode::UNAUTHORIZED, "用户不存在"))?;
    // 密码改过 → 旧网页会话全部失效，必须重新登录
    let cur_pw = db::get_pw_version(&conn, &user.user_id)
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    if pw_claim != cur_pw {
        return Err(api_err(
            StatusCode::UNAUTHORIZED,
            "密码已变更，请重新登录",
        ));
    }
    Ok(user)
}

/// 用户级接口（头像等）：客户端 Bearer 设备 Token 或网页用户会话 Cookie 都接受
pub fn require_user_identity(
    headers: &HeaderMap,
    state: &AppState,
) -> Result<UserInfo, ApiError> {
    if let Some(token) = extract_bearer(headers) {
        let (_device, user) = authenticate_device_token(&token, state)?;
        return Ok(user);
    }
    require_user_session(headers, state)
}

pub fn require_device(
    headers: &HeaderMap,
    state: &AppState,
) -> Result<(DeviceInfo, UserInfo), ApiError> {
    let token = extract_bearer(headers)
        .ok_or_else(|| api_err(StatusCode::UNAUTHORIZED, "缺少设备 Bearer Token"))?;
    authenticate_device_token(&token, state)
}

pub fn authenticate_device_token(
    token: &str,
    state: &AppState,
) -> Result<(DeviceInfo, UserInfo), ApiError> {
    let conn = state
        .db
        .lock()
        .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
    let pair = db::get_device_user_by_token(&conn, token)
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, format!("鉴权查询失败: {e}")))?;
    match pair {
        Some((device, user)) => {
            let _ = db::touch_device_seen(&conn, &device.device_id);
            Ok((device, user))
        }
        None => Err(api_err(StatusCode::UNAUTHORIZED, "设备 Token 无效或已失效")),
    }
}
