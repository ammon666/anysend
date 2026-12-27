# Anysend

面向小团队 / 家庭 / 个人多设备（**< 50 人**）的开源局域网极速互传与跨网加密聊天软件。

## 核心特性
- **局域网优先**：自动发现同局域网设备，消息与文件直接点对点高速传输（不经 VPS）。
- **单套客户端代码**：Flutter 维护 Android + Windows 客户端（后续可平滑接入 Rust `iroh 1.0` 核心）。
- **端到端加密离线消息与文件**：X25519 + HKDF-SHA256 + XChaCha20-Poly1305 信封加密，对方离线照样发，上线拉取并 ACK 后服务端自动清理。
- **中国大陆无 GMS 推送**：内置自建 `ntfy` 统一推送网关对接（兼容 UnifiedPush）。
- **Webhook 接收**：支持 Bearer Token / HMAC-SHA256 鉴权，将 NAS、监控、GitHub 通知直接推送给用户/群/全员并同步触发 `ntfy`。
- **1Panel 友好部署**：`docker-compose.yml` 直接复用外部网络 `1panel-network`。
- **GitHub 全自动编译**：内置 Android APK、Windows ZIP、服务端 Docker 镜像（GHCR）与 CI 工作流。

## 目录结构
- `docs/DESIGN.md`：完整架构设计文档
- `docs/DEPLOY.md`：1Panel + Docker Compose 详细部署教程
- `deploy/`：Docker Compose、`iroh-relay`、`ntfy`、OpenResty 反代配置模板
- `server/`：`anysend-hub`（Rust `axum 0.8` + SQLite + 离线文件存储 + Webhook + `ntfy`）
- `client/`：Flutter 单套代码客户端（Android + Windows）
- `.github/workflows/`：GitHub Actions 自动化编译与发布

## 快速文档入口
- 架构说明：[docs/DESIGN.md](docs/DESIGN.md)
- 部署教程：[docs/DEPLOY.md](docs/DEPLOY.md)
