// ============================== 网页与账号 API ==============================
// /register（邀请码注册）、/user（个人中心：登录、改用户名/密码、设备管理、绑定 Token）
// ADMIN_TOKEN 不参与注册/绑定：注册只认数据库邀请码，绑定只认 binding_tokens。
use crate::auth::{
    api_err, clear_cookie_header, cookie_header, issue_user_session, require_device,
    require_user_identity, require_user_session, USER_SESSION_COOKIE, ApiError,
};
use crate::db;
use crate::jwt;
use crate::models::{
    BindDeviceRequest, BindDeviceResponse, BindingTokenRow, ChangePasswordRequest,
    ChangeUsernameRequest, CreateBindingTokenRequest, DeviceInfo, RenameDeviceRequest,
    UserLoginRequest, UserInfo, WebRegisterRequest,
};
use crate::AppState;
use axum::body::{Body, Bytes};
use axum::extract::{Path, State};
use axum::http::{header, HeaderMap, StatusCode};
use axum::response::{Html, IntoResponse, Redirect, Response};
use axum::routing::{delete, get, post, put};
use axum::{Json, Router};
use chrono::Utc;
use rusqlite::OptionalExtension;
use serde_json::json;
use uuid::Uuid;

pub fn router() -> Router<AppState> {
    Router::new()
        .route("/register", get(register_page))
        .route("/user", get(user_page))
        .route("/api/v1/web/register", post(web_register))
        .route("/api/v1/auth/login", post(user_login))
        .route("/api/v1/auth/logout", post(user_logout))
        .route("/api/v1/auth/me", get(user_me))
        .route("/api/v1/auth/bind", post(bind_device))
        .route(
            "/api/v1/user/username",
            put(change_username),
        )
        .route("/api/v1/user/password", put(change_password))
        .route(
            "/api/v1/user/devices/{device_id}",
            put(rename_my_device).delete(unbind_my_device),
        )
        .route(
            "/api/v1/user/devices/{device_id}/binding-token",
            get(my_device_binding_token),
        )
        .route(
            "/api/v1/user/binding-tokens",
            post(create_binding_token).get(list_binding_tokens),
        )
        .route(
            "/api/v1/user/binding-tokens/{token_id}",
            delete(revoke_binding_token),
        )
        // 头像：上传/移除需要本人身份（设备 Token 或网页会话），读取路径公开
        .route("/api/v1/avatar", put(put_avatar).delete(delete_avatar))
        .route("/avatars/{name}", get(get_avatar))
}

// ------------------------------ 头像（用户级，全设备共享） ------------------------------
// 客户端上传前负责裁成正方形并压缩到 ≤256px 的 PNG；服务端只做校验与存储。
// 文件名形如 <user_id>.v<n>.png：版本号进文件名，因此可给 immutable 长缓存，
// 版本没变客户端就不会再拉一次（阿蒙强调的「不改就不拉」）。
const MAX_AVATAR_BYTES: usize = 2 * 1024 * 1024;
const PNG_MAGIC: &[u8] = &[0x89, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A];

fn avatar_object_name(user_id: &str, version: i64) -> String {
    format!("{}.v{}.png", user_id, version)
}

fn valid_user_id(user_id: &str) -> bool {
    user_id.starts_with("u_")
        && user_id.len() <= 40
        && user_id
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-')
}

/// 头像文件名里的版本号永不复用：移除头像会把版本归零，若下次上传又从 v1 开始，
/// 旧 URL（Cache-Control: immutable，一年）会被浏览器/代理端缓存命中而显示旧图。
/// 因此在头像目录留一个 `.hwm`（high-water mark）sidecar 记录已发布的最大版本号。
fn avatar_hwm_path(dir: &std::path::Path, user_id: &str) -> std::path::PathBuf {
    dir.join(format!("{user_id}.hwm"))
}

fn read_avatar_hwm(dir: &std::path::Path, user_id: &str) -> i64 {
    std::fs::read_to_string(avatar_hwm_path(dir, user_id))
        .ok()
        .and_then(|s| s.trim().parse::<i64>().ok())
        .unwrap_or(0)
}

/// 清掉某用户的全部头像图片（换头像 / 移除头像），保留 .hwm 版本号标记
pub(crate) fn purge_avatars(state: &AppState, user_id: &str) {
    let Ok(entries) = std::fs::read_dir(&state.config.avatar_dir) else {
        return;
    };
    let prefix = format!("{}.", user_id);
    for entry in entries.flatten() {
        let name = entry.file_name().to_string_lossy().to_string();
        if name.starts_with(&prefix) && name.ends_with(".png") {
            let _ = std::fs::remove_file(entry.path());
        }
    }
}

/// 删号：图片与版本号标记一起清掉（新用户 ID 是随机串，不会复用）
pub(crate) fn purge_avatar_history(state: &AppState, user_id: &str) {
    purge_avatars(state, user_id);
    let _ = std::fs::remove_file(avatar_hwm_path(&state.config.avatar_dir, user_id));
}

fn avatar_404() -> Response {
    (StatusCode::NOT_FOUND, "avatar not found").into_response()
}

/// PUT /api/v1/avatar：body = PNG 原始字节（≤2MB）
async fn put_avatar(
    headers: HeaderMap,
    State(state): State<AppState>,
    body: Bytes,
) -> Result<Json<serde_json::Value>, ApiError> {
    let user = require_user_identity(&headers, &state)?;
    if body.is_empty() {
        return Err(api_err(StatusCode::BAD_REQUEST, "头像内容为空"));
    }
    if body.len() > MAX_AVATAR_BYTES {
        return Err(api_err(
            StatusCode::PAYLOAD_TOO_LARGE,
            "头像图片不能超过 2MB，请先裁剪压缩",
        ));
    }
    if !body.starts_with(PNG_MAGIC) {
        return Err(api_err(
            StatusCode::BAD_REQUEST,
            "头像需为 PNG 图片（客户端会自动裁剪为 256px 方形 PNG）",
        ));
    }
    let version = {
        let conn = state
            .db
            .lock()
            .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
        let mut v = db::bump_avatar_version(&conn, &user.user_id)
            .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
        let hwm = read_avatar_hwm(&state.config.avatar_dir, &user.user_id);
        if v <= hwm {
            v = hwm + 1;
            db::set_avatar_version(&conn, &user.user_id, v)
                .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
        }
        v
    };
    std::fs::create_dir_all(&state.config.avatar_dir)
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    purge_avatars(&state, &user.user_id);
    let name = avatar_object_name(&user.user_id, version);
    std::fs::write(state.config.avatar_dir.join(&name), &body)
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    let _ = std::fs::write(
        avatar_hwm_path(&state.config.avatar_dir, &user.user_id),
        version.to_string(),
    );
    state
        .presence
        .broadcast_profile(&user.user_id, version)
        .await;
    Ok(Json(json!({
        "ok": true,
        "avatar_version": version,
        "avatar_url": format!("/avatars/{}", name),
    })))
}

/// DELETE /api/v1/avatar：回到按用户名生成的默认头像
async fn delete_avatar(
    headers: HeaderMap,
    State(state): State<AppState>,
) -> Result<Json<serde_json::Value>, ApiError> {
    let user = require_user_identity(&headers, &state)?;
    {
        let conn = state
            .db
            .lock()
            .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
        db::reset_avatar_version(&conn, &user.user_id)
            .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    }
    purge_avatars(&state, &user.user_id);
    state.presence.broadcast_profile(&user.user_id, 0).await;
    Ok(Json(json!({ "ok": true, "avatar_version": 0 })))
}

/// GET /avatars/<user_id>.v<n>.png：公开读取，immutable 一年缓存
async fn get_avatar(State(state): State<AppState>, Path(name): Path<String>) -> Response {
    let Some(stem) = name.strip_suffix(".png") else {
        return avatar_404();
    };
    let Some((user_id, ver)) = stem.rsplit_once(".v") else {
        return avatar_404();
    };
    if ver.is_empty() || !ver.chars().all(|c| c.is_ascii_digit()) || !valid_user_id(user_id) {
        return avatar_404();
    }
    match std::fs::read(state.config.avatar_dir.join(&name)) {
        Ok(data) => Response::builder()
            .status(StatusCode::OK)
            .header(header::CONTENT_TYPE, "image/png")
            .header(header::CACHE_CONTROL, "public, max-age=31536000, immutable")
            .body(Body::from(data))
            .unwrap_or_else(|_| avatar_404()),
        Err(_) => avatar_404(),
    }
}

// ------------------------------ 页面 ------------------------------

async fn register_page() -> Html<&'static str> {
    Html(include_str!("register.html"))
}

async fn user_page() -> Html<&'static str> {
    Html(include_str!("user.html"))
}

// ------------------------------ 注册 / 登录 ------------------------------

fn validate_username(username: &str) -> Result<String, ApiError> {
    let name = username.trim().to_string();
    if name.len() < 2 || name.len() > 32 {
        return Err(api_err(StatusCode::BAD_REQUEST, "用户名长度需在 2~32 之间"));
    }
    if !name.chars().all(|c| c.is_ascii_alphabetic() || c.is_ascii_digit() || c == '_') {
        return Err(api_err(
            StatusCode::BAD_REQUEST,
            "用户名只能包含字母（区分大小写）、数字和下划线",
        ));
    }
    Ok(name)
}

fn validate_password(password: &str) -> Result<(), ApiError> {
    if password.len() < 6 {
        return Err(api_err(StatusCode::BAD_REQUEST, "密码至少 6 位"));
    }
    if password.len() > 128 {
        return Err(api_err(StatusCode::BAD_REQUEST, "密码最长 128 位"));
    }
    Ok(())
}

async fn web_register(
    State(state): State<AppState>,
    Json(req): Json<WebRegisterRequest>,
) -> Result<impl IntoResponse, ApiError> {
    // 注册限速：全局 60 分钟内最多 30 次（防刷库；个人规模完全够用）
    if !state.limiter.check("register", 30, 3600) {
        return Err(api_err(
            StatusCode::TOO_MANY_REQUESTS,
            "注册请求过于频繁，请稍后再试",
        ));
    }
    let username = validate_username(&req.username)?;
    validate_password(&req.password)?;
    let code = req.invite_code.trim().to_string();
    if code.is_empty() {
        return Err(api_err(StatusCode::BAD_REQUEST, "邀请码必填"));
    }

    let conn = state
        .db
        .lock()
        .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;

    if crate::admin::registration_closed(&conn) {
        return Err(api_err(StatusCode::FORBIDDEN, "服务器已关闭新用户注册"));
    }

    // 注册只认数据库邀请码；ADMIN_TOKEN 在这里只是普通字符串，绝不会命中
    let consumed = db::consume_invite(&conn, &code)
        .map_err(|e| match e {
            rusqlite::Error::QueryReturnedNoRows => {
                api_err(StatusCode::FORBIDDEN, "邀请码无效")
            }
            other => api_err(StatusCode::INTERNAL_SERVER_ERROR, other.to_string()),
        })?;
    if !consumed {
        return Err(api_err(StatusCode::FORBIDDEN, "邀请码无效、已过期或使用次数已满"));
    }

    if db::get_user_by_username(&conn, &username)
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .is_some()
    {
        return Err(api_err(StatusCode::CONFLICT, "用户名已被占用"));
    }

    let password_hash = db::hash_password(&req.password);
    let user = db::create_user(&conn, &username, &password_hash)
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    tracing::info!("新用户注册成功: {} ({})", user.username, user.user_id);
    let cookie = issue_user_session(&state.config, &user.user_id, 0)?;
    let mut resp =
        (StatusCode::OK, Json(json!({ "ok": true, "user": user }))).into_response();
    if let Ok(v) = header::HeaderValue::from_str(&cookie_header(
        USER_SESSION_COOKIE,
        &cookie,
        24 * 3600,
    )) {
        resp.headers_mut().append(header::SET_COOKIE, v);
    }
    Ok(resp)
}

async fn user_login(
    State(state): State<AppState>,
    Json(req): Json<UserLoginRequest>,
) -> Result<impl IntoResponse, ApiError> {
    let username = req.username.trim().to_string();
    // 登录限速：同一账号名 60s 内最多 8 次尝试，防在线爆破
    if !state
        .limiter
        .check(&format!("login:{}", username.to_lowercase()), 8, 60)
    {
        return Err(api_err(
            StatusCode::TOO_MANY_REQUESTS,
            "尝试过于频繁，请一分钟后再试",
        ));
    }
    let pair = {
        let conn = state
            .db
            .lock()
            .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
        db::get_user_with_password(&conn, &username)
            .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
    };
    let (user, stored_hash) = pair
        .filter(|(_, hash)| db::verify_password(&req.password, hash))
        .ok_or_else(|| api_err(StatusCode::FORBIDDEN, "用户名或密码错误"))?;
    let (disabled, must_change, pw_version) = {
        let conn = state
            .db
            .lock()
            .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
        let flags = db::get_user_flags(&conn, &user.user_id)
            .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
        let pw = db::get_pw_version(&conn, &user.user_id)
            .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
        (flags.0, flags.1, pw)
    };
    if disabled {
        return Err(api_err(StatusCode::FORBIDDEN, "账号已被管理员停用"));
    }
    let cookie = issue_user_session(&state.config, &user.user_id, pw_version)?;
    let mut resp = (StatusCode::OK, Json(json!({ "ok": true, "user": user, "must_change_password": must_change }))).into_response();
    if let Ok(v) = header::HeaderValue::from_str(&cookie_header(
        USER_SESSION_COOKIE,
        &cookie,
        24 * 3600,
    )) {
        resp.headers_mut().append(header::SET_COOKIE, v);
    }
    Ok(resp)
}

async fn user_logout() -> impl IntoResponse {
    let mut resp = (StatusCode::OK, Json(json!({ "ok": true }))).into_response();
    if let Ok(v) = header::HeaderValue::from_str(&clear_cookie_header(USER_SESSION_COOKIE)) {
        resp.headers_mut().append(header::SET_COOKIE, v);
    }
    resp
}

async fn user_me(
    headers: HeaderMap,
    State(state): State<AppState>,
) -> Result<Json<serde_json::Value>, ApiError> {
    let user = require_user_session(&headers, &state)?;
    let devices = {
        let conn = state
            .db
            .lock()
            .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
        db::list_devices_for_user(&conn, &user.user_id)
            .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
    };
    let online_set: Vec<String> = state.presence.online_device_ids().await;
    let devices: Vec<DeviceInfo> = devices
        .into_iter()
        .map(|mut d| {
            d.online = online_set.iter().any(|id| id == &d.device_id);
            d
        })
        .collect();
    let must_change = {
        let conn = state
            .db
            .lock()
            .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
        db::get_user_flags(&conn, &user.user_id)
            .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
            .1
    };
    Ok(Json(
        json!({ "user": user, "devices": devices, "must_change_password": must_change }),
    ))
}

// ------------------------------ 绑定 Token ------------------------------

/// 客户端唯一注册通道：粘贴绑定 Token → 解析服务地址 → POST 本接口核验并建设备
/// 用户页：取自己某台设备的绑定 Token（复制后可重新登录恢复原 device_id）
async fn my_device_binding_token(
    headers: HeaderMap,
    State(state): State<AppState>,
    Path(device_id): Path<String>,
) -> Result<Json<serde_json::Value>, ApiError> {
    let user = require_password_changed(&headers, &state)?;
    let token = {
        let conn = state
            .db
            .lock()
            .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
        db::get_device_binding_token(&conn, &user.user_id, &device_id)
            .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
    };
    Ok(Json(json!({ "binding_token": token })))
}

async fn bind_device(
    State(state): State<AppState>,
    Json(req): Json<BindDeviceRequest>,
) -> Result<Json<BindDeviceResponse>, ApiError> {
    let token = req.binding_token.trim();
    if token.is_empty() {
        return Err(api_err(StatusCode::BAD_REQUEST, "绑定 Token 不能为空"));
    }
    if req.public_key.trim().is_empty() {
        return Err(api_err(StatusCode::BAD_REQUEST, "缺少设备公钥"));
    }

    // 恢复路径：该 Token 曾成功绑定某台设备 → 直接恢复原 device_id，不新建设备。
    // Token 过期/已使用不影响恢复，只要 Token 原文与设备记录匹配（解绑/删除设备后自然失效）。
    if let Some(device) = {
        let conn = state
            .db
            .lock()
            .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
        db::find_device_by_binding_token(&conn, token)
            .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
    } {
        let user = {
            let conn = state
                .db
                .lock()
                .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
            db::get_user_by_id(&conn, &device.user_id)
                .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
                .ok_or_else(|| api_err(StatusCode::FORBIDDEN, "绑定 Token 所属用户不存在"))?
        };
        // K1 修复（审查报告）：恢复绑定一律生成全新 device_id，绝不复用旧 id，
        // 避免新绑定继承旧设备的离线消息与历史状态。旧设备记录与离线队列一并清理。
        let old_device_id = device.device_id.clone();
        let device_name = device.device_name.clone();
        let device_token = format!("ast_{}", Uuid::new_v4().simple());
        let device = {
            let mut conn = state
                .db
                .lock()
                .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
            let tx = conn
                .transaction()
                .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
            let _ = db::purge_device_offline_messages(&tx, &old_device_id);
            tx.execute(
                "DELETE FROM devices WHERE device_id = ?1",
                rusqlite::params![old_device_id],
            )
            .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
            let new_device = db::bind_device(
                &tx,
                &user.user_id,
                &device_name,
                req.platform.trim().to_lowercase().as_str(),
                req.public_key.trim(),
                req.iroh_endpoint_id.as_deref(),
                &db::hash_token(&device_token),
                token,
            )
            .map_err(|e| match e {
                rusqlite::Error::SqliteFailure(err, _)
                    if err.code == rusqlite::ErrorCode::ConstraintViolation =>
                {
                    api_err(StatusCode::CONFLICT, "设备名与已有设备重复，请换一个名字")
                }
                other => api_err(StatusCode::INTERNAL_SERVER_ERROR, other.to_string()),
            })?;
            tx.commit()
                .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
            new_device
        };
        // 旧设备的 WS 连接若仍在，立即踢下线
        state.presence.drop_connection(&old_device_id).await;
        tracing::info!(
            "设备通过绑定 Token 恢复登录（新 device_id，不继承旧消息）: user={} device={} old={}",
            user.username,
            device.device_id,
            old_device_id
        );
        return Ok(Json(BindDeviceResponse {
            ntfy_topic: user.ntfy_topic.clone(),
            user,
            device,
            device_token,
            relay_url: state.config.relay_url.clone(),
            ntfy_public_url: state.config.ntfy_public_url.clone(),
        }));
    }
    let token_hash = db::hash_token(token);
    let (user_id, bound_device_name) = {
        let conn = state
            .db
            .lock()
            .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
        db::get_valid_binding_token(&conn, &token_hash)
            .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
            .ok_or_else(|| api_err(StatusCode::FORBIDDEN, "绑定 Token 无效、已使用或已过期"))?
    };
    // 设备名以生成 Token 时登记的名字为准（客户端不再填写设备名）
    let device_name = bound_device_name;

    let user = {
        let conn = state
            .db
            .lock()
            .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
        db::get_user_by_id(&conn, &user_id)
            .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
            .ok_or_else(|| api_err(StatusCode::FORBIDDEN, "绑定 Token 所属用户不存在"))?
    };

    // 事务：核验到「标记已使用 + 创建设备」原子完成，Token 严格一次性
    let (device, device_token) = {
        let mut conn = state
            .db
            .lock()
            .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
        let tx = conn
            .transaction()
            .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
        db::mark_binding_token_used(&tx, &token_hash)
            .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
        let device_token = format!("ast_{}", Uuid::new_v4().simple());
        let device = db::bind_device(
            &tx,
            &user.user_id,
            &device_name,
            req.platform.trim().to_lowercase().as_str(),
            req.public_key.trim(),
            req.iroh_endpoint_id.as_deref(),
            &db::hash_token(&device_token),
            token,
        )
        .map_err(|e| match e {
            rusqlite::Error::SqliteFailure(err, _)
                if err.code == rusqlite::ErrorCode::ConstraintViolation =>
            {
                api_err(StatusCode::CONFLICT, "设备名与已有设备重复，请换一个名字")
            }
            other => api_err(StatusCode::INTERNAL_SERVER_ERROR, other.to_string()),
        })?;
        tx.commit()
            .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
        (device, device_token)
    };
    tracing::info!(
        "设备绑定成功: user={} device={} ({})",
        user.username,
        device.device_name,
        device.device_id
    );

    Ok(Json(BindDeviceResponse {
        ntfy_topic: user.ntfy_topic.clone(),
        user,
        device,
        device_token,
        relay_url: state.config.relay_url.clone(),
        ntfy_public_url: state.config.ntfy_public_url.clone(),
    }))
}

/// 返回 { token, info }：完整 Token 只在此刻返回一次
async fn create_binding_token(
    headers: HeaderMap,
    State(state): State<AppState>,
    Json(req): Json<CreateBindingTokenRequest>,
) -> Result<Json<serde_json::Value>, ApiError> {
    let user = require_password_changed(&headers, &state)?;
    let device_name = req.device_name.trim().to_string();
    if device_name.is_empty() || device_name.len() > 64 {
        return Err(api_err(StatusCode::BAD_REQUEST, "设备名需在 1~64 字之间"));
    }

    // 设备名需未被该用户现有设备占用
    let dup = {
        let conn = state
            .db
            .lock()
            .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
        db::list_devices_for_user(&conn, &user.user_id)
            .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
            .into_iter()
            .any(|d| d.device_name == device_name)
    };
    if dup {
        return Err(api_err(StatusCode::CONFLICT, "设备名与已有设备重复，请换一个名字"));
    }

    let token_id = db::new_binding_token_id();
    let now = Utc::now().timestamp();
    let expire_at = now + 24 * 3600;
    // Token 采用 HS256 JWT，payload 内含服务地址，客户端粘贴后自行解析
    let secret = jwt::derive_secret(&state.config.session_secret, "binding");
    let token = jwt::sign_token(&secret, &json!({
        "server": state.config.public_url.trim_end_matches('/'),
        "user_id": user.user_id,
        "device_name": device_name,
        "jti": token_id,
        "exp": expire_at,
    }));
    {
        let conn = state
            .db
            .lock()
            .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
        db::insert_binding_token(
            &conn,
            &token_id,
            &db::hash_token(&token),
            &user.user_id,
            &device_name,
            expire_at,
        )
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    }

    Ok(Json(json!({
        "token": token,
        "info": {
            "token_id": token_id,
            "device_name": device_name,
            "expire_at": expire_at,
            "created_at": now,
        }
    })))
}

async fn list_binding_tokens(
    headers: HeaderMap,
    State(state): State<AppState>,
) -> Result<Json<Vec<BindingTokenRow>>, ApiError> {
    let user = require_user_session(&headers, &state)?;
    let conn = state
        .db
        .lock()
        .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
    let rows = db::list_binding_tokens(&conn, &user.user_id)
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(rows))
}

async fn revoke_binding_token(
    headers: HeaderMap,
    State(state): State<AppState>,
    Path(token_id): Path<String>,
) -> Result<Json<serde_json::Value>, ApiError> {
    let user = require_user_session(&headers, &state)?;
    let conn = state
        .db
        .lock()
        .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
    let n = db::revoke_binding_token(&conn, &user.user_id, &token_id)
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    if n == 0 {
        return Err(api_err(StatusCode::NOT_FOUND, "绑定 Token 不存在或已失效"));
    }
    Ok(Json(json!({ "ok": true })))
}

// ------------------------------ 个人中心：资料 / 设备 ------------------------------

/// 需改密状态下（管理员重置密码后）拦截除改密外的个人功能
fn require_password_changed_guard_flag(user: &UserInfo, state: &AppState) -> Result<(), ApiError> {
    let must_change = {
        let conn = state
            .db
            .lock()
            .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
        db::get_user_flags(&conn, &user.user_id)
            .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
            .1
    };
    if must_change {
        return Err(api_err(StatusCode::FORBIDDEN, "请先修改密码后再使用此功能"));
    }
    Ok(())
}

fn require_password_changed(headers: &HeaderMap, state: &AppState) -> Result<UserInfo, ApiError> {
    let user = require_user_session(headers, state)?;
    require_password_changed_guard_flag(&user, state)?;
    Ok(user)
}

async fn change_username(
    headers: HeaderMap,
    State(state): State<AppState>,
    Json(req): Json<ChangeUsernameRequest>,
) -> Result<Json<serde_json::Value>, ApiError> {
    let user = require_password_changed(&headers, &state)?;
    let username = validate_username(&req.username)?;
    {
        let conn = state
            .db
            .lock()
            .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
        if db::get_user_by_username(&conn, &username)
            .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
            .map(|u| u.user_id != user.user_id)
            .unwrap_or(false)
        {
            return Err(api_err(StatusCode::CONFLICT, "用户名已被占用"));
        }
        db::update_username(&conn, &user.user_id, &username)
            .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    }
    Ok(Json(json!({ "ok": true, "username": username })))
}

async fn change_password(
    headers: HeaderMap,
    State(state): State<AppState>,
    Json(req): Json<ChangePasswordRequest>,
) -> Result<axum::response::Response, ApiError> {
    let user = require_user_session(&headers, &state)?;
    validate_password(&req.new_password)?;
    {
        let conn = state
            .db
            .lock()
            .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
        let stored = conn
            .query_row(
                "SELECT password_hash FROM users WHERE user_id = ?1",
                rusqlite::params![user.user_id],
                |r| r.get::<_, String>(0),
            )
            .optional()
            .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
            .ok_or_else(|| api_err(StatusCode::UNAUTHORIZED, "用户不存在"))?;
        if !db::verify_password(&req.old_password, &stored) {
            return Err(api_err(StatusCode::FORBIDDEN, "当前密码错误"));
        }
        db::update_password(&conn, &user.user_id, &db::hash_password(&req.new_password))
            .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
        db::admin_set_must_change_password(&conn, &user.user_id, false)
            .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
        // A1：用户改密成功，清除管理员重置时暂存的临时明文，恢复只存哈希
        db::set_temp_password(&conn, &user.user_id, None)
            .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    }
    // 会话版本 +1：本用户所有旧网页会话立即失效；当前设备换发新会话
    let pw_version = {
        let conn = state
            .db
            .lock()
            .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
        db::bump_pw_version(&conn, &user.user_id)
            .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
    };
    let cookie = issue_user_session(&state.config, &user.user_id, pw_version)?;
    let mut resp = (StatusCode::OK, Json(json!({ "ok": true }))).into_response();
    if let Ok(v) = header::HeaderValue::from_str(&cookie_header(
        USER_SESSION_COOKIE,
        &cookie,
        24 * 3600,
    )) {
        resp.headers_mut().append(header::SET_COOKIE, v);
    }
    Ok(resp)
}

fn owned_device(
    headers: &HeaderMap,
    state: &AppState,
    device_id: &str,
) -> Result<UserInfo, ApiError> {
    let user = require_user_session(headers, state)?;
    {
        let conn = state
            .db
            .lock()
            .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
        if db::get_user_flags(&conn, &user.user_id)
            .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
            .1
        {
            return Err(api_err(StatusCode::FORBIDDEN, "请先修改密码后再使用此功能"));
        }
    }
    let exists: Option<i64> = {
        let conn = state
            .db
            .lock()
            .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
        conn.query_row(
            "SELECT 1 FROM devices WHERE device_id = ?1 AND user_id = ?2",
            rusqlite::params![device_id, user.user_id],
            |r| r.get(0),
        )
        .optional()
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
    };
    if exists.is_none() {
        return Err(api_err(StatusCode::NOT_FOUND, "设备不存在或不属于你"));
    }
    Ok(user)
}

async fn rename_my_device(
    headers: HeaderMap,
    State(state): State<AppState>,
    Path(device_id): Path<String>,
    Json(req): Json<RenameDeviceRequest>,
) -> Result<Json<serde_json::Value>, ApiError> {
    let user = owned_device(&headers, &state, &device_id)?;
    let device_name = req.device_name.trim().to_string();
    if device_name.is_empty() || device_name.len() > 64 {
        return Err(api_err(StatusCode::BAD_REQUEST, "设备名需在 1~64 字之间"));
    }
    let conn = state
        .db
        .lock()
        .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
    db::rename_device(&conn, &user.user_id, &device_id, &device_name)
        .map_err(|e| match e {
            rusqlite::Error::SqliteFailure(err, _)
                if err.code == rusqlite::ErrorCode::ConstraintViolation =>
            {
                api_err(StatusCode::CONFLICT, "设备名与已有设备重复，请换一个名字")
            }
            other => api_err(StatusCode::INTERNAL_SERVER_ERROR, other.to_string()),
        })?;
    Ok(Json(json!({ "ok": true, "device_id": device_id, "device_name": device_name })))
}

async fn unbind_my_device(
    headers: HeaderMap,
    State(state): State<AppState>,
    Path(device_id): Path<String>,
) -> Result<Json<serde_json::Value>, ApiError> {
    let _user = owned_device(&headers, &state, &device_id)?;
    let (purged, n) = {
        let conn = state
            .db
            .lock()
            .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
        let purged = db::purge_device_offline_messages(&conn, &device_id)
            .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
        let n = conn
            .execute(
                "DELETE FROM devices WHERE device_id = ?1",
                rusqlite::params![device_id],
            )
            .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
        (purged, n)
    };
    // 解绑即下线：先发撤销事件（客户端清本地库回绑定页），再强制断开该设备的 WS
    let _ = state
        .presence
        .send_json(
            &device_id,
            &serde_json::json!({ "event": "device_revoked", "reason": "unbound" }),
        )
        .await;
    let _ = state.presence.drop_connection(&device_id).await;
    Ok(Json(json!({ "ok": true, "deleted": n, "purged_messages": purged })))
}
