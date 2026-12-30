# Anysend

> 面向小团队 / 家庭 / 个人多设备（**< 50 人**）的开源软件：类 LocalSend 的局域网极速互传 + 互联网跨网中转 + 端到端加密离线消息/文件 + 自建 ntfy 无 GMS 推送。Android / Windows 双端共用一套 Flutter 代码，服务端为 Rust（Axum + SQLite）单镜像。

**当前版本：`v1.1.9+20`**（客户端与服务端同仓库，发布走 GitHub Releases，客户端内置自动更新）。

## 文档导航

| 文档 | 内容 |
| :--- | :--- |
| [docs/DESIGN.md](docs/DESIGN.md) | 设计文档：架构、数据库 schema、API、E2EE 协议、更新记录 |
| [docs/DEPLOY.md](docs/DEPLOY.md) | 部署/运维文档：Docker Compose、域名接入、管理后台、发布流程、更新记录 |
| [rust_core/README.md](rust_core/README.md) | iroh P2P 核心（C ABI）符号契约与构建说明 |

## 总体架构

```text
用户设备（Android / Windows，Flutter）
 ├─ 同局域网：UDP 子网定向广播发现 + HTTP 直传（不经服务器）
 ├─ 跨网在线：WebSocket 连 Hub 实时投递（E2EE 信封）
 ├─ 跨网离线：Hub 离线信箱暂存（E2EE，服务端不可读）
 └─ P2P 通道：iroh 加密中继（relay 不落盘、不解密）

服务端三容器（Docker Compose，同网络内互通）
 ├─ anysend-hub   Rust Axum + SQLite：账号/设备/邀请码/绑定 Token、WS 信令、
 │                离线消息/文件、Blob 存储、Webhook 分发、ntfy 调用
 ├─ iroh-relay    n0computer/iroh-relay：P2P 加密中继与地址协助
 └─ ntfy          binwiederhier/ntfy：无 GMS 环境统一推送（兼容 UnifiedPush）

外部系统（可选）：Webhook 鉴权后接收消息副本
```

Hub 对外通过反向代理（HTTPS + WebSocket 升级）暴露，示例地址使用 `https://anysend-hub.example.com` / `https://anysend-ntfy.example.com`（部署时替换为自己的域名，compose 配置见 [docs/DEPLOY.md](docs/DEPLOY.md)）。

## 功能现状（v1.1.9+20）

### 账号与设备体系

- **注册只认数据库邀请码**：管理页签发（可设使用次数与有效期），网页 `/register` 填邀请码 + 用户名 + 密码注册，支持 `?code=` 链接自动填；注册开关默认关闭，邀请码与开关状态相互独立。
- **`ADMIN_TOKEN` 只用于管理页**：登录 `/admin` 与管理 API 鉴权，与注册/邀请码完全无关；轮换只失效管理会话，不影响用户会话与设备绑定。
- **绑定 Token 设备绑定**：网页 `/user` 登录后生成绑定 Token（签名 JWT，一次性、默认 24h、可作废），客户端粘贴 Token → 服务端核验后签发 `device_id` 并拉取配置；老客户端手填服务器地址/邀请码的注册入口已移除。
- **网页自助**：改用户名、改密码（改密/被重置后所有旧网页会话立刻失效）、查看/改名/解绑自己的设备。
- **解绑/删除/禁用设备立即踢下线**：清离线队列 + WS 推 `device_revoked` + 断连，客户端强制登出并清本地消息；重新绑定生成全新 `device_id`，不继承旧消息。

### 管理后台 `/admin`

- ADMIN_TOKEN 登录换 HttpOnly 会话 Cookie（HMAC JWT，24h），管理 API 未登录 401。
- 用户/设备树、删用户（级联设备）、删/禁用设备、删消息、邀请码生成/列出/作废、注册开关、统计。
- 批量操作与「重置密码」：随机 12 位临时密码，管理页可查看复制，用户改密后立即清除，明文不入日志。

### 传输与推送

- 同账号多设备、设备名标注、群聊/设备间互发；消息搜索、图片缩略图（发送端本地生成长边 320px、与原图同密钥单独加密，列表秒显）。
- 局域网直连：遍历所有 IPv4 网卡子网定向广播（VPN 场景可用），直连中显示对端设备名与 IP；iroh P2P 加密中继通道，失败自动回退 Hub。
- ntfy 无 GMS 推送 + Android 前台保活、锁屏电池优化白名单设置项；点通知直达对应会话（Android payload 路由 / Windows Toast 点击唤起）。
- Webhook 接入：Bearer Token / HMAC-SHA256 鉴权，可把 NAS、监控、GitHub 通知推给用户/群并同步触发 ntfy；secret 掩码展示，完整值仅创建时一次性返回。

### 客户端体验（Windows / Android）

- Windows 托盘常驻：右键菜单（打开主窗口 / 开机自启开关 / 退出）、未读角标实时刷新（已读后立即下降）、新消息托盘红蓝闪烁提示、任务栏图标（显式 `WM_SETICON`，部分 Win11 下不再丢失）。
- 安装即注册：安装器默认放行 Windows 防火墙（一次 UAC，幂等）与右键「发送到 Anysend」二级子菜单 + 「发送到」快捷方式；覆盖安装/升级始终指向新 exe，静默自动升级不弹 UAC，卸载全部清理。应用内按钮保留为兜底。
- 图片查看只存应用私有缓存（不进系统相册/下载目录）；全屏查看器长按（手机）/右键（桌面）/保存按钮，确认后写入「下载\Anysend」（Windows）或相册 Anysend 分组（Android）。
- WS 断线指数退避重连；失败文本消息点按重发；开机静默自启（登录后静默进托盘）。

### 安全基线

- 端到端加密：X25519 密钥协商 + HKDF-SHA256 派生 + XChaCha20-Poly1305 信封，服务端只存密文。
- 密码 Argon2id（旧 `salt$sha256` 仅保留校验兼容）；登录/注册/管理登录内存令牌桶限速，超限 429；敏感比较常量时间。
- 会话密钥隔离：管理会话由 `ADMIN_TOKEN` 派生；用户会话与绑定 Token 用库内持久化独立 `session_secret`，轮换 ADMIN_TOKEN 不影响绑定与投递（已实测）。
- 投递校验：`send_message` 校验发件人公钥与收件设备归属；网页模板无内插用户数据（XSS 加固）；设备名/用户名可控数据全部走事件委托传参。

## 快速开始

### 服务端

```bash
# 1. 准备 .env（至少含 ANYSEND_ADMIN_TOKEN），按 docs/DEPLOY.md 配置域名与反代
# 2. 拉起三容器
docker compose -f deploy/docker-compose.yml up -d
# 3. 健康检查（示例域名替换为你的实际域名）
curl https://anysend-hub.example.com/health
# 4. 浏览器打开 https://anysend-hub.example.com/admin 登录，签发邀请码
```

### 客户端

- 从 GitHub Releases 下载对应平台的安装包（Windows：`anysend-setup-*.exe`；Android：`anysend-android-*.apk`），或使用应用内自动更新；全部产物由 GitHub Actions 自动编译发布（服务端 Docker 镜像推送 GHCR）。
- 首次使用：网页 `/user` 登录 → 生成绑定 Token → 客户端粘贴绑定即可（无需手填服务器地址）。

## 仓库结构

```text
server/          Rust Axum 服务端（anysend-hub 镜像源码）
client/          Flutter 客户端（Android + Windows）
rust_core/       iroh P2P 核心（C ABI，供客户端 FFI 调用）
installer/       Windows Inno Setup 安装器（防火墙/右键菜单安装时注册）
deploy/          Docker Compose（默认接入外部 1panel-network）、iroh-relay 配置、反代示例
docs/            DESIGN.md（设计）、DEPLOY.md（部署运维）
.github/workflows/  GitHub Actions：CI、双端客户端构建、Docker 镜像、发布
```

## 文档版本

- 2026-12-30：随 `v1.1.9+20` 全量刷新至最新状态；真实部署域名/IP 一律以 RFC 2606 / TEST-NET-3 占位地址（`example.com` / `203.0.113.10`）代替，部署时替换为自己的域名即可。
