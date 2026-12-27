# rust_core — Anysend P2P 核心（iroh C ABI）

> ⚠️ **尚未编译验证**：AMMON-PC 上没有 Rust 工具链（cargo/rustc 均缺失），本 crate
> 是按 C ABI 契约写好的代码，首次构建时请按下面「可能需要调整的符号」核对 iroh 版本。

## 导出的 C ABI（与 client/lib/services/p2p_service.dart 对应）

| 符号 | 签名 | 说明 |
| --- | --- | --- |
| `anysend_iroh_start` | `int32_t start(const char* cfg_json, cb, void* user)` | 启动端点；0 成功，-1 参数错，-3 已在运行，-4 启动失败 |
| `anysend_iroh_send` | `int32_t send(const char* peer, const char* payload)` | 异步发送一条信封（已加密 JSON）；0 已入队，-2 未启动 |
| `anysend_iroh_endpoint_id` | `const char* endpoint_id(void)` | 本机 endpoint_id（NUL 结尾，stop 前有效），未启动返回 NULL |
| `anysend_iroh_stop` | `void stop(void)` | 停止并清空状态，可重复调用 |

回调：`void (*cb)(int32_t kind, const char* peer, const char* payload, void* user)`

- `kind = 1`：就绪，`peer` = 本机 endpoint_id
- `kind = 2`：收到信封，`peer` = 对端 endpoint_id，`payload` = 信封 JSON
- `kind = 3`：发送结果，`peer` = 目标 endpoint_id，`payload` = `"ok"` / `"err"`

cfg_json：`{"relay_url":"http://149.118.43.128:3340","alpn":"anysend/p2p/1"}`（两项均可省略）。

## 线上协议

每条信封 = 一个 iroh 双向流（bi stream）：UTF-8 的 E2EE 信封 JSON；对端读完回一个字节 `k` 作 ack，发方收到 ack 才回调 `ok`，否则（8s 连接超时 / 12s IO 超时 / 失败）回调 `err`，Dart 侧收到 `err` 后回退 Hub。

## 构建

```powershell
cd D:\98.Vibe_coding\anysend\rust_core
cargo build --release
# Windows：产物在 target\release\anysend_iroh.dll，拷到 client\windows 可执行文件旁（或加入 PATH）
# Android：cargo ndk -t arm64-v8a -t armeabi-v7a -o ..\client\android\app\src\main\jniLibs build --release
```

Dart 侧 `p2p_service.dart` 会按名称加载 `anysend_iroh`（Windows 找 `anysend_iroh.dll`，Android 找 `libanysend_iroh.so`），找不到时自动降级为不走 P2P。

## 可能需要调整的符号（按锁定版本 `iroh = "0.35"`，未验证）

- `Endpoint::builder(presets::Minimal)` / `builder.alpn(..)` / `builder.secret_key(..)` / `builder.relay_mode(..)` / `builder.bind()`
- `endpoint.node_id()`（1.x 中可能叫 `id()`）、`endpoint.accept()` → `Incoming`、`endpoint.connect(addr, alpn)`
- `EndpointAddr::new(node_id)`（若只有 `node_id`，也可直接 `connect(node_id, alpn)`）
- `SecretKey::generate(&mut rng)` 的参数形式（可能需要 `rand::thread_rng()` 或 `SecretKey::generate()`）
- `RelayMap::from(url)`（若没有该 impl，改用 `RelayMap::from_iter([url])` 或 `RelayMap::empty().with_relay_url(url)`）
- `conn.open_bi() / accept_bi()`、`send.finish()`（quinn 1.x 可能需要 `.await`）、`recv.read_to_end(limit)`
- `conn.remote_node_id()`（失败返回 Result）