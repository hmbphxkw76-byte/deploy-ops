# Windows GitHub 推送环境：CLI / gh / GitHub Desktop 三方回退最佳实践

> 适用：Windows 10/11（实测 build 26300），Git for Windows + PowerShell 5.1/7。
> 目标：**新机器一次装好，之后 `git push` 无需思考协议与凭证**——命令行通道三级轮换 **SSH(22) → SSH(443) → HTTPS**，任一通道可用即推送成功；gh CLI 负责签发与管理 token；GitHub Desktop 作为**独立的人工兜底通道**共存。
> 配套脚本 [`scripts/github-push-setup.ps1`](scripts/github-push-setup.ps1)（幂等，可重复执行）；shim 源码快照 [`scripts/git-shim/`](scripts/git-shim/)。
>
> 已通过版本（本机实测，2026-12-30）：Git **2.55.0.windows.5**（winget 最新 2.56.1.2）、GitHub CLI **2.103.3**（最新 2.108.0）、Git LFS **3.7.1**（最新 3.8.1）、Git Credential Manager **2.9.1**、GitHub Desktop **4.0.1**（内置 git 2.56.1.windows.1）、GnuPG 2.4.9。账号 `hmbphxkw76-byte`。

---

## 0. 参数区

| 参数 | 本机默认值 | 说明 |
| --- | --- | --- |
| `GIT_SHIM_DIR` | `%USERPROFILE%\.git-shim` | shim 目录；Machine PATH 首位指向它 |
| `REAL_GIT` | `C:\Program Files\Git\cmd\git.exe` | 由 `.git-shim\real-git.path` 记录，供 shim 回调真实 git |
| `GIT_NAME` / `GIT_EMAIL` | `hmbphxkw76-byte` / `hmbphxkw76@privaterelay.appleid.com` | 提交身份 |
| `SSH_KEY` | `%USERPROFILE%\.ssh\id_ed25519` | ED25519，指纹 `SHA256:krfafNGILtvWSA3mhjoYx+y9j9zT3CgAo+mPzrrnWEU` |
| `GH_CONFIG` | `%APPDATA%\GitHub CLI\` | `config.yml` + `hosts.yml` |
| `GIT_SHIM_FIRST` | 未设（等价 `ssh`） | `ssh` \| `https`，首选通道 |
| `GIT_SHIM_DISABLE` | 未设 | 置 `1` 时 shim 完全透传原生 git（逃生开关） |

执行前只需确认 `GIT_NAME`/`GIT_EMAIL`（换新机器若邮箱变了才需要改）。

---

## 1. 结论：三方是怎么 fall back 的

先给结论，再讲配置。三条通道**共享同一个 GitHub 账号和同一个 Windows 凭据库，但协议路径彼此独立**：

```mermaid
flowchart TD
    A["git push / pull / ls-remote<br/>（PowerShell / cmd / IDE 终端）"] --> B{"PATH 解析到 .git-shim/git.cmd"}
    B --> C["git-fallback.ps1<br/>按顺序尝试三条通道"]
    C --> D1["① SSH:22<br/>改写为 git@github.com:"]
    D1 -->|成功| OK(["退出码 0"])
    D1 -->|失败且命中通道正则| D2["② SSH:443<br/>改写为 git@ssh.github.com:<br/>+ ssh -p 443"]
    D2 -->|成功| OK
    D2 -->|失败且命中通道正则| D3["③ HTTPS<br/>改写回 https:// + GCM token"]
    D3 -->|成功| OK
    D3 -->|失败| G["停止并报错（exit≠0）<br/>提示改用 Desktop / GIT_SHIM_DISABLE=1"]
    H["gh CLI"] --> I["gh auth login<br/>token 写入 Windows 凭据库"]
    I --> D3
    J["GitHub Desktop<br/>（无命令行接口）"] --> K["内置 dugite git + 自带 GCM<br/>仅 HTTPS，作人工兜底"]
    K -.->|CLI 全失败时人工接管| OK
```

### 1.1 四个层次

| 层 | 谁负责 | 机制 | 失败后果 |
| --- | --- | --- | --- |
| ① 通道轮换 | `~/.git-shim/git-fallback.ps1` | 依次尝试 SSH(22) → SSH(443) → HTTPS；每步用一组 `-c` 配置做 URL 改写（443 那一步额外设 `core.sshCommand=ssh -p 443`） | 三步都失败即停（实测 exit=128），并打印绕过提示 |
| ② HTTPS 凭证 | Git Credential Manager（系统级 `credential.helper=manager`） | 从 Windows 凭据管理器取 token；token 由 `gh auth login` 写入、`gh auth setup-git` 桥接 | token 失效则 HTTPS 也失败 → 整体停止 |
| ③ SSH 凭证 | `~/.ssh/id_ed25519` | ssh 客户端直接读默认私钥文件（**不依赖 ssh-agent**） | 密钥未登记/被拒 → 判定失败 → 回退 HTTPS |
| ④ 桌面通道 | GitHub Desktop 内置 git | 自带 dugite 与 `git-credential-manager.exe`，只走 HTTPS | 与 CLI 通道互不影响 |

### 1.2 关键行为（均已实测）

- 轮换触发条件不止「网络不通」：脚本的正则同时覆盖 `could not resolve`、`connection refused/timed out`、`permission denied (publickey)`、`host key verification`、`authentication failed`、`repository not found`、`ssl/tls/proxy`、`broken pipe` 等。**所以某一级认证失败也会继续降级到下一级**，任一级成功则整体成功。
- 每一步都会打印降级原因，便于定位到底走了哪条路：`[git-shim] SSH(22) 不可用，改用 SSH(443) 重试…`、`[git-shim] SSH(443) 不可用，改用 HTTPS 重试…`。
- 第二级 SSH(443) 依赖 `~/.ssh/known_hosts` 中的 `[ssh.github.com]:443` 条目（GitHub 官方说明其与 github.com 共用同一 host key）。缺失会报 `Host key verification failed`，虽仍会降到 HTTPS，但 SSH 通道等于只剩 22 一条。安装脚本会自动补齐。
- 非本地错误（如 `fatal: not a git repository`）**不会**触发回退，直接透传退出码，避免误伤。
- 三步失败的终态消息：`[git-shim] 全通道不可用（SSH(22) → SSH(443) → HTTPS）：已停止，等下一次再试（临时绕过：GIT_SHIM_DISABLE=1）。`
- 逃生开关：`GIT_SHIM_FIRST=https` 反转为 **HTTPS → SSH(443) → SSH(22)**；`GIT_SHIM_DISABLE=1` 全程原生 git。
- **优先级总结**：CLI = `shim(SSH:22 → SSH:443 → HTTPS)`；Desktop = `内置 git → 自带 GCM`（HTTPS only，不进 shim，也无法被脚本调用）。二者唯一的交集体是 Windows 凭据库；CLI 三步全败时才需要人工打开 Desktop 完成推送。

### 1.3 本机的仓库协议现状（不一致，但行为一致）

| 仓库 | 存储的 remote URL | 经 shim 后实际通道 |
| --- | --- | --- |
| aisec-slides / redteam-forge / tech-context-digest | `git@github.com:…` | ① SSH(22) |
| deploy-ops / jp-life-work / orca-dev-bots | `https://github.com/…` | ① SSH(22)（改写）→ 逐级降级 |

因为回写在**运行时**进行，存储协议不同不影响结果；但会造成 `git remote -v` 显示值与存储值不一致（见 6.2）。

---

## 2. 前置检查（只读，可先跑一遍摸底）

```powershell
$env:Path = [Environment]::GetEnvironmentVariable('Path','Machine') + ';' +
            [Environment]::GetEnvironmentVariable('Path','User')

# 工具与版本
git --version                 # 期望走 shim；要确认真实 git 见下
& (Get-Content "$env:USERPROFILE\.git-shim\real-git.path" -Raw).Trim() --version
gh --version ; gh auth status
git lfs version
gpg --version

# 协议与凭证层
(Get-Command git).Source                       # 期望 C:\Users\liude\.git-shim\git.cmd
git config --show-origin --list | Select-String credential
Get-Service ssh-agent | Select Name,Status,StartType   # 本机 Disabled

# SSH
ssh-keygen -lf "$env:USERPROFILE\.ssh\id_ed25519.pub"
ssh -o BatchMode=yes -o ConnectTimeout=10 -T git@github.com   # 期望 Hi <user>!

# 凭据库条目
cmdkey /list | Select-String 'git:https://github.com','gh:github.com','api.github.com'
```

本机正常输出应为：`credential.helper=manager` 来源 `C:/Program Files/Git/etc/gitconfig`（系统级）、`ssh-agent` 为 Disabled、SSH 探测返回 `Hi hmbphxkw76-byte!`、凭据库有 4 条相关记录。

---

## 3. 幂等安装步骤

### 3.0 一键执行（推荐）

```powershell
# 标准：普通权限即可跑完大部分步骤
pwsh -NoProfile -ExecutionPolicy Bypass -File scripts\github-push-setup.ps1

# 预览变更不落地
pwsh -NoProfile -ExecutionPolicy Bypass -File scripts\github-push-setup.ps1 -WhatIf

# 顺带装 GitHub Desktop
pwsh -NoProfile -ExecutionPolicy Bypass -File scripts\github-push-setup.ps1 -IncludeDesktop
```

脚本做：检测/安装工具 → 补 git 全局配置 → 按需生成 ed25519 密钥并尝试登记 → 校准 gh 登录与 `setup-git` → 落盘 shim 并把目录前置到 Machine PATH（需管理员，缺失时打印提权命令）→ 输出 PASS/FAIL 汇总，退出码非 0 表示有 FAIL。**已在本机连续执行多次验证幂等（第二次全 PASS 且无写入）。**

以下分步说明便于排障与手动执行。

### 3.1 安装工具（winget，缺啥装啥）

```powershell
winget install --id Git.Git          --exact --accept-source-agreements --accept-package-agreements
winget install --id GitHub.cli       --exact --accept-source-agreements --accept-package-agreements
winget install --id GitHub.GitLFS    --exact --accept-source-agreements --accept-package-agreements
winget install --id GitHub.GitHubDesktop --exact --disable-interactivity   # 可选
```

装完**新开终端**（或重启妙手）再继续，否则 PATH 未刷新。

### 3.2 git 全局配置

```bash
git config --global user.name  "hmbphxkw76-byte"
git config --global user.email "hmbphxkw76@privaterelay.appleid.com"
git config --global safe.directory '*'          # 规避 Windows 属主不一致的 dubious ownership
git config --global credential.helper manager   # 系统级已有则不必写（`--get` 确认有效值）
```

> Git for Windows 安装器已在**系统级**写入 `credential.helper=manager`、`http.sslbackend=schannel`、`core.autocrlf=true`、`init.defaultbranch=master`。系统级对所有用户生效，重装后无需重复配置。

### 3.3 SSH 密钥

```powershell
ssh-keygen -t ed25519 -C "$env:USERNAME@$env:COMPUTERNAME"   # 交互式，空口令直接回车
ssh-keygen -lf "$env:USERPROFILE\.ssh\id_ed25519.pub"
# 登记公钥（需 token 具备 admin:public_key scope）：
gh ssh-key add "$env:USERPROFILE\.ssh\id_ed25519.pub" --title $env:COMPUTERNAME
```

**为 SSH(443) 准备主机密钥**（shim 第二通道前提）：

```powershell
ssh-keyscan -p 443 ssh.github.com >> ~/.ssh/known_hosts
```

若系统 OpenSSH 版本偏旧，keyscan 会报 `choose_kex: unsupported KEX method sntrup761x25519-sha512@openssh.com`。此时可从已有的 github.com 主机密钥派生（GitHub 官方说明两主机共用同一 host key）：

```powershell
Get-Content ~/.ssh/known_hosts | Where-Object { $_ -match '^github\.com\s' } | ForEach-Object {
    $p = $_ -split '\s+'
    Add-Content ~/.ssh/known_hosts "[ssh.github.com]:443 $($p[1]) $($p[2])"
}
```

> 安装脚本已内含该逻辑（优先 keyscan，失败则从 github.com 条目派生），无需手工执行；但重装后请务必验证 443 通道（第 4 章 ②b）。

**本机当前 token 只有 `gist, read:org, repo` 三个 scope，无法管理 SSH key**（`gh ssh-key list` 返回 404 并要求 `admin:public_key`）。二选一处理：

```powershell
gh auth refresh -h github.com -s admin:public_key     # 给现有登录加 scope（会打开浏览器）
# 或手动粘贴公钥：GitHub 网页 Settings > SSH and GPG keys > New SSH key
```

### 3.4 gh 登录与 git 凭证桥接

```powershell
gh auth login                 # 交互登录（浏览器/设备码）
# 非交互： echo $env:GH_TOKEN | gh auth login --with-token
gh auth setup-git             # 让 git 的 GCM 能拿到 gh 的 token
gh config set git_protocol https   # 可选；影响 gh 自己发起的 clone 等操作
```

期望 `gh auth status` 显示 `Token scopes: 'gist', 'read:org', 'repo'` 或含 `admin:public_key`。

### 3.5 安装 git shim（SSH-first / HTTPS fallback）

```powershell
# 1) 落盘（从仓库快照复制，覆盖前自动备份 *.bak-<yyyyMMdd>）
New-Item -ItemType Directory -Force -Path "$env:USERPROFILE\.git-shim" | Out-Null
Copy-Item scripts\git-shim\* "$env:USERPROFILE\.git-shim\" -Force

# 2) 记录真实 git 路径（装完 Git 后必须正确）
Set-Content "$env:USERPROFILE\.git-shim\real-git.path" `
  -Value 'C:\Program Files\Git\cmd\git.exe' -NoNewline

# 3) 前置到 Machine PATH（必须管理员；工具会去重并打印结果）
powershell -NoProfile -ExecutionPolicy Bypass `
  -File "$env:USERPROFILE\.git-shim\machine-path-tool.ps1" -Action Add
```

撤销：`-Action Remove`；原 Machine PATH 备份在 `.git-shim\backup-machine-path.txt`。
 shim 逻辑要点（源码约百行，建议通读）：

| 要素 | 值 |
| --- | --- |
| 入口 | `git.cmd` → pwsh 7（找不到则回落到 `pwsh.exe`）执行 `git-fallback.ps1` |
| ① SSH(22) | `-c url.git@github.com:.insteadOf=https://github.com/` |
| ② SSH(443) | `-c url.git@ssh.github.com:.insteadOf=https://github.com/`、`-c url.git@ssh.github.com:.insteadOf=git@github.com:`、`-c core.sshCommand=ssh -p 443` |
| ③ HTTPS | `-c url.https://github.com/.insteadOf=git@github.com:` |
| 为何不用 `ssh://host:443` | Git 默认 ssh variant（simple）不支持 URL 端口，会报 `ssh variant 'simple' does not support setting port`；所以改用「改写主机名 + sshCommand 指定端口」 |
| 透传条件 | 退出码非 0 且输出**不**匹配网络/认证正则 |
| 终止条件 | 三级均失败 → 打印告警并返回最后一次退出码（实测 exit=128） |

### 3.6 GitHub Desktop

安装后**在 UI 里登录 GitHub 账号**即可（OAuth 走浏览器，无法也无需脚本化）。Desktop 会写入自己的凭据条目 `GitHub - https://api.github.com/<user>`，并使用安装目录内的 dugite git 与 GCM：

```
%LOCALAPPDATA%\GitHubDesktop\app-4.0.1\resources\app\git\cmd\git.exe        (git 2.56.1)
%LOCALAPPDATA%\GitHubDesktop\app-4.0.1\resources\app\git\ucrt64\bin\git-credential-manager.exe
```

**它不读 PATH 里的 `git`**，因此 shim 对 Desktop 完全不生效——这是设计预期，不是故障。Desktop 添加的仓库（`Add from cloned/已存在`）走 HTTPS 提交与推送。

---

## 4. 验证部署

逐条照跑，任一项不符先回到第 3 章对应小节。

```powershell
cd <任一仓库>

# ① 基础
& (Get-Content "$env:USERPROFILE\.git-shim\real-git.path" -Raw).Trim() --version
gh --version ; git lfs version

# ② SSH(22)
ssh -o BatchMode=yes -o ConnectTimeout=10 -T git@github.com
#   期望： Hi hmbphxkw76-byte! You've successfully authenticated, ...

# ②b SSH(443)（无命令行接口的 Desktop 不涉及）
ssh -o BatchMode=yes -o ConnectTimeout=10 -T -p 443 git@ssh.github.com

# ②c 强制 22 失效，验证 22→443 轮换（临时 ssh config，测完立即删）
@"
Host github.com
    HostName 127.0.0.1
"@ | Set-Content "$env:USERPROFILE\.ssh\config" -Encoding ascii
git ls-remote origin HEAD
#   期望： connection refused → "[git-shim] SSH(22) 不可用，改用 SSH(443) 重试…" → 成功
Remove-Item "$env:USERPROFILE\.ssh\config" -Force

# ③ CLI 端到端（经 shim，默认应走 SSH:22）
git ls-remote origin HEAD

# ④ 全 SSH 失效时的深降：应看到两级提示后 HTTPS 成功
$env:GIT_SSH_COMMAND='false'
git ls-remote origin HEAD
Remove-Item Env:\GIT_SSH_COMMAND

# ⑤ 双通道失败的终态（用不存在的域名，纯探测、无副作用）
git ls-remote https://nonexistent-host-catpaw-test.invalid/x.git
#   期望：两条 fatal + "[git-shim] …已停止…" ，$? / 退出码非 0

# ⑥ HTTPS-only 模式
$env:GIT_SHIM_FIRST='https'; git ls-remote origin HEAD; Remove-Item Env:\GIT_SHIM_FIRST

# ⑦ 完全透传（排障用）
$env:GIT_SHIM_DISABLE='1'; git ls-remote origin HEAD; Remove-Item Env:\GIT_SHIM_DISABLE

# ⑧ Desktop 与 gh 通道
gh auth status
gh repo view hmbphxkw76-byte/<repo> --json name,viewerPermission   # 验证 token 权限
```

验收标准：③成功、④出现回退提示且成功、⑤以非 0 退出、⑧显示已登录且有 `repo` 权限。

---

## 5. 故障排查

| 症状 | 可能原因 | 处理 |
| --- | --- | --- | 
| `[git-shim] 找不到真实 git` | `.git-shim\real-git.path` 指向已不存在的路径 | 重跑 3.5 第 2 步；或删掉该文件让 shim 用默认路径 |
| `ssh -T` 报 `Permission denied (publickey)` | 公钥没登记到 GitHub，或用了别的密钥 | 3.3 登记公钥；`ssh -vT git@github.com` 看加载了哪个 key |
| `git push` 卡在密码输入 | HTTPS 分支拿不到 token | 跑 `gh auth login && gh auth setup-git`；检查凭据库 `git:https://github.com` 是否存在 |
| `gh ssh-key list` 报 404 / needs scope | token 缺 `admin:public_key` | `gh auth refresh -h github.com -s admin:public_key` |
| 推送偶发超时后才成功 | SSH 通道不稳，靠回退兜住 | 先看 shim 日志确认是哪条通道；考虑修正网络（`C:\Program Files\Cloudflare\Cloudflare WARP\` 在 PATH 中）或固定 `GIT_SHIM_FIRST=https` |
| `warning: Could not resolve host` 且立即重试两次 | 正常回退探测，非报错 | 忽略；若最终成功即符合预期 |
| `fatal: ssh variant 'simple' does not support setting port` | 自写过 `ssh://host:443` 方案 | 改用主机名改写 + `core.sshCommand=ssh -p 443`（见 3.5） |
| `Host key verification failed`（ssh.github.com） | known_hosts 缺 443 条目 | 跑 3.3 的 keyscan/派生步骤 |
| `choose_kex: unsupported KEX method …`（ssh-keyscan 报错） | 系统 OpenSSH 版本偏旧 | 用 github.com 条目派生，或升级 OpenSSH |
| `detected dubious ownership in repository` | 属主/权限差异 | `git config --global safe.directory '*'` |
| `fatal: not a git repository` 被回退两次才报错 | 非 GitHub URL 也会被重试一次 | 无害；URL 不含 `github.com` 时改写不生效，只是多探测一次 |
| 重装后 `git` 仍是旧版/找不到 | PATH 未刷新 | 新开终端；确认 Machine PATH 首位是 `.git-shim` |

---

## 6. Agent 注意事项（已知坑）

1. **Agent 的 bash 工具绕过 shim。** 该 shell 的 PATH 中 `C:\Program Files\Git\mingw64\bin` 排在 `.git-shim` 之前，`where git` 得到的是 Git 自带二进制；而 PowerShell 全新 shell 的 `Get-Command git` 是 `.git-shim\git.cmd`。要复现用户视角必须用 PowerShell。
2. **`git remote -v` / `config --get remote.origin.url` 显示的是改写后 URL。** 经 shim 执行时 GitHub 的 HTTPS 会被显示成 SSH 形式（即使仓库存的是 HTTPS），排障时别被误导；看存储值请用 `real-git.path` 指向的真实 git。
3. **shim 捕获全部输出后再回显**（为判断是否回退），因此没有流式进度；交互式操作（clone/pull 时的凭据提示、rebase 编辑器、`git push` 进度条）观感异常。敏感场景用 `GIT_SHIM_DISABLE=1`。
4. **shim 的 `param()` 坑**：脚本刻意不用 `param(...)` 接参数，因为 PowerShell 参数绑定会吞掉 `-v` 这类单字母开关，导致 `git remote -v` 丢 URL、`gh` 报 "no git remotes found"。改动该脚本时勿改回 `param`。
5. **环境注入的 HTTP 头**：妙手会话带有 `GIT_CONFIG_COUNT/KEY/VALUE`，会给所有 HTTP(S) 请求附加 `X-CatDesk-Request`、`x-ai-source`。理论上 GitHub 无感；若出现莫名 4xx，先去掉这两个变量验证。
6. **ssh-agent 服务为 Disabled + 私钥空口令**：这是「换机免配」的代价——私钥明文落盘且无口令保护。若要加口令（`ssh-keygen -p`），必须先把 `ssh-agent` 设为自动启动并 `ssh-add`，否则 SSH 通道在交互环境卡住、非交互环境直接失败（会回退 HTTPS，不会报错中断）。
7. **仓库存储协议不统一**（见 1.3）。建议新仓库一律用 HTTPS 存储（少一层改写歧义），老仓库可不动——运行时行为一致。
8. **不要同时改 `credential.helper`**：Desktop 与 CLI 共用系统级的 `manager`，各自写入凭据库；手工改成 `store` 会产生明文凭据文件，属回退。
9. **别全局设置 `GIT_SSH_COMMAND`**：环境变量优先级高于 `core.sshCommand`，会把 443 那一级里的 `-p 443` 抹掉，使其退化成连 22 端口。仅用于临时诊断，用完即删。

---

## 7. 重装迁移清单

| 项目 | 是否需要人工搬运 | 说明 |
| --- | --- | --- |
| `~/.ssh/id_ed25519(.pub)` | **需要**（唯一敏感物） | 备份到离线介质；新机器就位后放回同路径，再登记公钥 |
| `~/.gitconfig` | 可选 | 脚本会重建核心项；LFS filter 由 Git/LFS 安装器写入 |
| `.git-shim/` | 不需要 | 仓库快照 `scripts/git-shim/` 已含全部文件 |
| `~/.ssh/known_hosts` | 建议备份 | 含 `github.com` 与 `[ssh.github.com]:443` 主机密钥；缺失会让 443 通道直接跳到 HTTPS |
| gh token | 重新登录 | `gh auth login`；不要在仓库/文档里保存 token |
| GitHub Desktop 登录 | 重新登录（UI） | OAuth，无法脚本化 |
| 各仓库工作区 | 不需要 | 重新 clone 或本地保留 |
| Machine PATH | 脚本处理 | 需要一次管理员权限执行 `machine-path-tool.ps1 -Action Add` |

最小可执行顺序：`winget 三件套` → `脚本一次` → 管理员执行 PATH 前置 → `gh auth login` + `gh auth refresh -s admin:public_key` → 第 4 章验证 → 日常推送交给第 8 章的保险脚本。

---

## 8. 一键推送保险：`scripts/github-push-guard.ps1`

把四级轮询封装成一条命令：**先体检 ①~③，再真实推送（shim 自动轮换），三级全败则接管第 ④ 级**。不再需要人工判断该走哪条路。

| 级别 | 触发条件 | 行为 |
| --- | --- | --- |
| ① SSH:22 | 默认首选 | shim 改写 URL，无需干预 |
| ② SSH:443 | 22 失败且命中通道正则 | shim 自动降级 |
| ③ HTTPS | 两条 SSH 均不可用 | shim 改写回 https + GCM token |
| ④ GitHub Desktop | 三级全败 | 打印操作步骤，并自动拉起 Desktop 定位到本仓库 |

```powershell
# 日常推送（默认 push origin HEAD；自动完成四级轮询）
pwsh -NoProfile -ExecutionPolicy Bypass -File scripts\github-push-guard.ps1

# 体检模式：只看三条 CLI 通道状态，不推
pwsh -NoProfile -ExecutionPolicy Bypass -File scripts\github-push-guard.ps1 -NoPush

# 演练：插入 --dry-run，不产生真实推送（可在 -File 方式下安全传递）
pwsh -NoProfile -ExecutionPolicy Bypass -File scripts\github-push-guard.ps1 -DryRun

# 自定义目标 / 无人值守（不自动拉起 Desktop）：需在 PowerShell 会话内调用
& scripts\github-push-guard.ps1 -NoLaunchDesktop -GitPushArgs @('push','--dry-run','origin','main')
```

退出码：`0`=通道健康且推送成功（仅体检时至少一级可用）；`2`=CLI 三级全败已转 Desktop；其余非 0=需人工介入。

> 两个使用要点：① GitHub Desktop **没有可用的命令行接口**，所以第 ④ 级只能“自动打开应用 + 指引”，这一步必须人工点一下 Push；无人值守场景加 `-NoLaunchDesktop`。② `-GitPushArgs` 是数组参数，只在 PowerShell 会话内传递才不会被 `powershell -File` 摊平——演示请优先用 `-DryRun`。
