<#
.SYNOPSIS
    Suite automatizada avanzada de mantenimiento Windows 10/11 basada en WinUtil Pro.

.DESCRIPTION
    Traduce las fases seguras del procedimiento WinUtil a PowerShell nativo, offline y auditable,
    añadiendo mejoras corporativas de rendimiento y telemetría de salud para el Panel SentinelAD:
    - Guardas estrictas: aborta en servidores, controladores de dominio o equipos con BD locales.
    - Limpieza profunda: Windows\Temp, temporales de perfiles, caché de Windows Update,
      reportes WER, dumps CBS antiguos, caché temporal >7d de Edge/Chrome (sin tocar sesiones),
      DNS cache, papelera, DISM StartComponentCleanup, hibernación (solo Desktop) y TRIM/Defrag.
    - Optimización Pro: telemetría, historial, Delivery Optimization P2P, desactivación de Fast Startup
      (HiberbootEnabled=0 para garantizar GPOs), bloqueo de apps UWP en segundo plano,
      fsutil disablelastaccess=1, servicios seguros a Manual y plan de energía según chasis.
    - Depuración AppX: remoción de bloatware no esencial conservando herramientas de trabajo.
    - Integridad y apps: DISM RestoreHealth + SFC y actualización silenciosa con WinGet.
    - Reversión (-Undo) y reporte JSON enriquecido con salud de hardware/antivirus.

    v2.1:
    - DISM (StartComponentCleanup 180 s / RestoreHealth 1800 s), sfc /scannow y winget (600 s) se ejecutan
      con timeout; al vencer se mata el árbol de procesos (taskkill /T /F), se registra WARN y se continúa.
    - Política segura de procesadores: elimina un límite BCD `numproc` menor al total de procesadores
      lógicos reales (con respaldo previo del BCD). truncatememory/removememory solo se reportan.
    - Switch -ProcessorsOnly: solo diagnostica/corrige el límite de procesadores y escribe cpu_status.json.

.EXAMPLE
    .\Invoke-SentinelMaintenance.ps1 -CleanDisk -OptimizeSystem -RemoveBloatware -WhatIf

.EXAMPLE
    .\Invoke-SentinelMaintenance.ps1 -ProcessorsOnly -WhatIf
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [switch]$All,
    [switch]$CleanDisk,
    [switch]$OptimizeSystem,
    [switch]$RemoveBloatware,
    [switch]$CheckIntegrity,
    [switch]$UpdateApps,
    [switch]$Undo,
    [switch]$ProcessorsOnly,
    [string]$ReportOutputDir = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Continue'

Import-Module (Join-Path $PSScriptRoot 'Sentinel-ClientCore.psm1') -Force

if ($All) {
    $CleanDisk = $true
    $OptimizeSystem = $true
    $RemoveBloatware = $true
    $CheckIntegrity = $true
    $UpdateApps = $true
}

$logName = 'sentinel_maintenance'
$maintVer = '2.1'

function Invoke-SentinelTimedProcess {
    <#
    .SYNOPSIS
        Ejecuta un proceso oculto con timeout; si vence, mata todo el árbol de procesos (taskkill /T /F).
    .DESCRIPTION
        Retorna un objeto con Status ('Completed' | 'Timeout' | 'Error'), ExitCode y Seconds.
        Nunca lanza excepciones: el llamador decide cómo continuar.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [Parameter(Mandatory = $true)][string[]]$ArgumentList,
        [Parameter(Mandatory = $true)][int]$TimeoutSec,
        [string]$Label = ''
    )
    $res = [ordered]@{ Status = 'Error'; ExitCode = $null; Seconds = 0 }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $proc = Start-Process -FilePath $FilePath -ArgumentList $ArgumentList -PassThru -WindowStyle Hidden -ErrorAction Stop
        $null = $proc.Handle
        if ($proc.WaitForExit($TimeoutSec * 1000)) {
            $proc.WaitForExit()
            $res.Status = 'Completed'
            $res.ExitCode = [int]$proc.ExitCode
        } else {
            Write-SentinelLog "[$Label] Timeout de $TimeoutSec s vencido (PID $($proc.Id)); terminando árbol de procesos y continuando con las demás fases." 'WARN' $logName
            & taskkill.exe /PID $proc.Id /T /F 2>&1 | Out-Null
            $null = $proc.WaitForExit(10000)
            $res.Status = 'Timeout'
        }
    } catch {
        $res.Status = 'Error'
        Write-SentinelLog "[$Label] No se pudo ejecutar el proceso: $($_.Exception.Message)" 'WARN' $logName
    }
    $sw.Stop()
    $res.Seconds = [math]::Round($sw.Elapsed.TotalSeconds, 1)
    return [PSCustomObject]$res
}

function Invoke-SentinelDism {
    <#
    .SYNOPSIS
        Ejecuta DISM /Online /Cleanup-Image con timeout (evita cuelgues indefinidos en StartComponentCleanup).
    .DESCRIPTION
        Timeout por defecto: 180 s para StartComponentCleanup y 1800 s para RestoreHealth.
        Retorna Result = 'OK' | 'Timeout' | 'Error:<código>' y el ExitCode (si existe).
    #>
    param(
        [Parameter(Mandatory = $true)][ValidateSet('StartComponentCleanup', 'RestoreHealth')][string]$Operation,
        [int]$TimeoutSec = 0
    )
    if ($TimeoutSec -le 0) {
        $TimeoutSec = if ($Operation -eq 'RestoreHealth') { 1800 } else { 180 }
    }
    $r = Invoke-SentinelTimedProcess -FilePath 'dism.exe' -ArgumentList @('/Online', '/Cleanup-Image', "/$Operation", '/Quiet') -TimeoutSec $TimeoutSec -Label "DISM $Operation"
    $result = switch ($r.Status) {
        'Timeout'   { 'Timeout' }
        'Completed' { if ($r.ExitCode -eq 0 -or $r.ExitCode -eq 3010) { 'OK' } else { "Error:$($r.ExitCode)" } }
        default     { 'Error:SinEjecutar' }
    }
    if ($result -like 'Error:*') {
        Write-SentinelLog "DISM $Operation terminó con $result" 'WARN' $logName
    }
    return [PSCustomObject]@{ Result = $result; ExitCode = $r.ExitCode; Seconds = $r.Seconds }
}

Write-SentinelLog "=== Inicio de mantenimiento SentinelAD-WinUtil Pro en $env:COMPUTERNAME (WhatIf=$WhatIfPreference) ===" 'INFO' $logName

# 1. Guarda de seguridad obligatoria (anti-servidor / anti-BD)
$guard = Test-SentinelWorkstationGuard
if (-not $guard.IsSafe) {
    $reasonText = $guard.BlockReasons -join ' | '
    Write-SentinelLog "EJECUCIÓN ABORTADA POR SEGURIDAD: $reasonText" 'ERROR' $logName
    throw "Equipo bloqueado por guarda de seguridad: $reasonText"
}

$chassis = Get-SentinelChassisType
$health = Get-SentinelSystemHealth
$diskInfo = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='C:'"
$freeBeforeGB = [math]::Round($diskInfo.FreeSpace / 1GB, 2)
$diskTotalGB = [math]::Round($diskInfo.Size / 1GB, 2)
Write-SentinelLog "Equipo validado: $($guard.OSCaption) | Chasis: $chassis | Disco: $($health.DiskMediaType) | RAM: $($health.RAM_GB) GB | Libre C:: $freeBeforeGB/$diskTotalGB GB" 'INFO' $logName

# 1B. Modo solo-procesadores (-ProcessorsOnly): diagnostica/corrige numproc y sale sin limpiar ni optimizar
if ($ProcessorsOnly) {
    Write-SentinelLog "[Modo ProcessorsOnly] Evaluando política de procesadores (WhatIf=$WhatIfPreference)..." 'INFO' $logName
    $pol = Invoke-SentinelProcessorPolicy -LogName $logName -WhatIf:$WhatIfPreference
    $cpuStatus = [ordered]@{
        ComputerName     = $env:COMPUTERNAME
        Timestamp        = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        MaintenanceVer   = $maintVer
        CpuName          = $health.CPU
        CpuCores         = $health.CpuCores
        CpuLogical       = $pol.CpuLogical
        BcdNumProcBefore = $pol.BcdNumProcBefore
        BcdNumProcAfter  = $pol.BcdNumProcAfter
        Action           = $pol.Action
        RebootRequired   = [bool]$pol.RebootRequired
        BcdMemoryLimit   = $pol.BcdMemoryLimit
    }
    $cpuJson = ($cpuStatus | ConvertTo-Json -Depth 3)

    # En simulación no se escribe cpu_status.json real (evita que el Bootstrap lo tome como ya evaluado)
    $cpuFileName = if ($WhatIfPreference) { 'cpu_status_whatif.json' } else { 'cpu_status.json' }
    $cpuLocalPath = Join-Path (Get-SentinelLogDirectory) $cpuFileName
    $cpuJson | Set-Content -Path $cpuLocalPath -Encoding UTF8 -WhatIf:$false

    if ($ReportOutputDir -and -not $WhatIfPreference) {
        if (Test-Path $ReportOutputDir) {
            $cpuRemote = Join-Path $ReportOutputDir ("{0}_cpu.json" -f $env:COMPUTERNAME)
            try {
                $cpuJson | Set-Content -Path $cpuRemote -Encoding UTF8 -ErrorAction Stop
            } catch {
                Write-SentinelLog "No se pudo escribir '$cpuRemote': $($_.Exception.Message)" 'WARN' $logName
            }
        } else {
            Write-SentinelLog "Ruta ReportOutputDir no accesible: '$ReportOutputDir' (se conserva copia local en $cpuLocalPath)" 'WARN' $logName
        }
    }
    Write-SentinelLog "=== ProcessorsOnly finalizado: Acción=$($pol.Action) | numproc $($pol.BcdNumProcBefore)->$($pol.BcdNumProcAfter) | Lógicos=$($pol.CpuLogical) | Reinicio=$($pol.RebootRequired) ===" 'OK' $logName
    return [PSCustomObject]$cpuStatus
}

# 2. Modo Reversión (-Undo)
if ($Undo) {
    Write-SentinelLog "Ejecutando protocolo de reversión de ajustes..." 'WARN' $logName
    Set-SentinelRegistryValue -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\DataCollection' -Name 'AllowTelemetry' -Value 3 -WhatIf:$WhatIfPreference
    Set-SentinelRegistryValue -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\System' -Name 'EnableActivityFeed' -Value 1 -WhatIf:$WhatIfPreference
    Set-SentinelRegistryValue -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\DeliveryOptimization' -Name 'DODownloadMode' -Value 1 -WhatIf:$WhatIfPreference
    Set-SentinelRegistryValue -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\AppPrivacy' -Name 'LetAppsRunInBackground' -Value 0 -WhatIf:$WhatIfPreference
    Set-SentinelRegistryValue -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power' -Name 'HiberbootEnabled' -Value 1 -WhatIf:$WhatIfPreference
    if ($PSCmdlet.ShouldProcess($env:COMPUTERNAME, 'Reactivar hibernación (powercfg -h on)')) {
        & powercfg.exe -h on | Out-Null
    }
    Write-SentinelLog "Reversión finalizada. Se recomienda reiniciar el equipo." 'OK' $logName
    return
}

# 3. Punto de restauración previo si se van a modificar ajustes del sistema
if ($OptimizeSystem -or $RemoveBloatware) {
    New-SentinelRestorePoint -Description 'SentinelAD-WinUtil Mantenimiento' -WhatIf:$WhatIfPreference | Out-Null
}

$summary = [ordered]@{
    ComputerName      = $env:COMPUTERNAME
    Timestamp         = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    MaintenanceVer    = $maintVer
    Chassis           = $chassis
    OS                = $guard.OSCaption
    RAM_GB            = $health.RAM_GB
    CPU               = $health.CPU
    CpuCores          = $health.CpuCores
    CpuLogical        = $health.CpuLogical
    BcdNumProc        = $health.BcdNumProc
    SerialWMI         = $health.SerialWMI
    DiskMediaType     = $health.DiskMediaType
    DiskTotalGB       = $diskTotalGB
    Antivirus         = $health.Antivirus
    PendingReboot     = $health.PendingReboot
    LastBoot          = $health.LastBoot
    FreeBeforeGB      = $freeBeforeGB
    FreeAfterGB       = $freeBeforeGB
    ReclaimedGB       = 0
    WhatIf            = [bool]$WhatIfPreference
    CleanDiskDone     = $false
    OptimizeDone      = $false
    AppXRemovedCount  = 0
    IntegrityResult   = 'Omitido'
    DismCleanupResult = 'Omitido'
    WinGetResult      = 'Omitido'
    BcdAction         = 'Omitido'
    BcdNumProcBefore  = ''
    BcdNumProcAfter   = ''
    BcdMemoryLimit    = ''
    StartupItems      = @()
    Errors            = @()
}

function Remove-OldItemsSafely {
    <#
    .SYNOPSIS
        Elimina archivos/carpetas más antiguos que el umbral de horas sin abortar por archivos bloqueados.
    #>
    param([string]$TargetPath, [int]$MinAgeHours = 24)
    if (-not (Test-Path $TargetPath)) { return }
    $cutoff = (Get-Date).AddHours(-$MinAgeHours)
    Get-ChildItem -Path $TargetPath -Force -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -lt $cutoff } | ForEach-Object {
        if ($PSCmdlet.ShouldProcess($_.FullName, 'Eliminar archivo/carpeta temporal')) {
            try { Remove-Item -Path $_.FullName -Recurse -Force -ErrorAction Stop } catch {}
        }
    }
}

# FASE A: Limpieza profunda de disco, temporales, dumps y optimización de volumen
if ($CleanDisk) {
    Write-SentinelLog "[Fase Limpieza] Purgando temporales, WER, cachés de navegadores (>7d) y Windows Update..." 'INFO' $logName
    Remove-OldItemsSafely -TargetPath 'C:\Windows\Temp' -MinAgeHours 24
    Remove-OldItemsSafely -TargetPath 'C:\ProgramData\Microsoft\Windows\WER\ReportArchive' -MinAgeHours 24
    Remove-OldItemsSafely -TargetPath 'C:\ProgramData\Microsoft\Windows\WER\ReportQueue' -MinAgeHours 24
    Remove-OldItemsSafely -TargetPath 'C:\Windows\Minidump' -MinAgeHours 168
    Remove-OldItemsSafely -TargetPath 'C:\Windows\Logs\CBS' -MinAgeHours 168

    # Temporales y caché segura de Edge/Chrome por cada perfil real en C:\Users (nunca cookies ni sesiones)
    Get-ChildItem 'C:\Users' -Directory -Attributes !ReparsePoint -ErrorAction SilentlyContinue | ForEach-Object {
        $uRoot = $_.FullName
        Remove-OldItemsSafely -TargetPath (Join-Path $uRoot 'AppData\Local\Temp') -MinAgeHours 24
        foreach ($browserCache in @(
            'AppData\Local\Microsoft\Edge\User Data\Default\Cache\Cache_Data',
            'AppData\Local\Microsoft\Edge\User Data\Default\Code Cache',
            'AppData\Local\Google\Chrome\User Data\Default\Cache\Cache_Data',
            'AppData\Local\Google\Chrome\User Data\Default\Code Cache'
        )) {
            Remove-OldItemsSafely -TargetPath (Join-Path $uRoot $browserCache) -MinAgeHours 168
        }
    }

    # Caché de descargas de Windows Update
    $wuPath = 'C:\Windows\SoftwareDistribution\Download'
    if (Test-Path $wuPath) {
        if ($PSCmdlet.ShouldProcess($wuPath, 'Detener wuauserv y limpiar caché de descargas de Windows Update')) {
            $wuRunning = (Get-Service wuauserv -ErrorAction SilentlyContinue).Status -eq 'Running'
            try { Stop-Service wuauserv -Force -ErrorAction SilentlyContinue } catch {}
            Get-ChildItem $wuPath -Force -ErrorAction SilentlyContinue | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
            if ($wuRunning) { try { Start-Service wuauserv -ErrorAction SilentlyContinue } catch {} }
        }
    }

    # Limpieza de caché DNS y Papelera de reciclaje
    if ($PSCmdlet.ShouldProcess($env:COMPUTERNAME, 'Limpiar caché DNS y vaciar papelera')) {
        try { Clear-DnsClientCache -ErrorAction SilentlyContinue } catch {}
        try { Clear-RecycleBin -Force -ErrorAction SilentlyContinue } catch {}
    }

    # Hibernación: solo desactivar en PCs de escritorio; conservar en Laptops
    if ($chassis -eq 'Desktop') {
        if ($PSCmdlet.ShouldProcess($env:COMPUTERNAME, 'Desactivar hibernación en Desktop (libera hiberfil.sys)')) {
            & powercfg.exe -h off | Out-Null
            Write-SentinelLog "Hibernación desactivada en Desktop para liberar espacio." 'OK' $logName
        }
    } else {
        Write-SentinelLog "Equipo portátil (Laptop): se conserva la hibernación habilitada." 'INFO' $logName
    }

    # Limpieza de componentes WinSxS segura (con timeout de 180 s)
    if ($PSCmdlet.ShouldProcess($env:COMPUTERNAME, 'Ejecutar DISM /StartComponentCleanup (timeout 180 s)')) {
        $dismClean = Invoke-SentinelDism -Operation 'StartComponentCleanup'
        $summary.DismCleanupResult = $dismClean.Result
        if ($dismClean.Result -eq 'OK') {
            Write-SentinelLog "DISM StartComponentCleanup completado en $($dismClean.Seconds) s." 'OK' $logName
        }
    } else {
        $summary.DismCleanupResult = 'Simulado'
    }

    # Optimización inteligente de disco (TRIM en SSD / Defrag en HDD)
    if ($health.DiskMediaType -eq 'SSD') {
        if ($PSCmdlet.ShouldProcess('Unidad C: (SSD)', 'Ejecutar Optimize-Volume -ReTrim')) {
            try { Optimize-Volume -DriveLetter 'C' -ReTrim -ErrorAction SilentlyContinue | Out-Null } catch {}
        }
    } elseif ($health.DiskMediaType -eq 'HDD') {
        if ($PSCmdlet.ShouldProcess('Unidad C: (HDD)', 'Ejecutar Optimize-Volume -Defrag')) {
            try { Optimize-Volume -DriveLetter 'C' -Defrag -ErrorAction SilentlyContinue | Out-Null } catch {}
        }
    }

    $summary.CleanDiskDone = $true
}

# FASE B: Optimización avanzada de sistema, servicios seguros y plan de energía
if ($OptimizeSystem) {
    Write-SentinelLog "[Fase Optimización] Aplicando ajustes WinUtil Pro (telemetría, P2P, FastStartup, BackgroundApps, energía)..." 'INFO' $logName

    Set-SentinelRegistryValue -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\DataCollection' -Name 'AllowTelemetry' -Value 0 -WhatIf:$WhatIfPreference
    Set-SentinelRegistryValue -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\System' -Name 'EnableActivityFeed' -Value 0 -WhatIf:$WhatIfPreference
    Set-SentinelRegistryValue -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\System' -Name 'PublishUserActivities' -Value 0 -WhatIf:$WhatIfPreference
    Set-SentinelRegistryValue -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\DeliveryOptimization' -Name 'DODownloadMode' -Value 0 -WhatIf:$WhatIfPreference
    Set-SentinelRegistryValue -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\CloudContent' -Name 'DisableWindowsConsumerFeatures' -Value 1 -WhatIf:$WhatIfPreference

    # Bloquear ejecución en segundo plano de apps UWP innecesarias (ahorra RAM y CPU)
    Set-SentinelRegistryValue -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\AppPrivacy' -Name 'LetAppsRunInBackground' -Value 2 -WhatIf:$WhatIfPreference

    # Desactivar Inicio Rápido (Fast Startup) para garantizar aplicación real de GPOs al encender
    Set-SentinelRegistryValue -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power' -Name 'HiberbootEnabled' -Value 0 -WhatIf:$WhatIfPreference

    # Reducir sobrecarga I/O NTFS desactivando actualización de último acceso
    if ($PSCmdlet.ShouldProcess($env:COMPUTERNAME, 'fsutil behavior set disablelastaccess 1')) {
        & fsutil.exe behavior set disablelastaccess 1 | Out-Null
    }

    # Ajuste seguro de servicios opcionales a Manual (sin tocar red, AD, impresoras ni antivirus)
    $safeManualServices = @('DiagTrack', 'dmwappushservice', 'MapsBroker', 'RetailDemo', 'XblAuthManager', 'XblGameSave', 'XboxNetApiSvc', 'XboxGipSvc', 'WerSvc')
    foreach ($svcName in $safeManualServices) {
        $svc = Get-Service -Name $svcName -ErrorAction SilentlyContinue
        if ($svc -and $svc.StartType -ne 'Manual' -and $svc.StartType -ne 'Disabled') {
            if ($PSCmdlet.ShouldProcess("Servicio $svcName", 'Cambiar inicio a Manual')) {
                try {
                    Set-Service -Name $svcName -StartupType Manual -ErrorAction Stop
                    if ($svc.Status -eq 'Running') { Stop-Service -Name $svcName -Force -ErrorAction SilentlyContinue }
                } catch {}
            }
        }
    }

    # Plan de energía según chasis (Alto rendimiento en Desktop / Equilibrado en Laptop)
    $targetGuid = if ($chassis -eq 'Desktop') { '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c' } else { '381b4222-f694-41f0-9685-ff5bb260df2e' }
    if ($PSCmdlet.ShouldProcess($env:COMPUTERNAME, "Aplicar plan de energía para $chassis ($targetGuid)")) {
        & powercfg.exe /setactive $targetGuid | Out-Null
    }

    # Recopilar elementos de inicio (Startup) para auditoría en el Panel
    $startupPaths = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run'
    )
    $startups = foreach ($sp in $startupPaths) {
        if (Test-Path $sp) {
            $props = Get-ItemProperty $sp
            $props.PSObject.Properties | Where-Object { $_.Name -notmatch '^PS' } | ForEach-Object {
                "$($_.Name)=$($_.Value)"
            }
        }
    }
    $summary.StartupItems = @($startups)

    # Política segura de procesadores: elimina numproc solo si es menor a los lógicos reales
    $pol = Invoke-SentinelProcessorPolicy -LogName $logName -WhatIf:$WhatIfPreference
    $summary.BcdAction = $pol.Action
    $summary.BcdNumProcBefore = $pol.BcdNumProcBefore
    $summary.BcdNumProcAfter = $pol.BcdNumProcAfter
    $summary.BcdMemoryLimit = $pol.BcdMemoryLimit
    if ($pol.RebootRequired) { $summary.PendingReboot = $true }
    if ($pol.Action -like 'Error:*') { $summary.Errors += "BcdPolicy_$($pol.Action)" }
    $summary.OptimizeDone = $true
}

# FASE C: Depuración de Bloatware AppX
if ($RemoveBloatware) {
    Write-SentinelLog "[Fase AppX] Removiendo paquetes UWP prescindibles..." 'INFO' $logName
    $bloatPatterns = @(
        'Microsoft.BingSearch',
        'Microsoft.BingNews',
        'Microsoft.BingWeather',
        'Microsoft.Copilot',
        'Microsoft.StartExperiencesApp',
        'Microsoft.Windows.DevHome',
        'Microsoft.PowerAutomateDesktop',
        'Microsoft.MicrosoftSolitaireCollection',
        'Microsoft.GamingApp',
        'Microsoft.XboxApp',
        'Microsoft.XboxGameOverlay',
        'Microsoft.XboxGamingOverlay',
        'Microsoft.XboxIdentityProvider',
        'Microsoft.XboxSpeechToTextOverlay',
        'Microsoft.Xbox.TCUI',
        'Microsoft.WindowsFeedbackHub',
        'Microsoft.GetHelp',
        'Microsoft.YourPhone',
        'Clipchamp.Clipchamp',
        'Microsoft.ZuneVideo',
        'MicrosoftCorporationII.QuickAssist',
        'Microsoft.Todos'
    )

    $removedCount = 0
    try {
        $allInstalled = @(Get-AppxPackage -AllUsers -ErrorAction Stop)
        $allProvisioned = @(Get-AppxProvisionedPackage -Online -ErrorAction Stop)

        foreach ($pattern in $bloatPatterns) {
            $pkgs = $allInstalled | Where-Object { $_.Name -like "*$pattern*" }
            foreach ($pkg in $pkgs) {
                if ($PSCmdlet.ShouldProcess($pkg.Name, 'Desinstalar paquete AppX (AllUsers)')) {
                    try {
                        Remove-AppxPackage -Package $pkg.PackageFullName -AllUsers -ErrorAction Stop
                        $removedCount++
                    } catch {}
                }
            }
            $provPkgs = $allProvisioned | Where-Object { $_.DisplayName -like "*$pattern*" }
            foreach ($prov in $provPkgs) {
                if ($PSCmdlet.ShouldProcess($prov.DisplayName, 'Desinstalar paquete provisionado AppX')) {
                    try { Remove-AppxProvisionedPackage -Online -PackageName $prov.PackageName -ErrorAction Stop | Out-Null } catch {}
                }
            }
        }
    } catch {
        Write-SentinelLog "Fase AppX requiere privilegios de Administrador/SYSTEM: $($_.Exception.Message)" 'WARN' $logName
        $summary.Errors += 'AppX_Requiere_Admin'
    }
    $summary.AppXRemovedCount = $removedCount
    Write-SentinelLog "Paquetes AppX eliminados: $removedCount" 'OK' $logName
}

# FASE D: Reparación de integridad (DISM + SFC)
if ($CheckIntegrity) {
    Write-SentinelLog "[Fase Integridad] Ejecutando DISM RestoreHealth (timeout 1800 s) y sfc /scannow (timeout 600 s)..." 'INFO' $logName
    if ($PSCmdlet.ShouldProcess($env:COMPUTERNAME, 'Ejecutar DISM /RestoreHealth y sfc /scannow con timeout')) {
        $dismRestore = Invoke-SentinelDism -Operation 'RestoreHealth'
        $dismCode = if ($dismRestore.Result -eq 'Timeout') { 'Timeout' } elseif ($null -ne $dismRestore.ExitCode) { $dismRestore.ExitCode } else { 'Error' }

        $sfcRun = Invoke-SentinelTimedProcess -FilePath 'sfc.exe' -ArgumentList @('/scannow') -TimeoutSec 600 -Label 'SFC scannow'
        $sfcCode = switch ($sfcRun.Status) {
            'Timeout'   { 'Timeout' }
            'Completed' { $sfcRun.ExitCode }
            default     { 'Error' }
        }
        $summary.IntegrityResult = "DISM=$dismCode;SFC=$sfcCode"
        Write-SentinelLog "Integridad finalizada: $($summary.IntegrityResult)" 'OK' $logName
    } else {
        $summary.IntegrityResult = 'Simulado'
    }
}

# FASE E: Actualización silenciosa de aplicaciones con WinGet
if ($UpdateApps) {
    $wingetCmd = Get-Command winget.exe -ErrorAction SilentlyContinue
    if ($wingetCmd) {
        Write-SentinelLog "[Fase WinGet] Actualizando aplicaciones compatibles en silencio..." 'INFO' $logName
        if ($PSCmdlet.ShouldProcess($env:COMPUTERNAME, 'Ejecutar winget upgrade --all --silent (timeout 600 s)')) {
            $wgRun = Invoke-SentinelTimedProcess -FilePath $wingetCmd.Source -ArgumentList @('upgrade', '--all', '--silent', '--accept-package-agreements', '--accept-source-agreements', '--disable-interactivity') -TimeoutSec 600 -Label 'winget upgrade'
            $summary.WinGetResult = switch ($wgRun.Status) {
                'Timeout'   { 'Timeout' }
                'Completed' { "ExitCode=$($wgRun.ExitCode)" }
                default     { 'Error:SinEjecutar' }
            }
        } else {
            $summary.WinGetResult = 'Simulado'
        }
    } else {
        $summary.WinGetResult = 'WinGet_No_Disponible'
        Write-SentinelLog "WinGet no está instalado en este equipo; se omite actualización de terceros." 'WARN' $logName
    }
}

# Cálculo final de espacio liberado y exportación de reporte JSON
$freeAfterGB = [math]::Round(((Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='C:'").FreeSpace) / 1GB, 2)
$summary.FreeAfterGB = $freeAfterGB
$summary.ReclaimedGB = [math]::Round($freeAfterGB - $freeBeforeGB, 2)

$localReportFile = if ($WhatIfPreference) { 'maintenance_status_whatif.json' } else { 'maintenance_status.json' }
$localReportPath = Join-Path (Get-SentinelLogDirectory) $localReportFile
$jsonContent = ($summary | ConvertTo-Json -Depth 4)
$jsonContent | Set-Content -Path $localReportPath -Encoding UTF8 -WhatIf:$false

if ($ReportOutputDir -and -not $WhatIfPreference) {
    if (Test-Path $ReportOutputDir) {
        $remoteFile = Join-Path $ReportOutputDir ("{0}_maintenance.json" -f $env:COMPUTERNAME)
        try {
            $jsonContent | Set-Content -Path $remoteFile -Encoding UTF8 -ErrorAction Stop
        } catch {
            Write-SentinelLog "No se pudo escribir el reporte en '$remoteFile' (verificar permisos SMB/NTFS para cuenta de equipo o usuario): $($_.Exception.Message)" 'WARN' $logName
        }
    } else {
        Write-SentinelLog "Ruta ReportOutputDir no accesible: '$ReportOutputDir' (se conserva copia local en $localReportPath)" 'WARN' $logName
    }
}

Write-SentinelLog "=== Mantenimiento finalizado. Libre antes: $freeBeforeGB GB | Libre después: $freeAfterGB GB | Ganancia: $($summary.ReclaimedGB) GB ===" 'OK' $logName
[PSCustomObject]$summary
