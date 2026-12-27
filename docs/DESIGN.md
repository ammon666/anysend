# Anysend 系统设计文档 (v1.0)

> **定位**：面向小团队/家庭/个人多设备（**人数 < 50**）的开源跨平台互传与轻量聊天软件。
> 类似 LocalSend 的局域网极速体验 + 互联网跨网传输 + 端到端加密离线消息/文件 + 自建 `ntfy` 无 GMS 推送 + 外部 Webhook 接入。

---

## 1. 核心目标与设计原则

1. **单套客户端代码**：使用 **Flutter** 维护 Android 与 Windows 共用 UI 与业务逻辑，后续演进可通过 `flutter_rust_bridge` 无缝接入 Rust `iroh`（QUIC + NAT 打洞）核心。
2. **局域网优先，无感降级**：
   - 同局域网：自动发现并走本地直连高速传输（消息 & 文件不经服务器）。
   - 跨网在线：直连/P2P（MVP 阶段通过 Hub WebSocket 实时转发，Phase 2 通过 `iroh` QUIC 打洞 + `iroh-relay` 中继兜底）。
   - 对方离线：自动进入端到端加密的**离线消息信箱**与**离线文件缓存**，上线即收、拉取后 ACK 清理。
3. **中国大陆无 GMS 友好**：不依赖 Google FCM，自建 **`ntfy`** 作为统一推送网关，同时支持 UnifiedPush、App 打开即增量同步及可选的 Android 前台保活服务。
4. **轻量自托管（1Panel 友好）**：服务端全部通过 Docker Compose 部署，直接复用已有 **`1panel-network`** 网络，HTTPS/TLS 由 1Panel OpenResty 统一终结，无需引入 Redis/Kafka/MinIO。
5. **代码托管与编译全在 GitHub**：客户端（Android APK / Windows EXE）与服务端 Docker 镜像（GHCR）均由 GitHub Actions 自动构建。
6. **Webhook 接入**：暴露带签名/Token 鉴权的 Webhook 接口，可将监控告警、GitHub 通知、NAS 状态、Home Assistant 事件等直接推送到指定用户、群聊或广播通道，并同步触发 `ntfy` 提醒。

---

## 2. 总体架构

```text
                       ┌───────────────────────────────────────────┐
   外部系统             │        VPS (1Panel + 1panel-network)       │
   (GitHub/监控/NAS)    │  OpenResty (HTTPS/TLS + WebSocket 反代)    │
         │              └──────┬──────────────┬──────────────┬─────┘
         │ POST Webhook        │              │              │
         ▼                     ▼              ▼              ▼
  ┌──────────────┐     ┌──────────────┐ ┌───────────┐ ┌────────────┐
  │ Webhook 鉴权 │────►│ anysend-hub  │ │iroh-relay │ │    ntfy    │
  └──────────────┘     │ (Rust Axum   │ │ (QUIC/WS  │ │ (统一推送   │
                       │  + SQLite    │ │  加密中继) │ │  无 GMS)   │
                       │  + Disk Blob)│ └─────▲─────┘ └──────┬─────┘
                       └───────▲──────┘       │              │ 推送唤醒
                               │              │              ▼
                 在线心跳/离线信箱/离线文件      │    ┌────────────────┐
                 WebSocket 实时信令            │    │ Android ntfy   │
                               │              │    │ App / 客户端订阅│
        ┌──────────────────────┴──────┐       │    └────────────────┘
        │                             │       │
        ▼                             ▼       │
┌───────────────────┐  LAN 发现/直传  ┌───────────────────┐
│  Anysend Android  │ ◄────────────► │  Anysend Windows  │
│  (Flutter 共用代码)│  (UDP+HTTP /   │  (Flutter 共用代码)│
└───────────────────┘   Phase2: iroh) └───────────────────┘
```

### 组件职责清单

| 组件 | 镜像/技术栈 | 职责 |
| :--- | :--- | :--- |
| **`anysend-hub`** | 自建 Rust (`axum 0.8` + `rusqlite` bundled) | 邀请码准入、用户与多设备公钥目录、WebSocket 在线状态与实时信令、加密离线消息投递与 ACK、加密离线文件分块暂存/引用计数/过期清理、Webhook 接收与分发、调用 `ntfy` 发通知 |
| **`iroh-relay`** | 官方 `n0computer/iroh-relay` | Phase 2 `iroh` P2P 客户端的加密中继与地址协助（不落盘、不解密业务数据） |
| **`ntfy`** | 官方 `binwiederhier/ntfy` | 中国大陆无 GMS 环境下的统一推送通知网关，同时兼容 UnifiedPush 标准 |
| **Anysend 客户端** | Flutter（Android + Windows） | 联系人/设备/群聊 UI、局域网自动发现与直传、Hub 实时通道与离线降级、端到端加密解密、文件分块上传下载、`ntfy` 推送配置与 Webhook 管理 |

---

## 3. 多用户与身份模型（人数 < 50）

一个人可以同时拥有手机、笔记本、台式机等多台设备，因此必须区分 **`User`** 与 **`Device`**：

- **`users`**：`user_id`、`username`（唯一）、`display_name`、`role`（`admin` / `member`）、`ntfy_topic`（每个用户独立随机 topic）、`created_at`
- **`devices`**：`device_id`、`user_id`、`device_name`、`platform`（`android` / `windows`）、`public_key`（X25519 公钥 Base64，用于信封加密）、`iroh_endpoint_id`（Phase 2 预留）、`token_hash`（SHA-256）、`last_seen_at`
- **`invite_codes`**：管理员签发的一次性/限次邀请码，**关闭开放公网注册**，防止陌生人占用服务器资源。
- **`groups` & `group_members`**：轻量群聊（< 50 人采用**客户端扇出 Fan-out**投递，天然支持端到端加密与任意成员离线）。
- **`offline_messages`**：按目标 `device_id` 存放的密文消息队列，`msg_id` + `to_device_id` 联合唯一，客户端拉取并 ACK 后删除。
- **`offline_blobs`**：加密离线文件元数据（`blob_id`、`file_size`、`uploaded_size`、`sha256`、`ref_count`、`disk_path`、`expire_at`）。
- **`webhooks`**：`webhook_id`、`name`、`secret`（Bearer/HMAC 鉴权）、`target_type`（`user` / `group` / `broadcast`）、`target_id`、`enabled`。

---

## 4. 消息与文件路由策略

每条消息均拥有全局唯一 `msg_id`（UUIDv4/v7），接收端本地做幂等去重。

### 4.1 在线消息路由（MVP → Phase 2）

1. **优先级 1：局域网直连（LAN）**
   - 客户端启动后绑定 UDP 发现端口（默认 `53318`），周期性广播/多播自身 `{ device_id, user_id, http_port, public_key }`。
   - 若检测到目标设备在同局域网且心跳新鲜，直接向对方内嵌 HTTP 服务（MVP）/ `iroh` 本地 QUIC 流（Phase 2）投递。
   - 成功后消息角标显示 **`局域网`**，完全不消耗 VPS 带宽。
2. **优先级 2：公网 P2P / 实时通道**
   - MVP 阶段：通过 `anysend-hub` WebSocket 实时加密转发，角标显示 **`在线直转`**。
   - Phase 2 阶段：接入 `iroh 1.0`（Rust core），按 `iroh_endpoint_id` 公钥自动尝试 UDP 打洞直连（`P2P`）→ 打不通回退 `iroh-relay`（`中继`）。
3. **优先级 3：离线暂存兜底**
   - 若目标设备不在线，或直连探测超时（默认 2 秒），自动上传密文至 `anysend-hub` 的 `offline_messages`，角标显示 **`离线暂存`**。
   - 同时由 `anysend-hub` 异步向目标用户关联的 **`ntfy_topic`** 推送一条不含敏感正文的唤醒通知（或摘要，可配置）。

### 4.2 端到端信封加密（E2EE）

所有经由 `anysend-hub` 中转或离线暂存的用户消息与文件均遵循**端到端信封加密**：

1. **消息加密**：
   - 发送端生成随机 32 字节对称密钥 `msg_key`；
   - 使用 **XChaCha20-Poly1305**（MVP 使用跨平台纯 Dart `cryptography` 包，支持 `X25519` + `XChaCha20-Poly1305`）加密消息体，生成 `ciphertext` 与 `nonce`；
   - 使用发送端临时/长期 X25519 密钥与接收方设备 `public_key` 做 ECDH 密钥协商（配合 HKDF-SHA256），将 `msg_key` 封装为 `wrapped_key`；
   - 服务端仅存储 `sender_pubkey`、`wrapped_key`、`nonce`、`ciphertext`，**无法解密正文**。
2. **离线文件加密**：
   - 发送端生成随机 `file_key` 与 `file_nonce`（MVP 支持流式或整文件加密，大文件按分块追加上传并校验 SHA-256）；
   - 将加密后的文件字节流通过 `PUT /api/v1/blobs/{blob_id}`（支持 `Content-Range` / `offset` 续传）上传到服务端磁盘；
   - 再发一条加密的 `file_offer` 消息给目标设备（含 `blob_id`、`file_name`、`file_size`、`sha256`、`file_key`）；
   - 服务端记录 `ref_count = 目标设备数`；每台设备下载并 `POST /api/v1/blobs/{blob_id}/ack` 后 `ref_count -= 1`，归零或过期（默认 7 天）自动删除磁盘文件。

> **注**：外部 **Webhook** 消息因来自第三方系统（不持有客户端私钥），以系统消息形式投递（`envelope_mode: "plaintext_system"`），传输全程由 HTTPS/TLS 保护，客户端清晰标注为 `[Webhook]` 来源。

---

## 5. 无 GMS 推送方案（自建 `ntfy`）

在中国大陆无 Google Play 服务环境下，采用三层提醒组合：

1. **实时在线**：
   - Windows 端常驻托盘并维持 WebSocket；
   - Android 端前台使用时维持 WebSocket，切后台后依赖 `ntfy`。
2. **后台唤醒 / 系统推送**：
   - 服务端 `anysend-hub` 在产生离线消息、离线文件或 Webhook 时，向 `ntfy` 内网地址 `http://ntfy:80/{user.ntfy_topic}` POST 通知（携带鉴权 Token）。
   - 手机安装开源 **`ntfy` Android App**（F-Droid / GitHub Release），填入自建地址并关闭电池优化，即可稳定收到系统通知（也可以后续将 UnifiedPush 集成进 Anysend 客户端自身）。
3. **打开即补收**：
   - 每次客户端启动或网络恢复，立即调用 `GET /api/v1/messages/pending` 增量拉取所有离线消息并逐条 `ACK`。

---

## 6. Webhook 设计

### 调用方式
```http
POST https://hub.yourdomain.com/api/v1/webhooks/{webhook_id}
Authorization: Bearer <webhook_secret>
Content-Type: application/json

{
  "title": "NAS 硬盘告警",
  "message": "/dev/sda 温度达到 52°C",
  "level": "warning",
  "url": "https://nas.yourdomain.com"
}
```
- 也支持可选 HMAC-SHA256 签名校验（请求头 `X-Anysend-Signature: sha256=...`），或纯文本 `text/plain` Body 直接投递。
- 管理员在客户端或 API 创建 Webhook 后，绑定投递目标：
  - `user`：投递给该用户的**全部设备**；
  - `group`：投递给指定群聊的**全部成员设备**；
  - `broadcast`：广播给全部活跃设备（适合系统运维通知）。
- 投递同时会：
  1. 实时推送给在线设备 WebSocket；
  2. 为离线设备写入 `offline_messages`（上线必收）；
  3. 触发对应用户的 `ntfy` 通知。

---

## 7. GitHub Actions CI/CD 规划

| 工作流文件 | 触发条件 | 产出 |
| :--- | :--- | :--- |
| `.github/workflows/ci.yml` | PR / Push | Rust `cargo check` + Flutter `analyze` & `test` |
| `.github/workflows/build-hub-docker.yml` | `server/**` 变更或打 tag `v*` | 构建 `anysend-hub` Docker 镜像并推送到 `ghcr.io/<owner>/anysend-hub` |
| `.github/workflows/build-client-android.yml` | `client/**` 变更或打 tag `v*` | 编译 `app-release.apk` 上传 Artifact / 挂载 Release |
| `.github/workflows/build-client-windows.yml` | `client/**` 变更或打 tag `v*` | 编译 Windows Release 并打包 `.zip` 上传 Artifact / 挂载 Release |

---

## 8. 演进路线

- **MVP（当前已完成骨架与核心代码）**：
  - `anysend-hub` 完整 Rust 服务（邀请码、多设备目录、WebSocket、加密离线信箱、离线文件分块上传/下载/引用计数/过期清理、Webhook、自建 `ntfy` 对接）。
  - `deploy/` 完整 `1panel-network` Docker Compose、`iroh-relay`、`ntfy` 与 OpenResty 反代模板。
  - `client/` Flutter 单套代码（Android + Windows）：局域网 UDP 发现 + HTTP 直传、Hub 在线转发、X25519 + XChaCha20-Poly1305 离线信封加密、离线文件上传下载、Webhook/ntfy 设置。
  - `.github/workflows/` 四条完整自动化流水线。
- **Phase 2（增强体验）**：
  - 将 `client/` 中网络层通过 `flutter_rust_bridge v2` 替换为 `rust_core`（集成 **`iroh 1.0`** + `iroh-blobs`），实现公网跨 NAT QUIC 打洞与 `iroh-relay` 加密中继。
  - 集成 Windows 系统托盘、开机自启与原生 Toast 通知，以及 Android 分享菜单、本地通知与可选前台保活服务。
  - 群聊管理 UI、消息搜索、图片/视频缩略图预览与桌面端拖拽发送。
