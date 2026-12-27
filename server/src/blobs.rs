use crate::auth::{api_err, require_device, ApiError};
use crate::models::{BlobStatusResponse, InitBlobRequest, InitBlobResponse};
use crate::AppState;
use axum::body::Bytes;
use axum::extract::{Path, Query, State};
use axum::http::{header, HeaderMap, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::Json;
use chrono::Utc;
use rusqlite::{params, OptionalExtension};
use serde::Deserialize;
use std::io::{Seek, SeekFrom, Write};
use uuid::Uuid;

pub async fn init_blob(
    headers: HeaderMap,
    State(state): State<AppState>,
    Json(req): Json<InitBlobRequest>,
) -> Result<Json<InitBlobResponse>, ApiError> {
    let (device, _user) = require_device(&headers, &state)?;

    if req.file_size == 0 || req.file_size > state.config.max_blob_size_bytes {
        return Err(api_err(
            StatusCode::PAYLOAD_TOO_LARGE,
            format!(
                "文件大小超出限制 (最大 {} MB)",
                state.config.max_blob_size_bytes / 1024 / 1024
            ),
        ));
    }

    let ref_count = req.target_device_ids.len().max(1) as i64;
    let blob_id = format!("blob_{}", Uuid::new_v4().simple());
    let disk_path = state.config.blob_dir.join(format!("{}.enc", blob_id));
    let now = Utc::now().timestamp();
    let expire_at = now + state.config.expire_secs;

    // 校验总磁盘配额
    let total_used: u64 = {
        let conn = state
            .db
            .lock()
            .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
        let sum: i64 = conn
            .query_row(
                "SELECT COALESCE(SUM(file_size), 0) FROM offline_blobs",
                [],
                |r| r.get(0),
            )
            .unwrap_or(0);
        sum.max(0) as u64
    };
    if total_used + req.file_size > state.config.max_total_blobs_bytes {
        return Err(api_err(
            StatusCode::INSUFFICIENT_STORAGE,
            "服务端离线文件空间已满，请等待过期清理或调大配额",
        ));
    }

    // 创建空占位文件
    std::fs::File::create(&disk_path)
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, format!("创建文件失败: {e}")))?;

    let conn = state
        .db
        .lock()
        .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
    conn.execute(
        "INSERT INTO offline_blobs (blob_id, owner_device_id, file_size, uploaded_size, sha256, ref_count, disk_path, created_at, expire_at)
         VALUES (?1, ?2, ?3, 0, ?4, ?5, ?6, ?7, ?8)",
        params![
            blob_id,
            device.device_id,
            req.file_size as i64,
            req.sha256.unwrap_or_default(),
            ref_count,
            disk_path.to_string_lossy().to_string(),
            now,
            expire_at
        ],
    )
    .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, format!("写入记录失败: {e}")))?;

    Ok(Json(InitBlobResponse {
        upload_url: format!("{}/api/v1/blobs/{}", state.config.public_url, blob_id),
        blob_id,
        uploaded_size: 0,
        expire_at,
    }))
}

#[derive(Deserialize)]
pub struct ChunkQuery {
    pub offset: Option<u64>,
}

pub async fn upload_blob_chunk(
    headers: HeaderMap,
    Path(blob_id): Path<String>,
    Query(query): Query<ChunkQuery>,
    State(state): State<AppState>,
    body: Bytes,
) -> Result<Json<BlobStatusResponse>, ApiError> {
    let (device, _user) = require_device(&headers, &state)?;
    let offset = query.offset.unwrap_or(0);

    let (owner, file_size, sha256, ref_count, disk_path, expire_at): (
        String,
        i64,
        String,
        i64,
        String,
        i64,
    ) = {
        let conn = state
            .db
            .lock()
            .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
        conn.query_row(
            "SELECT owner_device_id, file_size, sha256, ref_count, disk_path, expire_at
             FROM offline_blobs WHERE blob_id = ?1",
            params![blob_id],
            |r| {
                Ok((
                    r.get(0)?,
                    r.get(1)?,
                    r.get(2)?,
                    r.get(3)?,
                    r.get(4)?,
                    r.get(5)?,
                ))
            },
        )
        .optional()
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .ok_or_else(|| api_err(StatusCode::NOT_FOUND, "Blob 不存在"))?
    };

    if owner != device.device_id {
        return Err(api_err(StatusCode::FORBIDDEN, "无权上传此 Blob"));
    }
    if offset + (body.len() as u64) > (file_size as u64) + 1024 * 1024 {
        // 允许少量加密认证标签 (AEAD tag / nonce) 溢出容错
        if offset + (body.len() as u64) > state.config.max_blob_size_bytes {
            return Err(api_err(StatusCode::PAYLOAD_TOO_LARGE, "分块超出文件大小限制"));
        }
    }

    let mut file = std::fs::OpenOptions::new()
        .create(true)
        .write(true)
        .read(true)
        .open(&disk_path)
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, format!("打开文件失败: {e}")))?;
    file.seek(SeekFrom::Start(offset))
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, format!("定位失败: {e}")))?;
    file.write_all(&body)
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, format!("写入失败: {e}")))?;
    let actual_size = file
        .metadata()
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .len();

    let conn = state
        .db
        .lock()
        .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
    conn.execute(
        "UPDATE offline_blobs SET uploaded_size = ?1 WHERE blob_id = ?2",
        params![actual_size as i64, blob_id],
    )
    .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;

    Ok(Json(BlobStatusResponse {
        blob_id,
        file_size: file_size as u64,
        uploaded_size: actual_size,
        sha256,
        ref_count,
        expire_at,
    }))
}

pub async fn download_blob(
    headers: HeaderMap,
    Path(blob_id): Path<String>,
    State(state): State<AppState>,
) -> Result<Response, ApiError> {
    let (_device, _user) = require_device(&headers, &state)?;
    let disk_path: String = {
        let conn = state
            .db
            .lock()
            .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
        conn.query_row(
            "SELECT disk_path FROM offline_blobs WHERE blob_id = ?1",
            params![blob_id],
            |r| r.get(0),
        )
        .optional()
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .ok_or_else(|| api_err(StatusCode::NOT_FOUND, "离线文件不存在或已过期清理"))?
    };

    let bytes = tokio::fs::read(&disk_path)
        .await
        .map_err(|_| api_err(StatusCode::NOT_FOUND, "离线文件数据已不存在"))?;

    Ok((
        StatusCode::OK,
        [(header::CONTENT_TYPE, "application/octet-stream")],
        bytes,
    )
        .into_response())
}

pub async fn blob_status(
    headers: HeaderMap,
    Path(blob_id): Path<String>,
    State(state): State<AppState>,
) -> Result<Json<BlobStatusResponse>, ApiError> {
    let (_device, _user) = require_device(&headers, &state)?;
    let conn = state
        .db
        .lock()
        .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;
    let info = conn
        .query_row(
            "SELECT blob_id, file_size, uploaded_size, sha256, ref_count, expire_at
             FROM offline_blobs WHERE blob_id = ?1",
            params![blob_id],
            |r| {
                Ok(BlobStatusResponse {
                    blob_id: r.get(0)?,
                    file_size: r.get::<_, i64>(1)? as u64,
                    uploaded_size: r.get::<_, i64>(2)? as u64,
                    sha256: r.get(3)?,
                    ref_count: r.get(4)?,
                    expire_at: r.get(5)?,
                })
            },
        )
        .optional()
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .ok_or_else(|| api_err(StatusCode::NOT_FOUND, "Blob 不存在"))?;
    Ok(Json(info))
}

pub async fn ack_blob(
    headers: HeaderMap,
    Path(blob_id): Path<String>,
    State(state): State<AppState>,
) -> Result<Json<serde_json::Value>, ApiError> {
    let (device, _user) = require_device(&headers, &state)?;
    let now = Utc::now().timestamp();

    let to_delete_path: Option<String> = {
        let conn = state
            .db
            .lock()
            .map_err(|_| api_err(StatusCode::INTERNAL_SERVER_ERROR, "数据库锁异常"))?;

        let inserted = conn
            .execute(
                "INSERT OR IGNORE INTO blob_acks (blob_id, device_id, acked_at) VALUES (?1, ?2, ?3)",
                params![blob_id, device.device_id, now],
            )
            .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;

        if inserted > 0 {
            conn.execute(
                "UPDATE offline_blobs SET ref_count = ref_count - 1 WHERE blob_id = ?1",
                params![blob_id],
            )
            .ok();
        }

        let row: Option<(i64, String)> = conn
            .query_row(
                "SELECT ref_count, disk_path FROM offline_blobs WHERE blob_id = ?1",
                params![blob_id],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()
            .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;

        if let Some((ref_count, path)) = row {
            if ref_count <= 0 {
                conn.execute("DELETE FROM offline_blobs WHERE blob_id = ?1", params![blob_id])
                    .ok();
                Some(path)
            } else {
                None
            }
        } else {
            None
        }
    };

    if let Some(path) = to_delete_path {
        let _ = std::fs::remove_file(&path);
        tracing::info!("离线文件已全部接收完毕并自动清理: {}", blob_id);
    }

    Ok(Json(serde_json::json!({ "ok": true })))
}
