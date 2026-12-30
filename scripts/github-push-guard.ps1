<#
.github-push-guard.ps1 — GitHub 推送保险链：四级轮询，确保一次推送成功

轮询顺序：① SSH:22 → ② SSH:443 → ③ HTTPS(GCM token) → ④ GitHub Desktop 人工兜底
  - ①~③ 由 ~/.git-shim/git-fallback.ps1 在 `git push` 时自动逐级尝试；
  - 本脚本先做三通道体检，再执行真实推送；若 CLI 三级全败，则接管到第④级
    （打开 GitHub Desktop 并给出操作指引），不在命令行里静默失败。

用法：
  # 只做体检（不推送）
  pwsh -NoProfile -ExecutionPolicy Bypass -File scripts\github-push-guard.ps1 -NoPush

  # 正常推送（默认 origin HEAD，走完整四级链路）
  pwsh -NoProfile -ExecutionPolicy Bypass -File scripts\github-push-guard.ps1

  # dry-run 演练（不会真正推送；-DryRun 可在 powershell -File 下安全传递）
  pwsh -NoProfile -ExecutionPolicy Bypass -File scripts\github-push-guard.ps1 -DryRun

  # 自定义目标：在 PowerShell 会话内调用（用 -File 传数组参数会被摊平）
  & scripts\github-push-guard.ps1 -GitPushArgs @('push','--dry-run','origin','main')

退出码：0=通道健康且推送成功（或仅体检时至少一级可用）；2=CLI 三级全败已转 Desktop；其余非 0=需人工介入。
#>

[CmdletBinding()]
param(
    [string]$RepoPath = '.',
    [string[]]$GitPushArgs = @('push', 'origin', 'HEAD'),
    [switch]$NoPush,
    # 演练模式：自动插入 --dry-run，不会产生真实推送
    [switch]$DryRun,
    # 只给出兜底指引，不自动拉起 Desktop（测试 / 无人值守场景）
    [switch]$NoLaunchDesktop
)

if ($DryRun) {
    if ($GitPushArgs.Count -and $GitPushArgs[0] -eq 'push') {
        $GitPushArgs = @($GitPushArgs[0], '--dry-run') + $GitPushArgs[1..($GitPushArgs.Count - 1)]
    } else {
        $GitPushArgs = @('push', '--dry-run') + $GitPushArgs
    }
}

$ErrorActionPreference = 'Stop'

function Write-Title { param([string]$Text) Write-Host ''; Write-Host "== $Text" -ForegroundColor Cyan }
function Write-Ok { param([string]$Text) Write-Host "  [可用] $Text" -ForegroundColor Green }
function Write-No { param([string]$Text) Write-Host "  [不可用] $Text" -ForegroundColor Yellow }

# 原生命令安全调用（合并 stdout/stderr，避免 PS 5.1 因 stderr 抛错）
function Invoke-Native {
    param([Parameter(Mandatory = $true)][string]$Exe,
          [Parameter(Mandatory = $true)][string[]]$ArgumentList)
    $saved = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & $Exe @ArgumentList 2>&1 | Out-String
        return [pscustomobject]@{ Code = $LASTEXITCODE; Text = $out }
    } finally { $ErrorActionPreference = $saved }
}

# 找真实 git.exe（绕过 shim，避免递归）
function Get-RealGit {
    $rec = Join-Path $env:USERPROFILE '.git-shim\real-git.path'
    if (Test-Path $rec) {
        $p = (Get-Content $rec -Raw).Trim()
        if ($p -and (Test-Path $p)) { return $p }
    }
    foreach ($dir in ($env:Path -split ';')) {
        if (-not $dir -or $dir -like '*git-shim*') { continue }
        $cand = Join-Path $dir 'git.exe'
        if (Test-Path $cand) { return $cand }
    }
    $def = 'C:\Program Files\Git\cmd\git.exe'
    if (Test-Path $def) { return $def }
    return ''
}

# ---------------------------------------------------------------- 0. 环境

$env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' +
            [Environment]::GetEnvironmentVariable('Path', 'User')
$realGit = Get-RealGit
if (-not $realGit) { Write-Host '未找到 git.exe' -ForegroundColor Red; exit 1 }

try { Set-Location (Resolve-Path $RepoPath) } catch { Write-Host "仓库路径无效：$RepoPath" -ForegroundColor Red; exit 1 }
$url = (& $realGit config --get remote.origin.url 2>&1 | Out-String).Trim()
if (-not $url) { Write-Host '当前目录不是 git 仓库或缺少 origin remote' -ForegroundColor Red; exit 1 }
Write-Host ("仓库: {0}" -f (Get-Location).Path)
Write-Host ("origin: {0}" -f $url)

# 非 GitHub 仓库：shim 的改写规则不适用，直接用真实 git 透传
if ($url -notmatch 'github\.com') {
    Write-Host 'origin 非 github.com，跳过通道轮询，直接执行原生 git push。'
    $plain = Invoke-Native -Exe $realGit -ArgumentList $GitPushArgs
    Write-Host $plain.Text.Trim()
    exit $plain.Code
}

# ---------------------------------------------------------------- 1. 三通道体检

Write-Title '1. CLI 三通道体检'

# ① SSH:22
$r22 = Invoke-Native -Exe ssh -ArgumentList @('-o', 'BatchMode=yes', '-o', 'ConnectTimeout=8', '-T', 'git@github.com')
$ok22 = ($r22.Text -match 'successfully authenticated')
if ($ok22) { Write-Ok '① SSH:22    认证成功' } else { Write-No ('① SSH:22    ' + (($r22.Text -split "`r?`n") | Where-Object { $_ -match '\S' } | Select-Object -First 1)) }

# ② SSH:443
$r443 = Invoke-Native -Exe ssh -ArgumentList @('-o', 'BatchMode=yes', '-o', 'ConnectTimeout=8', '-T', '-p', '443', 'git@ssh.github.com')
$ok443 = ($r443.Text -match 'successfully authenticated')
if ($ok443) { Write-Ok '② SSH:443   认证成功' } else { Write-No ('② SSH:443   ' + (($r443.Text -split "`r?`n") | Where-Object { $_ -match '\S' } | Select-Object -First 1)) }

# ③ HTTPS（强制走 HTTPS 改写后 ls-remote；成功即 GCM 凭证可用）
$rHttps = Invoke-Native -Exe $realGit -ArgumentList @(
    '-c', 'url.https://github.com/.insteadOf=git@github.com:', 'ls-remote', 'origin', 'HEAD')
$okHttps = ($rHttps.Code -eq 0)
if ($okHttps) { Write-Ok '③ HTTPS     GCM 凭证有效，ls-remote 成功' }
else { Write-No ('③ HTTPS     ' + (($rHttps.Text -split "`r?`n") | Where-Object { $_ -match '\S' } | Select-Object -First 1)) }

$anyCli = ($ok22 -or $ok443 -or $okHttps)
Write-Host ''
if ($anyCli) { Write-Host '结论：CLI 至少一条通道可用。' -ForegroundColor Green }
else { Write-Host '结论：CLI 三级全部不可用，需直接转 GitHub Desktop。' -ForegroundColor Red }

if ($NoPush) { if ($anyCli) { exit 0 } else { exit 1 } }

# ---------------------------------------------------------------- 2. 真实推送（经 shim 自动轮换）

Write-Title '2. 执行 git push（shim 将按 ① → ② → ③ 自动轮换）'

if (-not $anyCli) {
    Write-Host '无可用 CLI 通道，跳过命令行推送。' -ForegroundColor Yellow
} else {
    $pushOut = (& git @GitPushArgs 2>&1 | Out-String)
    Write-Host $pushOut.Trim()
    if ($LASTEXITCODE -eq 0) {
        Write-Host '推送成功。' -ForegroundColor Green
        exit 0
    }
    Write-Host ("git push 退出码 {0}。" -f $LASTEXITCODE) -ForegroundColor Red
}

# ---------------------------------------------------------------- 3. 第四级：GitHub Desktop 兜底

Write-Title '3. 兜底到 GitHub Desktop（第④级）'

$desktopExe = Join-Path $env:LOCALAPPDATA 'GitHubDesktop\GitHubDesktop.exe'
Write-Host '命令行三级轮换已用尽。请用 GitHub Desktop 完成本次推送：'
Write-Host '  1) 确认 Desktop 右上角账号为 hmbphxkw76-byte（Settings > Accounts）'
Write-Host '  2) File > Add Local Repository，选择本仓库（若已添加会直接显示）'
Write-Host '  3) 点击 Push origin（或 Ctrl+P）'

if ($NoLaunchDesktop) {
    Write-Host '（-NoLaunchDesktop 已指定，未自动拉起 Desktop。）'
} elseif (Test-Path $desktopExe) {
    Write-Host ''
    Write-Host '正在尝试打开 Desktop 并定位到本仓库…'
    try {
        Start-Process -FilePath $desktopExe -ArgumentList (Get-Location).Path -ErrorAction Stop
        Write-Host '已拉起 Desktop。' -ForegroundColor Green
    } catch {
        Write-Host ("拉起失败：{0}" -f $_.Exception.Message) -ForegroundColor Yellow
    }
} else {
    Write-Host '未检测到 GitHub Desktop，如需该兜底通道请先安装：winget install --id GitHub.GitHubDesktop --exact'
}
exit 2
