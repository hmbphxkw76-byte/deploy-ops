# Portainer 部署手册 — Linux（供 AI IDE / Agent 执行）

## 文档说明

本文档面向任意 AI IDE 或 AI Agent（如 Trae、Qoder、WorkBuddy 等），用于在 **Linux（默认 Ubuntu 24.04 + Docker CE + Compose v2）** 上以 Docker Compose 部署 Portainer CE，并通过它管理本机 Docker。

Agent 应按「参数区 → 前置检查 → 幂等执行 → 验证部署」的模式逐步操作；各步骤幂等，已完成的内容会自动跳过。镜像加速配置见 [linux-docker.md](linux-docker.md) 第 2.2 章。

**凭据纪律**：真实口令只写入本机 `.tmp-*` 文件（已被 [.gitignore](.gitignore) 忽略），**不写进仓库、不写进 compose 文件**。compose 一律用 `${VAR}` 引用环境变量。

> **实测基线（2026-12-02）**：Ubuntu 24.04.4 LTS / x86_64，Docker 29.10.1 + Compose v5.8.1；Portainer 现场解析版本 **2.16.2**，HTTP 走宿主 `9999 → 容器 9000`。现场部署与最佳实践的差距见 §1.3。

---

## 0. 参数区（执行前由用户确认或使用默认值）

| 参数 | 默认值 | 说明 |
| --- | --- | --- |
| `HOST_IP` | **必填** | 宿主机对局域网提供服务的 IP；端口只绑该 IP（见 §2 说明） |
| `PORTAINER_HTTP_PORT` | `9999` | 对外 HTTP 端口，部署前须确认空闲 |
| `PORTAINER_IMAGE` | `portainer/portainer-ce:2.16.2` | **固定 tag，禁用 `:latest`**；升级前先看官方 Release Notes |
| `DATA_DIR` | `/opt/portainer/data` | 宿主数据目录（bind mount），备份与迁移友好 |
| `ADMIN_USER` | `admin` | 首个管理员用户名 |
| `ADMIN_PASSWORD` | **必填（≥12 位）** | Portainer 强制初始密码最短 12 位；仅写入 `.tmp-portainer.env` |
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
# 目标端口应为空闲
ss -tlnp | grep -E ':9999\b' || echo '9999 空闲'

# 是否已有 Portainer 容器 / 数据目录
docker ps -a --filter name=portainer --format '{{.Names}} {{.Status}}'
ls -ld /opt/portainer /opt/portainer/data 2>/dev/null || echo '无本地数据目录'
```

### 1.3 现状差距（对照现场，逐项核对）

以下为该类「一条 `docker run` 手工拉起」的部署常见缺口，本手册逐项修复：

| 缺口 | 风险 | 本手册做法 |
| --- | --- | --- |
| 镜像用 `:latest` | 重建即漂移，无法回滚 | 固定 tag 并记录 `RepoDigests` |
| 数据落在**匿名卷**（形如 64 位 hex 卷名） | 备份/迁移找不到数据、易被误删 | 改用宿主目录 bind mount |
| 明文口令存在目录文件的 `account.txt` | 凭据随目录扩散 | 只留 `.tmp-*`，见 §2 Step 1 |
| 容器内建 healthcheck 不可用（该镜像无 `sh`/`curl`） | 健康状态长期 `unhealthy` 或根本没有检查 | 改为宿主侧探测（§3） |
| 端口绑 `0.0.0.0` | 暴露面最大化 | 只绑 `HOST_IP` |
| 未做 TLS | 管理台明文传输口令 | 反代终止 TLS 或容器自带证书（§2 Step 5） |

> 现场若已存在匿名卷，先用 `docker inspect <容器> --format '{{json .Mounts}}'` 确认其内容，**确认无用后再由用户决定是否删除**，不得直接清理。

---

## 2. 幂等执行步骤

### Step 1 · 生成凭据文件（只落盘到 .tmp-*，不入库）

```bash
mkdir -p /opt/portainer
cat > /opt/portainer/.tmp-portainer.env <<'ENV'
HOST_IP=__填写宿主机局域网IP__
PORTAINER_HTTP_PORT=9999
PORTAINER_IMAGE=portainer/portainer-ce:2.16.2
DATA_DIR=/opt/portainer/data
ADMIN_USER=admin
ADMIN_PASSWORD=__填写至少12位的强口令__
TZ=Asia/Shanghai
ENV
chmod 600 /opt/portainer/.tmp-portainer.env
```

> `__填写…__` 为占位符，执行前替换为真实值。仓库根 [.gitignore](.gitignore) 当前仅忽略 `.tmp-*.yaml` 与 `.tmp/`；`.tmp-portainer.env` 若可能进入任何版本库，请先补 `.tmp-*` 规则或改用 `.tmp/portainer.env`。

### Step 2 · 目录与 compose 文件

```bash
install -d -m 0700 /opt/portainer/data

cat > /opt/portainer/docker-compose.yml <<'YAML'
services:
  portainer:
    image: ${PORTAINER_IMAGE}
    container_name: portainer
    restart: unless-stopped
    ports:
      # 只绑业务网卡 IP，不对 0.0.0.0 暴露
      - "${HOST_IP}:${PORTAINER_HTTP_PORT}:9000"
    environment:
      TZ: ${TZ}
    volumes:
      - ${DATA_DIR}:/data
      # 管理本机 Docker 必需；等同授予 Portainer root 级能力，见 §6 安全提示
      - /var/run/docker.sock:/var/run/docker.sock
YAML
```

**配置项说明**

| 配置 | 作用 |
| --- | --- |
| `image: ${PORTAINER_IMAGE}` | 固定版本 tag；`${VAR}` 来自 Step 1 的环境文件 |
| `restart: unless-stopped` | 开机自启、异常退出重启；比 `always` 更克制（手动停止后不再自启） |
| `"${HOST_IP}:9999:9000"` | 端口只绑业务 IP，避免默认对所有网卡开放 |
| `${DATA_DIR}:/data` | 设置、用户、数据库均在此，可直接整目录备份 |
| `docker.sock` 挂载 | Portainer 靠它列出/控制容器；**这是提权面，不是可选项** |

### Step 3 · 启动

```bash
cd /opt/portainer
set -a; . ./.tmp-portainer.env; set +a
docker compose up -d
docker compose ps
```

### Step 4 · 初始化管理员（无管理员时才有意义）

Portainer 首启无账号时，可用 API 预建管理员；密码最短 12 位：

```bash
curl -fsS -X POST "http://${HOST_IP}:${PORTAINER_HTTP_PORT}/api/users/admin/init" \
  -H 'Content-Type: application/json' \
  -d "{\"Username\":\"${ADMIN_USER}\",\"Password\":\"${ADMIN_PASSWORD}\"}" \
  && echo INIT_OK
```

判定：

- `INIT_OK` → 管理员已创建。
- HTTP `409` + `An administrator user already exists` → 已有管理员，改走 Web UI 登录（§3），**不要试图覆盖**。
- 连接被拒 → 看 `docker logs --tail 50 portainer`，通常是端口未映射或容器反复重启。

### Step 5 · 安全加固

```bash
# 登录后立即改密（若 Step 4 未启用），并确认版本与数据落点
curl -fsS "http://${HOST_IP}:${PORTAINER_HTTP_PORT}/api/status"
docker inspect portainer --format '{{.Config.Image}} {{json .Mounts}}'
```

- **必须修改默认/弱口令**；密码策略与 2FA 在 UI → Settings 中配置。
- **TLS**：管理台含全部 Docker 控制权，明文 HTTP 会把管理口令暴露给同网段。二选一：
  - 反向代理终止 TLS（与 [kubernetes-ingress-cert-manager.md](kubernetes-ingress-cert-manager.md) 同思路）；
  - 容器自带证书：增加 `9443:9443` 映射并通过命令行参数指定证书，具体 flag 以 `portainer --help` 输出为准（**待核实**，不同版本 flag 有差异）。
- **最小授权**：日常使用非管理员账号；Portainer 用户角色按需分配。

---

## 3. 验证部署

> 端口绑定在 `${HOST_IP}` 上：**`127.0.0.1:<端口>` 探测必然失败**，这是预期行为而非故障；
> 宿主侧验证一律用 `http://${HOST_IP}:...`。容器内 healthcheck 不受此限制（它在容器网络内）。

```bash
# 1) 版本与实例信息（期望 JSON 内含 Version）
curl -fsS "http://${HOST_IP}:${PORTAINER_HTTP_PORT}/api/status"

# 2) 端口归属正确（只绑 HOST_IP）
ss -lntp | grep ":${PORTAINER_HTTP_PORT}\b"

# 3) 数据确实落在宿主目录（期望看到 /opt/portainer/data 下的文件）
ls -la /opt/portainer/data

# 4) 管理台可登录（浏览器访问）
#    http://<HOST_IP>:9999
```

> **不做容器内 healthcheck**：该镜像内无 `sh` / `curl`（现场实测 `docker exec portainer sh` 报 `executable file not found`），内置 healthcheck 必然失败。健康检查改由 §3 的宿主侧 `curl` 与 `docker compose ps` 承担。

---

## 4. 备份与升级

```bash
# 备份（停容器保证 SQLite 一致；数据也可整目录复制）
cd /opt/portainer
docker compose stop portainer
tar -czf "/backup/portainer-data-$(date +%F).tar.gz" -C /opt/portainer data
docker compose start portainer

# 升级（固定 tag → 换 tag 后重建；升级前必须先备份）
sed -i 's/^PORTAINER_IMAGE=.*/PORTAINER_IMAGE=portainer\/portainer-ce:<新版本>/' .tmp-portainer.env
docker compose pull && docker compose up -d
```

跨版本大升级（如 2.x → 更新主版本）先在测试机验证；`/data` 结构变动不向后兼容时以官方迁移文档为准（**待核实**）。

---

## 5. 卸载（谨慎）

```bash
cd /opt/portainer
docker compose down                 # 删容器与网络，保留数据目录
rm -rf /opt/portainer               # 不可逆：删除全部设置与数据，必须先备份并经用户确认
docker rmi "${PORTAINER_IMAGE}"     # 可选：回收镜像
```

---

## 6. Agent 注意事项

- **提权告知**：Portainer + `docker.sock` 等同 root 级权限；只绑 `HOST_IP`、配置强口令与 TLS、限制用户角色，缺一项都要向用户说明风险。
- **不要动既有数据**：发现匿名卷/旧目录时先 `docker inspect` 溯源，清理与删除一律先经用户确认。
- **不做无谓变更**：`docker compose up -d` 仅在 compose 变化时重建容器；不要为「让状态好看」重启或重置服务。
- **日志定位**：启动异常看 `docker logs --tail 100 portainer`；端口不通先 `ss -lntp` 与 `docker compose ps`。
- **每完成一章**向用户汇报当前状态与下一步计划。

---

## 附录 A · 命令速查

| 目的 | 命令 |
| --- | --- |
| 启动 | `cd /opt/portainer && set -a; . ./.tmp-portainer.env; set +a; docker compose up -d` |
| 状态 | `docker compose -f /opt/portainer/docker-compose.yml ps` |
| 日志 | `docker logs --tail 100 portainer` |
| 版本 | `curl -fsS http://${HOST_IP}:${PORTAINER_HTTP_PORT}/api/status` |
| 备份 | `tar -czf /backup/portainer-data-$(date +%F).tar.gz -C /opt/portainer data` |
| 数据落点 | `docker inspect portainer --format '{{json .Mounts}}'` |

## 附录 B · 常见问题

**Q1：`/api/users/admin/init` 返回 409？**
说明已有管理员（历史部署残留）。直接浏览器登录；忘记密码需在数据目录层面处理，属破坏性操作，先与用户确认。

**Q2：容器一直 `unhealthy`？**
本手册不在容器内做 healthcheck；`docker ps` 显示 `(unhealthy)` 多为沿用旧部署的内建检查，重建为 compose 部署后消失。判断可用性以 `/api/status` 与登录页为准。

**Q3：端口 9999 被占用？**
`ss -lntp | grep 9999` 定位占用方，改 `PORTAINER_HTTP_PORT` 后同步更新访问地址与（如有）反代配置。

**Q4：换 `HOST_IP` 后打不开？**
端口只绑原 IP。要么改 `.tmp-portainer.env` 的 `HOST_IP` 并 `docker compose up -d`，要么临时改绑 `0.0.0.0`（需用户接受暴露面变大）。
