//! Anysend P2P 核心（基于 iroh）：通过 C ABI 供 Dart `dart:ffi` 调用。
//!
//! 状态：⚠ 尚未在 AMMON-PC 上编译验证（本机没有 Rust 工具链）。
//! `iroh` 在 0.3x → 1.x 期间 API 改名频繁，首次 `cargo build` 时请对照 README
//! 里的「可能需要调整的符号」清单。

use std::ffi::{c_char, c_void, CStr, CString};
use std::str::FromStr;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Mutex, OnceLock};
use std::time::Duration;

use iroh::endpoint::presets;
use iroh::{Endpoint, EndpointAddr, NodeId, RelayMap, RelayMode, RelayUrl, SecretKey};
use serde::Deserialize;
use tokio::runtime::Runtime;

/// 回调类型：
/// - kind = 1：已就绪，peer = 本机 endpoint_id，payload = 空串
/// - kind = 2：收到一条信封，peer = 对端 endpoint_id，payload = 信封 JSON
/// - kind = 3：发送结果，peer = 目标 endpoint_id，payload = "ok" / "err"
pub type AnysendIrohCallback =
    extern "C" fn(kind: i32, peer: *const c_char, payload: *const c_char, user: *mut c_void);

const ALPN_FALLBACK: &[u8] = b"anysend/p2p/1";
const CONNECT_TIMEOUT: Duration = Duration::from_secs(8);
const IO_TIMEOUT: Duration = Duration::from_secs(12);
/// 单条信封上限（E2EE 文本信封很小，这里留足余量）
const MAX_PAYLOAD: usize = 2 * 1024 * 1024;

#[derive(Deserialize)]
struct StartConfig {
    #[serde(default)]
    relay_url: String,
    #[serde(default)]
    alpn: String,
}

struct Inner {
    endpoint: Endpoint,
    endpoint_id: CString,
    alpn: Vec<u8>,
    cb: usize,
    user: usize,
}

// 回调函数指针与 user 指针由 Dart 侧保证在 stop 之前有效。
unsafe impl Send for Inner {}
unsafe impl Sync for Inner {}

static RUNTIME: OnceLock<Runtime> = OnceLock::new();
static INNER: Mutex<Option<std::sync::Arc<Inner>>> = Mutex::new(None);
static STARTED: AtomicBool = AtomicBool::new(false);

fn emit(inner: &Inner, kind: i32, peer: &str, payload: &str) {
    let cb: AnysendIrohCallback = unsafe { std::mem::transmute(inner.cb) };
    let peer_c = CString::new(peer).unwrap_or_default();
    let payload_c = CString::new(payload).unwrap_or_default();
    cb(kind, peer_c.as_ptr(), payload_c.as_ptr(), inner.user as *mut c_void);
}

fn run_start(cfg_json: *const c_char, cb: AnysendIrohCallback, user: *mut c_void) -> Result<(), String> {
    let raw = unsafe { CStr::from_ptr(cfg_json) }.to_string_lossy().into_owned();
    let cfg: StartConfig = serde_json::from_str(&raw).map_err(|e| format!("bad cfg json: {e}"))?;
    let alpn: Vec<u8> = if cfg.alpn.trim().is_empty() {
        ALPN_FALLBACK.to_vec()
    } else {
        cfg.alpn.trim().as_bytes().to_vec()
    };

    let rt = RUNTIME.get_or_init(|| {
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .thread_name("anysend-iroh")
            .build()
            .expect("failed to build tokio runtime")
    });

    let endpoint = rt.block_on(async {
        let secret = SecretKey::generate(&mut rand::rngs::OsRng);
        let mut builder = Endpoint::builder(presets::Minimal)
            .alpn(alpn.clone())
            .secret_key(secret);
        if !cfg.relay_url.trim().is_empty() {
            let url = RelayUrl::from_str(cfg.relay_url.trim())
                .map_err(|e| format!("bad relay_url {:?}: {e}", cfg.relay_url))?;
            builder = builder.relay_mode(RelayMode::Custom(RelayMap::from(url)));
        }
        builder.bind().await.map_err(|e| format!("endpoint bind failed: {e}"))
    })?;

    let endpoint_id = endpoint.node_id().to_string();
    let inner = std::sync::Arc::new(Inner {
        endpoint,
        endpoint_id: CString::new(endpoint_id.clone()).unwrap_or_default(),
        alpn,
        cb: cb as usize,
        user: user as usize,
    });

    // 后台接受入站连接
    let accept_inner = inner.clone();
    rt.spawn(async move { accept_loop(accept_inner).await });

    *INNER.lock().unwrap() = Some(inner.clone());
    emit(&inner, 1, &endpoint_id, "");
    Ok(())
}

/// 启动 P2P 端点。返回 0 成功；-1 参数错；-3 已在运行；-4 启动失败；-5 panic。
/// 成功后当就绪时以 kind=1 回调 endpoint_id。
#[no_mangle]
pub extern "C" fn anysend_iroh_start(
    cfg_json: *const c_char,
    callback: Option<AnysendIrohCallback>,
    user: *mut c_void,
) -> i32 {
    if cfg_json.is_null() {
        return -1;
    }
    let Some(cb) = callback else { return -1 };
    if STARTED.swap(true, Ordering::SeqCst) {
        return -3;
    }
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| run_start(cfg_json, cb, user)));
    match result {
        Ok(Ok(())) => 0,
        Ok(Err(e)) => {
            eprintln!("[anysend-iroh] start failed: {e}");
            STARTED.store(false, Ordering::SeqCst);
            -4
        }
        Err(_) => {
            STARTED.store(false, Ordering::SeqCst);
            -5
        }
    }
}

/// 异步发送一条信封给对端。返回 0 已入队；-1 参数错；-2 未启动。
/// 结果通过回调 kind=3 告知（成功 "ok"，失败 "err"；超时也会回 err 以便 Dart 回退 Hub）。
#[no_mangle]
pub extern "C" fn anysend_iroh_send(peer: *const c_char, payload: *const c_char) -> i32 {
    if peer.is_null() || payload.is_null() {
        return -1;
    }
    let inner = match INNER.lock().unwrap().clone() {
        Some(i) => i,
        None => return -2,
    };
    let peer_s = unsafe { CStr::from_ptr(peer) }.to_string_lossy().into_owned();
    let payload_s = unsafe { CStr::from_ptr(payload) }.to_string_lossy().into_owned();
    let rt = match RUNTIME.get() {
        Some(r) => r,
        None => return -2,
    };
    rt.spawn(async move {
        let ok = send_one(&inner, &peer_s, payload_s).await.is_ok();
        emit(&inner, 3, &peer_s, if ok { "ok" } else { "err" });
    });
    0
}

/// 当前本机 endpoint_id（NUL 结尾）。未启动时返回 NULL。
/// 指针在下次 stop / 重新 start 之前保持有效，调用方不要释放。
#[no_mangle]
pub extern "C" fn anysend_iroh_endpoint_id() -> *const c_char {
    let guard = INNER.lock().unwrap();
    match guard.as_ref() {
        Some(inner) => inner.endpoint_id.as_ptr(),
        None => std::ptr::null(),
    }
}

/// 停止 P2P 端点并释放全局状态，可重复调用。
#[no_mangle]
pub extern "C" fn anysend_iroh_stop() {
    let taken = { INNER.lock().unwrap().take() };
    if let Some(inner) = taken {
        if let Some(rt) = RUNTIME.get() {
            rt.block_on(async {
                inner.endpoint.close().await;
            });
        }
    }
    STARTED.store(false, Ordering::SeqCst);
}

async fn accept_loop(inner: std::sync::Arc<Inner>) {
    while let Some(incoming) = inner.endpoint.accept().await {
        let inner2 = inner.clone();
        tokio::spawn(async move {
            match incoming.await {
                Ok(conn) => handle_connection(inner2, conn).await,
                Err(e) => eprintln!("[anysend-iroh] accept failed: {e}"),
            }
        });
    }
}

async fn handle_connection(inner: std::sync::Arc<Inner>, conn: iroh::endpoint::Connection) {
    let peer = conn
        .remote_node_id()
        .map(|n| n.to_string())
        .unwrap_or_default();
    loop {
        match conn.accept_bi().await {
            Ok((mut send, mut recv)) => {
                let inner = inner.clone();
                let peer = peer.clone();
                tokio::spawn(async move {
                    match recv.read_to_end(MAX_PAYLOAD).await {
                        Ok(bytes) => {
                            match String::from_utf8(bytes) {
                                Ok(text) => emit(&inner, 2, &peer, &text),
                                Err(e) => eprintln!("[anysend-iroh] non-utf8 payload from {peer}: {e}"),
                            }
                            // 回一个 ack 字节，发送方收到后才会报 ok
                            let _ = send.write_all(b"k").await;
                            let _ = send.finish();
                        }
                        Err(e) => eprintln!("[anysend-iroh] read payload from {peer} failed: {e}"),
                    }
                });
            }
            Err(_) => break, // 对端关闭连接
        }
    }
}

async fn send_one(inner: &Inner, peer: &str, payload: String) -> Result<(), String> {
    let node_id = NodeId::from_str(peer).map_err(|e| format!("bad peer endpoint id: {e}"))?;
    let addr = EndpointAddr::new(node_id);
    let conn = tokio::time::timeout(CONNECT_TIMEOUT, inner.endpoint.connect(addr, &inner.alpn))
        .await
        .map_err(|_| "connect timeout".to_string())?
        .map_err(|e| format!("connect failed: {e}"))?;

    let (mut send, mut recv) = tokio::time::timeout(IO_TIMEOUT, conn.open_bi())
        .await
        .map_err(|_| "open_bi timeout".to_string())?
        .map_err(|e| format!("open_bi failed: {e}"))?;

    let io = async {
        send.write_all(payload.as_bytes())
            .await
            .map_err(|e| std::io::Error::new(std::io::ErrorKind::Other, e.to_string()))?;
        send.finish()
            .map_err(|e| std::io::Error::new(std::io::ErrorKind::Other, e.to_string()))?;
        let ack = recv
            .read_to_end(8)
            .await
            .map_err(|e| std::io::Error::new(std::io::ErrorKind::Other, e.to_string()))?;
        if ack.first() == Some(&b'k') {
            Ok(())
        } else {
            Err(std::io::Error::new(std::io::ErrorKind::Other, "no ack from peer"))
        }
    };

    tokio::time::timeout(IO_TIMEOUT, io)
        .await
        .map_err(|_| "io timeout".to_string())?
        .map_err(|e| format!("io failed: {e}"))?;
    Ok(())
}