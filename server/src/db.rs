use crate::config::AppConfig;
use crate::models::{BindingTokenRow, DeviceInfo, EnvelopePayload, GroupInfo, InviteInfo, UserInfo};
use argon2::password_hash::{
    rand_core::OsRng, PasswordHash, PasswordHasher, PasswordVerifier, SaltString,
};
use argon2::Argon2;
use chrono::Utc;
use rusqlite::{params, Connection, OptionalExtension, Result as SqlResult};
use sha2::{Digest, Sha256};
use uuid::Uuid;

/// 网页会话 / 绑定 Token 的签名密钥存放在 settings 表的键名
pub const SETTING_SESSION_SECRET: &str = "session_secret";

pub fn hash_token(token: &str) -> String {
    let mut hasher = Sha256::new();
    hasher.update(token.as_bytes());
    hex::encode(hasher.finalize())
}

/// 密码哈希：Argon2id（PHC 自描述格式，参数取库默认；GPU 暴力破解代价数量级提升）。
/// 旧格式 `salt$hash`（单轮加盐 SHA-256）仅在 verify 时兼容识别。
pub fn hash_password(password: &str) -> String {
    let salt = SaltString::generate(&mut OsRng);
    Argon2::default()
        .hash_password(password.as_bytes(), &salt)
        .map(|h| h.to_string())
        .unwrap_or_else(|_| legacy_hash_password(password))
}

pub fn verify_password(password: &str, stored: &str) -> bool {
    if stored.starts_with("$argon2") {
        let Ok(ph) = PasswordHash::new(stored) else {
            return false;
        };
        return Argon2::default()
            .verify_password(password.as_bytes(), &ph)
            .is_ok();
    }
    legacy_verify_password(password, stored)
}

fn legacy_hash_password(password: &str) -> String {
    let binding = Uuid::new_v4();
    let salt = binding.as_bytes();
    let mut hasher = Sha256::new();
    hasher.update(salt);
    hasher.update(b"$");
    hasher.update(password.as_bytes());
    format!("{}${}", hex::encode(salt), hex::encode(hasher.finalize()))
}

fn legacy_verify_password(password: &str, stored: &str) -> bool {
    let Some((salt_hex, want)) = stored.split_once('$') else {
        return false;
    };
    let Ok(salt) = hex::decode(salt_hex) else {
        return false;
    };
    let mut hasher = Sha256::new();
    hasher.update(&salt);
    hasher.update(b"$");
    hasher.update(password.as_bytes());
    hex::encode(hasher.finalize()) == want
}

/// 取出（或首次生成并持久化）网页会话/绑定 Token 签名密钥。
/// 存在 settings 表：重启与镜像更新不失效；与 ADMIN_TOKEN 完全独立。
pub fn get_or_create_session_secret(conn: &Connection) -> SqlResult<String> {
    if let Some(v) = get_setting(conn, SETTING_SESSION_SECRET)? {
        if v.len() >= 32 {
            return Ok(v);
        }
    }
    let secret = format!(
        "{}{}",
        Uuid::new_v4().simple(),
        Uuid::new_v4().simple()
    );
    set_setting(conn, SETTING_SESSION_SECRET, &secret)?;
    Ok(secret)
}

/// 掩码展示：只保留前 4 后 4（长度不足一律 `****`）
pub fn mask_secret(s: &str) -> String {
    let chars: Vec<char> = s.chars().collect();
    if chars.len() > 12 {
        format!("{}\u{2026}{}", chars[..4].iter().collect::<String>(), chars[chars.len()-4..].iter().collect::<String>())
    } else {
        "****".to_string()
    }
}

/// 设备归属（send_message 校验 to_device_id 属于 to_user_id 用）
pub fn get_device_owner(conn: &Connection, device_id: &str) -> SqlResult<Option<String>> {
    conn.query_row(
        "SELECT user_id FROM devices WHERE device_id = ?1",
        params![device_id],
        |r| r.get(0),
    )
    .optional()
}

/// v2 账号体系全新 schema。
/// 不保留旧数据：检测到旧结构（users 仍有 display_name 列）时整库清空重建。
pub fn init_db(cfg: &AppConfig) -> SqlResult<Connection> {
    std::fs::create_dir_all(&cfg.data_dir).ok();
    std::fs::create_dir_all(&cfg.blob_dir).ok();
    std::fs::create_dir_all(&cfg.avatar_dir).ok();

    let conn = Connection::open(&cfg.db_path)?;
    conn.execute_batch(
        "
        PRAGMA journal_mode = WAL;
        PRAGMA foreign_keys = ON;
        ",
    )?;

    let needs_rebuild = old_schema_detected(&conn);
    if needs_rebuild {
        tracing::info!("检测到旧版数据库结构，按 v2 账号体系清空重建（不保留旧数据）");
        conn.execute_batch(
            "
            PRAGMA foreign_keys = OFF;
            DROP TABLE IF EXISTS blob_acks;
            DROP TABLE IF EXISTS offline_blobs;
            DROP TABLE IF EXISTS offline_messages;
            DROP TABLE IF EXISTS group_members;
            DROP TABLE IF EXISTS groups;
            DROP TABLE IF EXISTS devices;
            DROP TABLE IF EXISTS invite_codes;
            DROP TABLE IF EXISTS binding_tokens;
            DROP TABLE IF EXISTS webhooks;
            DROP TABLE IF EXISTS settings;
            DROP TABLE IF EXISTS users;
            PRAGMA foreign_keys = ON;
            ",
        )?;
    }

    // v2.1：username 唯一性改为区分大小写——检测到旧 NOCASE 列时重建 users 表（保留现有数据）
    let users_sql: Option<String> = conn
        .query_row(
            "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'users'",
            [],
            |r| r.get(0),
        )
        .ok();
    if let Some(sql) = users_sql {
        if sql.contains("COLLATE NOCASE") {
            tracing::info!("users.username 为 NOCASE，重建为大小写敏感唯一（保留现有数据）");
            conn.execute_batch(
                "
                PRAGMA foreign_keys = OFF;
                BEGIN;
                CREATE TABLE users_v3 (
                    user_id TEXT PRIMARY KEY,
                    username TEXT NOT NULL UNIQUE,
                    password_hash TEXT NOT NULL,
                    ntfy_topic TEXT NOT NULL,
                    created_at INTEGER NOT NULL
                );
                INSERT INTO users_v3 (user_id, username, password_hash, ntfy_topic, created_at)
                    SELECT user_id, username, password_hash, ntfy_topic, created_at FROM users;
                DROP TABLE users;
                ALTER TABLE users_v3 RENAME TO users;
                COMMIT;
                PRAGMA foreign_keys = ON;
                ",
            )?;
        }
    }

    // v4：管理员批量操作所需列（旧库自动补列，保留数据）。
    // 仅在 users 表已存在时执行：全新库走下方 CREATE TABLE，避免对不存在的表 ALTER 报错。
    {
        let users_exists: bool = conn
            .query_row(
                "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = 'users'",
                [],
                |r| r.get::<_, i64>(0),
            )
            .map(|n| n > 0)
            .unwrap_or(false);
        if !users_exists {
            tracing::info!("users 表尚未创建，跳过 v4 补列（全新库由 CREATE TABLE 提供）");
        }
    }
    {
        let users_exists: bool = conn
            .query_row(
                "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = 'users'",
                [],
                |r| r.get::<_, i64>(0),
            )
            .map(|n| n > 0)
            .unwrap_or(false);
        let has_col = |name: &str| -> bool {
            conn.query_row(
                "SELECT COUNT(*) FROM pragma_table_info('users') WHERE name = ?1",
                params![name],
                |r| r.get::<_, i64>(0),
            )
            .map(|n| n > 0)
            .unwrap_or(false)
        };
        if users_exists && !has_col("disabled") {
            conn.execute_batch("ALTER TABLE users ADD COLUMN disabled INTEGER NOT NULL DEFAULT 0;")?;
            tracing::info!("users.disabled 列已补充");
        }
        if users_exists && !has_col("must_change_password") {
            conn.execute_batch(
                "ALTER TABLE users ADD COLUMN must_change_password INTEGER NOT NULL DEFAULT 0;",
            )?;
            tracing::info!("users.must_change_password 列已补充");
        }
        // v4.1：用户头像版本号（非破坏性迁移，现有账号数据全部保留）
        if users_exists && !has_col("avatar_version") {
            conn.execute_batch(
                "ALTER TABLE users ADD COLUMN avatar_version INTEGER NOT NULL DEFAULT 0;",
            )?;
            tracing::info!("users.avatar_version 列已补充（保留现有账号）");
        }
        // v4.2：网页会话版本号。改密/重置密码后 +1，旧网页会话（JWT 带 pw 声明）全部失效
        if users_exists && !has_col("pw_version") {
            conn.execute_batch(
                "ALTER TABLE users ADD COLUMN pw_version INTEGER NOT NULL DEFAULT 0;",
            )?;
            tracing::info!("users.pw_version 列已补充（网页会话版本，改密后旧会话失效）");
        }
        // v4.3：管理员重置密码的临时明文（审查报告 A1 + 阿蒙确认的妥协方案）。
        // 重置后用户未重新改密前，管理页可查看/复制该临时明文；用户改密成功即清除，恢复只存哈希。
        if users_exists && !has_col("temp_password") {
            conn.execute_batch("ALTER TABLE users ADD COLUMN temp_password TEXT;")?;
            tracing::info!("users.temp_password 列已补充（重置密码临时明文，用户改密后清除）");
        }
    }

    conn.execute_batch(

        "
        CREATE TABLE IF NOT EXISTS users (
            user_id TEXT PRIMARY KEY,
            username TEXT NOT NULL UNIQUE,
            password_hash TEXT NOT NULL,
            ntfy_topic TEXT NOT NULL,
            created_at INTEGER NOT NULL,
            disabled INTEGER NOT NULL DEFAULT 0,
            must_change_password INTEGER NOT NULL DEFAULT 0,
            avatar_version INTEGER NOT NULL DEFAULT 0,
            pw_version INTEGER NOT NULL DEFAULT 0,
            temp_password TEXT
        );

        CREATE TABLE IF NOT EXISTS devices (
            device_id TEXT PRIMARY KEY,
            user_id TEXT NOT NULL,
            device_name TEXT NOT NULL,
            platform TEXT NOT NULL,
            public_key TEXT NOT NULL,
            iroh_endpoint_id TEXT,
            token_hash TEXT NOT NULL UNIQUE,
            binding_token TEXT,
            disabled INTEGER NOT NULL DEFAULT 0,
            created_at INTEGER NOT NULL,
            last_seen_at INTEGER NOT NULL,
            FOREIGN KEY (user_id) REFERENCES users(user_id) ON DELETE CASCADE
        );
        CREATE UNIQUE INDEX IF NOT EXISTS idx_devices_user_name
            ON devices(user_id, device_name);
        CREATE INDEX IF NOT EXISTS idx_devices_binding_token
            ON devices(binding_token);

        CREATE TABLE IF NOT EXISTS invite_codes (
            code TEXT PRIMARY KEY,
            max_uses INTEGER NOT NULL DEFAULT 1,
            used_count INTEGER NOT NULL DEFAULT 0,
            note TEXT NOT NULL DEFAULT '',
            expire_at INTEGER NOT NULL,
            created_at INTEGER NOT NULL
        );

        CREATE TABLE IF NOT EXISTS binding_tokens (
            token_id TEXT PRIMARY KEY,
            token_hash TEXT NOT NULL UNIQUE,
            user_id TEXT NOT NULL,
            device_name TEXT NOT NULL,
            created_at INTEGER NOT NULL,
            expire_at INTEGER NOT NULL,
            used_at INTEGER,
            revoked_at INTEGER,
            FOREIGN KEY (user_id) REFERENCES users(user_id) ON DELETE CASCADE
        );
        CREATE INDEX IF NOT EXISTS idx_binding_tokens_user ON binding_tokens(user_id, created_at);

        CREATE TABLE IF NOT EXISTS groups (
            group_id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            created_by TEXT NOT NULL,
            created_at INTEGER NOT NULL
        );

        CREATE TABLE IF NOT EXISTS group_members (
            group_id TEXT NOT NULL,
            user_id TEXT NOT NULL,
            PRIMARY KEY (group_id, user_id),
            FOREIGN KEY (group_id) REFERENCES groups(group_id) ON DELETE CASCADE,
            FOREIGN KEY (user_id) REFERENCES users(user_id) ON DELETE CASCADE
        );

        CREATE TABLE IF NOT EXISTS offline_messages (
            msg_id TEXT NOT NULL,
            to_device_id TEXT NOT NULL,
            from_user_id TEXT NOT NULL,
            from_device_id TEXT NOT NULL,
            from_display_name TEXT NOT NULL,
            from_device_name TEXT NOT NULL DEFAULT '',
            to_user_id TEXT,
            group_id TEXT,
            envelope_mode TEXT NOT NULL,
            msg_type TEXT NOT NULL,
            sender_pubkey TEXT NOT NULL,
            wrapped_key TEXT NOT NULL,
            nonce TEXT NOT NULL,
            ciphertext TEXT NOT NULL,
            created_at INTEGER NOT NULL,
            expire_at INTEGER NOT NULL,
            PRIMARY KEY (msg_id, to_device_id)
        );
        CREATE INDEX IF NOT EXISTS idx_offline_msg_device ON offline_messages(to_device_id, created_at);

        CREATE TABLE IF NOT EXISTS offline_blobs (
            blob_id TEXT PRIMARY KEY,
            owner_device_id TEXT NOT NULL,
            file_size INTEGER NOT NULL,
            uploaded_size INTEGER NOT NULL DEFAULT 0,
            sha256 TEXT NOT NULL DEFAULT '',
            ref_count INTEGER NOT NULL DEFAULT 1,
            disk_path TEXT NOT NULL,
            created_at INTEGER NOT NULL,
            expire_at INTEGER NOT NULL
        );

        CREATE TABLE IF NOT EXISTS blob_acks (
            blob_id TEXT NOT NULL,
            device_id TEXT NOT NULL,
            acked_at INTEGER NOT NULL,
            PRIMARY KEY (blob_id, device_id),
            FOREIGN KEY (blob_id) REFERENCES offline_blobs(blob_id) ON DELETE CASCADE
        );

        CREATE TABLE IF NOT EXISTS webhooks (
            webhook_id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            secret TEXT NOT NULL,
            target_type TEXT NOT NULL,
            target_id TEXT NOT NULL DEFAULT '',
            enabled INTEGER NOT NULL DEFAULT 1,
            created_at INTEGER NOT NULL
        );

        CREATE TABLE IF NOT EXISTS settings (
            key TEXT PRIMARY KEY,
            value TEXT NOT NULL
        );
        ",
    )?;

    // v5：消息负载新增「发送设备名」。历史行回退为空字符串（客户端按设备 id 反查），
    // 因此补列即可，无需清库、不影响现有账号与绑定。
    if !has_column(&conn, "offline_messages", "from_device_name") {
        conn.execute_batch(
            "ALTER TABLE offline_messages ADD COLUMN from_device_name TEXT NOT NULL DEFAULT '';",
        )?;
        tracing::info!("offline_messages.from_device_name 列已补充");
    }

    conn.pragma_update(None, "user_version", 2)?;
    Ok(conn)
}

/// 表列是否存在（用于幂等补列）
fn has_column(conn: &Connection, table: &str, column: &str) -> bool {
    let sql = format!(
        "SELECT COUNT(*) FROM pragma_table_info('{}') WHERE name = '{}'",
        table, column
    );
    conn.query_row(&sql, [], |r| r.get::<_, i64>(0))
        .map(|n| n > 0)
        .unwrap_or(false)
}

/// 旧 schema 判定：users 存在 display_name 列（v2 已移除）
fn old_schema_detected(conn: &Connection) -> bool {
    conn.query_row(
        "SELECT COUNT(*) FROM pragma_table_info('users') WHERE name = 'display_name'",
        [],
        |r| r.get::<_, i64>(0),
    )
    .map(|n| n > 0)
    .unwrap_or(false)
}

// ------------------------------ 用户 ------------------------------

fn row_to_user(r: &rusqlite::Row<'_>) -> SqlResult<UserInfo> {
    Ok(UserInfo {
        user_id: r.get(0)?,
        username: r.get(1)?,
        display_name: r.get(1)?,
        role: "member".to_string(),
        ntfy_topic: r.get(2)?,
        created_at: r.get(3)?,
        avatar_version: r.get::<_, Option<i64>>(4)?.unwrap_or(0),
    })
}

/// 所有走 row_to_user 的查询统一的列清单（第 5 列必须是 avatar_version）
const USER_COLS: &str =
    "user_id, username, ntfy_topic, created_at, COALESCE(avatar_version, 0) AS avatar_version";

pub fn get_user_by_id(conn: &Connection, user_id: &str) -> SqlResult<Option<UserInfo>> {
    conn.query_row(
        &format!("SELECT {} FROM users WHERE user_id = ?1", USER_COLS),
        params![user_id],
        row_to_user,
    )
    .optional()
}

pub fn get_user_by_username(conn: &Connection, username: &str) -> SqlResult<Option<UserInfo>> {
    conn.query_row(
        &format!("SELECT {} FROM users WHERE username = ?1", USER_COLS),
        params![username],
        row_to_user,
    )
    .optional()
}

pub fn get_user_with_password(
    conn: &Connection,
    username: &str,
) -> SqlResult<Option<(UserInfo, String)>> {
    conn.query_row(
        "SELECT user_id, username, ntfy_topic, created_at, password_hash,
                COALESCE(avatar_version, 0)
         FROM users WHERE username = ?1",
        params![username],
        |r| {
            Ok((
                UserInfo {
                    user_id: r.get(0)?,
                    username: r.get(1)?,
                    display_name: r.get(1)?,
                    role: "member".to_string(),
                    ntfy_topic: r.get(2)?,
                    created_at: r.get(3)?,
                    avatar_version: r.get::<_, Option<i64>>(5)?.unwrap_or(0),
                },
                r.get(4)?,
            ))
        },
    )
    .optional()
}

pub fn list_users(conn: &Connection) -> SqlResult<Vec<UserInfo>> {
    let mut stmt = conn.prepare(
        &format!("SELECT {} FROM users ORDER BY created_at ASC", USER_COLS),
    )?;
    let rows = stmt.query_map([], row_to_user)?;
    rows.collect()
}

pub fn create_user(conn: &Connection, username: &str, password_hash: &str) -> SqlResult<UserInfo> {
    let user_id = format!("u_{}", &Uuid::new_v4().simple().to_string()[..16]);
    let topic = format!("anysend-{}", &Uuid::new_v4().simple().to_string()[..16]);
    let now = Utc::now().timestamp();
    conn.execute(
        "INSERT INTO users (user_id, username, password_hash, ntfy_topic, created_at)
         VALUES (?1, ?2, ?3, ?4, ?5)",
        params![user_id, username, password_hash, topic, now],
    )?;
    Ok(UserInfo {
        user_id,
        username: username.to_string(),
        display_name: username.to_string(),
        role: "member".to_string(),
        ntfy_topic: topic,
        created_at: now,
        avatar_version: 0,
    })
}

/// 头像版本 +1（新自定义头像）
pub fn bump_avatar_version(conn: &Connection, user_id: &str) -> SqlResult<i64> {
    conn.query_row(
        "UPDATE users
         SET avatar_version = COALESCE(avatar_version, 0) + 1
         WHERE user_id = ?1
         RETURNING avatar_version",
        params![user_id],
        |r| r.get::<_, i64>(0),
    )
}

/// 把版本号直接抬到指定值（只上调），用于跳过历史已发布过的版本号
pub fn set_avatar_version(conn: &Connection, user_id: &str, version: i64) -> SqlResult<()> {
    conn.execute(
        "UPDATE users
         SET avatar_version = ?1
         WHERE user_id = ?2 AND COALESCE(avatar_version, 0) < ?1",
        params![version, user_id],
    )?;
    Ok(())
}

/// 清空自定义头像：版本归零（客户端回落到用户名生成的默认头像），返回清理前的版本号
pub fn reset_avatar_version(conn: &Connection, user_id: &str) -> SqlResult<i64> {
    let prev = conn
        .query_row(
            "SELECT COALESCE(avatar_version, 0) FROM users WHERE user_id = ?1",
            params![user_id],
            |r| r.get::<_, i64>(0),
        )
        .optional()?
        .unwrap_or(0);
    conn.execute(
        "UPDATE users SET avatar_version = 0 WHERE user_id = ?1",
        params![user_id],
    )?;
    Ok(prev)
}

pub fn update_username(conn: &Connection, user_id: &str, username: &str) -> SqlResult<usize> {

    conn.execute(
        "UPDATE users SET username = ?1 WHERE user_id = ?2",
        params![username, user_id],
    )
}

pub fn update_password(conn: &Connection, user_id: &str, password_hash: &str) -> SqlResult<usize> {
    conn.execute(
        "UPDATE users SET password_hash = ?1 WHERE user_id = ?2",
        params![password_hash, user_id],
    )
}

/// 密码变更后递增网页会话版本；返回新版本号
pub fn bump_pw_version(conn: &Connection, user_id: &str) -> SqlResult<i64> {
    conn.execute(
        "UPDATE users SET pw_version = pw_version + 1 WHERE user_id = ?1",
        params![user_id],
    )?;
    let v: i64 = conn.query_row(
        "SELECT pw_version FROM users WHERE user_id = ?1",
        params![user_id],
        |r| r.get(0),
    )?;
    Ok(v)
}

/// 记录/清除管理员重置密码的临时明文（None = 清除，用户改密成功后调用）
pub fn set_temp_password(conn: &Connection, user_id: &str, temp: Option<&str>) -> SqlResult<usize> {
    conn.execute(
        "UPDATE users SET temp_password = ?2 WHERE user_id = ?1",
        params![user_id, temp],
    )
}

/// 读取临时明文（管理页「临时密码」按钮用；None = 无待改密临时密码）
pub fn get_temp_password(conn: &Connection, user_id: &str) -> SqlResult<Option<String>> {
    conn.query_row(
        "SELECT temp_password FROM users WHERE user_id = ?1",
        params![user_id],
        |r| r.get::<_, Option<String>>(0),
    )
}

/// 当前网页会话版本号（用户不存在返回 0）
pub fn get_pw_version(conn: &Connection, user_id: &str) -> SqlResult<i64> {
    match conn.query_row(
        "SELECT pw_version FROM users WHERE user_id = ?1",
        params![user_id],
        |r| r.get(0),
    ) {
        Ok(v) => Ok(v),
        Err(rusqlite::Error::QueryReturnedNoRows) => Ok(0),
        Err(e) => Err(e),
    }
}

pub fn admin_set_user_disabled(conn: &Connection, user_id: &str, disabled: bool) -> SqlResult<usize> {
    conn.execute(
        "UPDATE users SET disabled = ?1 WHERE user_id = ?2",
        params![disabled as i64, user_id],
    )
}

pub fn admin_set_must_change_password(
    conn: &Connection,
    user_id: &str,
    flag: bool,
) -> SqlResult<usize> {
    conn.execute(
        "UPDATE users SET must_change_password = ?1 WHERE user_id = ?2",
        params![flag as i64, user_id],
    )
}

/// (disabled, must_change_password)
pub fn get_user_flags(conn: &Connection, user_id: &str) -> SqlResult<(bool, bool)> {
    conn.query_row(
        "SELECT COALESCE(disabled, 0), COALESCE(must_change_password, 0) FROM users WHERE user_id = ?1",
        params![user_id],
        |r| Ok((r.get::<_, i64>(0)? != 0, r.get::<_, i64>(1)? != 0)),
    )
}

// ------------------------------ 设备 ------------------------------

fn row_to_device(r: &rusqlite::Row<'_>) -> SqlResult<DeviceInfo> {
    Ok(DeviceInfo {
        device_id: r.get(0)?,
        user_id: r.get(1)?,
        device_name: r.get(2)?,
        platform: r.get(3)?,
        public_key: r.get(4)?,
        iroh_endpoint_id: r.get(5)?,
        last_seen_at: r.get(6)?,
        online: false,
    })
}

const DEVICE_COLS: &str =
    "device_id, user_id, device_name, platform, public_key, iroh_endpoint_id, last_seen_at";

pub fn list_devices(conn: &Connection) -> SqlResult<Vec<DeviceInfo>> {
    let mut stmt = conn.prepare(&format!(
        "SELECT {} FROM devices ORDER BY last_seen_at DESC",
        DEVICE_COLS
    ))?;
    let rows = stmt.query_map([], row_to_device)?;
    rows.collect()
}

pub fn list_devices_for_user(conn: &Connection, user_id: &str) -> SqlResult<Vec<DeviceInfo>> {
    let mut stmt = conn.prepare(&format!(
        "SELECT {} FROM devices WHERE user_id = ?1 ORDER BY last_seen_at DESC",
        DEVICE_COLS
    ))?;
    let rows = stmt.query_map(params![user_id], row_to_device)?;
    rows.collect()
}

/// 设备的绑定 Token（仅设备主人可取，用于用户页「复制 Token」重新登录）
pub fn get_device_binding_token(
    conn: &Connection,
    user_id: &str,
    device_id: &str,
) -> SqlResult<Option<String>> {
    conn.query_row(
        "SELECT binding_token FROM devices WHERE device_id = ?1 AND user_id = ?2",
        params![device_id, user_id],
        |r| r.get(0),
    )
    .optional()
}

/// 恢复登录：按绑定 Token 原文精确匹配已绑定的设备（不看过期/已用状态）
pub fn find_device_by_binding_token(conn: &Connection, token: &str) -> SqlResult<Option<DeviceInfo>> {
    conn.query_row(
        "SELECT device_id, user_id, device_name, platform, public_key, iroh_endpoint_id, last_seen_at
         FROM devices WHERE binding_token = ?1 AND disabled = 0",
        params![token],
        |r| {
            Ok(DeviceInfo {
                device_id: r.get(0)?,
                user_id: r.get(1)?,
                device_name: r.get(2)?,
                platform: r.get(3)?,
                public_key: r.get(4)?,
                iroh_endpoint_id: r.get(5)?,
                last_seen_at: r.get(6)?,
                online: false,
            })
        },
    )
    .optional()
}

pub fn get_device_user_by_token(
    conn: &Connection,
    token: &str,
) -> SqlResult<Option<(DeviceInfo, UserInfo)>> {
    let hash = hash_token(token);
    conn.query_row(
        "SELECT d.device_id, d.user_id, d.device_name, d.platform, d.public_key, d.iroh_endpoint_id, d.last_seen_at,
                u.user_id, u.username, u.ntfy_topic, u.created_at, COALESCE(u.avatar_version, 0)
         FROM devices d
         JOIN users u ON d.user_id = u.user_id
         WHERE d.token_hash = ?1 AND d.disabled = 0",
        params![hash],
        |r| {
            Ok((
                DeviceInfo {
                    device_id: r.get(0)?,
                    user_id: r.get(1)?,
                    device_name: r.get(2)?,
                    platform: r.get(3)?,
                    public_key: r.get(4)?,
                    iroh_endpoint_id: r.get(5)?,
                    last_seen_at: r.get(6)?,
                    online: false,
                },
                UserInfo {
                    user_id: r.get(7)?,
                    username: r.get(8)?,
                    display_name: r.get(8)?,
                    role: "member".to_string(),
                    ntfy_topic: r.get(9)?,
                    created_at: r.get(10)?,
                    avatar_version: r.get::<_, Option<i64>>(11)?.unwrap_or(0),
                },
            ))
        },
    )
    .optional()
}

/// 绑定 Token 核验通过后创建设备。device_name 同一用户下唯一由唯一索引保证。
pub fn bind_device(
    conn: &Connection,
    user_id: &str,
    device_name: &str,
    platform: &str,
    public_key: &str,
    iroh_endpoint_id: Option<&str>,
    token_hash: &str,
    binding_token: &str,
) -> SqlResult<DeviceInfo> {
    let device_id = format!("d_{}", &Uuid::new_v4().simple().to_string()[..12]);
    let now = Utc::now().timestamp();
    conn.execute(
        "INSERT INTO devices (device_id, user_id, device_name, platform, public_key, iroh_endpoint_id, token_hash, binding_token, last_seen_at, created_at)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)",
        params![device_id, user_id, device_name, platform, public_key, iroh_endpoint_id, token_hash, binding_token, now, now],
    )?;
    Ok(DeviceInfo {
        device_id,
        user_id: user_id.to_string(),
        device_name: device_name.to_string(),
        platform: platform.to_string(),
        public_key: public_key.to_string(),
        iroh_endpoint_id: iroh_endpoint_id.map(|s| s.to_string()),
        last_seen_at: now,
        online: false,
    })
}

pub fn rename_device(conn: &Connection, user_id: &str, device_id: &str, device_name: &str) -> SqlResult<usize> {
    conn.execute(
        "UPDATE devices SET device_name = ?1 WHERE device_id = ?2 AND user_id = ?3",
        params![device_name, device_id, user_id],
    )
}

pub fn touch_device_seen(conn: &Connection, device_id: &str) -> SqlResult<()> {
    let now = Utc::now().timestamp();
    conn.execute(
        "UPDATE devices SET last_seen_at = ?1 WHERE device_id = ?2",
        params![now, device_id],
    )?;
    Ok(())
}

// ------------------------------ 绑定 Token ------------------------------

pub fn new_binding_token_id() -> String {
    format!("bt_{}", &Uuid::new_v4().simple().to_string()[..16])
}

pub fn insert_binding_token(
    conn: &Connection,
    token_id: &str,
    token_hash: &str,
    user_id: &str,
    device_name: &str,
    expire_at: i64,
) -> SqlResult<()> {
    let now = Utc::now().timestamp();
    conn.execute(
        "INSERT INTO binding_tokens (token_id, token_hash, user_id, device_name, created_at, expire_at)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
        params![token_id, token_hash, user_id, device_name, now, expire_at],
    )?;
    Ok(())
}

/// 有效 = 未使用、未作废、未过期；返回 (user_id, device_name)
pub fn get_valid_binding_token(
    conn: &Connection,
    token_hash: &str,
) -> SqlResult<Option<(String, String)>> {
    let now = Utc::now().timestamp();
    conn.query_row(
        "SELECT user_id, device_name FROM binding_tokens
         WHERE token_hash = ?1 AND used_at IS NULL AND revoked_at IS NULL AND expire_at > ?2",
        params![token_hash, now],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )
    .optional()
}

pub fn mark_binding_token_used(conn: &Connection, token_hash: &str) -> SqlResult<()> {
    let now = Utc::now().timestamp();
    conn.execute(
        "UPDATE binding_tokens SET used_at = ?1 WHERE token_hash = ?2 AND used_at IS NULL",
        params![now, token_hash],
    )?;
    Ok(())
}

pub fn list_binding_tokens(conn: &Connection, user_id: &str) -> SqlResult<Vec<BindingTokenRow>> {
    let mut stmt = conn.prepare(
        "SELECT token_id, device_name, created_at, expire_at FROM binding_tokens
         WHERE user_id = ?1 AND used_at IS NULL AND revoked_at IS NULL AND expire_at > ?2
         ORDER BY created_at DESC",
    )?;
    let now = Utc::now().timestamp();
    let rows = stmt
        .query_map(params![user_id, now], |r| {
            Ok(BindingTokenRow {
                token_id: r.get(0)?,
                device_name: r.get(1)?,
                created_at: r.get(2)?,
                expire_at: r.get(3)?,
            })
        })?
        .collect::<SqlResult<Vec<_>>>()?;
    Ok(rows)
}

pub fn revoke_binding_token(conn: &Connection, user_id: &str, token_id: &str) -> SqlResult<usize> {
    let now = Utc::now().timestamp();
    conn.execute(
        "UPDATE binding_tokens SET revoked_at = ?1
         WHERE token_id = ?2 AND user_id = ?3 AND used_at IS NULL AND revoked_at IS NULL",
        params![now, token_id, user_id],
    )
}

// ------------------------------ 邀请码 ------------------------------

/// 事务内消费邀请码：有效返回 Ok(true)，无效/过期/用尽返回 Ok(false)，码不存在返回 Err(NotFound)
pub fn consume_invite(conn: &Connection, code: &str) -> SqlResult<bool> {
    let row: Option<(i64, i64, i64)> = conn
        .query_row(
            "SELECT max_uses, used_count, expire_at FROM invite_codes WHERE code = ?1",
            params![code],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .optional()?;
    let Some((max_uses, used_count, expire_at)) = row else {
        return Err(rusqlite::Error::QueryReturnedNoRows);
    };
    let now = Utc::now().timestamp();
    if expire_at <= now || used_count >= max_uses {
        return Ok(false);
    }
    conn.execute(
        "UPDATE invite_codes SET used_count = used_count + 1 WHERE code = ?1 AND used_count < max_uses",
        params![code],
    )?;
    Ok(true)
}

pub fn list_invites(conn: &Connection) -> SqlResult<Vec<InviteInfo>> {
    let mut stmt = conn.prepare(
        "SELECT code, max_uses, used_count, note, expire_at, created_at
         FROM invite_codes ORDER BY created_at DESC",
    )?;
    let rows = stmt.query_map([], |r| {
        Ok(InviteInfo {
            code: r.get(0)?,
            max_uses: r.get(1)?,
            used_count: r.get(2)?,
            note: r.get(3)?,
            expire_at: r.get(4)?,
            created_at: r.get(5)?,
        })
    })?;
    rows.collect()
}

// ------------------------------ 离线消息 ------------------------------

pub fn store_offline_message(
    conn: &Connection,
    to_device_id: &str,
    env: &EnvelopePayload,
    expire_secs: i64,
) -> SqlResult<()> {
    let expire_at = env.created_at + expire_secs;
    conn.execute(
        "INSERT OR IGNORE INTO offline_messages (
            msg_id, to_device_id, from_user_id, from_device_id, from_display_name,
            from_device_name, to_user_id, group_id, envelope_mode, msg_type,
            sender_pubkey, wrapped_key, nonce, ciphertext, created_at, expire_at
         ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16)",
        params![
            env.msg_id,
            to_device_id,
            env.from_user_id,
            env.from_device_id,
            env.from_display_name,
            env.from_device_name,
            env.to_user_id,
            env.group_id,
            env.envelope_mode,
            env.msg_type,
            env.sender_pubkey,
            env.wrapped_key,
            env.nonce,
            env.ciphertext,
            env.created_at,
            expire_at
        ],
    )?;
    Ok(())
}

pub fn fetch_pending_messages(conn: &Connection, device_id: &str) -> SqlResult<Vec<EnvelopePayload>> {
    let mut stmt = conn.prepare(
        "SELECT msg_id, from_user_id, from_device_id, from_display_name,
                from_device_name, to_user_id, group_id, envelope_mode, msg_type,
                sender_pubkey, wrapped_key, nonce, ciphertext, created_at
         FROM offline_messages
         WHERE to_device_id = ?1
         ORDER BY created_at ASC
         LIMIT 500",
    )?;
    let rows = stmt.query_map(params![device_id], |r| {
        Ok(EnvelopePayload {
            msg_id: r.get(0)?,
            from_user_id: r.get(1)?,
            from_device_id: r.get(2)?,
            from_display_name: r.get(3)?,
            from_device_name: r.get(4)?,
            to_user_id: r.get(5)?,
            group_id: r.get(6)?,
            envelope_mode: r.get(7)?,
            msg_type: r.get(8)?,
            sender_pubkey: r.get(9)?,
            wrapped_key: r.get(10)?,
            nonce: r.get(11)?,
            ciphertext: r.get(12)?,
            created_at: r.get(13)?,
        })
    })?;
    rows.collect()
}

// ------------------------------ 群组 ------------------------------

pub fn list_groups_for_user(conn: &Connection, user_id: &str) -> SqlResult<Vec<GroupInfo>> {
    let mut stmt = conn.prepare(
        "SELECT g.group_id, g.name, g.created_by, g.created_at
         FROM groups g
         JOIN group_members gm ON g.group_id = gm.group_id
         WHERE gm.user_id = ?1
         ORDER BY g.created_at DESC",
    )?;
    let group_rows: Vec<(String, String, String, i64)> = stmt
        .query_map(params![user_id], |r| {
            Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?))
        })?
        .collect::<SqlResult<Vec<_>>>()?;

    let mut result = Vec::new();
    for (group_id, name, created_by, created_at) in group_rows {
        let mut mstmt =
            conn.prepare("SELECT user_id FROM group_members WHERE group_id = ?1")?;
        let members: Vec<String> = mstmt
            .query_map(params![group_id], |r| r.get(0))?
            .collect::<SqlResult<Vec<_>>>()?;
        result.push(GroupInfo {
            group_id,
            name,
            created_by,
            member_user_ids: members,
            created_at,
        });
    }
    Ok(result)
}

pub fn list_webhooks(conn: &Connection, public_url: &str) -> SqlResult<Vec<crate::models::WebhookInfo>> {
    let mut stmt = conn.prepare(
        "SELECT webhook_id, name, secret, target_type, target_id, enabled, created_at
         FROM webhooks ORDER BY created_at DESC",
    )?;
    let rows = stmt.query_map([], |r| {
        let id: String = r.get(0)?;
        let enabled_int: i64 = r.get(5)?;
        Ok(crate::models::WebhookInfo {
            invoke_url: format!("{}/api/v1/webhooks/{}", public_url, id),
            webhook_id: id,
            name: r.get(1)?,
            secret: mask_secret(&r.get::<_, String>(2)?),
            target_type: r.get(3)?,
            target_id: r.get(4)?,
            enabled: enabled_int != 0,
            created_at: r.get(6)?,
        })
    })?;
    rows.collect()
}

pub fn cleanup_expired(conn: &Connection) -> SqlResult<(usize, usize)> {
    let now = Utc::now().timestamp();
    let msg_deleted = conn.execute(
        "DELETE FROM offline_messages WHERE expire_at <= ?1",
        params![now],
    )?;

    let mut stmt = conn.prepare(
        "SELECT blob_id, disk_path FROM offline_blobs WHERE expire_at <= ?1 OR ref_count <= 0",
    )?;
    let expired_blobs: Vec<(String, String)> = stmt
        .query_map(params![now], |r| Ok((r.get(0)?, r.get(1)?)))?
        .collect::<SqlResult<Vec<_>>>()?;

    let mut blob_deleted = 0usize;
    for (blob_id, disk_path) in expired_blobs {
        if let Err(e) = std::fs::remove_file(&disk_path) {
            if e.kind() != std::io::ErrorKind::NotFound {
                tracing::warn!("删除过期文件失败 {}: {}", disk_path, e);
            }
        }
        conn.execute("DELETE FROM offline_blobs WHERE blob_id = ?1", params![blob_id])?;
        blob_deleted += 1;
    }

    Ok((msg_deleted, blob_deleted))
}

/// 按 ID 读取单个群（含成员列表）；不存在返回 None。
pub fn get_group(conn: &Connection, group_id: &str) -> SqlResult<Option<GroupInfo>> {
    let row: Option<(String, String, String, i64)> = conn
        .query_row(
            "SELECT group_id, name, created_by, created_at FROM groups WHERE group_id = ?1",
            params![group_id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
        )
        .optional()?;
    let Some((group_id, name, created_by, created_at)) = row else {
        return Ok(None);
    };
    let mut mstmt = conn.prepare("SELECT user_id FROM group_members WHERE group_id = ?1 ORDER BY rowid")?;
    let members: Vec<String> = mstmt
        .query_map(params![group_id], |r| r.get(0))?
        .collect::<SqlResult<Vec<_>>>()?;
    Ok(Some(GroupInfo {
        group_id,
        name,
        created_by,
        member_user_ids: members,
        created_at,
    }))
}

pub fn update_group_name(conn: &Connection, group_id: &str, name: &str) -> SqlResult<usize> {
    conn.execute(
        "UPDATE groups SET name = ?1 WHERE group_id = ?2",
        params![name, group_id],
    )
}

/// 用新的成员集合替换群成员（群主始终保留在群里）。返回最终成员列表。
pub fn set_group_members(
    conn: &Connection,
    group_id: &str,
    created_by: &str,
    member_user_ids: &[String],
) -> SqlResult<Vec<String>> {
    let mut desired: Vec<String> = member_user_ids.to_vec();
    if !desired.iter().any(|u| u == created_by) {
        desired.push(created_by.to_string());
    }
    desired.sort();
    desired.dedup();

    let existing: Vec<String> = {
        let mut stmt = conn.prepare("SELECT user_id FROM group_members WHERE group_id = ?1")?;
        let rows = stmt.query_map(params![group_id], |r| r.get(0))?;
        let collected = rows.collect::<SqlResult<Vec<String>>>()?;
        collected
    };
    for uid in existing.iter().filter(|u| !desired.contains(u)) {
        conn.execute(
            "DELETE FROM group_members WHERE group_id = ?1 AND user_id = ?2",
            params![group_id, uid],
        )?;
    }
    for uid in desired.iter() {
        conn.execute(
            "INSERT OR IGNORE INTO group_members (group_id, user_id) VALUES (?1, ?2)",
            params![group_id, uid],
        )?;
    }
    let mut mstmt = conn.prepare("SELECT user_id FROM group_members WHERE group_id = ?1 ORDER BY rowid")?;
    let rows = mstmt.query_map(params![group_id], |r| r.get(0))?;
    let members = rows.collect::<SqlResult<Vec<String>>>()?;
    Ok(members)
}

pub fn add_group_member(conn: &Connection, group_id: &str, user_id: &str) -> SqlResult<usize> {
    conn.execute(
        "INSERT OR IGNORE INTO group_members (group_id, user_id) VALUES (?1, ?2)",
        params![group_id, user_id],
    )
}

pub fn remove_group_member(conn: &Connection, group_id: &str, user_id: &str) -> SqlResult<usize> {
    conn.execute(
        "DELETE FROM group_members WHERE group_id = ?1 AND user_id = ?2",
        params![group_id, user_id],
    )
}

pub fn delete_group(conn: &Connection, group_id: &str) -> SqlResult<()> {
    conn.execute("DELETE FROM group_members WHERE group_id = ?1", params![group_id])?;
    conn.execute("DELETE FROM groups WHERE group_id = ?1", params![group_id])?;
    Ok(())
}

/// 设备上报/更新自己的 iroh endpoint id（用于 P2P 直连寻址）。
pub fn update_device_endpoint(
    conn: &Connection,
    device_id: &str,
    endpoint_id: &str,
) -> SqlResult<usize> {
    conn.execute(
        "UPDATE devices SET iroh_endpoint_id = ?1 WHERE device_id = ?2",
        params![endpoint_id, device_id],
    )
}

pub fn get_setting(conn: &Connection, key: &str) -> SqlResult<Option<String>> {
    conn.query_row(
        "SELECT value FROM settings WHERE key = ?1",
        params![key],
        |r| r.get(0),
    )
    .optional()
}

pub fn set_setting(conn: &Connection, key: &str, value: &str) -> SqlResult<()> {
    conn.execute(
        "INSERT INTO settings (key, value) VALUES (?1, ?2)
         ON CONFLICT(key) DO UPDATE SET value = excluded.value",
        params![key, value],
    )?;
    Ok(())
}

/// 生成人类可读的邀请码（去掉易混淆字符）
pub fn create_invite_code() -> String {
    const ALPHABET: &[u8] = b"ABCDEFGHJKLMNPQRSTUVWXYZ23456789";
    let uuid = Uuid::new_v4();
    let bytes = uuid.as_bytes();
    let mut code = String::with_capacity(10);
    for i in 0..10 {
        code.push(ALPHABET[(bytes[i % 16] as usize + i * 7) % ALPHABET.len()] as char);
    }
    code
}

pub fn insert_invite(
    conn: &Connection,
    code: &str,
    max_uses: i64,
    note: &str,
    expire_at: i64,
) -> SqlResult<()> {
    let now = Utc::now().timestamp();
    conn.execute(
        "INSERT INTO invite_codes (code, max_uses, used_count, note, expire_at, created_at)
         VALUES (?1, ?2, 0, ?3, ?4, ?5)",
        params![code, max_uses, note, expire_at, now],
    )?;
    Ok(())
}

// ---------------- 删除设备/用户时的遗留数据清理 ----------------

/// 删除设备时一并清理其收件离线消息（设备与绑定 Token 由外键 CASCADE 处理）
pub fn purge_device_offline_messages(conn: &Connection, device_id: &str) -> SqlResult<usize> {
    conn.execute(
        "DELETE FROM offline_messages WHERE to_device_id = ?1",
        params![device_id],
    )
}

/// 删除用户时清理其个人 Webhook（群发 Webhook 由管理员单独管理）
pub fn purge_user_webhooks(conn: &Connection, user_id: &str) -> SqlResult<usize> {
    conn.execute(
        "DELETE FROM webhooks WHERE target_type = 'user' AND target_id = ?1",
        params![user_id],
    )
}
