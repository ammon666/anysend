use crate::config::AppConfig;
use crate::models::{DeviceInfo, EnvelopePayload, GroupInfo, InviteInfo, UserInfo, WebhookInfo};
use chrono::Utc;
use rusqlite::{params, Connection, OptionalExtension, Result as SqlResult};
use sha2::{Digest, Sha256};
use uuid::Uuid;

pub fn hash_token(token: &str) -> String {
    let mut hasher = Sha256::new();
    hasher.update(token.as_bytes());
    hex::encode(hasher.finalize())
}

pub fn init_db(cfg: &AppConfig) -> SqlResult<Connection> {
    std::fs::create_dir_all(&cfg.data_dir).ok();
    std::fs::create_dir_all(&cfg.blob_dir).ok();

    let conn = Connection::open(&cfg.db_path)?;
    conn.execute_batch(
        "
        PRAGMA journal_mode = WAL;
        PRAGMA foreign_keys = ON;

        CREATE TABLE IF NOT EXISTS users (
            user_id TEXT PRIMARY KEY,
            username TEXT NOT NULL UNIQUE,
            display_name TEXT NOT NULL,
            role TEXT NOT NULL DEFAULT 'member',
            ntfy_topic TEXT NOT NULL UNIQUE,
            created_at INTEGER NOT NULL
        );

        CREATE TABLE IF NOT EXISTS devices (
            device_id TEXT PRIMARY KEY,
            user_id TEXT NOT NULL,
            device_name TEXT NOT NULL,
            platform TEXT NOT NULL,
            public_key TEXT NOT NULL,
            iroh_endpoint_id TEXT,
            token_hash TEXT NOT NULL UNIQUE,
            last_seen_at INTEGER NOT NULL,
            FOREIGN KEY (user_id) REFERENCES users(user_id) ON DELETE CASCADE
        );

        CREATE TABLE IF NOT EXISTS invite_codes (
            code TEXT PRIMARY KEY,
            max_uses INTEGER NOT NULL DEFAULT 1,
            used_count INTEGER NOT NULL DEFAULT 0,
            note TEXT NOT NULL DEFAULT '',
            expire_at INTEGER NOT NULL,
            created_at INTEGER NOT NULL
        );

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
        ",
    )?;

    // 管理后台迁移：设备禁用标记 + 运行时配置表（幂等）
    let has_disabled: i64 = conn
        .query_row(
            "SELECT COUNT(*) FROM pragma_table_info('devices') WHERE name = 'disabled'",
            [],
            |r| r.get(0),
        )
        .unwrap_or(0);
    if has_disabled == 0 {
        conn.execute(
            "ALTER TABLE devices ADD COLUMN disabled INTEGER NOT NULL DEFAULT 0",
            [],
        )?;
    }
    conn.execute(
        "CREATE TABLE IF NOT EXISTS settings (
            key TEXT PRIMARY KEY,
            value TEXT NOT NULL
        )",
        [],
    )?;

    ensure_seed_data(&conn, cfg)?;
    Ok(conn)
}

fn ensure_seed_data(conn: &Connection, cfg: &AppConfig) -> SqlResult<()> {
    let now = Utc::now().timestamp();
    let existing_admin: Option<String> = conn
        .query_row(
            "SELECT user_id FROM users WHERE username = ?1",
            params![cfg.admin_username],
            |r| r.get(0),
        )
        .optional()?;

    if existing_admin.is_none() {
        let user_id = Uuid::new_v4().to_string();
        let topic = format!("anysend-{}", &Uuid::new_v4().simple().to_string()[..16]);
        conn.execute(
            "INSERT INTO users (user_id, username, display_name, role, ntfy_topic, created_at)
             VALUES (?1, ?2, ?3, 'admin', ?4, ?5)",
            params![user_id, cfg.admin_username, cfg.admin_display_name, topic, now],
        )?;
        tracing::info!("已初始化管理员账号: {} (ntfy_topic={})", cfg.admin_username, topic);
    }

    let invite_count: i64 =
        conn.query_row("SELECT COUNT(*) FROM invite_codes", [], |r| r.get(0))?;
    if invite_count == 0 {
        let code = format!("ANY-{}", &Uuid::new_v4().simple().to_string()[..8].to_uppercase());
        conn.execute(
            "INSERT INTO invite_codes (code, max_uses, used_count, note, expire_at, created_at)
             VALUES (?1, 10, 0, '初始邀请码(最多10次)', ?2, ?3)",
            params![code, now + 30 * 24 * 3600, now],
        )?;
        tracing::info!("已生成初始邀请码: {}", code);
    }

    Ok(())
}

pub fn get_user_by_id(conn: &Connection, user_id: &str) -> SqlResult<Option<UserInfo>> {
    conn.query_row(
        "SELECT user_id, username, display_name, role, ntfy_topic, created_at
         FROM users WHERE user_id = ?1",
        params![user_id],
        |r| {
            Ok(UserInfo {
                user_id: r.get(0)?,
                username: r.get(1)?,
                display_name: r.get(2)?,
                role: r.get(3)?,
                ntfy_topic: r.get(4)?,
                created_at: r.get(5)?,
            })
        },
    )
    .optional()
}

pub fn get_user_by_username(conn: &Connection, username: &str) -> SqlResult<Option<UserInfo>> {
    conn.query_row(
        "SELECT user_id, username, display_name, role, ntfy_topic, created_at
         FROM users WHERE username = ?1",
        params![username],
        |r| {
            Ok(UserInfo {
                user_id: r.get(0)?,
                username: r.get(1)?,
                display_name: r.get(2)?,
                role: r.get(3)?,
                ntfy_topic: r.get(4)?,
                created_at: r.get(5)?,
            })
        },
    )
    .optional()
}

pub fn list_users(conn: &Connection) -> SqlResult<Vec<UserInfo>> {
    let mut stmt = conn.prepare(
        "SELECT user_id, username, display_name, role, ntfy_topic, created_at
         FROM users ORDER BY created_at ASC",
    )?;
    let rows = stmt.query_map([], |r| {
        Ok(UserInfo {
            user_id: r.get(0)?,
            username: r.get(1)?,
            display_name: r.get(2)?,
            role: r.get(3)?,
            ntfy_topic: r.get(4)?,
            created_at: r.get(5)?,
        })
    })?;
    rows.collect()
}

pub fn list_devices(conn: &Connection) -> SqlResult<Vec<DeviceInfo>> {
    let mut stmt = conn.prepare(
        "SELECT device_id, user_id, device_name, platform, public_key, iroh_endpoint_id, last_seen_at
         FROM devices ORDER BY last_seen_at DESC",
    )?;
    let rows = stmt.query_map([], |r| {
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
    })?;
    rows.collect()
}

pub fn list_devices_for_user(conn: &Connection, user_id: &str) -> SqlResult<Vec<DeviceInfo>> {
    let mut stmt = conn.prepare(
        "SELECT device_id, user_id, device_name, platform, public_key, iroh_endpoint_id, last_seen_at
         FROM devices WHERE user_id = ?1 ORDER BY last_seen_at DESC",
    )?;
    let rows = stmt.query_map(params![user_id], |r| {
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
    })?;
    rows.collect()
}

pub fn get_device_user_by_token(
    conn: &Connection,
    token: &str,
) -> SqlResult<Option<(DeviceInfo, UserInfo)>> {
    let hash = hash_token(token);
    conn.query_row(
        "SELECT d.device_id, d.user_id, d.device_name, d.platform, d.public_key, d.iroh_endpoint_id, d.last_seen_at,
                u.user_id, u.username, u.display_name, u.role, u.ntfy_topic, u.created_at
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
                    display_name: r.get(9)?,
                    role: r.get(10)?,
                    ntfy_topic: r.get(11)?,
                    created_at: r.get(12)?,
                },
            ))
        },
    )
    .optional()
}

pub fn touch_device_seen(conn: &Connection, device_id: &str) -> SqlResult<()> {
    let now = Utc::now().timestamp();
    conn.execute(
        "UPDATE devices SET last_seen_at = ?1 WHERE device_id = ?2",
        params![now, device_id],
    )?;
    Ok(())
}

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
            to_user_id, group_id, envelope_mode, msg_type, sender_pubkey,
            wrapped_key, nonce, ciphertext, created_at, expire_at
         ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15)",
        params![
            env.msg_id,
            to_device_id,
            env.from_user_id,
            env.from_device_id,
            env.from_display_name,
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
                to_user_id, group_id, envelope_mode, msg_type, sender_pubkey,
                wrapped_key, nonce, ciphertext, created_at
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
            to_user_id: r.get(4)?,
            group_id: r.get(5)?,
            envelope_mode: r.get(6)?,
            msg_type: r.get(7)?,
            sender_pubkey: r.get(8)?,
            wrapped_key: r.get(9)?,
            nonce: r.get(10)?,
            ciphertext: r.get(11)?,
            created_at: r.get(12)?,
        })
    })?;
    rows.collect()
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

pub fn list_webhooks(conn: &Connection, public_url: &str) -> SqlResult<Vec<WebhookInfo>> {
    let mut stmt = conn.prepare(
        "SELECT webhook_id, name, secret, target_type, target_id, enabled, created_at
         FROM webhooks ORDER BY created_at DESC",
    )?;
    let rows = stmt.query_map([], |r| {
        let id: String = r.get(0)?;
        let enabled_int: i64 = r.get(5)?;
        Ok(WebhookInfo {
            invoke_url: format!("{}/api/v1/webhooks/{}", public_url, id),
            webhook_id: id,
            name: r.get(1)?,
            secret: r.get(2)?,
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