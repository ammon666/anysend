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
   - 正式形态只对外暴露 `80/tcp`、`443/tcp`（反向代理）以及 `3340/tcp`、`3478/udp`（iroh-relay 中继，P2P 兜底需要裸端口）。
   - Hub 与 ntfy **不发布任何宿主机端口**，全部由反代按容器名转发；历史上临时用过的 `18080` / `8081` 已关闭。
   - 若套 Cloudflare（橙云），回源走 HTTPS 即可，无需额外放行规则。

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
- `ANYSEND_ADMIN_TOKEN`：改成 32 位以上随机字符串（可用 `openssl rand -hex 24` 生成）；这是**管理员登录 `/admin` 后台用的令牌**，v2 起不再用于注册（注册只认邀请码）
- `ANYSEND_ADMIN_USERNAME`、`ANYSEND_ADMIN_DISPLAY_NAME`：已废弃，compose 不再引用（管理员身份只由 `ADMIN_TOKEN` 决定）
- **轮换 `ANYSEND_ADMIN_TOKEN`**：改 `.env` 后 `docker compose up -d` 重启即可。旧管理会话全部失效（需重新登录 `/admin`）；用户网页会话、设备绑定 Token、已发消息与客户端登录**全部不受影响**（v1.1.8 起用户侧签名密钥与 `ADMIN_TOKEN` 完全解耦）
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
- `anysend-hub`：v2 起**空库首次启动不再自动创建管理员和初始邀请码**；管理员身份由 `.env` 里的 `ADMIN_TOKEN` 决定（在 `/admin/login` 登录）。若数据目录里是 **v1 旧库，启动会检测到旧结构并整库重建（数据清空，无迁移）**，升级前务必备份 `./data/hub/anysend.db`。

**第二步：确认端口能访问**（Hub 是纯 API 服务，根路径 `/` 没有页面，404 属正常，健康检查用 `/health`）：

```bash
curl https://anysend-hub.example.com/health
# 预期: {"status":"ok","service":"anysend-hub"}
curl https://anysend-hub.example.com/api/v1/info
# 预期: public_url / ntfy_public_url 是 https://anysend-hub.example.com / https://anysend-ntfy.example.com，ntfy_enabled=true
```

| 服务 | 验证地址 | 预期 |
| :--- | :--- | :--- |
| Hub | `https://anysend-hub.example.com/health` | `{"status":"ok","service":"anysend-hub"}` |
| iroh-relay | `http://203.0.113.10:3340/` | 有 HTTP 响应（不是连接拒绝/超时）即说明中继在监听 |
| ntfy | `https://anysend-ntfy.example.com/` | ntfy Web 页面或 JSON 响应 |

> 域名形态下 `18080` / `8081` 已不再监听，直连 `IP:18080` 会连接被拒，属预期结果；验证一律走域名。若反代返回 502，检查 NPM 上游是否写成了容器名 + 容器内端口（`anysend-hub:8080` / `anysend-ntfy:80`）。

> **提示**：你也可以在 1Panel → **容器 → 编排 → 创建编排** 里粘贴 `docker-compose.yml` 管理，只要确保 `external: true` 的 `1panel-network` 已连接即可。

---

## 四、 配置 1Panel OpenResty 反向代理与 HTTPS

> 仓库里的 `deploy/docker-compose.yml` 已是**域名最终形态**：`PUBLIC_URL=https://anysend-hub.example.com`、`NTFY_PUBLIC_URL=NTFY_BASE_URL=https://anysend-ntfy.example.com`、`NTFY_BEHIND_PROXY=true`，并且 hub 与 ntfy **没有 ports 映射**。换成自己的域名时只改这几处字面值（不新增任何环境变量），再 `docker compose up -d --force-recreate`。三个容器与反代同在 `1panel-network`，可直接按下表容器名转发。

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

## 六、 注册、绑定 Token 与使用测试（v2 流程）

v2 起没有「客户端填邀请码注册」，全流程是：**管理后台开注册 + 发邀请码 → 网页注册 → `/user` 生成绑定 Token → 客户端粘贴 Token 绑定**。

1. **管理端准备**：浏览器打开 `https://anysend-hub.example.com/admin`，粘贴 `ADMIN_TOKEN` 登录；在「配置」打开「允许新用户注册」；在「邀请码」新建一个邀请码（可设使用次数与有效期）。
2. **注册账号**：浏览器打开 `https://anysend-hub.example.com/register`，填邀请码 + 用户名（字母（区分大小写）/数字/下划线）+ 密码注册。
3. **生成绑定 Token**：登录 `https://anysend-hub.example.com/user`（用户名 + 密码），在「添加设备」填设备名生成一个**绑定 Token**（24 小时内有效、一次性），复制 Token。
4. **客户端绑定**：手机安装 `anysend-android-<版本>.apk`，电脑运行 `anysend-setup-<版本>.exe` 安装版（见第十一节，装安装版才能自动更新），首次打开在设置页**粘贴绑定 Token** 即完成绑定。Token 内已包含服务地址，**无需再填 Hub 地址**；手机和电脑用同一账号各生成一个 Token 绑定，自动归到同一个人的多设备下。
5. **重新登录 / 换机恢复**：设备退出或重装后，去 `/user` 设备列表点对应设备的「**复制 Token**」，在客户端粘贴**同一个 Token**，即恢复原设备（`device_id` 不变，离线消息记录连续）。解绑设备后该 Token 才失效。
6. **验证局域网直传**：手机和电脑连同一 Wi-Fi，几秒后右上角会显示 `局域网发现 1 台`，长按消息气泡可在「消息详情」看到传输方式为 **`局域网`**（列表不再显示角标），文件不经过 VPS。
7. **验证离线发送**：把电脑端关掉（或退出），手机端发消息/发文件 → 状态显示 **`离线暂存`**，同时 `ntfy` 会收到唤醒通知；重新打开电脑端 → 自动拉取、解密并弹出记录。
8. **给他人开通（<50 人）**：管理员在管理后台生成新邀请码发给对方，对方按步骤 2~4 注册并绑定即可。

---

## 七、 Webhook 接入测试

管理员在管理后台（`/admin`）创建 Webhook（或调用 `POST /api/v1/admin/webhooks`，会话鉴权），复制页面显示的 `curl` 测试命令：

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

`anysend-hub` 内置管理页面，无需额外部署。v2 起使用**会话登录**：`ADMIN_TOKEN` 只在登录时比对一次，换取 24 小时 HttpOnly 会话 Cookie；所有管理 API 只认会话，**不再接受 Bearer ADMIN_TOKEN**。

1. 浏览器打开 `https://anysend-hub.example.com/admin`（通用写法 `https://<你的 Hub 域名>/admin`），未登录会跳转到 `/admin/login`，粘贴 `ANYSEND_ADMIN_TOKEN`（即 `.env` 里的 `ANYSEND_ADMIN_TOKEN`）登录。
2. 页面顶部标签页可：
   - **概览**：用户/设备/群组/离线消息/文件占用等统计；
   - **用户**：删除用户（级联删除其设备、离线消息与文件）；
   - **设备**：禁用/启用、删除设备；
   - **历史消息**：按设备或用户过滤查看、删除离线消息；
   - **邀请码**：新建/删除邀请码（注册只认这里的码）；
   - **配置**：开关「允许新用户注册」（**默认关闭**，需要开放注册时在此打开）、修改历史消息留存天数（覆盖 `EXPIRE_DAYS`，立即生效，无需重启）。

脚本化调用示例（先登录拿 Cookie，再带 Cookie 调 API）：

```bash
# 登录并保存会话 Cookie
curl -s -c /tmp/anysend_admin.cookie -H "Content-Type: application/json" \
  -d "{\"token\":\"$ANYSEND_ADMIN_TOKEN\"}" https://anysend-hub.example.com/admin/login
# 查看统计
curl -s -b /tmp/anysend_admin.cookie https://anysend-hub.example.com/api/v1/admin/stats
# 禁用设备
curl -s -b /tmp/anysend_admin.cookie -X PATCH -H "Content-Type: application/json" \
  -d '{"disabled": true}' https://anysend-hub.example.com/api/v1/admin/devices/<device_id>
# 清空某用户的离线消息
curl -s -b /tmp/anysend_admin.cookie -X POST -H "Content-Type: application/json" \
  -d '{"user_id":"<user_id>"}' https://anysend-hub.example.com/api/v1/admin/messages/delete
```

**v2 升级注意**：数据库 schema 版本为 2，从 v1 旧库升级时启动检测到旧结构会**整库重建（数据清空，无迁移脚本）**。升级前务必备份 `/opt/anysend/data/hub/anysend.db`，升级后重新走一遍「邀请码注册 → 绑定 Token」流程（见第六节）。

---

## 十、 更新记录（v2 改造）

| Commit | 改动 | 说明 |
| --- | --- | --- |
| `5be8585` | 服务端 v2 主体 | 全新 schema（`users` / `devices` / `invite_codes` / `binding_tokens` 等，`user_version=2`，旧库整库重建无迁移）；管理页/用户页改自签 JWT 会话，`ADMIN_TOKEN` 只换管理页会话；注册后门删除，注册只认数据库邀请码且默认关闭；新增 `/register` 注册页与 `/user` 个人中心 + 绑定 API；Webhook 管理移到 `/api/v1/admin/webhooks`。 |
| `7c6b9b9` | Token JWT 化 + 客户端 | 绑定 Token 改为内嵌服务地址的 HS256 JWT；修首轮 5 个编译错误；客户端设置页只剩「绑定 Token」输入框，删除邀请码 / `ADMIN_TOKEN` / Webhook 注册入口。 |
| `5ec1e5c` | compose 清理 | 移除废弃的 `ADMIN_USERNAME` / `ADMIN_DISPLAY_NAME`。 |
| `7cc97c4` | 管理设置接口 | 修并发问题。 |
| `5924bb4` | 绑定 Token 持久化 | 绑定成功后 Token 挂到设备名下；同 Token 重登恢复原 `device_id`；`/user` 支持「复制 Token」；解绑即失效。 |
| `eb82185` | SQL 修复 | 修 `bind_device` 缺少 `binding_token` 参数的问题。 |
| `73e08ae` | SQL 修复 | 修 `users` 建表缺少 `ntfy_topic` 列的问题。 |

**部署与验证（2026-12-28）**：服务端 CI 与 Docker 多架构镜像全绿；VPS 已清库重建重新部署，22 项验证全部 PASS（管理页登录拦截、邀请码一次性、`ADMIN_TOKEN` 不能注册、改用户名/密码立即生效、同 Token 重绑恢复原设备、解绑后 Token 立即失效等）。

---

## 十一、 客户端自动更新（产物在 GitHub Releases）

更新产物**只放 GitHub Releases**，VPS 不托管安装包；客户端自行检测、下载、校验、安装，Hub 侧不需要任何改动，也不新增配置项。

### 1. 发布流程

**推荐：手动触发 GitHub Actions（自动递增版本号并创建 tag）**

1. 打开 Actions → `Manual Client Release` → `Run workflow`，分支选 `main`。
2. 参数均可留空：
   - `version` 留空时，若当前 `client/pubspec.yaml` 版本还没有对应的 Release/tag，就直接发布当前版本；若已发布过，则自动把补丁版本 +1、build 号 +1（例：`1.1.12+23` → `1.1.13+24`），自动修改 `client/pubspec.yaml` 与 `client/lib/version.dart`，提交 `chore(release): vX.Y.Z+N [skip ci]` 并推送到 `main`。
   - 也可以手动填 `version`（如 `1.2.0` 或 `v1.2.0`，用于次版本/大版本发布），`build` 留空时自动在当前 build 上 +1。
3. 工作流会基于上述提交重新构建两端客户端、校验 APK 签名与各文件 SHA-256，自动创建指向该提交的 tag `vX.Y.Z`，发布 Release 并设为 Latest：
   - Windows：`anysend-setup-X.Y.Z+N.exe`（免 UAC 安装版）、`anysend-windows-x64.zip`（绿色版，仅备用）、`windows-checksums.json`
   - Android：`anysend-android-X.Y.Z+N.apk`、`android-checksums.json`
   - 另附 `SHA256SUMS.txt`

> 版本号文件必须同步：`client/pubspec.yaml` 的 `version` 与 `client/lib/version.dart` 的 `kAppVersion` / `kAppBuild` 不一致时工作流会直接失败（自动递增时会同时改好两处）。
> 旧的打 tag 方式（`git tag vX.Y.Z && git push origin vX.Y.Z`）仍可用，`Build Windows Client` / `Build Android Client` 会自动把产物挂到该 tag 的 Release；但推荐统一走 `Manual Client Release`，避免 tag 与构建产物版本不一致。

### 2. 客户端读取的清单

请求 `https://api.github.com/repos/ammon666/anysend/releases/latest`（仓库 Public，不需要 token），按平台挑资产：

- 安卓取 `anysend-android-*.apk`，Windows 取 `anysend-setup-*.exe`；
- 版本号来自资产名里的 `-X.Y.Z+N`，与内置版本比较，只有更新才提示；
- 再读同 Release 的 `*-checksums.json` 做 SHA-256 校验；没有校验文件时跳过校验并照常安装。

因此**没打 tag、没有 Release 时，客户端始终显示「已是最新版本」**，测试期不会误更新。

### 3. 升级体验

- **Windows**：发现新版 → 下载安装器到临时目录（进度 + 校验）→ 主程序退出释放文件占用 → 静默执行 `anysend-setup-*.exe /SILENT /NORESTART` → 覆盖安装后自动拉起新版本。安装位置 `%LOCALAPPDATA%\Programs\Anysend`，**全程不弹 UAC**，升级不换数据目录。
- **Android**：发现新版 → 下载 APK 到应用外部文件目录 → FileProvider 唤起系统安装器；首次需授予「安装未知应用」权限，更新弹窗里有直达按钮。
- **入口**：启动后静默检查（12 小时内不重复，可「跳过此版本」）；设置页 →「版本与更新」→「检查更新」手动触发。

### 4. 国内网络兜底

- 直连 GitHub 失败会明确提示，并提供**复制直链**（粘到浏览器 / 迅雷）和**打开发布页**两条出路；
- 更新弹窗里的「加速前缀」可填通用 GitHub 加速代理前缀（例如 `https://ghproxy.net/`），默认留空即直连。前缀只拼在下载 URL 前面，清单 API 仍走 GitHub。

### 5. 老版本迁移（重要）

1.0.9 及更早的 zip 绿色版**不含自更新代码**，永远不会自己升级。做法：手动下载并运行一次 `anysend-setup-<版本>.exe`，然后在设置页重新粘贴**同一个绑定 Token**（恢复原 `device_id`，离线消息记录连续）。装过安装版之后，后续版本即可在应用内一键升级。

---

## 十二、 更新记录（2026-12-29：域名化 + 自动更新）

| 变更 | 结果 |
| :--- | :--- |
| compose 域名化 | Hub / ntfy 取消 `18080` / `8081` 宿主端口映射；`PUBLIC_URL`、`NTFY_PUBLIC_URL`、`NTFY_BASE_URL` 改为 `https://anysend-hub.example.com` / `https://anysend-ntfy.example.com`，`NTFY_BEHIND_PROXY=true`；NPM 按容器名反代，前置 Cloudflare。 |
| 域名整链验证 | `/health`、`/api/v1/info`、`/admin`（未登录 303）、`/register`、`/user` 均正常；ntfy `/topic/ws` 经反代返回 101；邀请码→注册→登录→签发绑定 Token（Token 内 server 已是域名）→双设备绑定全部通过。 |
| 客户端自动更新 | 新增 `client/lib/version.dart`、`services/update_service.dart`、`widgets/update_dialog.dart`、Android `MainActivity.kt` 更新通道与 FileProvider、`installer/windows/anysend.iss`；两条 workflow 增加 Inno Setup 构建、SHA-256 清单生成与 Release 上传；版本升至 1.1.0+11。 |
| 用户侧待办 | 用 IP 旧 Token 绑定的设备需到 `https://anysend-hub.example.com/user` 重新生成绑定 Token 再重绑；安卓 ntfy App 的服务器地址改为 `https://anysend-ntfy.example.com`；老 zip 版需手动装一次 setup.exe 才有自更新。 |

---

## 十三、 更新记录（2026-12-30：v1.1.8+19 安全加固）

| 变更 | 结果 |
| :--- | :--- |
| 会话密钥解耦 | `user-session` / 绑定 Token 的签名密钥改为库内持久化的独立 `session_secret`；轮换 `ADMIN_TOKEN` 只失效管理页会话，用户会话与设备绑定不受影响（部署后已实测：轮换前后 `/health` 正常、绑定与消息投递均可用）。 |
| 登录/注册限速 | 内置内存令牌桶（登录 8 次/60s、注册 30 次/60min、管理登录 10 次/15min，超限 429），无新配置变量；`ADMIN_TOKEN` 与 Webhook secret 比较改常量时间。 |
| 密码哈希 | 新密码全部 Argon2id（旧 `salt$sha256` 保留校验兼容）。 |
| 投递校验 | `send_message` 校验发件人公钥与收件设备归属，伪造发件人/跨用户投递被拒。 |
| Webhook secret | 列表只显示掩码（前 4 后 4），完整值仅创建响应一次性返回。 |
| 客户端 | WS 断线指数退避重连；失败文本消息点按重发；Windows 托盘右键弹出菜单（打开主窗口 / 开机自启开关 / 退出）。 |

## 十四、 更新记录（2026-12-30：v1.1.9+20 Windows 安装体验与托盘修复）

| 变更 | 结果 |
| :--- | :--- |
| 任务栏图标 | runner 显式 `WM_SETICON`，任务栏按钮恢复 Anysend 图标（部分 Win11 下仅窗口类图标不生效）。 |
| 安装时防火墙放行 | 安装器安装完成段以 `ShellExec('runas')` 执行 `netsh add rule name="AnysendLAN"`（一次 UAC）；已有规则或 `/SILENT` 静默升级自动跳过；规则按固定安装路径持久生效，卸载时清理。 |
| 安装时右键菜单 | 安装器写 HKCU 二级子菜单与 `{sendto}\Anysend\` 快捷方式，覆盖安装/升级幂等重写、始终指向新 exe；卸载随父键清理。 |
| 应用内防火墙按钮 | 改用 `Start-Process netsh -ArgumentList @(...)` 提权，修复旧实现 cmd 引号二次解析导致 UAC 不弹、规则写不上的问题。 |
| 托盘角标 | 打开会话改为已读后同步，读完未读数实时下降；收到新消息托盘红蓝闪烁提示后恢复。 |
| 图片保存 | 查看器新增长按/右键/保存按钮，确认后写入下载\Anysend（Windows）或相册 Anysend 分组（Android）；平时仅私有缓存，不进图库。 |
