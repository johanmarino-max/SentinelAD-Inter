<#
.SYNOPSIS
    Inicia (si no está activo) el Panel Web de Control SentinelAD y abre el navegador.
#>
$ErrorActionPreference = 'Stop'
$serverPy = Join-Path $PSScriptRoot 'server.py'
$repoRoot = Split-Path $PSScriptRoot -Parent
$cfgPath = Join-Path $repoRoot 'config\organization.json'

$dashHost = if ($env:SENTINEL_DASHBOARD_HOST) { $env:SENTINEL_DASHBOARD_HOST } else { '127.0.0.1' }
$port = if ($env:SENTINEL_DASHBOARD_PORT) { [int]$env:SENTINEL_DASHBOARD_PORT } else { 8765 }

if (Test-Path $cfgPath) {
    try {
        $cfg = Get-Content -Path $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($cfg.dashboard) {
            if (-not $env:SENTINEL_DASHBOARD_HOST -and $cfg.dashboard.host) { $dashHost = [string]$cfg.dashboard.host }
            if (-not $env:SENTINEL_DASHBOARD_PORT -and $cfg.dashboard.port) { $port = [int]$cfg.dashboard.port }
        }
    } catch {}
}

$url = "http://${dashHost}:${port}/"

$listening = Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue
if (-not $listening) {
    Write-Host "[*] Iniciando servidor web SentinelAD en $url ..." -ForegroundColor Cyan
    Start-Process -FilePath 'python' -ArgumentList "`"$serverPy`"" -WindowStyle Hidden
    Start-Sleep -Seconds 2
} else {
    Write-Host "[*] El servidor web SentinelAD ya está activo en $url" -ForegroundColor Green
}

Start-Process $url
