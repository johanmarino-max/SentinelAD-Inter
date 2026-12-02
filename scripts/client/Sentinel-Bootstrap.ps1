<#
.SYNOPSIS
    Script de arranque (Bootstrap v2.1) ejecutado por GPO en estaciones de trabajo gestionadas.

.DESCRIPTION
    Se ejecuta con privilegios SYSTEM al inicio del equipo (GPO) o vía Push Online:
    1. Aborta inmediatamente si el equipo es Servidor o Controlador de Dominio.
    2. Habilita WinRM (puerto 5985) y regla de Firewall restringida a las subredes de administración TI.
    3. Sincroniza scripts e INV_Setup.exe desde \\<ShareServer>\<ShareName>\ hacia C:\ProgramData\SentinelAD\.
    4. Registra calendario automático completo de tareas:
       - SentinelAD_Maintenance_Weekly  : Domingos 02:00 AM (StartWhenAvailable para laptops/salas apagadas).
       - SentinelAD_DeepHealth_Monthly  : Cada 30 días 03:00 AM (DISM RestoreHealth + SFC + limpieza profunda).
       - SentinelAD_Inventory_Check     : Al arranque con retardo aleatorio de 3 min (si aún no está instalado/verificado).
    5. Si no existe cpu_status.json, ejecuta una vez Invoke-SentinelMaintenance.ps1 -ProcessorsOnly (oculto, timeout 120 s).
    6. Si el equipo nunca ha completado mantenimiento v2.0/v2.1 o inventario, los dispara en segundo plano.
#>
param(
    [string]$ShareServer = '',
    [string]$ShareName = 'SentinelDeploy$',
    [string[]]$AdminSubnets = @(),
    [string]$InventoryWebUrl = '',
    [string]$InstallerName = 'INV_Setup.exe',
    [string]$InstalledExePath = 'C:\Program Files (x86)\GestionINV2\INV.exe'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'SilentlyContinue'

# Guarda obligatoria: jamás ejecutar en Windows Server / Domain Controllers
$os = Get-CimInstance -ClassName Win32_OperatingSystem
if (-not $os -or $os.ProductType -ne 1) {
    exit 0
}

$localBase = 'C:\ProgramData\SentinelAD'
$localScripts = Join-Path $localBase 'Scripts'
$localPackages = Join-Path $localBase 'Packages'
$localLogs = Join-Path $localBase 'Logs'

New-Item -ItemType Directory -Path $localScripts -Force | Out-Null
New-Item -ItemType Directory -Path $localPackages -Force | Out-Null
New-Item -ItemType Directory -Path $localLogs -Force | Out-Null

# Cargar configuración cliente si existe (sentinel_client.json en carpeta de arranque o local)
$cfgCandidates = @(
    (Join-Path $PSScriptRoot 'sentinel_client.json'),
    (Join-Path $localScripts 'sentinel_client.json')
)
foreach ($cfgPath in $cfgCandidates) {
    if (Test-Path $cfgPath) {
        try {
            $cfg = Get-Content -Path $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if (-not $ShareServer -and $cfg.shareServer) { $ShareServer = [string]$cfg.shareServer }
            if ($ShareName -eq 'SentinelDeploy$' -and $cfg.shareName) { $ShareName = [string]$cfg.shareName }
            if ($AdminSubnets.Count -eq 0 -and $cfg.adminSubnets) { $AdminSubnets = @($cfg.adminSubnets) }
            if (-not $InventoryWebUrl -and $cfg.inventoryWebUrl) { $InventoryWebUrl = [string]$cfg.inventoryWebUrl }
            if ($cfg.installerName) { $InstallerName = [string]$cfg.installerName }
            if ($cfg.installedExePath) { $InstalledExePath = [string]$cfg.installedExePath }
            break
        } catch {}
    }
}

# Normalizar AdminSubnets en caso de recibirse como cadena separada por comas desde línea de comandos GPO
if ($AdminSubnets.Count -eq 1 -and $AdminSubnets[0] -like '*,*') {
    $AdminSubnets = @($AdminSubnets[0] -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}
if ($AdminSubnets.Count -eq 0 -and $ShareServer) {
    $AdminSubnets = @($ShareServer)
}

$shareScripts = if ($ShareServer) { "\\$ShareServer\$ShareName\Scripts" } else { '' }
$sharePackages = if ($ShareServer) { "\\$ShareServer\$ShareName\Packages" } else { '' }
$shareLogs = if ($ShareServer) { "\\$ShareServer\$ShareName\Logs" } else { '' }

# 1. Configurar WinRM para administración remota controlada desde TI
try {
    Set-Service -Name WinRM -StartupType Automatic
    if ((Get-Service -Name WinRM).Status -ne 'Running') {
        Start-Service -Name WinRM
    }
    Enable-PSRemoting -Force -SkipNetworkProfileCheck | Out-Null

    $ruleName = 'SentinelAD-WinRM-Admin-5985'
    $existingRule = Get-NetFirewallRule -Name $ruleName -ErrorAction SilentlyContinue
    if (-not $existingRule -and $AdminSubnets.Count -gt 0) {
        New-NetFirewallRule -Name $ruleName `
            -DisplayName 'SentinelAD TI - WinRM HTTP (5985)' `
            -Direction Inbound `
            -Protocol TCP `
            -LocalPort 5985 `
            -RemoteAddress $AdminSubnets `
            -Action Allow `
            -Profile Domain, Private | Out-Null
    }
} catch {}

# 2. Sincronizar scripts e instalador desde el repositorio central del servidor AD
if ($shareScripts -and (Test-Path $shareScripts)) {
    Copy-Item -Path (Join-Path $shareScripts '*') -Destination $localScripts -Recurse -Force
    Get-ChildItem $localScripts -Filter '*.ps*' -ErrorAction SilentlyContinue | Unblock-File -ErrorAction SilentlyContinue
}
$shareInvExe = if ($sharePackages) { Join-Path $sharePackages $InstallerName } else { '' }
$localInvExe = Join-Path $localPackages $InstallerName
if ($shareInvExe -and (Test-Path $shareInvExe)) {
    Copy-Item -Path $shareInvExe -Destination $localInvExe -Force
    Unblock-File -Path $localInvExe -ErrorAction SilentlyContinue
}

# Persistir sentinel_client.json localmente para ejecuciones programadas posteriores
if ($ShareServer -or $InventoryWebUrl) {
    [PSCustomObject]@{
        shareServer      = $ShareServer
        shareName        = $ShareName
        adminSubnets     = $AdminSubnets
        inventoryWebUrl  = $InventoryWebUrl
        installerName    = $InstallerName
        installedExePath = $InstalledExePath
    } | ConvertTo-Json -Depth 3 | Set-Content -Path (Join-Path $localScripts 'sentinel_client.json') -Encoding UTF8
}

$scriptsVersion = '2.1'
$principal = New-ScheduledTaskPrincipal -UserId 'NT AUTHORITY\SYSTEM' -LogonType ServiceAccount -RunLevel Highest
$maintScript = Join-Path $localScripts 'Invoke-SentinelMaintenance.ps1'
$bootstrapErrors = @()
$maintTriggered = $false
$cpuCheckTriggered = $false
$invTriggered = $false
$reportArg = if ($shareLogs) { " -ReportOutputDir `"$shareLogs`"" } else { '' }

if (Test-Path $maintScript) {
    try {
        # 3A. Tarea Semanal: Domingos 02:00 AM (o al encender si estuvo apagado gracias a StartWhenAvailable)
        $weeklyArgs = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$maintScript`" -CleanDisk -OptimizeSystem -RemoveBloatware$reportArg"
        $weeklyAction = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $weeklyArgs
        $weeklyTrigger = New-ScheduledTaskTrigger -Weekly -DaysOfWeek Sunday -At 2:00AM
        $weeklySettings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Hours 2)
        Register-ScheduledTask -TaskName 'SentinelAD_Maintenance_Weekly' -Action $weeklyAction -Trigger $weeklyTrigger -Principal $principal -Settings $weeklySettings -Force -ErrorAction Stop | Out-Null

        # 3B. Tarea Mensual de Integridad Profunda: cada 30 días a las 03:00 AM (DISM RestoreHealth + SFC)
        # Se usa -Daily -DaysInterval 30 porque -Once con -RepetitionInterval sin -RepetitionDuration caduca en Windows Task Scheduler.
        $monthlyArgs = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$maintScript`" -CleanDisk -CheckIntegrity$reportArg"
        $monthlyAction = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $monthlyArgs
        $monthlyTrigger = New-ScheduledTaskTrigger -Daily -DaysInterval 30 -At '03:00'
        $monthlySettings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Hours 3)
        Register-ScheduledTask -TaskName 'SentinelAD_DeepHealth_Monthly' -Action $monthlyAction -Trigger $monthlyTrigger -Principal $principal -Settings $monthlySettings -Force -ErrorAction Stop | Out-Null
    } catch {
        $bootstrapErrors += "TareasMantenimiento: $($_.Exception.Message)"
    }

    # 3C. Evaluación única de política de procesadores en BCD (si no existe cpu_status.json, oculto con timeout de 120 s)
    $cpuStatusFile = Join-Path $localLogs 'cpu_status.json'
    if (-not (Test-Path $cpuStatusFile)) {
        try {
            $cpuArgs = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$maintScript`" -ProcessorsOnly$reportArg"
            $cpuProc = Start-Process -FilePath 'powershell.exe' -ArgumentList $cpuArgs -PassThru -WindowStyle Hidden -ErrorAction Stop
            $null = $cpuProc.Handle
            if ($cpuProc.WaitForExit(120000)) {
                $cpuProc.WaitForExit()
                $cpuCheckTriggered = $true
            } else {
                & taskkill.exe /PID $cpuProc.Id /T /F 2>&1 | Out-Null
                $null = $cpuProc.WaitForExit(5000)
                $bootstrapErrors += 'ProcessorsOnly: Timeout de 120 s vencido'
            }
        } catch {
            $bootstrapErrors += "ProcessorsOnly: $($_.Exception.Message)"
        }
    }

    # 3D. Si nunca se ha completado el mantenimiento v2.0 o v2.1 real en este equipo, lanzarlo en segundo plano
    try {
        $maintStatusFile = Join-Path $localLogs 'maintenance_status.json'
        $needsFirstRun = $true
        if (Test-Path $maintStatusFile) {
            try {
                $mObj = Get-Content $maintStatusFile -Raw | ConvertFrom-Json
                if ($mObj.MaintenanceVer -in @('2.0', '2.1') -and ($mObj.WhatIf -eq $false)) {
                    $needsFirstRun = $false
                }
            } catch {}
        }
        $weeklyTask = Get-ScheduledTask -TaskName 'SentinelAD_Maintenance_Weekly' -ErrorAction SilentlyContinue
        $weeklyTaskState = if ($weeklyTask) { [string]$weeklyTask.State } else { '' }
        if ($needsFirstRun -and $weeklyTask -and $weeklyTaskState -ne 'Running') {
            Start-ScheduledTask -TaskName 'SentinelAD_Maintenance_Weekly' -ErrorAction Stop
            $maintTriggered = $true
        }
    } catch {
        $bootstrapErrors += "DisparoMantenimiento: $($_.Exception.Message)"
    }
}

# 4. Tarea de pre-chequeo e instalación silenciosa de INV_Setup.exe
$invScript = Join-Path $localScripts 'Invoke-SentinelInventoryCheck.ps1'
$invExeTarget = if (Test-Path $localInvExe) { $localInvExe } else { $shareInvExe }
if (Test-Path $invScript) {
    try {
        $invWebArg = if ($InventoryWebUrl) { " -InventoryWebUrl `"$InventoryWebUrl`"" } else { '' }
        $invArgs = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$invScript`" -SetupPath `"$invExeTarget`" -InstalledExePath `"$InstalledExePath`"$invWebArg$reportArg"
        $invAction = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $invArgs
        $invTrigger = New-ScheduledTaskTrigger -AtStartup -RandomDelay (New-TimeSpan -Minutes 3)
        $invSettings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable
        Register-ScheduledTask -TaskName 'SentinelAD_Inventory_Check' -Action $invAction -Trigger $invTrigger -Principal $principal -Settings $invSettings -Force -ErrorAction Stop | Out-Null

        $invTask = Get-ScheduledTask -TaskName 'SentinelAD_Inventory_Check' -ErrorAction SilentlyContinue
        $invTaskState = if ($invTask) { [string]$invTask.State } else { '' }
        if (-not (Test-Path (Join-Path $localLogs 'inventory_status.json')) -and $invTask -and $invTaskState -ne 'Running') {
            Start-ScheduledTask -TaskName 'SentinelAD_Inventory_Check' -ErrorAction Stop
            $invTriggered = $true
        }
    } catch {
        $bootstrapErrors += "TareaInventario: $($_.Exception.Message)"
    }
}

$shareLogsAccess = if ($shareLogs) { Test-Path $shareLogs } else { $false }
$winrmSvc = Get-Service -Name WinRM -ErrorAction SilentlyContinue

[PSCustomObject]@{
    ComputerName         = $env:COMPUTERNAME
    BootstrapAt          = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    ScriptsVersion       = $scriptsVersion
    ShareServer          = $ShareServer
    OS                   = $os.Caption
    WinRMStatus          = if ($winrmSvc) { $winrmSvc.Status.ToString() } else { 'NoDisponible' }
    ShareLogsAccessible  = $shareLogsAccess
    CpuCheckTriggered    = $cpuCheckTriggered
    MaintenanceTriggered = $maintTriggered
    InventoryTriggered   = $invTriggered
    Errors               = $bootstrapErrors
} | ConvertTo-Json -Depth 3 | Set-Content -Path (Join-Path $localLogs 'bootstrap_status.json') -Encoding UTF8
