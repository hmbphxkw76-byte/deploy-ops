# Langflow 部署手册 — Linux（供 AI IDE / Agent 执行）

## 文档说明

本文档面向任意 AI IDE 或 AI Agent（如 Trae、Qoder、WorkBuddy 等），用于在 **Linux（默认 Ubuntu 24.04 + Docker CE + Compose v2）** 上以 Docker Compose 部署 Langflow（低代码 LLM 编排），并给出局域网访问、**数据持久化**与验证的最佳实践。

Agent 应按「参数区 → 前置检查 → 幂等执行 → 验证部署」的模式逐步操作；各步骤幂等，已完成的内容会自动跳过。镜像加速配置见 [linux-docker.md](linux-docker.md) 第 2.2 章。

**凭据纪律**：超级用户口令只写入本机 `.tmp-*` 文件（不入库、不进仓库），compose 用 `${VAR}` 引用。

> **实测基线（2026-12-02，Ubuntu 24.04.4 + Docker 29.10.1 + Compose v5.8.1）**
> - 镜像 `langflowai/langflow:1.13.4`，容器 `HOME=/app/data`，**真实数据目录是 `/app/data`**（不是 `/app/langflow`）。
> - 镜像**自带预置库** `/app/.venv/lib/python3.14/site-packages/langflow/langflow.db`（含默认 `admin`），位于镜像层内 → 重建容器即丢失，**必须把数据库指向持久卷**。
> - 现场按旧写法把卷挂在 `/app/langflow` 时，卷始终为空：数据其实写在容器可写层，重启即失。本手册已修正。

---

## 0. 参数区（执行前由用户确认或使用默认值）

| 参数 | 默认值 | 说明 |
| --- | --- | --- |
| `HOST_IP` | **必填** | 宿主机对局域网的 IP；端口只绑该 IP |
| `LANGFLOW_PORT` | `7860` | 对外端口，部署前须确认空闲 |
| `LANGFLOW_IMAGE` | `langflowai/langflow:1.13.4` | **固定 tag，禁用 `:latest`** |
| `DATA_VOLUME` | `langflow_data` | 命名卷，挂在容器 `/app/data` |
| `LANGFLOW_DATABASE_URL` | `sqlite:////app/data/langflow.db` | 数据库落在持久卷；换 Postgres 时改用对应 DSN |
| `LANGFLOW_SUPERUSER` | `admin` | 首个超级用户名 |
| `LANGFLOW_SUPERUSER_PASSWORD` | **必填（强口令）** | 仅写入 `.tmp-langflow.env` |
| `TZ` | `Asia/Shanghai` | 时区 |

---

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
ss -lntpd | grep -E ':7860\b' || echo '7860 空闲'
docker ps -a --filter name=langflow --format '{{.Names}} {{.Status}}'
docker volume ls | grep -E 'langflow' || echo '无 langflow 卷'
ls -la /opt/langflow 2>/dev/null || echo '无本地目录'
```

### 1.3 现状差距（对照现场，逐项核对）

| 缺口 | 风险 | 本手册做法 |
| --- | --- | --- |
| 卷挂在 `/app/langflow`，而 1.13.x 数据写在 `/app/data` | 数据不持久化，重建即丢 | 挂 `/app/data`（§2） |
| 未指定 `LANGFLOW_DATABASE_URL` | 沿用镜像预置库（在包目录内，易失），且预置 `admin` 会让环境变量口令**不生效** | 显式指向持久卷（§2） |
| 端口绑 `0.0.0.0` | 暴露面最大化 | 只绑 `HOST_IP` |
| 首启就绪慢仍用短 `start_period` | 健康状态长期 `starting`，被误判为故障 | `start_period: 180s` |
| 明文口令留在目录文件里 | 凭据随目录扩散 | 只留 `.tmp-*`，见 §2 Step 1 |

> 现场若已存在旧容器/卷，先用 `docker inspect` 溯源再决定迁移或重建，**不要直接删除数据**。

---

## 2. 幂等执行步骤

### Step 1 · 生成凭据与参数文件

```bash
mkdir -p /opt/langflow
cat > /opt/langflow/.tmp-langflow.env <<'ENV'
HOST_IP=__填写宿主机局域网IP__
LANGFLOW_PORT=7860
LANGFLOW_IMAGE=langflowai/langflow:1.13.4
LANGFLOW_SUPERUSER=admin
LANGFLOW_SUPERUSER_PASSWORD=__填写强口令__
TZ=Asia/Shanghai
ENV
chmod 600 /opt/langflow/.tmp-langflow.env
```

> `__填写…__` 为占位符。仓库根 [.gitignore](.gitignore) 当前仅忽略 `.tmp-*.yaml` 与 `.tmp/`；`.tmp-langflow.env` 若可能进入任何版本库，请先补 `.tmp-*` 规则或改用 `.tmp/langflow.env`。

### Step 2 · compose 文件

```bash
cat > /opt/langflow/docker-compose.yml <<'YAML'
services:
  langflow:
    image: ${LANGFLOW_IMAGE}
    container_name: langflow
    restart: unless-stopped
    ports:
      # 只绑业务网卡 IP，不对 0.0.0.0 暴露
      - "${HOST_IP}:${LANGFLOW_PORT}:7860"
    environment:
      TZ: ${TZ}
      LANGFLOW_HOST: 0.0.0.0          # 容器内监听全地址，对外由端口绑定收敛
      LANGFLOW_PORT: 7860
      # 关键：把数据库放到持久卷，避免使用镜像自带的易失预置库
      LANGFLOW_DATABASE_URL: sqlite:////app/data/langflow.db
      # 首次启动按此创建超级用户（语义见 Step 4）
      LANGFLOW_SUPERUSER: ${LANGFLOW_SUPERUSER}
      LANGFLOW_SUPERUSER_PASSWORD: ${LANGFLOW_SUPERUSER_PASSWORD}
      LANGFLOW_AUTO_LOGIN: "false"     # 禁止免密自动登录
    volumes:
      - langflow_data:/app/data        # HOME 与数据库都在这里
    healthcheck:
      test: ["CMD-SHELL", "python -c \"import urllib.request;urllib.request.urlopen('http://127.0.0.1:7860/health_check')\""]
      interval: 30s
      timeout: 15s
      retries: 3
      start_period: 180s               # 首启要建组件索引/迁移数据库，给足时间

volumes:
  langflow_data:
    name: langflow_data
    external: true                     # 复用既有命名卷（全新环境改为 langflow_data: 即可）
YAML
```

**关键配置说明**

| 配置 | 作用 |
| --- | --- |
| `langflow_data:/app/data` | 1.13.x 的 `HOME` 与全部数据（含 `.langflow/`、知识库）；挂错目录等于没做持久化 |
| `LANGFLOW_DATABASE_URL` | 数据库位置；不设置会用镜像包目录里的预置库（易失，且其中的预置 `admin` 会让下面的口令变量失效） |
| `LANGFLOW_SUPERUSER*` | 仅在**用户不存在**或该用户仍是默认口令时生效；已存在且口令不同则保留原口令 |
| `LANGFLOW_AUTO_LOGIN=false` | 关闭自动登录，强制每次认证 |
| `external: true` | 复用服务器上已有的同名卷，避免产生孤儿卷；**全新主机**请删掉这两行改用 `langflow_data:` |

### Step 3 · 启动

```bash
cd /opt/langflow
set -a; . ./.tmp-langflow.env; set +a
docker compose up -d
docker compose ps

for i in $(seq 1 60); do
  [ "$(docker inspect -f '{{.State.Health.Status}}' langflow 2>/dev/null)" = "healthy" ] && break
  sleep 5
done
docker inspect -f '{{.State.Health.Status}}' langflow     # 期望 healthy
```

### Step 4 · 超级用户与加固

- 首次启动按 `LANGFLOW_SUPERUSER` / `LANGFLOW_SUPERUSER_PASSWORD` 自动创建超级用户。
- **若登录提示口令不符**：说明该用户名已存在且口令被改过（环境变量不会覆盖既有口令）。二选一：
  - 用 CLI 重建：`docker exec langflow langflow superuser --username "${LANGFLOW_SUPERUSER}" --password '<新口令>'`；
  - 备份后清空持久卷再重建（**破坏性，需用户确认**）。
- 登录后立即改密；为团队成员建独立账号并按需授权。
- 编排内容可能含 API Key / 模型凭据：数据在卷中，**备份与访问控制同等重要**；含凭据的流程导出不要进公开仓库。
- 需要 HTTPS 时在前面加反向代理（思路同 [kubernetes-ingress-cert-manager.md](kubernetes-ingress-cert-manager.md)）。

---

## 3. 验证部署

```bash
# 1) 版本（期望 JSON 内含 version / main_version）
curl -fsS "http://${HOST_IP}:${LANGFLOW_PORT}/api/v1/version"; echo

# 2) 健康端点（期望 200）
curl -s -o /dev/null -w 'health:%{http_code}\n' "http://${HOST_IP}:${LANGFLOW_PORT}/health_check"

# 3) 端口归属（只绑 HOST_IP）
ss -lntp | grep ":${LANGFLOW_PORT}\b"

# 4) 健康状态与数据落点
docker inspect -f '{{.State.Health.Status}}' langflow
docker inspect langflow --format '{{json .Mounts}}'

# 5) 登录链路：拿 Cookie 后 whoami（期望 200 + username=admin,is_superuser=true）
curl -s -o /dev/null -w 'login:%{http_code}\n' -X POST "http://${HOST_IP}:${LANGFLOW_PORT}/api/v1/login" \
  -H 'Content-Type: application/x-www-form-urlencoded' \
  -c /tmp/lf.cookie \
  -d "username=${LANGFLOW_SUPERUSER}&password=${LANGFLOW_SUPERUSER_PASSWORD}"
curl -s -b /tmp/lf.cookie "http://${HOST_IP}:${LANGFLOW_PORT}/api/v1/users/whoami"; echo
rm -f /tmp/lf.cookie

# 6) 数据确实落在卷里（应看到 langflow.db）
docker run --rm -v langflow_data:/d alpine:3 ls -la /d
```

> 端口绑定在 `${HOST_IP}` 上，因此 **`127.0.0.1:7860` 探测会失败**——这是预期行为，不是故障；验证一律走 `http://${HOST_IP}:...`（容器内 healthcheck 用 `127.0.0.1` 是对的，因为它在容器网络内）。
>
> 若健康检查长时间 `starting`：先看 `docker logs --tail 100 langflow`，常见为首启组件索引/数据库迁移耗时（放宽 `start_period`），或 `python` 不在 PATH（改用绝对路径 `/app/.venv/bin/python`，**待核实**）。

---

## 4. 备份与升级

```bash
cd /opt/langflow
# 备份数据库（停容器保证一致；或直接复制卷内 db 文件）
docker compose stop langflow
tar -czf "/backup/langflow-data-$(date +%F).tar.gz" -C /var/lib/docker/volumes/langflow_data/_data .
docker compose start langflow
cp /opt/langflow/.tmp-langflow.env "/backup/langflow-env-$(date +%F)"

# 升级（换 tag → 重建；升级前备份）
sed -i 's/^LANGFLOW_IMAGE=.*/LANGFLOW_IMAGE=langflowai\/langflow:<新版本>/' .tmp-langflow.env
docker compose pull && docker compose up -d
```

跨大版本升级前先确认官方迁移说明（**待核实**）；数据库结构变动可能要求手工迁移，故必须先备份。

---

## 5. 卸载（谨慎）

```bash
cd /opt/langflow
docker compose down                      # 删容器与网络，保留 langflow_data 卷
docker volume rm langflow_data            # 不可逆：先备份并经用户确认
rm -rf /opt/langflow                      # 含 .tmp-langflow.env，一并确认
```

---

## 6. Agent 注意事项

- **挂载点必须是 `/app/data`**：挂 `/app/langflow` 会让数据静默写在容器层，重启即失（现场实测教训）。
- **必须设 `LANGFLOW_DATABASE_URL`**：否则用镜像自带预置库，既不易失也绕过了你的口令设置。
- **不要动既有数据**：发现旧容器/卷/目录时先 `docker inspect` 溯源，删除与重建一律先经用户确认。
- **危险操作必须确认**：`docker compose down -v`、`docker volume rm/prune`、把绑定地址改成 `0.0.0.0`。
- **失败即停**：启动异常先看 `docker logs --tail 100 langflow`（常见为端口冲突、首启未就绪、磁盘满），不盲目重试。
- **每完成一章**向用户汇报当前状态与下一步计划。

---

## 附录 A · 命令速查

| 目的 | 命令 |
| --- | --- |
| 启动 | `cd /opt/langflow && set -a; . ./.tmp-langflow.env; set +a; docker compose up -d` |
| 状态 | `docker compose -f /opt/langflow/docker-compose.yml ps` |
| 健康 | `docker inspect -f '{{.State.Health.Status}}' langflow` |
| 健康端点 | `curl -fsS http://${HOST_IP}:${LANGFLOW_PORT}/health_check` |
| 版本 | `curl -fsS http://${HOST_IP}:${LANGFLOW_PORT}/api/v1/version` |
| 登录 | `curl -X POST http://${HOST_IP}:${LANGFLOW_PORT}/api/v1/login -d 'username=…&password=…'` |
| 建/重置超级用户 | `docker exec langflow langflow superuser --username <u> --password <p>` |
| 日志 | `docker logs --tail 100 langflow` |

## 附录 B · 常见问题

**Q1：一直 `starting`，健康检查不过？**
首启要建组件索引 + 跑数据库迁移，实测需要 1~3 分钟。先把 `start_period` 放宽到 180s 以上；仍不就绪看日志确认是否卡在下载/编译组件。

**Q2：超级用户口令不生效 / 登录报 `Incorrect username or password`？**
两个常见原因：① 卷里已有同名用户且口令被改过（环境变量不覆盖既有口令）；② 没设 `LANGFLOW_DATABASE_URL`，用了镜像预置库里的默认 `admin`。按 Step 4 处理，并确认数据库在持久卷里。

**Q3：卷是空的，数据去哪了？**
旧写法把卷挂在 `/app/langflow`，而 1.13.x 的真实数据目录是 `/app/data`（`HOME`）。改为挂 `/app/data` 并设置 `LANGFLOW_DATABASE_URL`。

**Q4：页面打不开 / 端口不通？**
多为端口绑定 IP 与访问地址不一致（只绑了 `HOST_IP`）；用 `ss -lntp` 核对，必要时改 `.tmp-langflow.env` 的 `HOST_IP` 后 `docker compose up -d`。

**Q5：流程里存的 API Key 会不会泄漏？**
Langflow 将项目与配置保存在卷内；备份文件与目录权限按敏感信息管理，含凭据的导出内容不要进公开仓库。
