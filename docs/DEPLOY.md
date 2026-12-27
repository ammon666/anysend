# Anysend 详细部署教程（GitHub 编译 + 1Panel `1panel-network` + 无 GMS `ntfy`）

本教程涵盖从**推送代码到 GitHub 自动编译**，到在 **VPS（1Panel）通过 Docker Compose 部署 `anysend-hub` + `iroh-relay` + `ntfy`**，再到**客户端接入、无 GMS 推送与 Webhook 测试**的完整步骤。

---

## 一、 前期准备

1. **三个二级域名**（均解析 A 记录到你的 VPS 公网 IP）：
   - `hub.example.com` → 对应 `anysend-hub`（API / WebSocket / 离线文件 / Webhook）
   - `relay.example.com` → 对应 `iroh-relay`（Phase 2 `iroh` 加密中继）
   - `ntfy.example.com` → 对应 `ntfy`（统一推送网关）
2. **确认 VPS 已存在 `1panel-network` 网络**：
   ```bash
   docker network ls | grep 1panel-network
   ```
   如果已经用 1Panel 安装过 OpenResty，该网络默认就存在。
3. **防火墙放行端口**：
   - **IP 直连验证阶段**（不做域名可先只放这些）：`18080/tcp`（Hub）、`3340/tcp` 与 `3478/udp`（iroh-relay）、`8081/tcp`（ntfy）；
   - **切域名之后**：`80/tcp`、`443/tcp`（OpenResty HTTPS/HTTP），`3340/tcp`、`3478/udp` 可继续保留给中继直连。
   - 注意：宿主机 `8080` 被 1Panel 已有服务占用，Hub 在验证阶段映射到 `18080`。

---

## 二、 推送到 GitHub 并自动编译

在本地项目根目录执行：

```bash
cd anysend
git init
git add .
git commit -m "chore: init Anysend MVP"
git branch -M main
git remote add origin https://github.com/<你的用户名>/anysend.git
git push -u origin main
```

推送后，打开 GitHub 仓库的 **Actions** 页面：

1. **服务端 Docker 镜像**：`Build Hub Docker Image` 会自动编译 `server/` 并推送到：
   `ghcr.io/<你的用户名(全小写)>/anysend-hub:latest`
   > 首次推送后，建议在 GitHub 仓库右侧 **Packages -> anysend-hub -> Package settings** 中将可见性改为 **Public**（或在 VPS 上 `docker login ghcr.io`）。
2. **客户端编译（Android APK & Windows ZIP）**：
   - 方式一：在 **Actions** 页面手动点击 `Build Android Client` / `Build Windows Client` → **Run workflow**，完成后下载 Artifacts。
   - 方式二：打 tag 自动发布 Release：
     ```bash
     git tag v0.1.0
     git push origin v0.1.0
     ```
     等待构建完成后，在 GitHub **Releases** 页面直接下载 `anysend-android.apk` 和 `anysend-windows-x64.zip`。

---

## 三、 在 VPS 上使用 Docker Compose 部署（复用 `1panel-network`）

### 1. 上传部署目录

在 VPS 创建目录，例如 `/opt/anysend`：

```bash
mkdir -p /opt/anysend
```

将本仓库中的 `deploy/` 目录内容（含 `docker-compose.yml`、`.env.example`、`iroh-relay/`、`ntfy/`）上传到 `/opt/anysend/`（也可在 1Panel 的「容器 → 编排」或「文件」中上传）。

### 2. 修改配置文件

```bash
cd /opt/anysend
cp .env.example .env
nano .env
```

`.env` 里与当前 compose 相关的字段：
- `ANYSEND_HUB_IMAGE`：改为 `ghcr.io/<你的用户名(全小写)>/anysend-hub:latest`
- `ANYSEND_ADMIN_TOKEN`：改成 32 位以上随机字符串（可用 `openssl rand -hex 24` 生成）；这是管理员令牌，注册时填与它完全一致的值可直接获得 admin 角色
- `NTFY_TOKEN`：验证阶段留空即可，跑通并开启 ntfy 鉴权后再填（见第五节）
- `IROH_RELAY_TOKEN`、`HUB_PUBLIC_URL`、`RELAY_PUBLIC_URL`、`NTFY_PUBLIC_URL`：占位保留；验证版 compose 里 `PUBLIC_URL` / `RELAY_URL` / `NTFY_PUBLIC_URL` 直接写死为公网 IP，不读这几项

子配置只有一处需要改：
1. **`/opt/anysend/iroh-relay/config.toml`**：把 `[access]` 下的 `shared_token` 改成随机字符串，与客户端填写的中继 Token 一致。

> **不要改也不要挂载 `ntfy/server.yml`**：新版 compose 的 ntfy 只用 `NTFY_*` 环境变量（`command: ["serve"]`），`deploy/ntfy/server.yml` 仅作字段参考，不参与部署；ntfy 本身也不会报 `config-path` 类错误。
> **`iroh-relay/config.toml` 必须以目录方式挂载**到容器 `/config`（compose 里是 `./iroh-relay:/config:ro` + `--config-path /config/config.toml`）；不要改成单文件挂载，否则宿主机文件缺失时 Docker 会把挂载点建成目录，容器报 `Error: config-path must be a file` 无限重启。

### 3. 启动容器

```bash
cd /opt/anysend
docker compose pull
docker compose up -d --force-recreate
```

> 改过 `.env` / compose 后必须用 `docker compose up -d --force-recreate` 重建（环境变量只在创建容器时注入，`restart` 不会重新读取）；只改了 `iroh-relay/config.toml` 时 `docker compose restart iroh-relay` 即可（它是只读目录挂载）。

**第一步：确认三个容器都没在重启**（状态应为 `Up`，不能是 `Restarting`）：

```bash
docker compose ps
docker compose logs --tail=50 anysend-iroh-relay
docker compose logs --tail=50 ntfy
docker compose logs anysend-hub
```

- `anysend-iroh-relay`：日志显示已按 `/config/config.toml` 启动并监听 `0.0.0.0:3340`，**不再出现 `Error: config-path must be a file`**；
- `anysend-ntfy`：日志显示监听 `:80`，没有崩溃重启；
- `anysend-hub`：**留意首次启动打印的初始邀请码**：
```text
已初始化管理员账号: admin (ntfy_topic=anysend-xxxxxxxxxxxx)
已生成初始邀请码: ANY-XXXXXXXX
```

**第二步：确认端口能访问**（Hub 是纯 API 服务，根路径 `/` 没有页面，404 属正常，健康检查用 `/health`）：

```bash
curl http://149.118.43.128:18080/health
# 预期: {"status":"ok","service":"anysend-hub"}
curl http://149.118.43.128:18080/api/v1/info
# 预期: public_url / relay_url / ntfy_public_url 为公网 IP 版本，ntfy_enabled=true
```

| 服务 | 验证地址 | 预期 |
| :--- | :--- | :--- |
| Hub | `http://149.118.43.128:18080/health` | `{"status":"ok","service":"anysend-hub"}` |
| iroh-relay | `http://149.118.43.128:3340/` | 有 HTTP 响应（不是连接拒绝/超时）即说明中继在监听 |
| ntfy | `http://149.118.43.128:8081/` | ntfy Web 页面或 JSON 响应 |

> 如果 `http://149.118.43.128:8080` 返回 **502 Bad Gateway**，那是 1Panel OpenResty 在应答（8080 被它占用、上游不可达），不是 Hub；验证阶段请一律访问 `18080`。

> **提示**：你也可以在 1Panel → **容器 → 编排 → 创建编排** 里粘贴 `docker-compose.yml` 管理，只要确保 `external: true` 的 `1panel-network` 已连接即可。

---

## 四、 配置 1Panel OpenResty 反向代理与 HTTPS

> **IP 直连验证阶段可先跳过本节**，直接用 `http://149.118.43.128:18080`；跑通后再配域名。切到域名时需把 compose 里的 `PUBLIC_URL` / `RELAY_URL` / `NTFY_PUBLIC_URL` 改成 `https://*.example.com`，把 ntfy 的 `NTFY_BASE_URL` 改成域名并置 `NTFY_BEHIND_PROXY=true`，然后 `docker compose up -d --force-recreate`。三个容器都已在 `1panel-network` 内，OpenResty 可直接用下表的容器名反代。

在 1Panel → **网站 → 创建网站 → 反向代理**，分别创建 3 个站点并申请 SSL 证书（Let's Encrypt）：

| 域名 | 代理目标地址（走 `1panel-network` 容器名） | 参考配置 |
| :--- | :--- | :--- |
| `hub.example.com` | `http://anysend-hub:8080` | `deploy/openresty/hub.conf.example` |
| `relay.example.com` | `http://anysend-iroh-relay:3340` | `deploy/openresty/relay.conf.example` |
| `ntfy.example.com` | `http://anysend-ntfy:80` | `deploy/openresty/ntfy.conf.example` |

创建完成后，点进每个网站的「**配置 → 反向代理**」，务必确认加上了以下关键参数（否则 WebSocket 和大文件会失败）：
- `proxy_http_version 1.1;`
- `proxy_set_header Upgrade $http_upgrade;`
- `proxy_set_header Connection "upgrade";`
- `proxy_read_timeout 86400s;`
- `hub.example.com` 额外增加 `client_max_body_size 520m;` 与 `proxy_request_buffering off;`

验证健康检查：
```bash
curl https://hub.example.com/health
# 返回: {"service":"anysend-hub","status":"ok"}
```

---

## 五、 配置自建 `ntfy` 鉴权（中国大陆无 GMS 推荐）

> 验证阶段 compose 里是 `NTFY_AUTH_DEFAULT_ACCESS=read-write`（允许匿名读写，便于 Hub 没配 Token 也能推送）。任何人知道 topic 就能订阅，**链路跑通后请务必按本节改回 `deny-all` 并配置 `NTFY_TOKEN`**。

1. 在 `anysend-ntfy` 容器内创建一个给 `anysend-hub` 推送用的管理员/服务账号，并生成 Token：
   ```bash
   docker exec -it anysend-ntfy ntfy user add --role=admin anysend_bot
   docker exec -it anysend-ntfy ntfy token add anysend_bot
   ```
2. 关闭匿名读写：把 compose 里 ntfy 的 `NTFY_AUTH_DEFAULT_ACCESS=read-write` 改为 `deny-all`，把输出的 `tk_...` Token 填入 `/opt/anysend/.env` 的 `NTFY_TOKEN=`，然后重建两个容器：
   ```bash
   cd /opt/anysend
   docker compose up -d --force-recreate ntfy anysend-hub
   ```
3. 给每位用户（或你自己）在 `ntfy` 里创建一个只读账号用于手机订阅（防止外人猜到 Topic）：
   ```bash
   docker exec -it anysend-ntfy ntfy user add phone_user
   # 假设 Anysend 设置页显示的 Topic 是 anysend-abcdef1234567890
   docker exec -it anysend-ntfy ntfy access phone_user anysend-abcdef1234567890 read-only
   ```
4. **Android 手机端设置（无 GMS）**：
   - 从 F-Droid 或 GitHub Release 安装开源 **`ntfy` App**；
   - 打开 App → 设置 → **默认服务器** 填写 `https://ntfy.example.com`；
   - **账户** 中登录刚刚创建的 `phone_user`；
   - 添加订阅，Topic 填入 Anysend 客户端「设置」页显示的 **我的专属 Topic**；
   - 在手机系统设置里给 `ntfy` App **关闭电池优化 / 允许自启动与后台运行**。

---

## 六、 客户端首次绑定与使用测试

1. 安装 `anysend-android.apk`（手机）和解压运行 `anysend-windows-x64.zip` 中的 `anysend_client.exe`（电脑）。
2. 首次打开填写：
   - **Hub 服务器地址**：验证阶段填 `http://149.118.43.128:18080`（切域名后填 `https://hub.example.com`）
   - **邀请码**：填入你日志里看到的初始邀请码（或填入与 `ADMIN_TOKEN` / `.env` 里 `ANYSEND_ADMIN_TOKEN` 完全相等的值，直接以 admin 身份注册）
   - **用户名**：如 `admin`（手机和电脑填**相同用户名**，它们会自动归到同一个人的“我的多设备”下）
   - **显示昵称**：如 `我`
   - **设备名称**：如 `主力电脑` / `红米手机`
3. **验证局域网直传**：手机和电脑连同一 Wi-Fi，几秒后右上角会显示 `局域网发现 1 台`，消息气泡角标显示 **`局域网`**，文件不经过 VPS。
4. **验证离线发送**：把电脑端关掉（或退出），手机端发消息/发文件 → 状态显示 **`离线暂存`**，同时 `ntfy` 会收到唤醒通知；重新打开电脑端 → 自动拉取、解密并弹出记录。
5. **给他人开通（<50 人）**：管理员在「设置」页点击「生成新邀请码」，把邀请码发给对方注册即可。

---

## 七、 Webhook 接入测试

管理员在 Anysend 客户端「设置 → Webhook 接收地址 → 新建」创建一个 Webhook（比如命名为 `NAS告警`），复制页面显示的 `curl` 测试命令：

```bash
curl -X POST "https://hub.example.com/api/v1/webhooks/wh_xxxxxxxxxxxx" \
  -H "Authorization: Bearer whsec_xxxxxxxxxxxxxxxx" \
  -H "Content-Type: application/json" \
  -d '{
    "title": "NAS 备份完成",
    "message": "今日凌晨 03:00 增量备份成功，耗时 4 分 12 秒",
    "level": "info"
  }'
```

也支持直接发纯文本：
```bash
curl -X POST "https://hub.example.com/api/v1/webhooks/wh_xxxxxxxxxxxx" \
  -H "Authorization: Bearer whsec_xxxxxxxxxxxxxxxx" \
  -H "Content-Type: text/plain" \
  -d "服务器 CPU 负载超过 85%"
```

或者用 HMAC-SHA256 签名校验（请求头 `X-Anysend-Signature: sha256=<hex>`），方便对接 GitHub / Gitea / Grafana / Home Assistant。

---

## 八、 日常运维与升级

- **升级 `anysend-hub`**：GitHub Actions 构建新镜像后，在 VPS 执行：
  ```bash
  cd /opt/anysend
  docker compose pull anysend-hub
  docker compose up -d anysend-hub
  ```
- **数据备份**：只需定期备份 `/opt/anysend/data/hub/anysend.db`（离线文件均为短期缓存，默认 7 天过期自动清理）。
- **磁盘清理**：`anysend-hub` 每 10 分钟自动清理过期离线消息和所有目标设备已 `ACK`（或过期）的离线文件。
- **Windows 防火墙**：首次运行客户端若弹出防火墙提示，请勾选「**专用网络**」放行，确保局域网 UDP `53318` 发现与直传端口正常工作。
---

## 九、 管理后台（/admin）

`anysend-hub` 内置管理页面，无需额外部署：

1. 浏览器打开 `http://<VPS_IP>:18080/admin`（或反代域名 `https://hub.example.com/admin`）。
2. 首次使用在右上角粘贴 `ANYSEND_ADMIN_TOKEN`（即 `.env` 里的 `ANYSEND_ADMIN_TOKEN`，不要修改该变量，改了客户端将无法注册设备）。
3. 页面顶部标签页可：
   - **概览**：用户/设备/群组/离线消息/文件占用等统计；
   - **用户**：列出用户，删除用户（级联删除其设备、离线消息与文件）；
   - **设备**：列出设备，禁用/启用、删除设备；
   - **历史消息**：按设备或用户过滤查看、删除离线消息；
   - **邀请码**：新建/删除邀请码（也可用现有 `/api/v1/admin/invites` API）；
   - **配置**：开关「允许新用户注册」、修改历史消息留存天数（覆盖 `EXPIRE_DAYS`，立即生效，无需重启）。

所有管理 API 均使用 `Authorization: Bearer <ANYSEND_ADMIN_TOKEN>`，脚本化调用示例：

```bash
# 查看统计
curl -s -H "Authorization: Bearer $ANYSEND_ADMIN_TOKEN" http://127.0.0.1:18080/api/v1/admin/stats
# 禁用设备
curl -s -X PATCH -H "Authorization: Bearer $ANYSEND_ADMIN_TOKEN" -H "Content-Type: application/json" \
  -d '{"disabled": true}' http://127.0.0.1:18080/api/v1/admin/devices/<device_id>
# 清空某用户的离线消息
curl -s -X DELETE -H "Authorization: Bearer $ANYSEND_ADMIN_TOKEN" \
  "http://127.0.0.1:18080/api/v1/admin/messages?user_id=<user_id>"
```

升级 hub 镜像后首次访问 `/admin` 会自动完成数据库迁移（新增 `settings` 表与 `devices.disabled` 列），不影响已有数据。