use std::env;
use std::path::PathBuf;

#[derive(Clone)]
pub struct AppConfig {
    pub bind_addr: String,
    pub data_dir: PathBuf,
    pub db_path: PathBuf,
    pub blob_dir: PathBuf,
    pub avatar_dir: PathBuf,
    pub admin_name: String,
    pub admin_token: String,
    pub public_url: String,
    pub relay_url: String,
    pub ntfy_enabled: bool,
    pub ntfy_internal_url: String,
    pub ntfy_public_url: String,
    pub ntfy_token: Option<String>,
    pub max_blob_size_bytes: u64,
    pub max_total_blobs_bytes: u64,
    pub expire_secs: i64,
    /// 网页会话 / 绑定 Token 签名密钥（首次启动随机生成并持久化在库内，
    /// 与 ADMIN_TOKEN 无关：轮换 ADMIN_TOKEN 不影响用户会话与设备绑定）
    pub session_secret: String,
}

impl std::fmt::Debug for AppConfig {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("AppConfig")
            .field("bind_addr", &self.bind_addr)
            .field("data_dir", &self.data_dir)
            .field("public_url", &self.public_url)
            .field("relay_url", &self.relay_url)
            .field("ntfy_public_url", &self.ntfy_public_url)
            .field("admin_name", &self.admin_name)
            .field("admin_token", &"<redacted>")
            .field("session_secret", &"<redacted>")
            .finish()
    }
}

impl AppConfig {
    pub fn from_env() -> Self {
        let data_dir = PathBuf::from(env::var("DATA_DIR").unwrap_or_else(|_| "/data".into()));
        let db_path = data_dir.join("anysend.db");
        let blob_dir = data_dir.join("blobs");
        let avatar_dir = data_dir.join("avatars");

        let max_blob_mb: u64 = env::var("MAX_BLOB_SIZE_MB")
            .ok()
            .and_then(|v| v.parse().ok())
            .unwrap_or(512);
        let max_total_gb: u64 = env::var("MAX_TOTAL_BLOBS_GB")
            .ok()
            .and_then(|v| v.parse().ok())
            .unwrap_or(20);
        let expire_days: i64 = env::var("EXPIRE_DAYS")
            .ok()
            .and_then(|v| v.parse().ok())
            .unwrap_or(7);

        let ntfy_enabled = env::var("NTFY_ENABLED")
            .map(|v| matches!(v.to_lowercase().as_str(), "1" | "true" | "yes"))
            .unwrap_or(false);
        let ntfy_token = env::var("NTFY_TOKEN")
            .ok()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());

        let admin_name = env::var("ADMIN_NAME")
            .ok()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| "admin".into());

        Self {
            bind_addr: env::var("BIND_ADDR").unwrap_or_else(|_| "0.0.0.0:8080".into()),
            data_dir,
            db_path,
            blob_dir,
            avatar_dir,
            admin_name,
            admin_token: env::var("ADMIN_TOKEN").unwrap_or_else(|_| "change-me-admin-token".into()),
            session_secret: String::new(),
            public_url: env::var("PUBLIC_URL")
                .unwrap_or_else(|_| "https://anysend-hub.example.com".into())
                .trim_end_matches('/')
                .to_string(),
            relay_url: env::var("RELAY_URL")
                .unwrap_or_default()
                .trim_end_matches('/')
                .to_string(),
            ntfy_enabled,
            ntfy_internal_url: env::var("NTFY_INTERNAL_URL")
                .unwrap_or_else(|_| "http://anysend-ntfy:80".into())
                .trim_end_matches('/')
                .to_string(),
            ntfy_public_url: env::var("NTFY_PUBLIC_URL")
                .unwrap_or_else(|_| "https://anysend-ntfy.example.com".into())
                .trim_end_matches('/')
                .to_string(),
            ntfy_token,
            max_blob_size_bytes: max_blob_mb * 1024 * 1024,
            max_total_blobs_bytes: max_total_gb * 1024 * 1024 * 1024,
            expire_secs: expire_days * 24 * 3600,
        }
    }
}
