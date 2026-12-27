use std::env;
use std::path::PathBuf;

#[derive(Clone, Debug)]
pub struct AppConfig {
    pub bind_addr: String,
    pub data_dir: PathBuf,
    pub db_path: PathBuf,
    pub blob_dir: PathBuf,
    pub admin_token: String,
    pub admin_username: String,
    pub admin_display_name: String,
    pub public_url: String,
    pub relay_url: String,
    pub ntfy_enabled: bool,
    pub ntfy_internal_url: String,
    pub ntfy_public_url: String,
    pub ntfy_token: Option<String>,
    pub max_blob_size_bytes: u64,
    pub max_total_blobs_bytes: u64,
    pub expire_secs: i64,
}

impl AppConfig {
    pub fn from_env() -> Self {
        let data_dir = PathBuf::from(env::var("DATA_DIR").unwrap_or_else(|_| "/data".into()));
        let db_path = data_dir.join("anysend.db");
        let blob_dir = data_dir.join("blobs");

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

        Self {
            bind_addr: env::var("BIND_ADDR").unwrap_or_else(|_| "0.0.0.0:8080".into()),
            data_dir,
            db_path,
            blob_dir,
            admin_token: env::var("ADMIN_TOKEN").unwrap_or_else(|_| "change-me-admin-token".into()),
            admin_username: env::var("ADMIN_USERNAME").unwrap_or_else(|_| "admin".into()),
            admin_display_name: env::var("ADMIN_DISPLAY_NAME").unwrap_or_else(|_| "Admin".into()),
            public_url: env::var("PUBLIC_URL")
                .unwrap_or_else(|_| "http://127.0.0.1:8080".into())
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
                .unwrap_or_default()
                .trim_end_matches('/')
                .to_string(),
            ntfy_token,
            max_blob_size_bytes: max_blob_mb * 1024 * 1024,
            max_total_blobs_bytes: max_total_gb * 1024 * 1024 * 1024,
            expire_secs: expire_days * 24 * 3600,
        }
    }
}
