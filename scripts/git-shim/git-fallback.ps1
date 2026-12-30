# git-fallback.ps1 — 全局 git 包装器（仅影响 github.com 通道选择）
# 通道轮换：SSH(22) → SSH(443) → HTTPS；三者都失败则停止（等下一次，不静默降级）。
# 逃生开关：GIT_SHIM_DISABLE=1 时完全透传原生 git；GIT_SHIM_FIRST=https 反转为 HTTPS 优先。
#
# 注意：不要改回 param(...) 形式。PowerShell 参数绑定会吞掉单字母开关（如 `-v`），
# 导致 `git remote -v` 丢失 URL、gh 报 "no git remotes found"。
$GitArgs = @($args)

$ErrorActionPreference = 'Continue'
$ShimDir = $PSScriptRoot

function Get-RealGit {
    $p = Join-Path $ShimDir 'real-git.path'
    if (Test-Path $p) { return (Get-Content $p -Raw).Trim() }
    return 'C:\Program Files\Git\cmd\git.exe'
}

$RealGit = Get-RealGit
if (-not (Test-Path $RealGit)) {
    Write-Host "[git-shim] 找不到真实 git：$RealGit" -ForegroundColor Red
    exit 127
}

if ($env:GIT_SHIM_DISABLE -eq '1') {
    & $RealGit @GitArgs
    exit $LASTEXITCODE
}

# 仅在「失败 + 报错文本像网络/通道问题」时才回退；其余错误直接透传，避免误伤本地操作
$TransportRx = 'could not resolve|connection refused|connection timed out|timed?\s?out|timeout|permission denied \(publickey\)|host key verification|unable to access|could not read from remote|the remote end hung up|ssl|tls|proxy|authentication failed|repository not found|network is unreachable|broken pipe|unexpected disconnect|fatal: could not read'

# 一次尝试 = 若干 -c 配置项（URL 改写 + 需要时的 ssh 命令）+ 原始 git 参数
function Invoke-GitAttempt {
    param([string[]]$GitCmdArgs, [string[]]$Config)
    $full = New-Object System.Collections.Generic.List[string]
    foreach ($c in $Config) { $full.Add('-c'); $full.Add($c) }
    foreach ($a in $GitCmdArgs) { $full.Add($a) }
    $arr = $full.ToArray()
    # 捕获合并输出（本机环境下 Tee 流式回传不稳，改用变量捕获后显式回显）
    $out = & $RealGit @arr 2>&1
    $code = $LASTEXITCODE
    $text = ($out | Out-String)
    if ($text) { Write-Host $text }
    return [pscustomobject]@{ Code = $code; Text = $text }
}

# 三个通道的归一化配置：
#   SSH(22) —— 把 https 存储形态改写为 scp 风格，走默认 22 端口
#   SSH(443) —— 改写为 ssh.github.com（scp 风格，规避 simple variant 不支持 URL 端口的限制），
#               并用 core.sshCommand 指定 -p 443
#   HTTPS   —— 把 scp 风格改写回 https，凭证由 GCM 提供
$attemptSsh = @(
    'url.git@github.com:.insteadOf=https://github.com/'
)
$attemptSsh443 = @(
    'url.git@ssh.github.com:.insteadOf=https://github.com/',
    'url.git@ssh.github.com:.insteadOf=git@github.com:',
    'core.sshCommand=ssh -p 443'
)
$attemptHttps = @(
    'url.https://github.com/.insteadOf=git@github.com:'
)

$first = 'ssh'
if ($env:GIT_SHIM_FIRST -eq 'https') { $first = 'https' }

if ($first -eq 'ssh') {
    $chain  = @($attemptSsh, $attemptSsh443, $attemptHttps)
    $labels = @('SSH(22)', 'SSH(443)', 'HTTPS')
} else {
    $chain  = @($attemptHttps, $attemptSsh443, $attemptSsh)
    $labels = @('HTTPS', 'SSH(443)', 'SSH(22)')
}

# 顺序尝试：成功即返回；某步失败但不是通道类错误，立即返回（不误伤本地错误）
$last = $null
for ($i = 0; $i -lt $chain.Count; $i++) {
    $r = Invoke-GitAttempt -GitCmdArgs $GitArgs -Config $chain[$i]
    if ($r.Code -eq 0) { exit 0 }
    $last = $r
    if ($r.Text -notmatch $TransportRx) { exit $r.Code }
    if ($i -lt $chain.Count - 1) {
        Write-Host ("[git-shim] {0} 不可用，改用 {1} 重试…" -f $labels[$i], $labels[$i + 1])
    }
}
Write-Host ("[git-shim] 全通道不可用（{0} → {1} → {2}）：已停止，等下一次再试（临时绕过：GIT_SHIM_DISABLE=1）。" -f $labels[0], $labels[1], $labels[2])
exit $last.Code
