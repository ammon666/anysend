// 最小 HS256 JWT 实现（管理后台会话 / 用户会话 / 设备绑定 Token）。
// 密钥隔离：admin-session 由 ADMIN_TOKEN 派生（换 token 只影响管理会话）；
// user-session 与 binding 使用库内持久化的独立 session_secret，
// 与 ADMIN_TOKEN 完全解耦：轮换 ADMIN_TOKEN 不影响用户会话与设备绑定。
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine;
use hmac::{Hmac, Mac};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};

type HmacSha256 = Hmac<Sha256>;

/// 按用途派生独立密钥（避免同一 Token 换个 header 就能通过另一种校验）
pub fn derive_secret(admin_token: &str, purpose: &str) -> Vec<u8> {
    let mut hasher = Sha256::new();
    hasher.update(purpose.as_bytes());
    hasher.update(b":");
    hasher.update(admin_token.as_bytes());
    hasher.finalize().to_vec()
}

fn b64_encode(data: &[u8]) -> String {
    URL_SAFE_NO_PAD.encode(data)
}

fn b64_decode(data: &str) -> Option<Vec<u8>> {
    URL_SAFE_NO_PAD.decode(data).ok()
}

pub fn sign_token(secret: &[u8], payload: &Value) -> String {
    let header = b64_encode(json!({ "alg": "HS256", "typ": "JWT" }).to_string().as_bytes());
    let body = b64_encode(payload.to_string().as_bytes());
    let signing_input = format!("{}.{}", header, body);
    let mut mac = HmacSha256::new_from_slice(secret).expect("HMAC 接受任意长度密钥");
    mac.update(signing_input.as_bytes());
    let sig = b64_encode(&mac.finalize().into_bytes());
    format!("{}.{}", signing_input, sig)
}

/// 常量时间比较（两侧各做一次 SHA-256 定长摘要后按位异或，避免时序侧信道）
pub fn constant_time_eq_digest(a: &str, b: &str) -> bool {
    let da = Sha256::digest(a.as_bytes());
    let db_ = Sha256::digest(b.as_bytes());
    let mut diff = 0u8;
    for (x, y) in da.iter().zip(db_.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

/// 校验签名与 exp；有效返回 payload
pub fn verify_token(secret: &[u8], token: &str) -> Option<Value> {
    let parts: Vec<&str> = token.split('.').collect();
    if parts.len() != 3 {
        return None;
    }
    let signing_input = format!("{}.{}", parts[0], parts[1]);
    let sig = b64_decode(parts[2])?;
    let mut mac = HmacSha256::new_from_slice(secret).ok()?;
    mac.update(signing_input.as_bytes());
    mac.verify_slice(&sig).ok()?;
    let payload: Value = serde_json::from_slice(&b64_decode(parts[1])?).ok()?;
    let exp = payload.get("exp")?.as_i64()?;
    if chrono::Utc::now().timestamp() >= exp {
        return None;
    }
    Some(payload)
}
