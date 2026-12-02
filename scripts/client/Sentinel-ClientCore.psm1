# Módulo base compartido para los scripts cliente de SentinelAD.
# Incluye guardas de seguridad anti-servidor/anti-BD, detección de chasis,
# registro estructurado, política segura de procesadores y puntos de restauración.

Set-StrictMode -Version Latest

function Get-SentinelLogDirectory {
    <#
    .SYNOPSIS
        Obtiene y garantiza la existencia del directorio local de logs de SentinelAD.
    #>
    $logDir = 'C:\ProgramData\SentinelAD\Logs'
    if (-not (Test-Path $logDir)) {
        New-Item -ItemType Directory -Path $logDir -Force -WhatIf:$false | Out-Null
    }
    return $logDir
}

function Write-SentinelLog {
    <#
    .SYNOPSIS
        Escribe un evento con marca de tiempo en consola y en el archivo de log diario.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR', 'OK')]
        [string]$Level = 'INFO',
        [string]$LogName = 'sentinel_client'
    )

    $logDir = Get-SentinelLogDirectory
    $logFile = Join-Path $logDir ("{0}_{1}.log" -f $LogName, (Get-Date -Format 'yyyyMMdd'))
    $line = "[{0}] [{1}] {2}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message

    Add-Content -Path $logFile -Value $line -Encoding UTF8 -WhatIf:$false
    switch ($Level) {
        'ERROR' { Write-Host $line -ForegroundColor Red }
        'WARN'  { Write-Host $line -ForegroundColor Yellow }
        'OK'    { Write-Host $line -ForegroundColor Green }
        default { Write-Host $line -ForegroundColor Gray }
    }
}

function Get-SentinelClientConfig {
    <#
    .SYNOPSIS
        Lee la configuración local del agente cliente (sentinel_client.json) si existe junto a los scripts.
    #>
    $cfgPath = Join-Path $PSScriptRoot 'sentinel_client.json'
    if (Test-Path $cfgPath) {
        try {
            return (Get-Content -Path $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json)
        } catch {}
    }
    return $null
}

function Test-SentinelWorkstationGuard {
    <#
    .SYNOPSIS
        Valida que el equipo sea una estación de trabajo Windows 10/11 sin motores de BD locales.
    .DESCRIPTION
        Retorna un objeto con IsSafe = $true únicamente si ProductType -eq 1 (Workstation),
        el SO es Windows 10/11 y no existen servicios de bases de datos instalados.
    #>
    $os = Get-CimInstance -ClassName Win32_OperatingSystem
    $isWorkstation = ($os.ProductType -eq 1)
    $isWin10Or11 = ($os.Caption -match 'Windows 10|Windows 11')

    # Detección de motores de bases de datos locales para evitar cualquier afectación
    $dbPattern = '^(MSSQL|SQLSERVERAGENT|MySQL|MariaDB|postgresql|Firebird|OracleService|MongoDB)'
    $dbServices = @(Get-Service -ErrorAction SilentlyContinue | Where-Object { $_.Name -match $dbPattern })

    $reasons = @()
    if (-not $isWorkstation) { $reasons += "SO tipo Servidor o Controlador de Dominio (ProductType=$($os.ProductType))" }
    if (-not $isWin10Or11)   { $reasons += "SO no compatible para perfil Win10/11: $($os.Caption)" }
    if ($dbServices.Count -gt 0) {
        $names = ($dbServices | Select-Object -ExpandProperty Name) -join ', '
        $reasons += "Servicios de base de datos detectados: $names"
    }

    return [PSCustomObject]@{
        IsSafe        = ($reasons.Count -eq 0)
        ComputerName  = $env:COMPUTERNAME
        OSCaption     = $os.Caption
        OSVersion     = $os.Version
        ProductType   = $os.ProductType
        DBServices    = ($dbServices | Select-Object -ExpandProperty Name)
        BlockReasons  = $reasons
    }
}

function Get-SentinelChassisType {
    <#
    .SYNOPSIS
        Determina si el equipo es Laptop o Desktop para aplicar políticas de energía e hibernación.
    #>
    $battery = Get-CimInstance -ClassName Win32_Battery -ErrorAction SilentlyContinue
    if ($battery) {
        return 'Laptop'
    }

    # Códigos SMBIOS estándar de portátiles/tablets: 8,9,10,11,12,14,18,21,30,31,32
    $portableCodes = @(8, 9, 10, 11, 12, 14, 18, 21, 30, 31, 32)
    $enclosure = Get-CimInstance -ClassName Win32_SystemEnclosure -ErrorAction SilentlyContinue
    if ($enclosure -and $enclosure.ChassisTypes) {
        foreach ($code in $enclosure.ChassisTypes) {
            if ($portableCodes -contains [int]$code) {
                return 'Laptop'
            }
        }
    }
    return 'Desktop'
}

function New-SentinelRestorePoint {
    <#
    .SYNOPSIS
        Crea un punto de restauración previo a modificaciones de registro o servicios.
    #>
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [string]$Description = 'SentinelAD-WinUtil Pre-Mantenimiento'
    )

    if (-not $PSCmdlet.ShouldProcess($env:COMPUTERNAME, "Crear punto de restauración: $Description")) {
        return $true
    }

    try {
        Enable-ComputerRestore -Drive "$env:SystemDrive\" -ErrorAction SilentlyContinue
        # Permitir creación aunque exista otro punto reciente (<24h)
        $srKey = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\SystemRestore'
        if (Test-Path $srKey) {
            New-ItemProperty -Path $srKey -Name 'SystemRestorePointCreationFrequency' -Value 0 -PropertyType DWord -Force | Out-Null
        }
        Checkpoint-Computer -Description $Description -RestorePointType 'MODIFY_SETTINGS' -ErrorAction Stop
        Write-SentinelLog "Punto de restauración creado correctamente." 'OK'
        return $true
    } catch {
        Write-SentinelLog "No se pudo crear el punto de restauración (continuando con respaldo de registro): $($_.Exception.Message)" 'WARN'
        return $false
    }
}

function Set-SentinelRegistryValue {
    <#
    .SYNOPSIS
        Aplica un valor de registro creando la ruta padre si no existe, respetando -WhatIf.
    #>
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)]$Value,
        [ValidateSet('DWord', 'String', 'ExpandString', 'QWord')]
        [string]$Type = 'DWord'
    )

    if ($PSCmdlet.ShouldProcess("$Path\$Name", "Establecer valor = $Value ($Type)")) {
        if (-not (Test-Path $Path)) {
            New-Item -Path $Path -Force | Out-Null
        }
        New-ItemProperty -Path $Path -Name $Name -Value $Value -PropertyType $Type -Force | Out-Null
    }
}

function Get-SentinelSystemHealth {
    <#
    .SYNOPSIS
        Recopila telemetría de hardware, núcleos de CPU, tipo de disco, antivirus y reinicio pendiente.
    #>
    $cs = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction SilentlyContinue
    $cpus = @(Get-CimInstance -ClassName Win32_Processor -ErrorAction SilentlyContinue)
    $cpu = $cpus | Select-Object -First 1
    $cpuCores = 0
    $cpuLogical = 0
    if ($cpus.Count -gt 0) {
        $cpuCores = [int](($cpus | Measure-Object -Property NumberOfCores -Sum).Sum)
        $cpuLogical = [int](($cpus | Measure-Object -Property NumberOfLogicalProcessors -Sum).Sum)
    }
    $prod = Get-CimInstance -ClassName Win32_ComputerSystemProduct -ErrorAction SilentlyContinue
    $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction SilentlyContinue

    # Límite artificial de procesadores en arranque (msconfig / bcdedit numproc)
    $bcdNumProc = ''
    try {
        $bcdLines = & bcdedit.exe /enum '{current}' 2>$null
        if ($LASTEXITCODE -eq 0 -and $bcdLines) {
            $npLine = $bcdLines | Where-Object { $_ -match '^\s*numproc\s+(\d+)' } | Select-Object -First 1
            if ($npLine -and $npLine -match '(\d+)') {
                $bcdNumProc = $Matches[1]
            } else {
                $bcdNumProc = 'SinLimite'
            }
        }
    } catch {}

    # Tipo de disco físico del sistema (SSD vs HDD)
    $diskType = 'Desconocido'
    try {
        $sysDisk = Get-Partition -DriveLetter 'C' -ErrorAction SilentlyContinue | Get-Disk -ErrorAction SilentlyContinue
        if ($sysDisk) {
            $phys = Get-PhysicalDisk -ErrorAction SilentlyContinue | Where-Object { $_.DeviceId -eq $sysDisk.Number } | Select-Object -First 1
            if ($phys -and $phys.MediaType) { $diskType = [string]$phys.MediaType }
        }
    } catch {}

    # Estado de Antivirus (Kaspersky o Windows Defender)
    $avStatus = 'SinDetectar'
    $kes = Get-Service -Name 'AVP*' -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Running' } | Select-Object -First 1
    if ($kes) {
        $avStatus = "Kaspersky ($($kes.Name))"
    } else {
        $def = Get-Service -Name 'WinDefend' -ErrorAction SilentlyContinue
        if ($def -and $def.Status -eq 'Running') { $avStatus = 'Windows Defender' }
    }

    # Reinicio pendiente en el registro
    $pendingReboot = (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') -or
                     (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\WindowsUpdate\Auto Update\RebootRequired')

    return [PSCustomObject]@{
        RAM_GB        = if ($cs) { [math]::Round($cs.TotalPhysicalMemory / 1GB, 1) } else { 0 }
        CPU           = if ($cpu) { ([string]$cpu.Name).Trim() } else { '' }
        CpuCores      = $cpuCores
        CpuLogical    = $cpuLogical
        BcdNumProc    = $bcdNumProc
        SerialWMI     = if ($prod) { ([string]$prod.IdentifyingNumber).Trim() } else { '' }
        DiskMediaType = $diskType
        Antivirus     = $avStatus
        PendingReboot = [bool]$pendingReboot
        LastBoot      = if ($os -and $os.LastBootUpTime) { $os.LastBootUpTime.ToString('yyyy-MM-dd HH:mm') } else { '' }
    }
}

function Invoke-SentinelProcessorPolicy {
    <#
    .SYNOPSIS
        Política segura de procesadores: elimina un límite artificial `numproc` del BCD si es menor al total real.
    .DESCRIPTION
        Lee `bcdedit /enum {current}` y compara `numproc` contra la suma de NumberOfLogicalProcessors.
        - Si numproc existe y es MENOR que los procesadores lógicos reales: exporta un respaldo del BCD
          (una sola vez) y ejecuta `bcdedit /deletevalue {current} numproc` (respeta -WhatIf/ShouldProcess).
        - Si numproc >= lógicos o no existe: NO modifica nada.
        - truncatememory/removememory solo se REPORTAN (BcdMemoryLimit); nunca se modifican.
        Retorna: CpuLogical, BcdNumProcBefore, BcdNumProcAfter, BcdMemoryLimit, Action, RebootRequired.
    #>
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [string]$LogName = 'sentinel_client'
    )

    function Read-BcdCurrent {
        $out = @{ Ok = $false; NumProc = $null; MemLimit = @() }
        try {
            $lines = @(& bcdedit.exe /enum '{current}' 2>$null)
            if ($LASTEXITCODE -ne 0 -or $lines.Count -eq 0) { return $out }
            $out.Ok = $true
            foreach ($l in $lines) {
                if ($l -match '^\s*numproc\s+(\d+)\s*$') { $out.NumProc = [int]$Matches[1] }
                elseif ($l -match '^\s*(truncatememory|removememory)\s+(\S+)') { $out.MemLimit += ('{0}={1}' -f $Matches[1], $Matches[2]) }
            }
        } catch {}
        return $out
    }

    $cpus = @(Get-CimInstance -ClassName Win32_Processor -ErrorAction SilentlyContinue)
    $cpuLogical = 0
    if ($cpus.Count -gt 0) {
        $cpuLogical = [int](($cpus | Measure-Object -Property NumberOfLogicalProcessors -Sum).Sum)
    }

    $result = [ordered]@{
        CpuLogical       = $cpuLogical
        BcdNumProcBefore = ''
        BcdNumProcAfter  = ''
        BcdMemoryLimit   = 'Ninguno'
        Action           = 'SinCambios'
        RebootRequired   = $false
    }

    $before = Read-BcdCurrent
    if (-not $before.Ok) {
        $result.Action = 'Error:BcdNoLegible'
        Write-SentinelLog 'Política de procesadores: no se pudo leer bcdedit (¿sin privilegios de administrador?).' 'WARN' $LogName
        return [PSCustomObject]$result
    }

    $result.BcdNumProcBefore = if ($null -ne $before.NumProc) { [string]$before.NumProc } else { 'SinLimite' }
    $result.BcdNumProcAfter = $result.BcdNumProcBefore
    if ($before.MemLimit.Count -gt 0) {
        $result.BcdMemoryLimit = ($before.MemLimit -join ';')
        Write-SentinelLog "Política de procesadores: límite de memoria en BCD detectado ($($result.BcdMemoryLimit)); solo se reporta, no se modifica." 'WARN' $LogName
    }

    if ($null -eq $before.NumProc) {
        Write-SentinelLog "Política de procesadores: sin límite numproc en BCD (lógicos reales: $cpuLogical). Sin cambios." 'INFO' $LogName
        return [PSCustomObject]$result
    }
    if ($cpuLogical -le 0 -or $before.NumProc -ge $cpuLogical) {
        Write-SentinelLog "Política de procesadores: numproc=$($before.NumProc) >= lógicos=$cpuLogical (o conteo no disponible). Sin cambios." 'INFO' $LogName
        return [PSCustomObject]$result
    }

    Write-SentinelLog "Política de procesadores: numproc=$($before.NumProc) limita el equipo a menos de los $cpuLogical procesadores lógicos reales." 'WARN' $LogName

    if (-not $PSCmdlet.ShouldProcess("BCD {current}", "Respaldar BCD y eliminar límite numproc=$($before.NumProc)")) {
        $result.Action = 'Simulado'
        return [PSCustomObject]$result
    }

    try {
        $logDir = Get-SentinelLogDirectory
        $existingBackup = @(Get-ChildItem -Path $logDir -Filter 'bcd_backup_*.bcd' -ErrorAction SilentlyContinue)
        if ($existingBackup.Count -eq 0) {
            $backupPath = Join-Path $logDir ("bcd_backup_{0}.bcd" -f (Get-Date -Format 'yyyyMMdd_HHmmss'))
            & bcdedit.exe /export $backupPath 2>&1 | Out-Null
            if ($LASTEXITCODE -ne 0 -or -not (Test-Path $backupPath)) {
                $result.Action = 'Error:RespaldoBCD'
                Write-SentinelLog 'No se pudo exportar el respaldo del BCD; se aborta la modificación por seguridad.' 'ERROR' $LogName
                return [PSCustomObject]$result
            }
            Write-SentinelLog "Respaldo del BCD exportado en $backupPath" 'OK' $LogName
        } else {
            Write-SentinelLog "Respaldo previo del BCD ya existe ($($existingBackup[0].Name)); no se repite." 'INFO' $LogName
        }

        & bcdedit.exe /deletevalue '{current}' numproc 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) {
            $result.Action = "Error:bcdedit=$LASTEXITCODE"
            Write-SentinelLog "bcdedit /deletevalue numproc falló con código $LASTEXITCODE." 'ERROR' $LogName
            return [PSCustomObject]$result
        }

        $after = Read-BcdCurrent
        $result.BcdNumProcAfter = if ($after.Ok -and $null -ne $after.NumProc) { [string]$after.NumProc } else { 'SinLimite' }
        $result.Action = 'LimiteEliminado'
        $result.RebootRequired = $true
        Write-SentinelLog "Límite numproc=$($before.NumProc) eliminado del BCD. Se requiere reiniciar para usar los $cpuLogical procesadores lógicos." 'OK' $LogName
    } catch {
        $result.Action = "Error:$($_.Exception.Message)"
        Write-SentinelLog "Error aplicando política de procesadores: $($_.Exception.Message)" 'ERROR' $LogName
    }
    return [PSCustomObject]$result
}

Export-ModuleMember -Function @(
    'Invoke-SentinelProcessorPolicy',
    'Get-SentinelLogDirectory',
    'Write-SentinelLog',
    'Get-SentinelClientConfig',
    'Test-SentinelWorkstationGuard',
    'Get-SentinelChassisType',
    'New-SentinelRestorePoint',
    'Set-SentinelRegistryValue',
    'Get-SentinelSystemHealth'
)
