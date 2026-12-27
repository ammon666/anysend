use crate::config::AppConfig;
use crate::db;
use crate::models::{DeviceInfo, ErrorResponse, UserInfo};
use crate::AppState;
use axum::http::{HeaderMap, StatusCode};
use axum::Json;

pub type ApiError = (StatusCode, Json<ErrorResponse>);

pub fn api_err(code: StatusCode, msg: impl Into<String>) -> ApiError {
    (code, Json(ErrorResponse { error: msg.into() }))
}

pub fn extract_bearer(headers: &HeaderMap) -> Option<String> {
    headers
        .get(axum::http::header::AUTHORIZATION)
        .and_then(|v| v.to_str().ok())
        .and_then(|s| s.strip_prefix("Bearer ").or_else(|| s.strip_prefix("bearer ")))
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
}

#[allow(dead_code)]
pub fn require_admin(headers: &HeaderMap, cfg: &AppConfig) -> Result<(), ApiError> {
    let token = extract_bearer(headers)
        .ok_or_else(|| api_err(StatusCode::UNAUTHORIZED, "缺少管理员 Bearer Token"))?;
    if token != cfg.admin_token {
        return Err(api_err(StatusCode::FORBIDDEN, "管理员 Token 无效"));
    }
    Ok(())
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

pub fn require_admin_or_admin_device(
    headers: &HeaderMap,
    state: &AppState,
) -> Result<(), ApiError> {
    if let Some(token) = extract_bearer(headers) {
        if token == state.config.admin_token {
            return Ok(());
        }
        if let Ok((_dev, user)) = authenticate_device_token(&token, state) {
            if user.role == "admin" {
                return Ok(());
            }
        }
    }
    Err(api_err(StatusCode::FORBIDDEN, "需要管理员权限"))
}
