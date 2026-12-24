# 09 · Samba AD DC（单台轻量 AD 域控，容器化）

> **所属**：`labs/` 实验环境部署 · **前置**：通用环境准备（Docker / 目录规范）见 `00-prerequisites.md`
> **适用**：Ubuntu 20.04 / 22.04 / 24.04（x86_64）· Docker ≥ 24 · **端口**：53 / 88 / 135 / 139 / 389 / 445 / 464 / 636
> **定位**：嵌套虚拟化不可用（如 VMware guest）时，替代 GOAD 全量的**最小 AD 环境**——单台域控即可练 Kerberoasting / AS-REP / ACL / 委派等手法。GOAD 全量方案见其[官方文档](https://orange-cyberdefense.github.io/GOAD/)。

- **来源**：Samba 官方 AD DC 能力（`samba-tool domain provision`）；容器化实践参考 [wiki.samba.org](https://wiki.samba.org)、社区实现 [guptamp/docker-samba-ad-dc](https://github.com/guptamp/docker-samba-ad-dc)、[helgeklein/samba-docker-home-server](https://github.com/helgeklein/samba-docker-home-server)
- **实测环境**：Ubuntu 24.04.2 · Docker 29.10.2 · Samba 4.19.5-Ubuntu（2026-12-24 于 192.168.40.185 落地验证）
- **资源占用**：内存 < 1 GB、磁盘 < 5 GB，几乎无负担；宿主剩余负载可忽略

> **边界（先读）**：Samba AD DC **不是 Windows Server**——ADCS（证书服务）、部分 GPO 攻击面、Zerologon 等系统级漏洞**无法复现**（ADCS ESC 系列需要真 Windows）。本环境仅供隔离内网练习，勿暴露公网。

## 1. 参数区

部署目录：`LAB_ROOT=/opt/security-labs/ad-dc`（与 labs 体系一致，可改）。

`.env`（权限 600，**不得提交到任何仓库**）：

```bash
# Samba AD DC parameters & credentials
REALM=ADLAB.LAN              # Kerberos realm / DNS zone（建议自有域名子域或 .lan/.internal；避开 .local 防 mDNS 冲突）
DOMAIN=ADLAB                 # NetBIOS 短域名（大写）
DC_HOSTNAME=DC01             # 域控主机名
HOST_IP=192.168.40.185       # 域控对外 IP（静态！DHCP 变动会导致 DNS/Kerberos 失效）
DNS_FORWARDER=223.5.5.5      # 外部解析转发器
ADMIN_PASS=<ADMIN_PASSWORD>  # Domain Administrator 初始密码
```

| 变量 | 必改 | 说明 |
|---|---|---|
| `REALM` / `DOMAIN` | 建议 | 命名保持全大写一致；`DOMAIN` 取 `REALM` 首段 |
| `DC_HOSTNAME` | 可选 | 默认 `DC01` |
| `HOST_IP` | **必改** | 目标机静态 IP；自动获取：`hostname -I \| awk '{print $1}'` |
| `DNS_FORWARDER` | 可选 | 内网 DNS 或公共 DNS |
| `ADMIN_PASS` | **必改** | 复杂度：大写 + 小写 + 数字（≥3 类）；生成：`openssl rand -base64 18` 或 `python3 -c "import secrets;print(secrets.token_urlsafe(24))"` |

**换机复用只需改**：`HOST_IP`、`REALM`/`DOMAIN`、`DNS_FORWARDER`，然后重新 provision（清卷）。

## 2. 前置检查

```bash
# a) Docker 就绪，且已配国内镜像加速（拉基础镜像用），检查：
docker version --format '{{.Server.Version}}'; cat /etc/docker/daemon.json | grep -A5 registry-mirrors

# b) 端口无冲突（88/135/139/389/445/464/636 应为空；53 被 systemd-resolved 占用 loopback 不影响，容器只绑 HOST_IP）
ss -ltnp | grep -E ':(53|88|135|139|389|445|464|636)\b'

# c) 时间同步（Kerberos 容忍 ±5 分钟）
timedatectl | grep -E 'synchronized|Time zone'

# d) 目标为静态 IP；建议写入 netplan/NetworkManager 固化
ip -4 addr show scope global | grep inet
```

## 3. 执行（幂等）

目录结构：

```
$LAB_ROOT/
├── Dockerfile
├── entrypoint.sh          # 首次启动自动 provision，随后台运行 samba
├── docker-compose.yml
├── .env                   # 600, 占位符配置
├── data/                  # 卷：/var/lib/samba（AD 库，重建容器不丢）
└── conf/                  # 卷：/etc/samba（smb.conf）
```

**Dockerfile**

```dockerfile
FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive

# 注意：Ubuntu 把 AD 组件拆包，必须同时装 samba-ad-dc（含 LDB/dsdb 模块）与
# samba-ad-provision（schema/setup 文件），缺任一个 provision 都会失败。
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      samba-ad-dc \
      samba-ad-provision \
      krb5-user \
      ldap-utils \
      dnsutils \
      ca-certificates \
 && rm -rf /var/lib/apt/lists/*

COPY entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod +x /usr/local/bin/entrypoint.sh

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
```

**entrypoint.sh**

```bash
#!/usr/bin/env bash
# Samba AD DC container entrypoint: provision on first boot, write krb5.conf, run foreground.
set -euo pipefail

DATA=/var/lib/samba

if [ ! -f "${DATA}/private/secrets.ldb" ]; then
    echo "[entrypoint] no AD database found -> provisioning ${REALM} (${DOMAIN}) as ${DC_HOSTNAME} on ${HOST_IP}"
    samba-tool domain provision \
        --server-role=dc \
        --use-rfc2307 \
        --dns-backend=SAMBA_INTERNAL \
        --realm="${REALM}" \
        --domain="${DOMAIN}" \
        --host-name="${DC_HOSTNAME}" \
        --host-ip="${HOST_IP}" \
        --adminpass="${ADMIN_PASS}" \
        --option="interfaces=${HOST_IP}" \
        --option="bind interfaces only=yes" \
        --option="dns forwarder=${DNS_FORWARDER}"
    echo "[entrypoint] provision finished"
else
    echo "[entrypoint] existing AD database found -> skip provision"
fi

# Kerberos 客户端配置：KDC/admin_server 固定为 HOST_IP，避免 host 网络下
# 容器沿用宿主 resolver 解析不到 AD 区（kinit: Cannot find KDC for realm）。
cat > /etc/krb5.conf <<EOF
[libdefaults]
    default_realm = ${REALM}
    dns_lookup_realm = false
    dns_lookup_kdc = false

[realms]
    ${REALM} = {
        kdc = ${HOST_IP}
        admin_server = ${HOST_IP}
        default_domain = $(echo "${REALM}" | tr '[:upper:]' '[:lower:]')
    }

[domain_realm]
    .$(echo "${REALM}" | tr '[:upper:]' '[:lower:]') = ${REALM}
    $(echo "${REALM}" | tr '[:upper:]' '[:lower:]') = ${REALM}
EOF

echo "[entrypoint] starting samba in foreground"
exec samba -F -i
```

**docker-compose.yml**

```yaml
services:
  ad-dc:
    build: .
    image: samba-ad-dc:local
    container_name: samba-ad-dc
    network_mode: host
    privileged: true        # 必需：provision 阶段经本地 smbd 打 SYSVOL NT ACL 需特权通道
    restart: unless-stopped
    env_file: .env
    volumes:
      - ./data:/var/lib/samba
      - ./conf:/etc/samba
```

**部署命令**

```bash
mkdir -p "$LAB_ROOT" && cd "$LAB_ROOT"
# 写入上述 4 个文件（.env 换行必须为 LF；Windows 编辑过则执行：sed -i 's/\r$//' .env）
chmod 600 .env
docker compose build
docker compose up -d
docker compose ps          # 期望：Up，不再 Restarting
docker logs --tail 20 samba-ad-dc
```

## 4. 验证清单

```bash
cd "$LAB_ROOT"; set -a; . ./.env; set +a

docker exec samba-ad-dc samba-tool user list        # Administrator / krbtgt / Guest
docker exec samba-ad-dc samba-tool group list       # 内置组齐全 = 域数据完整
docker exec samba-ad-dc samba-tool domain info "$HOST_IP"

# Kerberos：密码经 stdin 传入
docker exec -e P="$ADMIN_PASS" samba-ad-dc bash -c \
  'printf "%s\n" "$P" | kinit administrator@'"$REALM"' && klist'

# DNS：AD SRV 记录 + 外部转发
docker exec samba-ad-dc dig @"$HOST_IP" _ldap._tcp.$(echo "$REALM" | tr '[:upper:]' '[:lower:]') SRV +short
docker exec samba-ad-dc dig @"$HOST_IP" github.com +short

# LDAP：AD 默认要求传输加密，简单绑定被拒是预期；用 LDAPS
docker exec -e P="$ADMIN_PASS" -e LDAPTLS_REQCERT=never samba-ad-dc bash -c \
  'ldapsearch -H ldaps://'"$HOST_IP"' -x -D "CN=Administrator,CN=Users,DC='"${DOMAIN,,}"',DC=lan" -w "$P" -s base dn'
```

**客户端加域**：网卡 DNS 指向 `HOST_IP` → Windows「加入域」输入 `REALM`（如 `adlab.lan`）→ 用 `DOMAIN\Administrator`；Linux 可用 `realm join` / `adcli`。SMB 共享（445）从外部访问 `\\HOST_IP` 验证（容器内未装 samba-client，无需在镜像内验证 SMB）。

## 5. 排障

| 现象 | 原因 / 处理 |
|---|---|
| provision 报 `File [...ad-schema...] not found` | 缺 `samba-ad-provision` 包 → 补装后重建 |
| provision 报 `Module [samba_secrets] not found` | 缺 LDB 模块 → 确认装了 `samba-ad-dc`（而非裸 `samba`） |
| provision 到 SYSVOL ACL 报 `NT_STATUS_ACCESS_DENIED` | 容器非特权 → compose 设 `privileged: true` 重建 |
| 容器反复 `Restarting` | `docker logs samba-ad-dc` 看 provision 段；多为上述包/权限问题，修复后**清卷重来**（见下） |
| provision 中断后重启一直 `failed to prime database` | `secrets.ldb` 已存在但库不完整，幂等判断会跳过 provision。处理：`docker compose down && mv data data.bad && mv conf conf.bad && mkdir data conf && docker compose up -d` |
| `kinit: Cannot find KDC for realm` | krb5.conf 的 kdc 未固定/错误 → 确认 entrypoint 已写 krb5.conf、`.env` 的 `HOST_IP` 正确 |
| `ldap_bind: Strong(er) authentication required` | AD 默认策略（预期）→ 用 `ldaps://` 或先 `kinit` 走 GSSAPI |
| 认证报密码错（`data 52e`）而 `.env` 看似正确 | **CRLF 陷阱**：Windows 编辑的 `.env` 行尾 `\r` 混入值里 → `sed -i 's/\r$//' .env`，并清卷重新 provision |
| 日志刷 `samba_dnsupdate: Record already exists` | 正常噪声：provision 已建记录，启动重复注册被拒，无需处理 |
| Kerberos 报时钟偏差 | 宿主 `timedatectl` 未同步 → 开 NTP；容器与宿主同 clock |

## 6. 维护

```bash
# 修改管理员密码（交互式，容器内执行）
docker exec -it samba-ad-dc samba-tool user setpassword administrator

# 备份 / 恢复（停容器后打包卷即可）
docker compose down && tar czf ad-dc-backup.tgz data conf && docker compose up -d

# 彻底重建域（清数据，谨慎：域内对象全丢）
docker compose down && mv data data.old-$(date +%F) && mv conf conf.old-$(date +%F) \
  && mkdir data conf && docker compose up -d

# 卸载
docker compose down && cd .. && mv "$LAB_ROOT" "$LAB_ROOT.unused"
```

## 7. 复用 Checklist（搬到新主机）

1. 新机器满足第 2 节前置（Docker、端口、时间、静态 IP）。
2. 复制 4 个文件到新 `$LAB_ROOT`；改 `.env` 的 `HOST_IP` / `REALM` / `DOMAIN` / `DNS_FORWARDER` / `ADMIN_PASS`，确保 LF 换行。
3. `docker compose build && docker compose up -d`，跑第 4 节验证。
4. 验证通过后，把该主机的 IP/域名登记到本文档副本或运维台账。

## 8. 参考资料

- [Source: https://orange-cyberdefense.github.io/GOAD/installation/linux/, 2026] — GOAD 官方：lab 规模（GOAD 5 VM / Light 3 / MINILAB 2）与资源基线（GOAD ≥24GB RAM、总磁盘 ~115GB），作为"何时该上真 Windows 靶场"的对照
- [Source: https://www.samba.org/samba/docs/current/man-html/samba-tool.8.html, 2026] — `samba-tool` 官方手册
- [Source: https://wiki.samba.org, 2026] — Samba Wiki（AD DC 运维、容器化注意事项）
- [Source: https://github.com/guptamp/docker-samba-ad-dc, 2014] / [Source: https://github.com/helgeklein/samba-docker-home-server, 2026] — 容器化 AD DC 社区实现（privileged、bind mount 卷的通行做法）
