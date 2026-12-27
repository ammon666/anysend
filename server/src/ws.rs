use crate::auth;
use crate::models::EnvelopePayload;
use crate::AppState;
use axum::extract::ws::{Message, WebSocket, WebSocketUpgrade};
use axum::extract::{Query, State};
use axum::response::IntoResponse;
use futures_util::{SinkExt, StreamExt};
use serde::Deserialize;
use std::collections::HashMap;
use std::sync::Arc;
use tokio::sync::{mpsc, RwLock};

pub type WsSender = mpsc::UnboundedSender<String>;

#[derive(Clone, Default)]
pub struct PresenceHub {
    connections: Arc<RwLock<HashMap<String, WsSender>>>,
}

impl PresenceHub {
    pub fn new() -> Self {
        Self::default()
    }

    pub async fn insert(&self, device_id: String, tx: WsSender) {
        self.connections.write().await.insert(device_id, tx);
    }

    pub async fn remove(&self, device_id: &str) {
        self.connections.write().await.remove(device_id);
    }

    pub async fn is_online(&self, device_id: &str) -> bool {
        self.connections.read().await.contains_key(device_id)
    }

    pub async fn online_device_ids(&self) -> Vec<String> {
        self.connections.read().await.keys().cloned().collect()
    }

    pub async fn send_json(&self, device_id: &str, value: &serde_json::Value) -> bool {
        let tx_opt = self.connections.read().await.get(device_id).cloned();
        if let Some(tx) = tx_opt {
            tx.send(value.to_string()).is_ok()
        } else {
            false
        }
    }

    pub async fn push_envelope(&self, device_id: &str, env: &EnvelopePayload) -> bool {
        let event = serde_json::json!({
            "event": "message",
            "payload": env,
        });
        self.send_json(device_id, &event).await
    }

    pub async fn broadcast_presence(&self, device_id: &str, user_id: &str, online: bool) {
        let event = serde_json::json!({
            "event": "presence",
            "device_id": device_id,
            "user_id": user_id,
            "online": online,
        });
        let raw = event.to_string();
        let senders: Vec<WsSender> = self.connections.read().await.values().cloned().collect();
        for tx in senders {
            let _ = tx.send(raw.clone());
        }
    }
}

#[derive(Deserialize)]
pub struct WsQuery {
    pub token: String,
}

pub async fn ws_handler(
    ws: WebSocketUpgrade,
    Query(query): Query<WsQuery>,
    State(state): State<AppState>,
) -> impl IntoResponse {
    match auth::authenticate_device_token(&query.token, &state) {
        Ok((device, user)) => ws.on_upgrade(move |socket| {
            handle_socket(socket, state, device.device_id, user.user_id)
        }),
        Err(err) => err.into_response(),
    }
}

async fn handle_socket(socket: WebSocket, state: AppState, device_id: String, user_id: String) {
    let (mut sender, mut receiver) = socket.split();
    let (tx, mut rx) = mpsc::unbounded_channel::<String>();

    state.presence.insert(device_id.clone(), tx).await;
    state.presence.broadcast_presence(&device_id, &user_id, true).await;
    tracing::info!("WS 已连接: device={} user={}", device_id, user_id);

    // 连接成功立即通知客户端有几条离线消息待拉取
    let pending_count: usize = state
        .db
        .lock()
        .ok()
        .and_then(|c| {
            c.query_row(
                "SELECT COUNT(*) FROM offline_messages WHERE to_device_id = ?1",
                rusqlite::params![device_id],
                |r| r.get::<_, i64>(0),
            )
            .ok()
        })
        .unwrap_or(0) as usize;

    let welcome = serde_json::json!({
        "event": "welcome",
        "device_id": device_id,
        "pending_count": pending_count,
    });
    let _ = sender.send(Message::Text(welcome.to_string().into())).await;

    let send_task = tokio::spawn(async move {
        while let Some(msg) = rx.recv().await {
            if sender.send(Message::Text(msg.into())).await.is_err() {
                break;
            }
        }
    });

    while let Some(Ok(msg)) = receiver.next().await {
        match msg {
            Message::Text(text) => {
                if text.trim() == "ping" {
                    let pong = serde_json::json!({ "event": "pong" });
                    let _ = state.presence.send_json(&device_id, &pong).await;
                }
                if let Ok(conn) = state.db.lock() {
                    let _ = crate::db::touch_device_seen(&conn, &device_id);
                }
            }
            Message::Close(_) => break,
            _ => {}
        }
    }

    send_task.abort();
    state.presence.remove(&device_id).await;
    state.presence.broadcast_presence(&device_id, &user_id, false).await;
    tracing::info!("WS 已断开: device={} user={}", device_id, user_id);
}
