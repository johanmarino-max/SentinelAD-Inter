<#
.SYNOPSIS
    Despliegue y validación condicional de INV_Setup.exe (Inventario de Equipos).

.DESCRIPTION
    Evalúa en cada estación si cumple los requisitos técnicos antes de instalar o lanzar INV.exe:
    1. Guarda anti-servidor y anti-BD (Test-SentinelWorkstationGuard).
    2. Verifica .NET Framework >= 4.7.2 (Release >= 461808).
    3. Verifica que Win32_ComputerSystemProduct.IdentifyingNumber sea un serial WMI válido (no genérico).
    4. Prueba conectividad HTTPS (HTTP 200-399) hacia la URL de plataforma web parametrizada.
    Solo si todas las precondiciones pasan, instala silenciosamente INV_Setup.exe con /ALLUSERS
    (si no está instalado) y registra el estado estructurado en JSON para reporte central.

.PARAMETER SetupPath
    Ruta local o UNC de INV_Setup.exe.

.PARAMETER InventoryWebUrl
    URL base de la plataforma web de inventario (si se omite, se lee de sentinel_client.json).

.PARAMETER LaunchIfReady
    Si se especifica y el equipo cumple todas las condiciones en sesión de usuario, abre INV.exe.
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string]$SetupPath = '',
    [string]$InventoryWebUrl = '',
    [string]$InstalledExePath = 'C:\Program Files (x86)\GestionINV2\INV.exe',
    [switch]$LaunchIfReady,
    [switch]$AllowGenericSerial,
    [string]$ReportOutputDir = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Continue'

Import-Module (Join-Path $PSScriptRoot 'Sentinel-ClientCore.psm1') -Force
$logName = 'sentinel_inventory'

$clientCfg = Get-SentinelClientConfig
if (-not $InventoryWebUrl -and $clientCfg -and $clientCfg.inventoryWebUrl) {
    $InventoryWebUrl = [string]$clientCfg.inventoryWebUrl
}
if (-not $SetupPath -and $clientCfg -and $clientCfg.shareServer -and $clientCfg.shareName) {
    $SetupPath = "\\$($clientCfg.shareServer)\$($clientCfg.shareName)\Packages\INV_Setup.exe"
}

$guard = Test-SentinelWorkstationGuard
if (-not $guard.IsSafe) {
    $reason = $guard.BlockReasons -join ' | '
    Write-SentinelLog "INV_Setup bloqueado por guarda de seguridad: $reason" 'ERROR' $logName
    return [PSCustomObject]@{ ComputerName = $env:COMPUTERNAME; Eligible = $false; Status = 'Bloqueado_Seguridad'; Reason = $reason }
}

if (-not $InventoryWebUrl) {
    $msg = 'No se especificó InventoryWebUrl (ni parámetro ni sentinel_client.json).'
    Write-SentinelLog $msg 'ERROR' $logName
    throw $msg
}

# 1. Verificar .NET Framework >= 4.7.2 (Release >= 461808)
$ndpKey = 'HKLM:\SOFTWARE\Microsoft\NET Framework Setup\NDP\v4\Full'
$dotNetRelease = if (Test-Path $ndpKey) { (Get-ItemProperty $ndpKey -ErrorAction SilentlyContinue).Release } else { 0 }
$hasDotNet472 = ([int]$dotNetRelease -ge 461808)

# 2. Verificar número de serie WMI válido (misma propiedad que consulta INV.exe)
$prod = Get-CimInstance -ClassName Win32_ComputerSystemProduct -ErrorAction SilentlyContinue
$serial = if ($prod) { ([string]$prod.IdentifyingNumber).Trim() } else { '' }
$invalidSerials = @('', 'Default string', 'To be filled by O.E.M.', 'System Serial Number', 'None', 'N/A', 'NA', '0', '0000000', '123456789')
$hasValidSerial = ($serial.Length -ge 4) -and ($invalidSerials -notcontains $serial)

# 3. Verificar conectividad HTTPS hacia la plataforma web configurada
$webReachable = $false
$webStatus = 'No_Probado'
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 -bor [Net.SecurityProtocolType]::Tls11 -bor [Net.SecurityProtocolType]::Tls
    $resp = Invoke-WebRequest -Uri $InventoryWebUrl -UseBasicParsing -TimeoutSec 10 -ErrorAction Stop
    $webReachable = ($resp.StatusCode -ge 200 -and $resp.StatusCode -lt 400)
    $webStatus = "HTTP_$($resp.StatusCode)"
} catch {
    $webStatus = $_.Exception.Message
}

# Evaluar elegibilidad real para cargar información
$failReasons = @()
if (-not $hasDotNet472)   { $failReasons += "Falta .NET Framework 4.7.2 (Release=$dotNetRelease)" }
if (-not $webReachable)   { $failReasons += "Sin acceso a $InventoryWebUrl ($webStatus)" }
if (-not $hasValidSerial -and -not $AllowGenericSerial) {
    $failReasons += "Serial WMI inválido o genérico ('$serial')"
}

$alreadyInstalled = Test-Path $InstalledExePath
$status = 'Omitido'
$installExitCode = $null

if ($failReasons.Count -gt 0) {
    $status = 'No_Apto_Para_Carga'
    Write-SentinelLog "Equipo NO apto para INV_Setup ($($failReasons -join '; '))" 'WARN' $logName
} else {
    Write-SentinelLog "Pre-chequeo INV EXITOSO (Serial=$serial | .NET=$dotNetRelease | Web=$webStatus)." 'OK' $logName

    if (-not $alreadyInstalled) {
        if (-not $SetupPath -or -not (Test-Path $SetupPath)) {
            $status = 'Falta_Instalador_SetupPath'
            Write-SentinelLog "No se encontró INV_Setup.exe en: $SetupPath" 'ERROR' $logName
        } elseif ($PSCmdlet.ShouldProcess($env:COMPUTERNAME, "Instalar silenciosamente INV_Setup.exe desde $SetupPath")) {
            $innoLog = Join-Path (Get-SentinelLogDirectory) 'INV_Setup_Inno.log'
            Unblock-File -Path $SetupPath -ErrorAction SilentlyContinue
            $proc = Start-Process -FilePath $SetupPath -ArgumentList "/ALLUSERS /VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP- /LOG=`"$innoLog`"" -PassThru
            $exited = $proc.WaitForExit(60000)
            $installExitCode = if ($exited) { $proc.ExitCode } else { -1 }
            $alreadyInstalled = Test-Path $InstalledExePath
            $status = if ($exited -and $installExitCode -eq 0 -and $alreadyInstalled) { 'Instalado_Listo' } elseif (-not $exited) { 'Timeout_Instalacion' } else { "Error_Instalacion_$installExitCode" }
            Write-SentinelLog "Resultado instalación INV_Setup.exe: $status" $(if ($alreadyInstalled) { 'OK' } else { 'ERROR' }) $logName
        } else {
            $status = 'Simulado_Instalar'
        }
    } else {
        $status = 'Ya_Instalado_Apto'
        Write-SentinelLog "INV.exe ya está instalado y cumple condiciones para cargar datos." 'OK' $logName
    }

    if ($LaunchIfReady -and $alreadyInstalled -and $status -in @('Instalado_Listo', 'Ya_Instalado_Apto')) {
        if ($PSCmdlet.ShouldProcess($InstalledExePath, 'Iniciar aplicación Inventario de Equipos en sesión')) {
            Start-Process -FilePath $InstalledExePath
        }
    }
}

$result = [PSCustomObject]@{
    ComputerName     = $env:COMPUTERNAME
    Timestamp        = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    SerialWMI        = $serial
    DotNet472        = $hasDotNet472
    WebReachable     = $webReachable
    WebStatus        = $webStatus
    AlreadyInstalled = $alreadyInstalled
    InstallExitCode  = $installExitCode
    Eligible         = ($failReasons.Count -eq 0)
    Status           = $status
    Reasons          = ($failReasons -join '; ')
}

$jsonOut = $result | ConvertTo-Json -Depth 3
$jsonOut | Set-Content -Path (Join-Path (Get-SentinelLogDirectory) 'inventory_status.json') -Encoding UTF8
if ($ReportOutputDir -and (Test-Path $ReportOutputDir)) {
    try { $jsonOut | Set-Content -Path (Join-Path $ReportOutputDir ("{0}_inventory.json" -f $env:COMPUTERNAME)) -Encoding UTF8 -ErrorAction Stop } catch {}
}

$result
