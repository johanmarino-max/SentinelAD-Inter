<#
.SYNOPSIS
    Asistente inicial de configuración y verificación de requisitos para SentinelAD.

.DESCRIPTION
    1. Copia config\organization.example.json a config\organization.json si aún no existe.
    2. Opcionalmente copia .env.example a .env si se solicita (-CreateEnv).
    3. Verifica requisitos locales: PowerShell >= 5.1, Python >= 3.10, Microsoft Edge/Chrome (para PDF),
       instalador packages\INV_Setup.exe y carpeta de secretos DPAPI (%USERPROFILE%\.sentinel-secrets).
    4. Permite crear la credencial DPAPI de Active Directory de forma interactiva (-CreateCredential).

.EXAMPLE
    .\scripts\Initialize-SentinelAD.ps1
    .\scripts\Initialize-SentinelAD.ps1 -CreateCredential
#>
[CmdletBinding()]
param(
    [switch]$CreateEnv,
    [switch]$CreateCredential
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path $PSScriptRoot -Parent
$exampleJson = Join-Path $repoRoot 'config\organization.example.json'
$targetJson = Join-Path $repoRoot 'config\organization.json'
$exampleEnv = Join-Path $repoRoot '.env.example'
$targetEnv = Join-Path $repoRoot '.env'
$invSetup = Join-Path $repoRoot 'packages\INV_Setup.exe'
$secretsDir = Join-Path $env:USERPROFILE '.sentinel-secrets'
$credFile = Join-Path $secretsDir 'ad_cred.xml'

Write-Host "=== Inicialización de SentinelAD ===" -ForegroundColor Cyan

# 1. Archivo de configuración principal
if (-not (Test-Path $exampleJson)) {
    throw "No se encontró la plantilla: $exampleJson"
}

if (-not (Test-Path $targetJson)) {
    Copy-Item -Path $exampleJson -Destination $targetJson -Force
    Write-Host "[+] Creado config\organization.json desde la plantilla. Edítalo con los datos de tu dominio AD." -ForegroundColor Green
} else {
    Write-Host "[OK] config\organization.json ya existe." -ForegroundColor Gray
}

if ($CreateEnv -and (Test-Path $exampleEnv) -and -not (Test-Path $targetEnv)) {
    Copy-Item -Path $exampleEnv -Destination $targetEnv -Force
    Write-Host "[+] Creado .env desde .env.example." -ForegroundColor Green
}

# 2. Verificación de requisitos técnicos
Write-Host "`n[*] Verificando requisitos del entorno..." -ForegroundColor Cyan

$psVer = $PSVersionTable.PSVersion
$psOk = ($psVer.Major -gt 5) -or ($psVer.Major -eq 5 -and $psVer.Minor -ge 1)
Write-Host ("  - PowerShell {0}: {1}" -f $psVer, $(if ($psOk) { 'OK' } else { 'ACTUALIZAR (>= 5.1)' })) -ForegroundColor $(if ($psOk) { 'Green' } else { 'Red' })

$pyOk = $false
$pyText = 'No encontrado'
$pyCmd = Get-Command python -ErrorAction SilentlyContinue
if ($pyCmd) {
    try {
        $pyOut = (& python --version 2>&1) | Out-String
        if ($pyOut -match 'Python\s+(\d+)\.(\d+)') {
            $maj = [int]$Matches[1]; $min = [int]$Matches[2]
            $pyOk = ($maj -gt 3) -or ($maj -eq 3 -and $min -ge 10)
            $pyText = $pyOut.Trim()
        }
    } catch {}
}
Write-Host ("  - Python (>= 3.10): {0} -> {1}" -f $pyText, $(if ($pyOk) { 'OK' } else { 'INSTALAR PYTHON 3.10+' })) -ForegroundColor $(if ($pyOk) { 'Green' } else { 'Yellow' })

$browserCandidates = @(
    "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe",
    "${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe",
    "$env:ProgramFiles\Google\Chrome\Application\chrome.exe",
    "${env:ProgramFiles(x86)}\Google\Chrome\Application\chrome.exe",
    "$env:LocalAppData\Google\Chrome\Application\chrome.exe"
)
$browserFound = $browserCandidates | Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1
Write-Host ("  - Motor PDF (Edge/Chrome): {0}" -f $(if ($browserFound) { "OK ($browserFound)" } else { 'No detectado (requerido para exportar PDF)' })) -ForegroundColor $(if ($browserFound) { 'Green' } else { 'Yellow' })

$invOk = Test-Path $invSetup
Write-Host ("  - Instalador packages\INV_Setup.exe: {0}" -f $(if ($invOk) { 'OK' } else { 'Faltante' })) -ForegroundColor $(if ($invOk) { 'Green' } else { 'Yellow' })

# 3. Directorio de secretos DPAPI
if (-not (Test-Path $secretsDir)) {
    New-Item -ItemType Directory -Path $secretsDir -Force | Out-Null
}
if ($CreateCredential) {
    Write-Host "`n[*] Solicitando credencial administrativa de Active Directory para cifrado DPAPI..." -ForegroundColor Cyan
    $cred = Get-Credential
    $cred | Export-Clixml -Path $credFile
    Write-Host "[+] Credencial DPAPI guardada en: $credFile" -ForegroundColor Green
} elseif (-not (Test-Path $credFile)) {
    Write-Host ("`n[!] Aún no existe la credencial DPAPI en: {0}" -f $credFile) -ForegroundColor Yellow
    Write-Host "    Ejecuta: .\scripts\Initialize-SentinelAD.ps1 -CreateCredential" -ForegroundColor Yellow
} else {
    Write-Host ("  - Credencial DPAPI: OK ({0})" -f $credFile) -ForegroundColor Green
}

Write-Host "`nSiguientes pasos recomendados:" -ForegroundColor Cyan
Write-Host "  1. Edita config\organization.json con la IP de tu DC, dominio, OUs y URL de inventario."
Write-Host "  2. Simula la organización de equipos: .\scripts\ad\Organize-ADComputers.ps1 -WhatIf"
Write-Host "  3. Simula el despliegue de GPOs:     .\scripts\ad\Deploy-SentinelGPOs.ps1 -WhatIf"
Write-Host "  4. Inicia el panel web:              .\dashboard\Start-SentinelDashboard.ps1"
