# Anysend 系统设计文档 (v2.0)

> **定位**：面向小团队/家庭/个人多设备（**人数 < 50**）的开源跨平台互传与轻量聊天软件。
> 类似 LocalSend 的局域网极速体验 + 互联网跨网传输 + 端到端加密离线消息/文件 + 自建 `ntfy` 无 GMS 推送 + 外部 Webhook 接入。

---

## 1. 核心目标与设计原则

1. **单套客户端代码**：使用 **Flutter** 维护 Android 与 Windows 共用 UI 与业务逻辑，Rust `iroh`（QUIC + NAT 打洞）核心已独立为 `rust_core/` crate，经 C ABI + `dart:ffi` 接入（Phase 2 已落地，见 §9）。
2. **局域网优先，无感降级**：
   - 同局域网：自动发现并走本地直连高速传输（消息 & 文件不经服务器）。
   - 跨网在线：直连/P2P（MVP 阶段通过 Hub WebSocket 实时转发，Phase 2 通过 `iroh` QUIC 打洞 + `iroh-relay` 中继兜底）。
   - 对方离线：自动进入端到端加密的**离线消息信箱**与**离线文件缓存**，上线即收、拉取后 ACK 清理。
3. **中国大陆无 GMS 友好**：不依赖 Google FCM，自建 **`ntfy`** 作为统一推送网关，同时支持 UnifiedPush、App 打开即增量同步及可选的 Android 前台保活服务。
4. **轻量自托管（1Panel 友好）**：服务端全部通过 Docker Compose 部署，直接复用已有 **`1panel-network`** 网络，HTTPS/TLS 由 1Panel OpenResty 统一终结，无需引入 Redis/Kafka/MinIO。
5. **代码托管与编译全在 GitHub**：客户端（Android APK / Windows EXE）与服务端 Docker 镜像（GHCR）均由 GitHub Actions 自动构建。
6. **Webhook 接入**：暴露带签名/Token 鉴权的 Webhook 接口，可将监控告警、GitHub 通知、NAS 状态、Home Assistant 事件等直接推送到指定用户、群聊或广播通道，并同步触发 `ntfy` 提醒。Webhook 由管理员在管理后台（会话登录）创建与管理，客户端不再提供 Webhook 注册入口。
7. **账号体系 v2（邀请码 + 绑定 Token）**：注册只认数据库邀请码（`/register` 网页），`ADMIN_TOKEN` 仅用于登录管理后台；设备绑定一律使用「绑定 Token」（内嵌服务地址的一次性 JWT）。绑定成功后 Token 挂到设备名下，可随时从个人中心复制、用同一 Token 恢复原设备登录。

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
| **`anysend-hub`** | 自建 Rust (`axum 0.8` + `rusqlite` bundled) | 邀请码注册准入、用户与多设备公钥目录、绑定 Token 签发与恢复登录、WebSocket 在线状态与实时信令、加密离线消息投递与 ACK、加密离线文件分块暂存/引用计数/过期清理、Webhook 接收与分发、调用 `ntfy` 发通知 |
| **`iroh-relay`** | 官方 `n0computer/iroh-relay` | Phase 2 `iroh` P2P 客户端的加密中继与地址协助（不落盘、不解密业务数据） |
| **`ntfy`** | 官方 `binwiederhier/ntfy` | 中国大陆无 GMS 环境下的统一推送通知网关，同时兼容 UnifiedPush 标准 |
| **Anysend 客户端** | Flutter（Android + Windows） | 联系人/设备/群聊 UI、局域网自动发现与直传、Hub 实时通道与离线降级、端到端加密解密、文件分块上传下载、「绑定 Token」绑定与恢复登录、`ntfy` 推送配置 |

---

## 3. 多用户与身份模型（人数 < 50）

一个人可以同时拥有手机、笔记本、台式机等多台设备，因此必须区分 **`User`** 与 **`Device`**。v2 起，注册只认数据库邀请码，设备绑定只认「绑定 Token」：

- **`users`**：`user_id`、`username`（唯一，字母（区分大小写）/数字/下划线）、`password_hash`、`ntfy_topic`（每个用户独立随机 topic）、`created_at`。v2 起不再有全局 `display_name` 与 `role` 字段，发送方昵称随消息携带（`offline_messages.from_display_name`），发送方设备名同样随消息携带（`offline_messages.from_device_name`），管理权限只由「管理员会话」区分。
- **`devices`**：`device_id`、`user_id`、`device_name`、`platform`（`android` / `windows`）、`public_key`（X25519 公钥 Base64，用于信封加密）、`iroh_endpoint_id`（Phase 2 起由客户端经 `PUT /api/v1/me/endpoint` 上报）、`token_hash`（设备会话 Token `ast_...` 的 SHA-256）、`binding_token`（绑定成功后挂到设备名下的绑定 Token，用于恢复登录）、`disabled`（禁用开关）、`last_seen_at`。同一用户下设备名唯一。
- **`invite_codes`**：管理员签发的一次性/限次邀请码（`code`、`max_uses`、`used_count`、`note`、`expire_at`），**注册只认这里的码**；`ADMIN_TOKEN` 在注册接口里只是普通字符串，绝不会命中。
- **`binding_tokens`**：`token_id`、`token_hash`（SHA-256）、`user_id`、`device_name`、`expire_at`（签发后 24 小时内有效）、`used_at`、`revoked_at`。Token 原文是 HS256 JWT，payload 内嵌 `server`（服务地址）、`user_id`、`device_name`、`jti`、`exp`，客户端粘贴后自行解析出服务地址，无需再填 Hub 地址。
- **`groups` & `group_members`**：轻量群聊（< 50 人采用**客户端扇出 Fan-out**投递，天然支持端到端加密与任意成员离线）。
- **`offline_messages`**：按目标 `device_id` 存放的密文消息队列，`msg_id` + `to_device_id` 联合唯一，客户端拉取并 ACK 后删除。
- **`offline_blobs`**（含 `blob_acks`）：加密离线文件元数据（`blob_id`、`file_size`、`uploaded_size`、`sha256`、`ref_count`、`disk_path`、`expire_at`）。
- **`webhooks`**：`webhook_id`、`name`、`secret`（Bearer/HMAC 鉴权）、`target_type`（`user` / `group` / `broadcast`）、`target_id`、`enabled`。
- **`settings`**：运行时配置（`allow_registration`、`retention_days`）。
- **Schema 版本**：数据库 `user_version = 2`；启动时若检测到 v1 旧结构（如 `users` 表还有 `display_name` 列），会**整库重建，不做数据迁移**。

### 3.1 注册、绑定与重新登录（v2 全流程）

1. **注册**：管理后台默认**关闭**新用户注册；管理员打开「允许注册」并生成邀请码后，新人在 `/register` 页面填邀请码 + 用户名 + 密码注册（`POST /api/v1/web/register`）。
2. **首次绑定**：登录 `/user` 个人中心 → 「添加设备」填设备名生成一个绑定 Token（24 小时内有效、一次性）→ 在客户端设置页粘贴 Token 调用 `POST /api/v1/auth/bind`，服务端消费该 Token、创建设备并下发设备会话 Token（`ast_...`）。
3. **重新登录 / 换机恢复**：绑定成功后 Token 原文保存在该设备名下（`devices.binding_token`），`/user` 设备列表每台设备可随时「复制 Token」。设备退出或重装后，粘贴**同一个 Token** 即恢复**原 `device_id`**，离线消息与文件记录连续；恢复不要求 Token 未过期或未使用，只要求 Token 原文与设备记录匹配（`POST /api/v1/auth/bind` 的恢复路径）。
4. **失效**：`/user` 解绑设备（或管理后台删除设备）时，该 Token 随之失效；`binding_tokens` 里未使用的 Token 可在 `/user` 主动吊销（`DELETE /api/v1/user/binding-tokens/{token_id}`）。

### 3.2 头像：默认生成图与自定义头像缓存

- **默认头像**：未上传自定义头像（`avatar_version = 0`）时，客户端与网页端用同一算法即时生成——用户名做 FNV-1a(32bit，按 UTF-16 code unit) 取色 + 首字符大写，不依赖任何网络请求。
- **自定义头像**：`/user` 或客户端上传，服务端统一裁成 256px 方形 PNG 存盘并递增 `avatar_version`；静态读取地址为 `<server>/avatars/<user_id>.v<n>.png`，URL 含版本号，因此可以长期强缓存，「不改就不拉」。
- **客户端两级缓存**：内存 LRU（上限 40 条）+ 本地持久缓存（`SharedPreferences`，键含版本号，单条 ≤512KB）。
- **冷启动一致性**：`AnysendController.init()` 在结束 loading 之前先按本地目录缓存里的 `avatar_version` 调 `AvatarCache.warmUp()`，把已持久化的头像读进内存并预解码进 `ImageCache`，首帧即为自定义头像，不出现「默认图 → 自定义图」跳变；预热有 1200ms 预算与 24 条上限，超时直接放行首帧，不拖慢启动。
- **未命中缓存时**：仅在确实没有任何本地缓存记录（首次登录、他人头像首次出现）时才走网络，拉回后用 180ms 淡入切换；`avatar_version > 0` 且头像在途时显示同色系的淡色占位圆，不画默认字母图，避免硬切。
- **换人保护**：`userId` 变化时立即清空旧字节，绝不闪现上一位用户的头像。

---

## 4. 消息与文件路由策略

每条消息均拥有全局唯一 `msg_id`（UUIDv4/v7），接收端本地做幂等去重。

### 4.1 在线消息路由（MVP → Phase 2）

1. **优先级 1：局域网直连（LAN）**
   - 客户端启动后绑定 UDP 发现端口（默认 `53318`），周期性广播/多播自身 `{ device_id, user_id, http_port, public_key }`。
   - 若检测到目标设备在同局域网且心跳新鲜，直接向对方内嵌 HTTP 服务（MVP）/ `iroh` 本地 QUIC 流（Phase 2）投递。
   - 成功后消息角标显示 **`局域网`**，完全不消耗 VPS 带宽。
2. **优先级 2：公网 P2P / 实时通道**
   - MVP 阶段：通过 `anysend-hub` WebSocket 实时加密转发（消息列表不再显示传输方式角标，传输方式仅长按气泡在「消息详情」中查看）。
   - Phase 2 阶段（已实现）：`rust_core/`（crate `anysend_iroh`，Cargo 锁定 `iroh 0.35`）提供 iroh endpoint，按对端 `iroh_endpoint_id` 自动尝试 UDP 打洞直连（`P2P`）→ 打不通经 `iroh-relay`（`中继`）。ALPN 为 `anysend/p2p/1`，连接超时 8 秒、单次 IO 超时 12 秒，单条信封上限 2 MB；P2P 只承载已 E2EE 的文本信封，文件仍走 Hub blob；本机缺少 `anysend_iroh` 动态库时自动退化为 Hub 转发。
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
   - 服务端 `anysend-hub` 在产生离线消息、离线文件或 Webhook 时，向 `ntfy` 内网地址 `http://anysend-ntfy:80/{user.ntfy_topic}`（`NTFY_INTERNAL_URL`，走 `1panel-network` 容器名）POST 通知（携带鉴权 Token）。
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
- 管理员在管理后台（`/admin`，会话登录）或 `POST /api/v1/admin/webhooks` 创建 Webhook，绑定投递目标：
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
| `.github/workflows/ci.yml` | push 到 `main`/`master`、PR | ① `server/`：Rust `cargo check`；② `client/`：Flutter `pub get` + `analyze` + `test` |
| `.github/workflows/build-hub-docker.yml` | `server/**` 或本工作流变更、tag `v*`、手动 | 多架构（`linux/amd64` + `linux/arm64`）构建并推送 `ghcr.io/<owner>/anysend-hub`（`latest` / `sha-*` / semver） |
| `.github/workflows/build-client-android.yml` | tag `v*` 或手动 | 编译 `app-release.apk` 上传 Artifact / 挂到 GitHub Release |
| `.github/workflows/build-client-windows.yml` | tag `v*` 或手动 | 编译 Windows Release 并打包 `.zip` 上传 Artifact / 挂到 GitHub Release |

> **CI 依赖说明**：`client/` 的 `window_manager`、`tray_manager` 依赖 `nativeapi` → `cnativeapi`（带原生构建钩子）。在 ubuntu runner 上跑 `flutter test` 会编译该原生库，需要 GTK3 / X11 / Xi 的开发包；因此 `ci.yml` 的客户端任务先安装 `libgtk-3-dev libx11-dev libxi-dev pkg-config` 再执行 analyze / test。`rust_core/` 目前不参与 CI（无对应任务），需要本地 `cargo build --release` 验证。

---

## 8. 部署配置约定（Docker Compose）

`deploy/docker-compose.yml` 默认是 **IP 直连验证版**（跳过域名与反代），先把链路跑通，再切域名 + OpenResty（`docs/DEPLOY.md` 第四节）。两种形态下容器内监听端口、环境变量、网络保持一致，只换对外入口。

### 8.1 服务、端口与地址

| 服务 | 容器名 | 容器内监听 | 宿主机映射（验证版） | 对外地址 | 关键配置 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| Hub | `anysend-hub` | `8080`（`BIND_ADDR=0.0.0.0:8080`） | `18080:8080` | `http://149.118.43.128:18080` | `PUBLIC_URL`、`RELAY_URL`、`NTFY_PUBLIC_URL`、`NTFY_INTERNAL_URL` 等（见 8.4） |
| iroh-relay | `anysend-iroh-relay` | `3340/tcp`（`http_bind_addr`） | `3340:3340`、`3478:3478/udp` | `http://149.118.43.128:3340` | `deploy/iroh-relay/config.toml` |
| ntfy | `anysend-ntfy` | `80`（`NTFY_LISTEN_HTTP=:80`） | `8081:80` | `http://149.118.43.128:8081` | `NTFY_*` 环境变量 |

- **宿主机 8080 让给 1Panel 已有服务**，Hub 改映射到 `18080`；容器内 Hub 仍监听 `8080`，所以 `deploy/openresty/hub.conf.example` 里写的仍是 `anysend-hub:8080`。
- 三个服务都加入已存在的外部网络 `1panel-network`（`external: true`），不新建网络；后续切域名时 OpenResty 直接用容器名反代。
- 验证阶段 `PUBLIC_URL` / `RELAY_URL` / `NTFY_PUBLIC_URL` 在 compose 里固定写公网 IP，避免被 `.env` 里旧的 `https://*.example.com` 覆盖。

### 8.2 iroh-relay：配置必须以「文件」形式出现在容器里

- iroh-relay 只认 `--config-path <文件>`，配置是 **TOML**。镜像 ENTRYPOINT 已是 `/iroh-relay`，compose 的 `command: ["--config-path", "/config/config.toml"]` 只传参数。
- **挂载目录，不挂单文件**：`./iroh-relay:/config:ro`（`deploy/iroh-relay/config.toml` 就在这个目录里）。若写成单文件挂载，宿主机文件不存在时 Docker 会把挂载点建成**目录**，iroh-relay 随即报 `Error: config-path must be a file` 并无限重启——这是此前容器重启的根因。
- `http_bind_addr = "0.0.0.0:3340"` 必须是 `0.0.0.0`（写 `127.0.0.1` 容器外访问不到）；不加 `[tls]` 段（HTTPS 留给 OpenResty）；`[access] shared_token` 与客户端填的中继 Token 保持一致。

### 8.3 ntfy：只用 `NTFY_*` 环境变量，不挂配置文件

- `binwiederhier/ntfy` 镜像默认从 `/etc/ntfy/server.yml` 读配置。仓库里的 `deploy/ntfy/server.yml` **不再挂载**，仅作字段对照参考；compose 用 `command: ["serve"]` + 环境变量（`NTFY_BASE_URL`、`NTFY_LISTEN_HTTP`、`NTFY_BEHIND_PROXY`、`NTFY_CACHE_FILE`、`NTFY_CACHE_DURATION`、`NTFY_ATTACHMENT_CACHE_DIR`、`NTFY_AUTH_FILE`、`NTFY_AUTH_DEFAULT_ACCESS`、`NTFY_ENABLE_LOGIN`、`NTFY_WEB_ROOT`）完成配置，不依赖任何宿主机配置文件。
- `Error: config-path must be a file` 出自 iroh-relay，ntfy 本身不报这句；旧编排把配置文件挂载/参数搞混后才出现两个容器同时重启。
- 需要落盘的状态只在数据目录：`./data/ntfy/cache:/var/cache/ntfy`（缓存库与 `auth.db` 都在里面）。
- 验证阶段 `NTFY_AUTH_DEFAULT_ACCESS=read-write`，Hub 不配 Token 也能推送；**跑通后改回 `deny-all` 并配置 `NTFY_TOKEN`**，再重建容器（见 8.4）。

### 8.4 Hub 环境变量、注册与重建

- 环境变量名以 `server/src/config.rs` 为准：`BIND_ADDR`、`DATA_DIR`、`ADMIN_TOKEN`、`PUBLIC_URL`、`RELAY_URL`、`NTFY_ENABLED`、`NTFY_INTERNAL_URL`、`NTFY_PUBLIC_URL`、`NTFY_TOKEN`、`MAX_BLOB_SIZE_MB`、`MAX_TOTAL_BLOBS_GB`、`EXPIRE_DAYS`。v2 已移除 `ADMIN_USERNAME` / `ADMIN_DISPLAY_NAME`（管理员身份只由 `ADMIN_TOKEN` 决定）。
- compose 里的 `${ANYSEND_*}` 只是从 `.env` 取值再注入：`.env` 写 `ANYSEND_ADMIN_TOKEN=...` 才覆盖 `ADMIN_TOKEN`；默认值 `change-me-admin-token-please-use-random` 仅供首次试用，**正式使用前必须改掉**。`.env` 里旧的 `HUB_PUBLIC_URL` / `RELAY_PUBLIC_URL` / `NTFY_PUBLIC_URL` 目前不被 compose 引用。
- 环境变量只在创建容器时注入；改 `.env` 或 compose 之后必须 `docker compose up -d --force-recreate`（`restart` 不会重新读取）。
- **空库首次启动不再自动创建管理员或初始邀请码**。首次使用流程：用 `ADMIN_TOKEN` 登录 `/admin`（换 24 小时会话 Cookie）→ 需要新人注册时在「配置」打开「允许注册」→ 在「邀请码」签发邀请码。数据在 `./data/hub:/data`（`anysend.db` 与离线文件）。
- **注册只认邀请码表中的码**（且受「允许注册」开关约束）；在注册页填 `ADMIN_TOKEN` 会直接返回「邀请码无效」。
- **旧库整库重建**：启动时检测到 v1 旧 schema（`users` 含 `display_name` 列）会把所有表 DROP 后按 v2 结构重建（`user_version = 2`），**不做数据迁移**；从 v1 升级前务必备份 `data/hub/anysend.db`。

### 8.5 健康检查与 502 的由来

- Hub 是纯 API 服务，**根路径 `/` 没有页面**（404 属正常），健康检查看 `GET /health` → `{"status":"ok","service":"anysend-hub"}`；`GET /api/v1/info` 可核对 `public_url`、`relay_url`、`ntfy_enabled`、`ntfy_public_url` 等实际生效值。
- 之前访问 `http://149.118.43.128:8080` 返回 **502 Bad Gateway** 的原因：Hub 当时没有把端口发布到宿主机，宿主机 8080 上应答的是配域名时留下的 1Panel OpenResty 站点，它的上游指向不可达的地址，于是 OpenResty 回 502。验证版不再经 OpenResty，由 Hub 直接在宿主机 `18080` 对外提供；切回域名时再按 `deploy/openresty/*.conf.example` 反代到 `anysend-hub:8080` / `anysend-iroh-relay:3340` / `anysend-ntfy:80`（三者都在 `1panel-network` 内）。

---

## 9. 演进路线

- **MVP（已完成）**：
  - `anysend-hub` 完整 Rust 服务（邀请码、多设备目录、WebSocket、加密离线信箱、离线文件分块上传/下载/引用计数/过期清理、Webhook、自建 `ntfy` 对接）。
  - `deploy/` 完整 `1panel-network` Docker Compose、`iroh-relay`、`ntfy` 与 OpenResty 反代模板。
  - `client/` Flutter 单套代码（Android + Windows）：局域网 UDP 发现 + HTTP 直传、Hub 在线转发、X25519 + XChaCha20-Poly1305 离线信封加密、离线文件上传下载、Webhook/ntfy 设置。
  - `.github/workflows/` 四条完整自动化流水线。
- **Phase 2（已完成，2026-12-27）**：
  - **P2P / iroh 传输**：新增 `rust_core/`（crate `anysend_iroh`，`cdylib` + `staticlib`），以 C ABI（`anysend_iroh_start` / `send` / `endpoint_id` / `stop`，事件回调 kind 1 就绪、2 收到信封、3 发送结果）暴露给客户端，`client/lib/services/p2p_service.dart` 用 `dart:ffi` 加载；未采用 `flutter_rust_bridge` 与 `iroh-blobs`。当前锁定 `iroh 0.35`，**尚未在 AMMON-PC 上编译验证**（本机无 Rust 工具链），首次 `cargo build --release` 需按 `rust_core/README.md` 的「可能需要调整的符号」清单核对 API。客户端经 `PUT /api/v1/me/endpoint` 上报 `iroh_endpoint_id`，服务端由 `/api/v1/directory` 下发；发送时先试 LAN，再试 P2P（超时即放弃并回退），最后走 Hub 在线转发 / 离线信箱；文件仍走 Hub blob。
  - **群管理**：服务端新增 `PATCH/DELETE /api/v1/groups/{group_id}`、`POST/DELETE /api/v1/groups/{group_id}/members/{user_id}`、`POST /api/v1/groups/{group_id}/leave`（仅群主 `created_by` 可改名、增删成员、解散，群主不能退群）；客户端新增建群、改名、成员增删、退出与解散。
  - **系统集成**：Windows 托盘常驻（最小化到托盘、托盘右键菜单、关闭到托盘）、原生 Toast 通知、开机自启（写当前用户 `HKCU\Software\Microsoft\Windows\CurrentVersion\Run` 的 `Anysend` 项，值为 `"<exe 路径>" --silent`：开机登录后静默进托盘、不弹主窗口，托盘菜单「显示主窗口」随时唤出；关闭开关或卸载安装版都会删除该启动项）；Android 前台保活服务（`flutter_foreground_task`，类型 `remoteMessaging`）、本地通知（`flutter_local_notifications`，含通知权限）、分享菜单接收（`ACTION_SEND` / `ACTION_SEND_MULTIPLE`，`*/*`，文本与文件）。`android/app/build.gradle.kts` 开启 core library desugaring 与 multidex。
  - **体验增强**：消息搜索、图片/视频缩略图（`fc_native_video_thumbnail`）、系统打开附件（`open_filex`）、桌面端拖拽发送（`desktop_drop`）。
- **v2 改造（已完成，2026-12-28）**：
  - **账号体系重做**：全新 schema（`users` / `devices` / `invite_codes` / `binding_tokens` 等，`user_version=2`，旧库整库重建）；注册只认数据库邀请码（`/register` 页 + `POST /api/v1/web/register`），默认关闭注册，`ADMIN_TOKEN` 注册后门彻底删除。
  - **绑定 Token**：HS256 JWT（payload 内嵌服务地址），24 小时有效、一次性；绑定成功后挂到设备名下，同 Token 重登恢复原 `device_id`；`/user` 设备列表支持「复制 Token」，解绑即失效。
  - **会话认证**：管理页与用户页改为自签 JWT 会话（HttpOnly Cookie，24h），管理 API 不再接受 Bearer `ADMIN_TOKEN`。签名密钥隔离：管理会话由 `ADMIN_TOKEN` 派生（轮换即失效管理会话）；用户会话与设备绑定 Token 用库内持久化的独立 `session_secret`，与 `ADMIN_TOKEN` 完全解耦（v1.1.8 起）。
  - **Webhook 管理收归管理后台**：创建/列出/删除移到 `/api/v1/admin/webhooks`（会话鉴权），客户端删除 Webhook 注册入口，投递接口不变。
  - 详细逐条改动见文末「更新记录（v2 改造）」。
---

## 10. 管理后台（`/admin`）

Hub 内置单页管理后台，浏览器访问 `http://<hub>/admin`（或反代后的 `https://hub.example.com/admin`）。v2 起使用**会话登录**：未登录访问 `/admin` 会重定向到 `/admin/login`，在那里输入 `ADMIN_TOKEN`（`POST /admin/login`，值只在这一次比对），服务端签发 HttpOnly 会话 Cookie（HS256 JWT，签名密钥由 `ADMIN_TOKEN` 派生，轮换 `ADMIN_TOKEN` 即失效全部管理会话，24 小时有效，不落库）；之后管理页与全部管理 API 只认会话 Cookie，**不再接受 Bearer ADMIN_TOKEN**；登录比对为常量时间且带限速（15 分钟 10 次）。登出用 `POST /admin/logout` 清除 Cookie。**用户页会话与设备绑定 Token 的签名密钥是独立的 `session_secret`**（首次启动随机生成、持久化在库内 settings 表），轮换 `ADMIN_TOKEN` 不影响用户会话、设备绑定与消息投递。

### 10.1 管理 API 一览（全部需要管理员会话 Cookie）

| 方法 | 路径 | 说明 |
| --- | --- | --- |
| GET | `/admin` | 管理页面（内嵌单页 HTML，无外部依赖；未登录重定向 `/admin/login`） |
| GET/POST | `/admin/login`、`POST /admin/logout` | 会话登录（唯一使用 `ADMIN_TOKEN` 的地方）/ 登出 |
| GET | `/api/v1/admin/stats` | 用户/设备/群组/离线消息/文件数与磁盘占用/邀请码/Webhook 统计 |
| DELETE | `/api/v1/admin/users/{user_id}` | 删除用户（级联删除其设备、离线消息与文件） |
| DELETE/PATCH | `/api/v1/admin/devices/{device_id}` | 删除设备（连带其离线消息与文件）；禁用/启用设备（body: `{"disabled": true}`，禁用后该设备所有 API 与 WebSocket 均返回 401） |
| GET | `/api/v1/admin/messages` | 离线消息列表，可按 `device_id` / `user_id` 过滤，`limit` 1~500 |
| POST | `/api/v1/admin/messages/delete` | 删除历史消息（body 携带过滤条件，不带则清空全部） |
| GET/POST | `/api/v1/admin/invites` | 邀请码列表 / 新建邀请码 |
| DELETE | `/api/v1/admin/invites/{code}` | 删除邀请码 |
| GET/PUT | `/api/v1/admin/settings` | 运行时配置：`allow_registration`（是否允许新用户注册，**默认关闭**）、`retention_days`（历史消息留存天数） |
| POST/GET | `/api/v1/admin/webhooks` | 创建 / 列出 Webhook |
| DELETE | `/api/v1/admin/webhooks/{webhook_id}` | 删除 Webhook |

### 10.2 实现要点

- v2 schema（`user_version=2`）一次性建齐所有表；启动检测到 v1 旧库则**整库重建**，不再做逐列幂等迁移。
- 管理员身份只由 `ADMIN_TOKEN` 决定（登录换会话），没有 `role` 字段；用户页（`/user`）会话与管理页会话相互独立（不同签名用途）。
- 配置存储在 SQLite 的 `settings(key, value)` 表；`retention_days` 优先于环境变量 `EXPIRE_DAYS`，影响 `send_message` 的离线消息过期时间（后台清理循环随之生效）。
- `devices` 表带 `disabled` 列（默认 0）；设备鉴权 SQL 统一加 `AND d.disabled = 0`，禁用即全局失效。
- 关闭 `allow_registration` 只阻止「创建新用户」（且默认关闭）；已有用户添加新设备不受影响。
- 删除用户/设备会同时清理对应的 `offline_blobs` 磁盘文件。

---

## 11. 更新记录（v2 改造）

本轮改造把「邀请码/ADMIN_TOKEN 直接注册 + 一次性绑定」的 v1 账号体系重做为「邀请码注册 + 可恢复的绑定 Token + 会话认证」。逐条记录如下：

| Commit | 改动 | 说明 |
| --- | --- | --- |
| `5be8585` | 服务端 v2 主体 | 全新 schema：`users` / `devices` / `invite_codes` / `binding_tokens` / `groups` / `group_members` / `offline_messages` / `offline_blobs` / `blob_acks` / `webhooks` / `settings`（`user_version=2`），检测到 v1 旧库（`users` 含 `display_name`）**整库重建**，无迁移脚本；管理页与用户页改为自签 JWT 会话（`ADMIN_TOKEN` 只换管理页会话，管理 API 不再收 Bearer）；注册后门删除，注册只认数据库邀请码且默认关闭；新增注册页 `/register`、个人中心 `/user` 与绑定 API；Webhook 管理移到 `/api/v1/admin/webhooks`。 |
| `7c6b9b9` | 绑定 Token JWT 化 + 客户端改造 | 修首轮 5 个编译错误；绑定 Token 改为内嵌服务地址的 HS256 JWT（`server` / `user_id` / `device_name` / `jti` / `exp`），客户端粘贴后自行解析服务地址；客户端四文件改造：设置页只剩「绑定 Token」输入框，删除邀请码 / `ADMIN_TOKEN` / Webhook 注册入口。 |
| `5ec1e5c` | compose 清理 | 移除废弃的 `ADMIN_USERNAME` / `ADMIN_DISPLAY_NAME` 环境变量。 |
| `7cc97c4` | 管理设置接口 | 修管理设置接口的并发问题。 |
| `5924bb4` | 绑定 Token 持久化 | 绑定成功后 Token 挂到设备名下（`devices.binding_token`）；同 Token 重登恢复原 `device_id`，消息连续；`/user` 每台设备支持「复制 Token」；解绑设备即失效。 |
| `eb82185` | SQL 修复 | 修 `bind_device` 缺少 `binding_token` 参数的问题（CI 覆盖不到的 SQL 层）。 |
| `73e08ae` | SQL 修复 | 修 `users` 建表缺少 `ntfy_topic` 列的问题（CI 覆盖不到的 SQL 层）。 |

**部署与验证（2026-12-28）**：服务端 CI（check + clippy + test）与 Docker 多架构镜像全绿；VPS 已清库重建重新部署，22 项验证全部 PASS（管理页登录拦截、邀请码一次性、`ADMIN_TOKEN` 不能注册、改用户名/密码立即生效、同 Token 重绑恢复原设备、解绑后 Token 立即失效等）。

### 客户端 UI 修订（2026-12-29，v1.1.3+14）

最终状态（Android / Windows 共用同一份 `chat_screen.dart`，双端表现一致）：

- **消息左右分流**：`isMine=true` 的消息整行（气泡 + 送达状态 + 头像）靠右、头像贴最右；`isMine=false` 靠左、头像贴最左。关键实现是消息行 `Row.mainAxisAlignment` 按 `mine` 取 `end` / `start`（此前只设了内层 Column 的 `crossAxisAlignment`，Row 默认 `start` 会让整组贴左）。
- **链接取色**：链接颜色由气泡底色亮度决定：深底用浅青 `#AEE1FF`、浅底用深蓝 `#1D5BD0`，带下划线并加粗一档；不再固定 `#2563EB`（压在主题色深蓝气泡上几乎不可辨）。
- **气泡底色**：自己=主题主色深底；对方=浅色模式纯白 + 0.6px 细描边（暗色模式用 `surfaceContainerHighest` + 描边），与页面浅灰背景拉开对比。
- **传输路径提示移除**：气泡下方不再显示「在线直转 / 局域网 / P2P」角标，只保留必要送达状态（发送中… / 已送达 / 已暂存离线 / 发送失败）；传输方式改为长按气泡在「消息详情」中查看。

### 同账号设备名显示（2026-12-29，v1.1.4+15）

最终状态（Hub 与 Android / Windows 共用一套语义，双端表现一致）：

- **负载字段**：`EnvelopePayload.from_device_name`。走 Hub 的消息由服务端在 `send_message` 里用设备 Token 反查出的 `devices.device_name` 填入（客户端伪造不了），随 WebSocket 实时推送与离线信箱一并下发；局域网直连与 iroh P2P 由发送端在信封 JSON 的 `from_device_name`、文件流的 `x-anysend-from-device-name` 头里自带。Webhook 投递填 Webhook 名称（`from_user_id = "webhook"`，不触发设备标注）。
- **界面显示**：收到的消息若 `from_user_id` 与自己相同（同账号其它设备发来），气泡顶部灰色小字显示「用户名 · 设备名」；跨用户消息维持原样只显示用户名；自己发出的一侧不标注设备名。长按气泡的「消息详情」新增「发送设备」行。
- **取值口径**：显示的是发送时刻入库的设备名（改名不回溯历史消息）；补列之前的历史消息该字段为空串，客户端按 `from_device_id` 从目录缓存/本机会话反查（`deviceNameFor`），查不到就退回只显示用户名，不会出现空标签。
- **数据库**：`offline_messages` 通过 `ALTER TABLE ... ADD COLUMN from_device_name TEXT NOT NULL DEFAULT ''` 幂等补列（新增 `has_column()` 助手）。**无需清库**，现有用户、设备绑定、群组、Webhook、头像数据全部保留。
- **删除清理**：删除设备（用户在 `/user` 解绑、管理后台删设备）会一并清掉该设备的收件离线消息；删除用户（单个或批量）再额外清掉该用户的个人 Webhook。设备表、绑定 Token 表、群成员表、`blob_acks` 已有 `ON DELETE CASCADE`，无需手写。管理/解绑接口响应新增 `purged_messages` 字段。

### 头像冷启动跳变修复（2026-12-29，v1.1.4+15）

最终状态（Android / Windows 共用同一份 `user_avatar.dart`，双端一致）：

- **首帧即正确**：冷启动在 loading 阶段完成头像预热（本地持久缓存 → 内存 + 预解码进 `ImageCache`），不再出现先显示默认生成图、过一下才切自定义图的跳变。
- **自己的头像不再等网络**：本地目录缓存里已带 `avatar_version`，启动时立即 `_syncSelfAvatar()`，`/settings` 与自己的消息气泡首帧就用正确的版本号。
- **真未缓存才淡入**：只有本地从未缓存过该版本头像时才走网络，且用 180ms 淡入而非硬切；在途期间显示淡色占位圆，不画默认字母图。
- **上传即时生效**：上传成功后直接把已有字节 `AvatarCache.prime()` 进缓存，无需再拉一次服务器。
- **无需重绑、不涉及服务端与数据库**：纯客户端渲染时序修复，Hub 接口与数据不变。

### 更新过程（v1.1.4+15）

| 文件 | 改动 |
| --- | --- |
| `server/src/models.rs` | `EnvelopePayload` 新增 `from_device_name`（`#[serde(default)]`） |
| `server/src/db.rs` | 建表补列 + `has_column()` 幂等迁移；`store_offline_message` 列与占位符 15→16、`fetch_pending_messages` 选取列与行映射索引同步 |
| `server/src/main.rs` | `send_message` 用发送设备的 `device_name` 填充 `from_device_name` |
| `server/src/webhook.rs` | Webhook 信封 `from_device_name` 填 Webhook 名称 |
| `server/src/db.rs`（清理） | 新增 `purge_device_offline_messages()` / `purge_user_webhooks()` |
| `server/src/admin.rs` | 删用户、批量删用户、删设备时调用上述清理，响应补 `purged_messages` |
| `server/src/web.rs` | `/user` 解绑设备时同步清离线消息 |
| `client/lib/models/app_models.dart` | `ChatMessage.fromDeviceName` 字段与 `toJson` / `fromJson` / `copyWith` |
| `client/lib/services/anysend_controller.dart` | 出网信封与局域网文件头带上设备名；入站解析该字段；新增 `deviceNameFor()` 反查 |
| `client/lib/screens/chat_screen.dart` | 同账号来消息顶部显示设备名；「消息详情」新增「发送设备」 |
| `client/lib/version.dart` / `client/pubspec.yaml` | 版本同步 1.1.4+15 |
| `client/lib/widgets/user_avatar.dart` | 新增 `AvatarCache.warmUp()` / `prime()` / `_primeDecode()`；`UserAvatar` 增加在途占位、`AnimatedSwitcher` 淡入、换人清空 |
| `client/lib/services/anysend_controller.dart` | `init()` 里读缓存目录后补 `_syncSelfAvatar()` 并 `await _warmAvatars()`；新增 `_warmAvatars()`；`uploadAvatar()` 种入本地字节 |
| `docs/DESIGN.md` | 新增 §3.2 头像体系；更新记录补充设备名显示与头像跳变修复 |

### 会话列表回归修复与开机静默自启（2026-12-29，v1.1.6+17）

**现象**：v1.1.5+16 首页「消息」区每条会话只剩一个头像，名称/摘要/时间/未读角标全部不可见，个人 Webhook 条目也随之消失。

**根因**：为做左滑操作，`_buildListPane` 里每条会话被包成 `ClipRect > Stack`，而 Stack 的前景与动作区**都是** `Positioned.fill`。Flutter 的 `RenderStack` 在所有子节点都定位时会取 `constraints.biggest` 作为自身尺寸；`ListView` 给行的交叉轴高度约束是无界的，于是行高塌陷为 0，只有靠 `IntrinsicHeight` 撑出的头像残影可见。1.1.5 把 Webhook 收件箱并入会话列表，因此一并隐身（服务端与数据都没动）。

**修复**：

| 文件 | 改动 |
| --- | --- |
| `client/lib/widgets/swipe_actions_row.dart` | 新增公开 `SwipeActionsRow`：前景为非定位子节点（`width: double.infinity`），动作区仍 `Positioned.fill` 靠右对齐，Stack 尺寸由前景决定，无限高约束下也能正确测量 |
| `client/lib/screens/home_screen.dart` | 删除私有 `_SwipeActionsRow*`（仅 `home_screen.dart` 使用，无外部引用），改用公共组件 |
| `client/test/swipe_actions_row_test.dart` | 新增两例：`BoxConstraints(maxHeight: double.infinity)` 下行高有限；拖拽后前景左移 68px 露出删除键 |
| `client/lib/screens/settings_screen.dart` | Webhook 卡片每行加「发送测试通知」按钮，并补空态指引 |
| `client/lib/services/api_service.dart` | 新增 `invokeWebhook()`：直接 POST 接收地址（`Authorization: Bearer <secret>`），返回 HTTP 状态码 |
| `client/lib/services/anysend_controller.dart` | 新增 `testWebhook()`：状态码转中文失败原因，成功即 `syncPendingMessages()` + `refreshWebhooks()` |

**Windows 开机静默启动**：分三层落地，任一层单独生效都不会漏。

| 层 | 位置 | 作用 |
| --- | --- | --- |
| 启动参数 | `platform_shell_service.dart` 的 `PlatformShellService.argSilent`（`--silent`），`setAutoStartEnabled()` 写 Run 值，`_upgradeAutoStartValue()` 给 1.1.5 及更早的无参 Run 项补参数 | 自启项指向当前 exe 并带静默标记 |
| 原生窗口 | `client/windows/runner/{main.cpp,flutter_window.h,flutter_window.cpp}`：解析 `--silent` 后以 `start_hidden=true` 构造窗口，`OnCreate` 的首帧回调跳过 `Show()` | 窗口从头到尾没显示过，不会闪一下 |
| Dart 侧 | `main.dart` 置 `PlatformShellService.startSilent`；`_initWindows()` 先建托盘与通知、再做窗口握手（`ensureInitialized` 后 `hide()` 兜一层），静默时跳过更新弹窗 | 托盘优先就绪；若托盘初始化失败则回退显示窗口，避免「找不到入口」；窗口被隐藏期间收到文件时 `showMainWindow()` 自动唤出 |
| 卸载清理 | `installer/windows/anysend.iss` 的 `[Registry]`（`ValueType: none` + `uninsdeletevalue`） | 不创建键、卸载时删除 `Anysend` 启动项 |

**未做**：Android 开机自启。需要 `RECEIVE_BOOT_COMPLETED` 权限与前台服务（`flutter_foreground_task`）联动，Android 14+ 对后台启动前台服务有类型与时机限制，且无法在不重新签包实测的前提下保证「开机静默保活而不弹界面」。本轮只做 Windows，Android 端继续用「后台保活（前台服务）」开关。


### 解绑即下线、缩略图、直连广播等 8 项修复（2026-12-29，v1.1.7+18）

阿蒙实测 1.1.6 后反馈 6 项 + 追加 2 项，同批修复：

**1. 解绑/删除/禁用设备后立刻踢下线并清历史**：此前仅删库，WS 连接与本地消息库还在。
- 服务端：`admin.rs` 的删除设备、禁用/启用设备、批量操作（删除/重置密码）在库操作后统一「踢下线」；`web.rs` 的 `/user` 解绑接口同样处理。踢下线 = 先清该设备离线队列，再经 WS 推 `device_revoked` 事件并断开连接（`PresenceHub` 新增 `drop_connection()`）。`std::sync::Mutex` 的 guard 不能跨 await，实现为收集待踢列表、`drop(conn)` 后再逐台异步踢。
- 客户端：收到 `device_revoked` 或 API 返回 401 即 `forcedLogout()`：清空会话、本地消息（`storage.clearMessages()`）、预览/缩略图缓存，回到绑定 Token 页并弹原因提示（设备被解绑/Token 失效）。重新绑定生成新 `device_id`，按新设备处理，收不到旧消息。

**2. Windows 会话行动作不再常驻**：左滑动作按钮改为仅左滑时出现；桌面端禁用左滑（`SwipeActionsRow.enabled=false`），改用右键（`onSecondaryTapUp`，等同长按菜单），不再遮挡内容。

**3. Windows 右键发送报错**：待实机日志定位（本轮先保证菜单与 IPC 路径在 1.1.7 中可诊断）。

**4. 网页 `/user` 刷新闪登录页 + 改密后旧会话失效**：页面初始渲染改为「检查登录中…」占位卡，`/auth/me` 校验通过才进主界面，失败才显示登录表单。密码体系增加 `users.pw_version`：`change_password`、管理端 `reset_password` 时 `+1`，网页会话 JWT 携带该版本号、`require_user_session` 每次比对 DB，不一致即 401，改密/重置后所有网页会话立刻失效。

**5. 手机锁屏保活**：通知 channel 提升为 `Importance.high + Priority.high + NotificationVisibility.public`；新增 `REQUEST_IGNORE_BATTERY_OPTIMIZATIONS` 权限与「锁屏保持提醒（电池优化白名单）」设置项（`MainActivity` 新增 `isIgnoringBatteryOptimizations` / `requestIgnoreBatteryOptimizations` MethodChannel 方法，弹系统授权框）。国产 ROM 仍可能需手动开自启动，设置页有提示。

**6. 点通知进对应会话**：`AndroidNotificationDetails` 增加可选 `payload: conversationId`；初始化传 `onDidReceiveNotificationResponse` 回调，并读取 `getNotificationAppLaunchDetails()` 处理冷启。回调经 `AnysendController.onOpenConversationById` 路由到 HomeScreen 打开会话。

**7. 局域网直连发现修复（VPN 场景）**：`LanService._sendBeacon` 原来只发受限广播 `255.255.255.255`，开着 VPN 时该包通常从默认路由（VPN 隧道）出去，局域网收不到。现改为遍历 `NetworkInterface.list()` 所有 IPv4 网卡，对系统算好的每个子网定向广播地址（`InterfaceAddress.broadcast`）各发一份（并保留受限广播兜底）。Windows 防火墙：per-user 安装器无权预写防火墙规则，改为应用内按钮提权 `netsh advfirewall` 放行（规则名 `AnysendLAN`，一次 UAC 永久生效），设置页显示防火墙状态。设置页新增「局域网直连」状态行（直连中显示设备名与 IP，未发现则提示走服务器中转）。

**8. 安卓图片缩略图**：发送端对图片消息本地生成长边 320px 缩略图（`ImageDescriptor` 解码尺寸后按比例缩放为 PNG），与原图用同一文件密钥单独加密上传（`FileOffer` 新增 `thumb_blob_id` 字段，加密自带随机 nonce）；接收端会话列表先用 `ensureThumbnail()` 拉取解密缩略图秒显，点开大图才经 `ensureCachedMedia()` 下载解密原图（全屏查看器先显示缩略图、原图就绪后热替换）。缩略图按 blobId 磁盘缓存于临时目录 `anysend_thumbs/`，加载 Future 按消息 id 记忆化避免重复请求。

**其它**：退出登录（logout）现在同时清空本地消息与 `_msgIds`/预览缓存；`dart format` 全量通过。

### P0 安全修复并入 1.1.7（2026-12-29，同批）

按《安全与体验审查报告》4 项 P0 收口（K1/K6 已在 8 项批次内，此处补齐 A1/A2 与 Windows 半边），其中 A1 按阿蒙的要求调整：

**A1 管理页重置密码不再硬编码 123456**：改为随机 12 位十六进制临时密码（两枚 UUIDv4 拼接截取，熵 48bit，仅作为用户下次登录的一次性口令）。哈希入库（`hash_password`）；明文暂存 `users.temp_password`（新列，v4.3 补列 / 全新库直接建表）。按阿蒙确认的妥协方案：**用户重新改密之前，管理页可以查看并复制该临时明文**——用户列表对存在临时密码的用户显示「临时密码」按钮（`GET /api/v1/admin/users/{id}/temp-password`，需管理会话，查看/复制动作记日志、明文不入日志），批量/单个重置的响应也一次性返回 `temp_passwords` 供弹窗汇总展示。用户改密成功（`change_password`）即 `set_temp_password(None)` 清除明文，恢复只存哈希。日志只记动作不落明文。

**A2 网页模板存储型 XSS**：`esc()` 只转义 HTML 实体不含引号，而 `onclick="fn('${esc(device_name)}')"` 把用户可控的设备名/用户名内插进 JS 字符串，设备名含 `'` 或 `"` 即可在 admin/user 页注入执行。修复：admin.html 与 user.html 所有含用户可控数据的按钮统一改为 `data-*` 属性传参 + 文档级事件委托（`data-act` 分发），JS 字符串里不再出现任何内插的用户数据；新增 `escAttr()`（补转义 `"` 与 `'`）用于所有 data-* 属性值。管理页同时新增临时密码弹窗（`showDialog`）与批量重置结果汇总。

**K1 收尾：恢复绑定不再复用旧 device_id**：`bind_device` 的「绑定 Token 恢复」分支此前调 `restore_device()` 原地复活旧 `device_id`，新绑定会继承旧设备的离线消息。现改为：同一 Token 恢复时，删除旧设备记录并清空其离线队列，按原设备名**创建全新 `device_id`**（事务内完成，保证同名唯一），旧设备 WS 若仍在立即踢下线。`db::restore_device()` 已无调用方，删除。另修复迁移顺序隐患：全新库（先 DROP 后建）时 v4 补列 `ALTER TABLE users` 会在 users 表不存在时崩溃，现对 v4/v4.2/v4.3 补列统一加 `users` 表存在性守卫，`pw_version`/`temp_password` 同时写入 CREATE TABLE。

**K6 收尾：Windows Toast 点击路由**：`showIncomingNotification` 的 Windows 分支 `onClick` 此前仅移除通知自身；现闭包捕获 `conversationId`，点击后唤起主窗口（`showMainWindow()`）并经 `onNotificationTap` 路由到对应会话，与 Android payload 语义一致。

### P1 安全加固与托盘/重连/重发修复（2026-12-30，v1.1.8+19）

按《安全与体验审查报告》处理 6 项 P1 + Windows 托盘右键修复，直接结果如下：

- **A3 会话密钥解耦（本轮核心约束）**：此前 `user-session` 与 `binding` JWT 的签名密钥也由 `ADMIN_TOKEN` 派生，轮换 `ADMIN_TOKEN` 会把用户网页会话与设备绑定全部打散。现在 `admin-session` 仍由 `ADMIN_TOKEN` 派生（轮换即失效管理会话，符合预期）；`user-session` 与 `binding` 改用首次启动随机生成、持久化在库内 settings 表的独立 `session_secret`。设备 API 鉴权本就走库内 `token_hash`，与 `ADMIN_TOKEN` 无关。`AppConfig` 手动实现 `Debug`，`admin_token` / `session_secret` 不进日志。
- **A4 登录/注册限速 + 常量时间比较**：新增内存令牌桶 `server/src/ratelimit.rs`（无新配置变量，重启清零）：登录同账号 8 次/60s、注册全局 30 次/60min、管理登录 10 次/15min，超限 429；`ADMIN_TOKEN` 与 Webhook Bearer secret 的字符串比较改为常量时间（定长摘要异或）。
- **A5 密码哈希升级 Argon2id**：`hash_password` 改 Argon2id（PHC 自描述格式）；旧 `salt$sha256` 格式仅保留校验兼容，新密码全部 Argon2id。
- **B1 投递伪造防护**：`send_message` 校验 `sender_pubkey` 与发送设备注册公钥一致、`to_device_id` 必须归属 `to_user_id`，不一致分别 403 / 404。
- **B4 Webhook secret 掩码**：webhook 列表不再返回完整 secret（只显示前 4 后 4），完整值仅在创建响应一次性返回。
- **R1 重连退避**：WS 断线重连从固定 4s 改为指数退避 + ±20% 抖动（4s→8→16→…封顶 30s），收到服务端任何回包即重置计数。
- **R2 失败文本重发**：自己发的文本消息失败后状态行变红显示「发送失败，点按重发」，点按复用原 msgId 重新加密投递（投递流程抽为 `_startTextDelivery`，新消息与重发共用）；文件消息重发待 R4 流式化改造。
- **Windows 托盘右键菜单修复（本轮新增需求）**：tray_manager 0.8+ 只在 Linux 自动弹出右键菜单，Windows 必须显式 `popUpContextMenu()`——此前从未调用，右键永远没有菜单（「托盘找不到退出入口」的根因）。现右键弹出「打开主窗口 / 开机自启：已开启|已关闭 / 退出 Anysend」；自启项实时反映状态、点击即切换；「退出」走既有 `quitApp()`（停前台服务、断连、清托盘与通知后退出进程）。

### Windows 任务栏图标、安装时注册、托盘闪烁与图片保存（2026-12-30，v1.1.9+20）

Windows 实测反馈 4 项，最终行为如下：

- **任务栏图标**：runner 创建窗口后显式 `WM_SETICON`（ICON_BIG/ICON_SMALL，取 `IDI_APP_ICON`）。此前只依赖窗口类 `hIcon`，部分 Win11 版本下不生效，任务栏按钮无图标；显式设置后 hide/show、静默启动均保留。
- **防火墙与右键菜单改到安装时注册**（安装器 `installer/windows/anysend.iss`）：
  - 防火墙：安装完成段 `[Code] CurStepChanged(ssPostInstall)` 用 `ShellExec('runas', netsh advfirewall firewall add rule name="AnysendLAN" ...)` 弹一次 UAC（`[Run]` 段无 runas flag，必须走 Code）；`FirewallNeedsAdd` 查询已有同名规则时跳过（幂等）；静默升级（`WizardSilent`）直接跳过不弹窗——安装路径固定为 `{localappdata}\Programs\Anysend`，升级路径不变、规则持续有效；卸载时 `CurUninstallStepChanged` 用 runas `netsh delete rule` 清理（用户取消 UAC 不阻塞卸载）。
  - 右键菜单：`[Registry]` 写 HKCU `Software\Classes\*\shell\Anysend` 二级子菜单（发送给自己 / 发送给…，command 指向当前 exe），父键 `uninsdeletekey` 卸载整棵清理；同时写旧版单层 `command` 键的 deletekey 兜底。[Icons] 在 `{sendto}\Anysend\` 下创建「发送给自己 / 发送给…」快捷方式。覆盖安装/升级时每次重写，始终指向新版本 exe。
  - 应用内「防火墙放行」按钮保留为兜底并修复：改用 PowerShell `Start-Process netsh -ArgumentList @(...)` 直接提权，旧实现 `cmd /c` 单字符串引号被二次解析吃掉，导致 netsh 静默失败且 UAC 不弹。
- **托盘角标实时刷新与新消息闪烁**：`openConversation` 里角标同步从 `markRead` 之前移到之后（旧顺序导致读完未读数下降但角标永远不变）；收到新消息且窗口不在前台时，托盘图标红蓝角标交替闪烁约 2.5s 后恢复（`flashTrayIncoming`，420ms/次 × 6），角标同步或清零会打断闪烁并直接生效。
- **图片查看器保存入口**：图片平时只存应用私有预览缓存（`%TEMP%`/cache 下 `anysend_preview`，不写系统相册/下载目录，行为与 v1.1.7 一致）；全屏查看器新增长按（手机）、右键（桌面）与右上角保存按钮，三者都弹「保存到下载\Anysend（Windows）/ 保存到相册（Android）」确认框，确认后才写盘（Android 走 `Gal.putImage` 相册 Anysend 分组）。
