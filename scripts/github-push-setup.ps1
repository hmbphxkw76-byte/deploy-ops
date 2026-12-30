<#
.github-push-setup.ps1 — Windows GitHub 推送环境一键装配（幂等，可重复执行）

配套手册：windows-github-push.md
作用：把「CLI(git shim) / gh CLI / GitHub Desktop」三条通道装配成同一套可用状态，
      其中 CLI 通道为 SSH 优先、HTTPS 回退（回退由 ~/.git-shim/git-fallback.ps1 实现）。

设计约束：
  - 幂等：已存在的配置/密钥/shim 一律跳过或原地更新，不重复添加 PATH 条目。
  - 非破坏：覆盖 shim 文件前先把旧文件备份为 *.bak-<yyyyMMdd>；改 Machine PATH 前先备份。
  - 自感知：始终直接调用真实 git.exe（绕过 shim），避免递归与输出捕获干扰。
  - 需管理员的动作（写 Machine PATH、装 winget 包）单独识别，缺失时给出可照做的提权命令。

用法：
  # 标准（普通权限即可跑完大部分；PATH 那步会提示提权）
  pwsh -NoProfile -ExecutionPolicy Bypass -File scripts\github-push-setup.ps1

  # 预览将要发生的变更，不实际写入
  pwsh -NoProfile -ExecutionPolicy Bypass -File scripts\github-push-setup.ps1 -WhatIf

  # 同时安装 GitHub Desktop
  pwsh -NoProfile -ExecutionPolicy Bypass -File scripts\github-push-setup.ps1 -IncludeDesktop
#>

[CmdletBinding(SupportsShouldProcess = $true)]
param(
    # git 提交身份（仅当全局未设置时写入）
    [string]$GitName = '',
    [string]$GitEmail = '',

    # 本机用户名 / 主机名，用于生成密钥注释与 GitHub SSH key 标题
    [string]$KeyComment = '',
    [string]$KeyTitle = '',

    # 通道偏好：ssh（默认，SSH 优先 HTTPS 回退）| https（HTTPS 优先 SSH 回退）
    [ValidateSet('ssh', 'https')]
    [string]$ShimFirst = '',

    # 是否顺带安装 GitHub Desktop（默认不动它，见手册第 3.6 节）
    [switch]$IncludeDesktop,

    # 跳过 winget 工具安装（只做配置与验证）
    [switch]$SkipToolInstall
)

$ErrorActionPreference = 'Stop'
$script:FailCount = 0

# ---------------------------------------------------------------- 基础工具函数

function Write-Step { param([string]$Text) Write-Host ''; Write-Host "== $Text" -ForegroundColor Cyan }
function Write-Pass { param([string]$Text) Write-Host "  [PASS] $Text" -ForegroundColor Green }
function Write-Warn2 { param([string]$Text) Write-Host "  [WARN] $Text" -ForegroundColor Yellow }
function Write-Fail { param([string]$Text) Write-Host "  [FAIL] $Text" -ForegroundColor Red; $script:FailCount++ }

function Test-IsAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

# 刷新当前进程 PATH（机器级 + 用户级），模拟新终端的解析结果
function Update-SessionPath {
    $env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' +
                [Environment]::GetEnvironmentVariable('Path', 'User')
}

# 找到「真实」git.exe：优先读 shim 记录，其次扫 PATH（排除 .git-shim），最后用默认安装路径
function Get-RealGitExe {
    $shimRecord = Join-Path $env:USERPROFILE '.git-shim\real-git.path'
    if (Test-Path $shimRecord) {
        $p = (Get-Content $shimRecord -Raw).Trim()
        if ($p -and (Test-Path $p)) { return $p }
    }
    foreach ($dir in ($env:Path -split ';')) {
        if (-not $dir -or $dir -like '*git-shim*') { continue }
        $cand = Join-Path $dir 'git.exe'
        if (Test-Path $cand) { return $cand }
    }
    foreach ($p in @('C:\Program Files\Git\cmd\git.exe', 'C:\Program Files (x86)\Git\cmd\git.exe')) {
        if (Test-Path $p) { return $p }
    }
    return ''
}

# 统一入口：调真实 git，避免经过 shim（shim 会捕获输出并做 URL 改写）
function Invoke-RealGit {
    param([Parameter(ValueFromRemainingArguments = $true)][string[]]$GitArgs)
    if (-not $script:RealGit) { throw '未找到真实 git.exe' }
    & $script:RealGit @GitArgs
}

# 原生命令安全调用：合并 stdout/stderr，绝不因 stderr 输出抛错（PS 5.1 下必需）
function Invoke-Native {
    param([Parameter(Mandatory = $true)][string]$Exe,
          [Parameter(Mandatory = $true)][string[]]$ArgumentList)
    $saved = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & $Exe @ArgumentList 2>&1 | Out-String
        return [pscustomobject]@{ Code = $LASTEXITCODE; Text = $out }
    } finally {
        $ErrorActionPreference = $saved
    }
}

# ---------------------------------------------------------------- 0. 前置检查

Update-SessionPath
$script:RealGit = Get-RealGitExe

Write-Step '0. 前置检查（只读）'
if ($script:RealGit) {
    Write-Pass ("真实 git: {0}  ({1})" -f $script:RealGit, (& $script:RealGit --version 2>&1))
} else {
    Write-Fail '未找到 git.exe（且未安装 Git for Windows）'
}

$ghCmd = Get-Command gh -ErrorAction SilentlyContinue
if ($ghCmd) { Write-Pass ("gh: {0}  ({1})" -f $ghCmd.Source, (($ghCmd.Source | ForEach-Object { & $_ --version 2>&1 } | Select-Object -First 1))) }
else        { Write-Warn2 'gh 未安装' }

$lfsCmd = Get-Command git-lfs -ErrorAction SilentlyContinue
if ($lfsCmd) { Write-Pass ("git-lfs: {0}" -f (& git-lfs version 2>&1 | Select-Object -First 1)) }
else         { Write-Warn2 'git-lfs 未安装' }

$sshCmd = Get-Command ssh -ErrorAction SilentlyContinue
if ($sshCmd) { Write-Pass ("ssh: {0}" -f $sshCmd.Source) } else { Write-Fail '未找到 ssh.exe' }

$keyPath = Join-Path $env:USERPROFILE '.ssh\id_ed25519'
if (Test-Path $keyPath) {
    Write-Pass ("SSH 私钥: {0}" -f $keyPath)
} else {
    Write-Warn2 'SSH 私钥不存在（第 3.3 节生成）'
}

# ---------------------------------------------------------------- 1. 工具安装

Write-Step '1. 工具安装（winget，缺啥装啥）'

$winget = Get-Command winget -ErrorAction SilentlyContinue
if (-not $winget -and -not $SkipToolInstall) {
    Write-Fail '未找到 winget；无法自动安装缺失工具，请手动安装后重跑'
}

$targets = @(
    @{ Id = 'Git.Git';          Name = 'Git for Windows';  Need = [bool](-not $script:RealGit) },
    @{ Id = 'GitHub.cli';       Name = 'GitHub CLI';      Need = [bool](-not $ghCmd) },
    @{ Id = 'GitHub.GitLFS';    Name = 'Git LFS';         Need = [bool](-not $lfsCmd) }
)
if ($IncludeDesktop) {
    $desktop = Get-Command GitHubDesktop -ErrorAction SilentlyContinue
    if (-not $desktop -and $winget) {
        $targets += @{ Id = 'GitHub.GitHubDesktop'; Name = 'GitHub Desktop'; Need = $true }
    }
}

foreach ($t in $targets) {
    if (-not $t.Need) { Write-Pass ("{0} 已安装，跳过" -f $t.Name); continue }
    if ($SkipToolInstall) { Write-Warn2 ("{0} 缺失，但指定了 -SkipToolInstall" -f $t.Name); continue }
    if (-not $winget) { continue }

    $listed = Invoke-Native -Exe winget -ArgumentList @('list', '--id', $t.Id, '--exact', '--disable-interactivity')
    if ($listed.Code -eq 0 -and $listed.Text -match [regex]::Escape($t.Id)) {
        Write-Pass ("{0} 已在 winget 清单中，跳过" -f $t.Name)
        continue
    }
    if ($PSCmdlet.ShouldProcess($t.Name, "winget install --id $($t.Id)")) {
        Write-Host ("  -> 安装 {0} ({1})" -f $t.Name, $t.Id)
        $inst = Invoke-Native -Exe winget -ArgumentList @('install', '--id', $t.Id, '--exact',
            '--accept-source-agreements', '--accept-package-agreements', '--disable-interactivity')
        $inst.Text.Trim() | Where-Object { $_ } | ForEach-Object { Write-Host "    $_" }
        if ($inst.Code -ne 0) { Write-Fail ("{0} 安装失败（exit={1}）" -f $t.Name, $inst.Code) }
        else { Write-Pass ("{0} 安装完成" -f $t.Name) }
        Update-SessionPath
        $script:RealGit = Get-RealGitExe
    }
}

if (-not $SkipToolInstall -and $targets.Need -contains $true) {
    Write-Warn2 '有工具刚装好：PATH 变更需重开终端（或重启妙手）后再跑一次本脚本收尾'
}

# ---------------------------------------------------------------- 2. git 全局配置

Write-Step '2. git 全局配置（缺项才写）'

if ($GitName) {
    $cur = Invoke-RealGit config --global --get user.name 2>&1
    if (-not $cur) {
        if ($PSCmdlet.ShouldProcess('user.name', "git config --global user.name $GitName")) {
            Invoke-RealGit config --global user.name $GitName | Out-Null
            Write-Pass '已写 user.name'
        }
    } else { Write-Pass ("user.name 已是 {0}" -f $cur) }
}
if ($GitEmail) {
    $cur = Invoke-RealGit config --global --get user.email 2>&1
    if (-not $cur) {
        if ($PSCmdlet.ShouldProcess('user.email', "git config --global user.email $GitEmail")) {
            Invoke-RealGit config --global user.email $GitEmail | Out-Null
            Write-Pass '已写 user.email'
        }
    } else { Write-Pass ("user.email 已是 {0}" -f $cur) }
}

# safe.directory=* ：Windows 下仓库属主不一致时避免 "detected dubious ownership"
$safe = Invoke-RealGit config --global --get safe.directory 2>&1
if ($safe -ne '*') {
    if ($PSCmdlet.ShouldProcess('safe.directory', 'git config --global safe.directory *')) {
        Invoke-RealGit config --global safe.directory '*' | Out-Null
        Write-Pass '已写 safe.directory=*'
    }
} else { Write-Pass 'safe.directory=* 已存在' }

# 凭证助手：Git for Windows 默认在系统级写了 credential.helper=manager；这里保证有效值存在
$helper = Invoke-RealGit config --get credential.helper 2>&1
if ($helper -match 'manager') {
    Write-Pass ("credential.helper 有效值为 manager（来源见验证章节）")
} else {
    if ($PSCmdlet.ShouldProcess('credential.helper', 'git config --global credential.helper manager')) {
        Invoke-RealGit config --global credential.helper manager | Out-Null
        Write-Pass '已写 credential.helper=manager（全局）'
    }
}

# ---------------------------------------------------------------- 3. SSH 密钥

Write-Step '3. SSH 密钥（存在则跳过；生成后需登记到 GitHub）'

if (-not (Test-Path $keyPath)) {
    if ($PSCmdlet.ShouldProcess('ed25519 key', 'ssh-keygen -t ed25519')) {
        New-Item -ItemType Directory -Force -Path (Split-Path $keyPath) | Out-Null
        $comment = if ($KeyComment) { $KeyComment } else { "$env:USERNAME@$env:COMPUTERNAME" }
        # -N "" ：空口令。若想要口令保护，见手册 6.5（需同时启用 ssh-agent 服务）
        & ssh-keygen -t ed25519 -C $comment -N '""' -f $keyPath 2>&1 | Write-Host
        if (Test-Path $keyPath) { Write-Pass ("已生成 {0}" -f $keyPath) }
        else { Write-Fail 'ssh-keygen 未产出密钥' }
    }
} else {
    Write-Pass '密钥已存在，跳过生成'
}

if (Test-Path "$keyPath.pub") {
    $fp = (Invoke-Native -Exe ssh-keygen -ArgumentList @('-lf', "$keyPath.pub")).Text.Trim()
    Write-Host ("  公钥指纹: {0}" -f $fp)

    # 已登录 gh 时顺带登记公钥；失败不算致命（可稍后手动 gh ssh-key add）
    $authOk = $false
    if ($ghCmd) {
        $st = Invoke-Native -Exe gh -ArgumentList @('auth', 'status')
        $authOk = ($st.Code -eq 0 -and $st.Text -match 'Logged in')
    }
    if ($authOk) {
        # 注意：管理 SSH key 需要 token 具备 admin:public_key scope；
        # 仅 repo/read:org 的 token 调用会 404，属预期，转人工。
        $existing = Invoke-Native -Exe gh -ArgumentList @('ssh-key', 'list')
        if ($existing.Text -match ([regex]::Escape(($fp -split ' ')[1]))) {
            Write-Pass '该公钥已在 GitHub 账户中'
        } elseif ($existing.Code -ne 0) {
            $reason = (@($existing.Text -split "`r?`n") | Where-Object { $_ -match 'needs the|HTTP [45]\d\d' } | Select-Object -First 1)
            if (-not $reason) { $reason = '未知错误' }
            Write-Warn2 ("gh 无法读取公钥列表：{0}" -f $reason.Trim())
            Write-Warn2 '处理：gh auth login -s admin:public_key 重新登录，或把公钥粘贴到 GitHub 网页 Settings > SSH keys'
        } elseif ($PSCmdlet.ShouldProcess('GitHub SSH key', 'gh ssh-key add')) {
            $title = if ($KeyTitle) { $KeyTitle } else { $env:COMPUTERNAME }
            $add = Invoke-Native -Exe gh -ArgumentList @('ssh-key', 'add', "$keyPath.pub", '--title', $title)
            $add.Text.Trim() | Where-Object { $_ } | ForEach-Object { Write-Host "    $_" }
            if ($add.Code -eq 0) { Write-Pass '公钥已登记到 GitHub' }
            else { Write-Warn2 '登记失败：稍后手动执行 gh ssh-key add <pub路径>' }
        }
    } else {
        Write-Warn2 'gh 未登录，跳过公钥登记；登录后执行 gh ssh-key add <pub路径>'
    }
}

# SSH(443) 主机密钥：shim 的第二通道依赖 [ssh.github.com]:443 条目（GitHub 官方说明两主机共用同一 host key）
$kh = Join-Path $env:USERPROFILE '.ssh\known_hosts'
if ((Test-Path $kh) -and (Select-String -Path $kh -Pattern '^\[ssh\.github\.com\]:443\s' -Quiet)) {
    Write-Pass 'known_hosts 已含 [ssh.github.com]:443'
} else {
    # 先试 ssh-keyscan；旧版 OpenSSH 常因 KEX 不兼容而失败，失败则从 github.com 条目派生
    $scan = Invoke-Native -Exe ssh-keyscan -ArgumentList @('-p', '443', 'ssh.github.com')
    $method = ''
    if ($scan.Code -eq 0 -and $scan.Text -match 'ssh\.github\.com') {
        if ($PSCmdlet.ShouldProcess('known_hosts', '追加 ssh-keyscan 结果')) {
            $scan.Text -split "`r?`n" | Where-Object { $_ -match '^\S' } | ForEach-Object { Add-Content -Path $kh -Value $_ }
        }
        $method = 'ssh-keyscan'
    } else {
        $src = @(Get-Content $kh -ErrorAction SilentlyContinue | Where-Object { $_ -match '^github\.com\s' })
        if ($src.Count) {
            if ($PSCmdlet.ShouldProcess('known_hosts', '从 github.com 条目派生 [ssh.github.com]:443')) {
                foreach ($l in $src) {
                    $parts = $l -split '\s+'
                    if ($parts.Count -ge 3) { Add-Content -Path $kh -Value ("[ssh.github.com]:443 {0} {1}" -f $parts[1], $parts[2]) }
                }
            }
            $method = 'derived-from-github.com'
        }
    }
    if ($method) { Write-Pass ("known_hosts 已补 [ssh.github.com]:443（{0}）" -f $method) }
    else { Write-Warn2 '自动补充失败：请手动执行 ssh-keyscan -p 443 ssh.github.com >> ~/.ssh/known_hosts（或升级 OpenSSH）' }
}

# ---------------------------------------------------------------- 4. gh 登录 → git 凭证桥接

Write-Step '4. gh 认证与 git 凭证桥接'

$ghAuthed = $false
if ($ghCmd) {
    $status = Invoke-Native -Exe gh -ArgumentList @('auth', 'status')
    if ($status.Text -match 'Logged in') {
        $ghAuthed = $true
        Write-Pass ('gh 已登录: ' + (($status.Text -split "`n" | Where-Object { $_ -match 'Logged in' } | Select-Object -First 1).Trim()))
    } else {
        Write-Warn2 'gh 未登录。请在本脚本结束后执行（二选一）：'
        Write-Host '    交互登录 : gh auth login'
        Write-Host '    令牌登录 : $env:GH_TOKEN | gh auth login --with-token   (或 echo $tok | gh auth login --with-token)'
    }
}
if ($ghAuthed) {
    # 让 gh 把自己的 token 交给 GCM，git push 走 HTTPS 时免密
    if ($PSCmdlet.ShouldProcess('gh auth setup-git', '配置 git 使用 gh 凭证')) {
        $setup = Invoke-Native -Exe gh -ArgumentList @('auth', 'setup-git')
        if ($setup.Code -eq 0) { Write-Pass '已执行 gh auth setup-git' }
        else { Write-Fail ("gh auth setup-git 失败：{0}" -f ($setup.Text.Trim() -replace "`r?`n", ' ')) }
    }
    # gh 自身的协议偏好（影响 gh repo clone 等 gh 发起的 git 操作）
    $proto = Invoke-Native -Exe gh -ArgumentList @('config', 'get', 'git_protocol')
    if ($proto.Code -eq 0) { Write-Pass ("gh git_protocol = {0}" -f $proto.Text.Trim()) }
    else { Write-Warn2 ("读取 gh git_protocol 失败：{0}" -f ($proto.Text.Trim() -replace "`r?`n", ' ')) }
}

# ---------------------------------------------------------------- 5. git shim 安装（SSH22 → SSH443 → HTTPS 轮换）

Write-Step '5. git shim 安装（SSH22 → SSH443 → HTTPS 轮换）'

$srcDir = Join-Path $PSScriptRoot 'git-shim'
$dstDir = Join-Path $env:USERPROFILE '.git-shim'
if (-not (Test-Path $srcDir)) { Write-Fail "缺少源码目录 $srcDir"; }
else {
    if (-not (Test-Path $dstDir)) {
        if ($PSCmdlet.ShouldProcess($dstDir, '创建 shim 目录')) {
            New-Item -ItemType Directory -Force -Path $dstDir | Out-Null
        }
    }
    foreach ($f in @('git.cmd', 'git-fallback.ps1', 'machine-path-tool.ps1')) {
        $src = Join-Path $srcDir $f
        $dst = Join-Path $dstDir $f
        if ((Test-Path $dst) -and ((Get-FileHash $src).Hash -eq (Get-FileHash $dst).Hash)) {
            Write-Pass ("{0} 与仓库快照一致，跳过" -f $f); continue
        }
        if ($PSCmdlet.ShouldProcess($dst, "复制 $f")) {
            if (Test-Path $dst) {
                Copy-Item $dst (("$dst.bak-" + (Get-Date -Format 'yyyyMMdd'))) -Force
            }
            Copy-Item $src $dst -Force
            Write-Pass ("已更新 {0}" -f $f)
        }
    }
    # real-git.path：指向真实 git.exe（装完 Git 后可能变化，故每次校准）
    if ($script:RealGit) {
        $dstRecord = Join-Path $dstDir 'real-git.path'
        $cur = if (Test-Path $dstRecord) { (Get-Content $dstRecord -Raw).Trim() } else { '' }
        if ($cur -ne $script:RealGit) {
            if ($PSCmdlet.ShouldProcess($dstRecord, "写入 $($script:RealGit)")) {
                Set-Content -Path $dstRecord -Value $script:RealGit -NoNewline
                Write-Pass ("real-git.path -> {0}" -f $script:RealGit)
            }
        } else { Write-Pass 'real-git.path 已正确' }
    }
    # 可选：持久化默认首选通道（作用于之后新开的终端）
    if ($ShimFirst) {
        if ($PSCmdlet.ShouldProcess('GIT_SHIM_FIRST', "设为 $ShimFirst")) {
            [Environment]::SetEnvironmentVariable('GIT_SHIM_FIRST', $ShimFirst, 'User')
            Write-Pass ("GIT_SHIM_FIRST(User) = {0}" -f $ShimFirst)
        }
    }
}

# Machine PATH：把 shim 目录放到首位（必须管理员）
$machine = [Environment]::GetEnvironmentVariable('Path', 'Machine')
$parts = @($machine -split ';' | Where-Object { $_ })
$first = if ($parts.Count) { $parts[0] } else { '' }
if ($first -ieq $dstDir) {
    Write-Pass 'Machine PATH 首位已是 shim 目录'
} else {
    $admin = Test-IsAdmin
    if (-not $admin) {
        Write-Warn2 '需要管理员才能把 shim 写入 Machine PATH。请在【管理员 PowerShell】执行：'
        Write-Host ('     powershell -NoProfile -ExecutionPolicy Bypass -File "{0}\machine-path-tool.ps1" -Action Add' -f $dstDir)
        Write-Warn2 '（该工具会先移除同名旧条目再前置插入，幂等；改前请先备份 PATH）'
    } elseif ($PSCmdlet.ShouldProcess('Machine PATH', "前置插入 $dstDir")) {
        $backup = Join-Path $dstDir 'backup-machine-path.txt'
        if (-not (Test-Path $backup)) { Set-Content -Path $backup -Value $machine -NoNewline }
        [Environment]::SetEnvironmentVariable('Path', "$dstDir;" + ($parts -join ';'), 'Machine')
        Write-Pass 'Machine PATH 已前置 shim 目录（原值备份于 backup-machine-path.txt）'
        Update-SessionPath
    }
}

# ---------------------------------------------------------------- 6. 验证

Write-Step '6. 验证部署'

$checks = @()

$checks += [pscustomobject]@{
    Item = '真实 git'
    Ok   = [bool]$script:RealGit
    Detail = $script:RealGit
}
$checks += [pscustomobject]@{
    Item = 'gh 版本'
    Ok   = [bool]$ghCmd
    Detail = if ($ghCmd) { $ghCmd.Source } else { 'missing' }
}
$checks += [pscustomobject]@{
    Item = 'git-lfs'
    Ok   = [bool]$lfsCmd
    Detail = if ($lfsCmd) { (& git-lfs version 2>&1 | Select-Object -First 1) } else { 'missing' }
}
$checks += [pscustomobject]@{
    Item = 'SSH 私钥'
    Ok   = (Test-Path $keyPath)
    Detail = if (Test-Path "$keyPath.pub") { (Invoke-Native -Exe ssh-keygen -ArgumentList @('-lf', "$keyPath.pub")).Text.Trim() } else { 'missing' }
}
$checks += [pscustomobject]@{
    Item = 'SSH 连通 github.com:22'
    Ok   = $false
    Detail = '见下方实测'
}
$checks += [pscustomobject]@{
    Item = 'SSH 连通 github.com:443'
    Ok   = $false
    Detail = '见下方实测'
}
$checks += [pscustomobject]@{
    Item = 'shim 就位 + PATH 首位'
    Ok   = ((Test-Path (Join-Path $dstDir 'git-fallback.ps1')) -and
            (([Environment]::GetEnvironmentVariable('Path', 'Machine') -split ';')[0] -ieq $dstDir))
    Detail = $dstDir
}
$checks += [pscustomobject]@{
    Item = 'credential.helper=manager 生效'
    Ok   = ((Invoke-RealGit config --get credential.helper 2>&1) -match 'manager')
    Detail = (Invoke-RealGit config --get credential.helper 2>&1)
}

foreach ($c in $checks) {
    if ($c.Item -eq 'SSH 连通 github.com:22' -or $c.Item -eq 'SSH 连通 github.com:443') {
        if (-not (Test-Path $keyPath)) { Write-Warn2 ($c.Item + '：无密钥，跳过'); continue }
        $port = if ($c.Item -like '*:443') { '443' } else { '22' }
        $sshArgs = @('-o', 'BatchMode=yes', '-o', 'ConnectTimeout=10', '-T')
        if ($port -eq '443') { $sshArgs += @('-p', '443'); $sshHost = 'git@ssh.github.com' } else { $sshHost = 'git@github.com' }
        $probe = (Invoke-Native -Exe ssh -ArgumentList ($sshArgs + $sshHost)).Text
        if ($probe -match 'successfully authenticated') {
            Write-Pass ("${port} 连通: " + (($probe -split "`n" | Where-Object { $_ -match 'Hi ' } | Select-Object -First 1).Trim()))
        } else {
            Write-Fail ("SSH(${port}) 连通失败: " + $probe.Trim())
        }
        continue
    }
    if ($c.Ok) { Write-Pass ("{0} -> {1}" -f $c.Item, $c.Detail) }
    else       { Write-Fail ("{0} -> {1}" -f $c.Item, $c.Detail) }
}

Write-Step '汇总'
if ($script:FailCount -eq 0) {
    Write-Host '  全部通过。' -ForegroundColor Green
    Write-Host '  注意：PATH 改动对已打开的终端无效，新开终端（或重启妙手）后再使用 git。' -ForegroundColor Yellow
    exit 0
} else {
    Write-Host ("  有 {0} 项未通过，请按上述 FAIL/WARN 处理后重跑本脚本。" -f $script:FailCount) -ForegroundColor Red
    exit 1
}
