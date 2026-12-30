param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('Add', 'Remove')]
    [string]$Action
)

# Run as administrator.
#   Add    : prepend %USERPROFILE%\.git-shim to Machine PATH (idempotent)
#   Remove : drop that entry from Machine PATH

$d = Join-Path $env:USERPROFILE '.git-shim'
$m = [Environment]::GetEnvironmentVariable('Path', 'Machine')
$parts = @($m -split ';' | Where-Object { $_ -and ($_ -ne $d) })

if ($Action -eq 'Add') {
    [Environment]::SetEnvironmentVariable('Path', "$d;" + ($parts -join ';'), 'Machine')
    Write-Host "Added to Machine PATH: $d"
} else {
    [Environment]::SetEnvironmentVariable('Path', ($parts -join ';'), 'Machine')
    Write-Host "Removed from Machine PATH: $d"
}

Write-Host "---- current Machine PATH ----"
Write-Host ([Environment]::GetEnvironmentVariable('Path', 'Machine'))
