# n8n 部署手册 — Linux（供 AI IDE / Agent 执行）

## 文档说明

本文档面向任意 AI IDE 或 AI Agent（如 Trae、Qoder、WorkBuddy 等），用于在 **Linux（默认 Ubuntu 24.04 + Docker CE + Compose v2）** 上以 Docker Compose 部署 n8n（工作流自动化），并给出局域网访问、加密密钥、备份与升级的最佳实践。

Agent 应按「参数区 → 前置检查 → 幂等执行 → 验证部署」的模式逐步操作；各步骤幂等，已完成的内容会自动跳过。镜像加速配置见 [linux-docker.md](linux-docker.md) 第 2.2 章。

**凭据纪律**：加密密钥与账号口令只写入本机 `.tmp-*` 文件（不入库、不进仓库），compose 用 `${VAR}` 引用。

> **实测基线（2026-12-02）**：Ubuntu 24.04.4 LTS / x86_64，Docker 29.10.1 + Compose v5.8.1；现场镜像 `docker.n8n.io/n8nio/n8n:latest` 解析为 **3.4.1**，HTTP 走宿主 `5678`。现场部署与最佳实践的差距见 §1.3。

---

## 0. 参数区（执行前由用户确认或使用默认值）

| 参数 | 默认值 | 说明 |
| --- | --- | --- |
| `HOST_IP` | **必填** | 宿主机对局域网的 IP，决定 Webhook 链接与端口绑定 |
| `N8N_HTTP_PORT` | `5678` | 对外端口，部署前须确认空闲 |
| `N8N_IMAGE` | `n8nio/n8n:3.4.1` | **固定 tag，禁用 `:latest`**；Docker Hub 官方坐标 |
| `DATA_VOLUME` | `n8n_data` | 命名卷，挂在容器 `/home/node/.n8n` |
| `N8N_ENCRYPTION_KEY` | **必填（随机 32+ 字符）** | 凭据加密密钥；丢失即无法解密已保存的凭据 |
| `TZ` | `Asia/Shanghai` | 时区（同时设置 `GENERIC_TIMEZONE`） |
| `N8N_DEFAULT_LOCALE` | `zh-CN` | 界面语言 |

---

> **镜像坐标**：默认用 Docker Hub 官方坐标 `n8nio/n8n`，配合 `/etc/docker/daemon.json` 的
> `registry-mirrors` 走国内加速。官方域名 `docker.n8n.io` 在部分网络下解析异常/不可达
> （实测被 DNS 污染到无关 IPv6 地址而连接被拒），此时**不要直连该域名**，改用上面的坐标。

## 1. 前置检查（只读，不修改系统）

### 1.1 系统与 Docker

```bash
. /etc/os-release; echo "$PRETTY_NAME"; uname -m
docker --version 2>/dev/null || echo "DOCKER_NOT_INSTALLED"
docker compose version 2>/dev/null || echo "COMPOSE_NOT_INSTALLED"
systemctl is-active docker 2>/dev/null || true
```

判定：Docker / Compose 不可用 → 先按 [linux-docker.md](linux-docker.md) 第 2~3 章安装再继续。

### 1.2 端口与残留

```bash
ss -tlnp | grep -E ':5678\b' || echo '5678 空闲'
docker ps -a --filter name=n8n --format '{{.Names}} {{.Status}}'
docker volume ls | grep -E 'n8n' || echo '无 n8n 卷'
```

### 1.3 现状差距（对照现场，逐项核对）

| 缺口 | 风险 | 本手册做法 |
| --- | --- | --- |
| 镜像 `:latest` | 重建即漂移，回滚困难 | 固定 tag，记录摘要 |
| healthcheck 探 `http://localhost:5678/healthz` | 容器内 `/etc/hosts` 无 `localhost`，busybox wget 落到 IPv6 `::1`，服务明明正常却长期 `unhealthy` | 探测地址写 **`127.0.0.1`**（§2） |
| 用 `WEBHOOK_URL` | 官方已弃用（启动日志明确提示） | 改用 `N8N_WEBHOOK_URL` |
| 未显式设置加密密钥 | 密钥由卷内配置自动生成；一旦卷丢失/重建，**已保存的全部凭据失效** | 显式注入 `N8N_ENCRYPTION_KEY` 并单独备份（§4） |
| 端口绑 `0.0.0.0` | 暴露面最大化 | 只绑 `HOST_IP` |
| 历史遗留卷（同名前缀的孤儿卷） | 占用空间、易误挂 | 见 §4.3，清理必须经用户确认 |

---

## 2. 幂等执行步骤

### Step 1 · 生成凭据与参数文件

```bash
mkdir -p /opt/n8n
# 随机加密密钥（务必保存输出，后续备份依赖它）
openssl rand -hex 32

cat > /opt/n8n/.tmp-n8n.env <<'ENV'
HOST_IP=__填写宿主机局域网IP__
N8N_HTTP_PORT=5678
N8N_IMAGE=n8nio/n8n:3.4.1
N8N_ENCRYPTION_KEY=__粘贴上面生成的密钥__
TZ=Asia/Shanghai
N8N_DEFAULT_LOCALE=zh-CN
ENV
chmod 600 /opt/n8n/.tmp-n8n.env
```

> `__填写…__` 为占位符。仓库根 [.gitignore](.gitignore) 当前仅忽略 `.tmp-*.yaml` 与 `.tmp/`；`.tmp-n8n.env` 若可能进入任何版本库，请先补 `.tmp-*` 规则或改用 `.tmp/n8n.env`。

### Step 2 · compose 文件

```bash
cat > /opt/n8n/docker-compose.yml <<'YAML'
services:
  n8n:
    image: ${N8N_IMAGE}
    container_name: n8n
    restart: unless-stopped
    ports:
      # 只绑业务网卡 IP，不对 0.0.0.0 暴露
      - "${HOST_IP}:${N8N_HTTP_PORT}:5678"
    environment:
      # ---- 监听与对外地址 ----
      N8N_HOST: ${HOST_IP}
      N8N_PORT: 5678
      N8N_PROTOCOL: http
      N8N_LISTEN_ADDRESS: 0.0.0.0        # 容器内仍监听全部地址，对外由端口绑定收敛
      N8N_WEBHOOK_URL: http://${HOST_IP}:${N8N_HTTP_PORT}/   # 替代已弃用的 WEBHOOK_URL
      # ---- 纯 HTTP 内网访问必须关闭安全 Cookie，否则登录态失效 ----
      N8N_SECURE_COOKIE: "false"
      # ---- 凭据加密（密钥必须固定并备份，见 §4）----
      N8N_ENCRYPTION_KEY: ${N8N_ENCRYPTION_KEY}
      # ---- 时区与语言 ----
      TZ: ${TZ}
      GENERIC_TIMEZONE: ${TZ}
      N8N_DEFAULT_LOCALE: ${N8N_DEFAULT_LOCALE}
      # ---- 减少无谓上报（按需）----
      N8N_DIAGNOSTICS_ENABLED: "false"
    volumes:
      - n8n_data:/home/node/.n8n
    healthcheck:
      # 必须用 127.0.0.1：镜像内 /etc/hosts 没有 localhost，走 localhost 会解析到 ::1 而连接被拒
      test: ["CMD", "wget", "--quiet", "--tries=1", "--spider", "http://127.0.0.1:5678/healthz"]
      interval: 30s
      timeout: 10s
      retries: 3
      start_period: 60s

volumes:
  n8n_data:
YAML
```

**关键配置说明**

| 配置 | 作用 |
| --- | --- |
| `N8N_HOST` + `N8N_PROTOCOL` + `N8N_WEBHOOK_URL` | 决定 UI 跳转、Webhook/回调链接的正确性；三者必须与实际访问地址一致 |
| `N8N_SECURE_COOKIE=false` | 纯 HTTP 下必须为 false；一旦前端套了 HTTPS，改回 `true` |
| `N8N_ENCRYPTION_KEY` | 凭据加解密的主密钥，**不属于镜像、只属于部署** |
| `N8N_LISTEN_ADDRESS=0.0.0.0` | 容器内监听全地址；暴露面由 `ports` 的绑定 IP 控制 |
| healthcheck `127.0.0.1` | 现场根因修复点，见 §1.3 与附录 B Q2 |

### Step 3 · 启动

```bash
cd /opt/n8n
set -a; . ./.tmp-n8n.env; set +a
docker compose up -d
docker compose ps
```

等待健康：

```bash
for i in $(seq 1 30); do
  [ "$(docker inspect -f '{{.State.Health.Status}}' n8n 2>/dev/null)" = "healthy" ] && break
  sleep 5
done
docker inspect -f '{{.State.Health.Status}}' n8n     # 期望 healthy
```

### Step 4 · 创建属主账号（API，无需 UI）

首次启动后实例没有属主，用 `POST /rest/owner/setup` 创建（密码策略由 n8n 强制，实测要求含大写字母）：

```bash
N8N_OWNER_EMAIL=admin@example.com
N8N_OWNER_PASSWORD=__填写强口令__
curl -fsS -o /dev/null -w 'setup:%{http_code}\n' -X POST "http://${HOST_IP}:${N8N_HTTP_PORT}/rest/owner/setup" \
  -H 'Content-Type: application/json' \
  -d "{\"email\":\"${N8N_OWNER_EMAIL}\",\"firstName\":\"Admin\",\"lastName\":\"Owner\",\"password\":\"${N8N_OWNER_PASSWORD}\",\"agree\":true}"
# 期望 setup:200；登录校验（注意字段名是 emailOrLdapLoginId）
curl -s -o /dev/null -w 'login:%{http_code}\n' -X POST "http://${HOST_IP}:${N8N_HTTP_PORT}/rest/login" \
  -H 'Content-Type: application/json' \
  -d "{\"emailOrLdapLoginId\":\"${N8N_OWNER_EMAIL}\",\"password\":\"${N8N_OWNER_PASSWORD}\"}"
```

创建成功后将 `N8N_OWNER_EMAIL` / `N8N_OWNER_PASSWORD` 追加进 `.tmp-n8n.env`（chmod 600），
并在 UI → Settings → Personal 启用 2FA。属主数据落在命名卷的 SQLite 库中，随 §4 备份一起保护。

### Step 5 · 加固

```bash
# 确认监听只在业务 IP
ss -lntp | grep ":${N8N_HTTP_PORT}\b"
# 确认时区/语言生效（登录后 UI 右下角可见）
docker logs --tail 20 n8n
```

- 管理/编辑权限按最小化分配给成员账号；生产环境建议 `N8N_PERSONALIZATION_ENABLED=false`（老版本变量，视版本取舍）。
- 需要外网或 HTTPS 时，在前端加反向代理并把 `N8N_PROTOCOL` 改 `https`、`N8N_SECURE_COOKIE` 改 `true`。

---

## 3. 验证部署

```bash
# 1) 健康端点（期望 {"status":"ok"}）
curl -fsS "http://${HOST_IP}:${N8N_HTTP_PORT}/healthz"; echo

# 2) 端口归属（只绑 HOST_IP）
ss -lntp | grep ":${N8N_HTTP_PORT}\b"

# 3) 健康状态与重启次数（期望 healthy / 0）
docker inspect -f '{{.State.Health.Status}} restarts={{.RestartCount}}' n8n

# 4) 数据落点
docker inspect n8n --format '{{json .Mounts}}'

# 5) 浏览器访问 http://<HOST_IP>:5678 并完成属主创建
```

---

## 4. 备份、升级与遗留清理

### 4.1 备份（密钥 + 数据库缺一不可）

```bash
cd /opt/n8n
# 逻辑备份：直接拷出卷内数据目录
docker compose cp n8n:/home/node/.n8n "/backup/n8n-data-$(date +%F)"
# 加密密钥与参数单独保存（.key / .env 形式，权限 600，存放于仓库之外）
cp /opt/n8n/.tmp-n8n.env "/backup/n8n-env-$(date +%F)"
```

### 4.2 升级

```bash
cd /opt/n8n
# 1) 先备份（见 4.1）
# 2) 换 tag 并重建
sed -i 's/^N8N_IMAGE=.*/N8N_IMAGE=n8nio\/n8n:<新版本>/' .tmp-n8n.env
docker compose pull && docker compose up -d
# 3) 验证健康与版本（启动日志打印 Version）
```

大版本跳跃前在测试实例验证；数据库迁移由 n8n 自动完成，**迁移不可逆**，故必须先备份。

### 4.3 遗留卷清理（先确认，再动手）

现场常出现历史部署留下的孤儿卷（同前缀但无容器引用）：

```bash
docker volume ls -qf dangling=true
docker volume inspect <卷名>        # 看 Mountpoint 与内容，确认是否为空/是否在用
```

> 删除卷属破坏性操作：**必须逐项向用户确认**，禁止用 `docker volume prune` 批量清理。

---

## 5. 卸载（谨慎）

```bash
cd /opt/n8n
docker compose down                      # 删容器与网络，保留 n8n_data 卷
docker volume rm n8n_data                # 不可逆：先备份并经用户确认
rm -rf /opt/n8n                          # 含 .tmp-n8n.env，一并确认
```

---

## 6. Agent 注意事项

- **健康检查地址**必须 `127.0.0.1`；沿用 `localhost` 会在该镜像上产生长期假 `unhealthy`。
- **加密密钥是资产**：变更/丢失会让所有已保存凭据作废；不要把密钥写进仓库或对话。
- **不要清空或重建 `n8n_data` 卷**来「修」问题；先备份并与用户确认。
- **危险操作必须确认**：`docker compose down -v`、`docker volume rm/prune`、改绑定地址为 `0.0.0.0`。
- **失败即停**：启动异常先看 `docker logs --tail 100 n8n`（常见为端口冲突、密钥格式、磁盘满），不盲目重试。
- **每完成一章**向用户汇报当前状态与下一步计划。

---

## 附录 A · 命令速查

| 目的 | 命令 |
| --- | --- |
| 启动 | `cd /opt/n8n && set -a; . ./.tmp-n8n.env; set +a; docker compose up -d` |
| 状态 | `docker compose -f /opt/n8n/docker-compose.yml ps` |
| 健康 | `docker inspect -f '{{.State.Health.Status}}' n8n` |
| 健康端点 | `curl -fsS http://${HOST_IP}:${N8N_HTTP_PORT}/healthz` |
| 日志 | `docker logs --tail 100 n8n` |
| 备份数据 | `docker compose -f /opt/n8n/docker-compose.yml cp n8n:/home/node/.n8n /backup/n8n-data-$(date +%F)` |
| 生成新密钥 | `openssl rand -hex 32` |

## 附录 B · 常见问题

**Q1：容器一直 `unhealthy`，但网页能打开？**
现场根因：healthcheck 探 `http://localhost:5678/healthz`，而镜像 `/etc/hosts` 无 `localhost` 条目，wget 落到 IPv6 `::1`（n8n 只监听 `0.0.0.0:5678`）→ 连接被拒。改为 `127.0.0.1` 后恢复 `healthy`。

**Q2：启动日志提示 `WEBHOOK_URL` 已弃用？**
改用 `N8N_WEBHOOK_URL`，语义相同（同时覆盖测试与正式 Webhook 基址）。

**Q3：启动日志提示 `N8N_RUNNERS_MODE` internal 将移除？**
当前 internal 仍可用，属弃用预告。若要外置任务运行器，需额外启动 runner 进程并共享 `N8N_RUNNERS_AUTH_TOKEN`（具体 compose 片段以该版本 n8n 官方部署文档为准，**待核实**）。

**Q4：登录后 Cookie 丢失 / 反复跳登录？**
纯 HTTP 部署时 `N8N_SECURE_COOKIE` 必须为 `false`；若已套 HTTPS 则应为 `true`。

**Q5：换机器恢复后所有凭据报错？**
缺少原 `N8N_ENCRYPTION_KEY`。恢复时必须同时提供备份的数据库与密钥文件，二者缺一不可。
