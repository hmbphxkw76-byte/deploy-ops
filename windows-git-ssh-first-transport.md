# windows-git-ssh-first-transport — Git 传输策略：SSH 优先 / HTTPS 兜底 / 双失败即停

> 适用：Windows（git bash / PowerShell）· 以 github.com 为例，其他 Git 托管按同型改写
> 动机：HTTPS 通道依赖本地 HTTP 代理（存在 502 瞬断）；SSH 直连不经代理，传输稳定性显著更高。
> 来源：2027-01-01 redteam-forge 仓库实弹落地验证（GIT_TRACE 实证 + 双通道回退实测）。

## 一、参数区

| 参数 | 值 | 说明 |
| --- | --- | --- |
| SSH 密钥 | `~/.ssh/id_ed25519` | Ed25519；无则按 §三 步骤 1 生成 |
| SSH 主路 | `git@github.com:22` | 默认端口 |
| SSH 备路 | `ssh.github.com:443` | 22 端口被防火墙封锁时的备路 |
| 传输改写键 | `url.ssh://git@github.com/.insteadOf = https://github.com/` | 全局 + 项目双层写入 |
| HTTPS 兜底 | 命令级 `-c` 覆盖 | 不回写持久配置 |
| 失败纪律 | 双失败即停 | 禁止重试循环 |

## 二、前置检查（逐项跑，任何一步异常先处置再继续）

```bash
# 1. SSH 密钥在位性
ls ~/.ssh/id_ed25519 ~/.ssh/id_ed25519.pub

# 2. SSH 主路认证（期望输出 Hi <username>!）
ssh -T git@github.com

# 3. SSH 443 备路认证
ssh -T -p 443 git@ssh.github.com

# 4. 当前 insteadOf 状态（应为空；非空则已配置过，跳过 §三 步骤 3）
git config --global --get-regexp "url\."
git config --local  --get-regexp "url\."

# 5. 当前 remote 形态（HTTPS 型 URL 即可，本手册不改 remote URL）
git remote get-url origin
```

## 三、幂等执行步骤（重复运行安全：先查后写）

### 1. 生成 SSH 密钥（仅当 §二-1 缺失时）

```bash
ssh-keygen -t ed25519 -C "your_email@example.com" -f ~/.ssh/id_ed25519 -N ""
```

公钥注册到 GitHub：复制 `~/.ssh/id_ed25519.pub` 内容 → GitHub → Settings → SSH and GPG keys → New SSH key。或走 API（需 token）：

```bash
TOKEN=$(git credential fill <<< $'protocol=https\nhost=github.com\n' | grep ^password= | cut -d= -f2)
curl -s -X POST -H "Authorization: token $TOKEN" \
  https://api.github.com/user/keys \
  -d "{\"title\":\"$(hostname)\",\"key\":\"$(cat ~/.ssh/id_ed25519.pub)\"}"
```

> 私钥永不外传；token 不落盘、不写入任何文档。

### 2. 配置 443 备路（可选，22 端口不稳时启用）

写入 `~/.ssh/config`：

```
Host github.com
  HostName ssh.github.com
  Port 443
  User git
```

### 3. 写入 SSH 优先传输改写（全局 + 项目双层）

```bash
# 全局（本机全部仓库）
git config --global url."ssh://git@github.com/".insteadOf "https://github.com/"

# 项目（在目标仓库根执行；项目层显式保障，不依赖全局态）
git config --local url."ssh://git@github.com/".insteadOf "https://github.com/"
```

### 4. HTTPS 兜底（仅 SSH 失败时，单次调用级覆盖）

```bash
git -c url."https://github.com/".insteadOf="ssh://git@github.com/" push origin <branch>
```

> 兜底是单次命令级覆盖，**不回写任何持久配置**；下一次操作仍默认 SSH 优先。

### 5. 双失败即停纪律

SSH 与 HTTPS 都失败时：**停止操作并报告**，禁止进入重试循环（代理 502 瞬断等网络故障应等待恢复后人工重发，脚本化重试会放大半提交状态风险）。

## 四、验证部署

```bash
# 1. 配置双层在位
git config --global --get-regexp "url\."   # 期望含 url.ssh://git@github.com/.insteadof
git config --local  --get-regexp "url\."   # 项目内执行，期望同上

# 2. SSH 传输实弹（trace 可见 ssh run_command 且 rc=0）
GIT_TRACE=1 git ls-remote origin HEAD

# 3. HTTPS 兜底路径可达
git -c url."https://github.com/".insteadOf="ssh://git@github.com/" ls-remote origin HEAD
```

## 五、Agent 注意事项

- **优先级固定**：SSH 优先为持久默认，跨会话生效；不得改回 HTTPS 优先，不得删除 insteadOf 改写。
- **兜底纪律**：HTTPS 仅作 SSH 失败后的单次回退；双失败即停并上报，不重试循环。
- **凭据保护**：SSH 私钥、GitHub token 不写入仓库、文档、日志；`.tmp-*` 文件不入库。
- **零副作用**：本手册只改 git 传输层（insteadOf），不触 remote URL 形态、分支保护、CI 配置与工作树。
- **排障入口**：SSH 认证失败先跑 `ssh -T git@github.com`；443 备路用 `ssh -T -p 443 git@ssh.github.com`；GitHub 不提供 shell，`Hi <username>!` 即为认证成功。

## 六、关联手册

- [windows-github-push.md](windows-github-push.md) — 推送多通道轮询（git shim SSH:22 → SSH:443 → HTTPS 逐级降级）：本手册管**持久传输策略**，该手册管**单次推送的多通道轮询执行器**，两者互补。
