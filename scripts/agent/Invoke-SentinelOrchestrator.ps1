<#
.SYNOPSIS
    Agente Orquestador Central de SentinelAD (ejecución desde estación TI).

.DESCRIPTION
    Consola unificada para operar el Directorio Activo configurado en config\organization.json
    sin instalar software en el Controlador de Dominio:
    - AuditAD            : Audita OUs, equipos activos, versiones de Windows, GPOs y espacio en DC.
    - CollectReports     : Recolecta reportes JSON del repositorio central y genera CSVs para el Panel Web.
    - RunRemote          : Ejecuta mantenimiento o pre-chequeo de INV_Setup vía WinRM en equipos destino.
    - UnstickMaintenance : Libera un equipo con mantenimiento colgado (detiene tareas SentinelAD, mata dism/dismhost
                           y relanza SentinelAD_Maintenance_Weekly) vía WinRM/DNS; valida ProductType=1.
    - PromoteGPO         : Vincula una GPO probada a otra OU objetivo (con -WhatIf / confirmación).
    - ForceGPUpdateAll   : Ejecuta Invoke-GPUpdate -Force sobre equipos encendidos de la OU destino.

.EXAMPLE
    .\scripts\agent\Invoke-SentinelOrchestrator.ps1 -Action AuditAD
    .\scripts\agent\Invoke-SentinelOrchestrator.ps1 -Action CollectReports
    .\scripts\agent\Invoke-SentinelOrchestrator.ps1 -Action UnstickMaintenance -ComputerName PC-01 -WhatIf
    .\scripts\agent\Invoke-SentinelOrchestrator.ps1 -Action RunRemote -Task InventoryCheck -WhatIf
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('AuditAD', 'CollectReports', 'RunRemote', 'PromoteGPO', 'ForceGPUpdateAll', 'UnstickMaintenance')]
    [string]$Action,

    [string]$Server = '',
    [string]$DomainDns = '',
    [string]$DomainDn = '',
    [string]$ManagedRootOuName = '',
    [string]$CredentialPath = '',
    [string]$TargetOU = '',
    [string]$ServerBaseDir = '',
    [string]$ShareName = '',
    [string]$InventoryWebUrl = '',
    [string]$InstallerName = '',
    [string[]]$ComputerName = @(),
    [ValidateSet('Maintenance', 'InventoryCheck', 'ForceGPUpdate')]
    [string]$Task = 'InventoryCheck',
    [string]$GpoName = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
Import-Module (Join-Path $repoRoot 'scripts\ConfigHelper.psm1') -Force

$cfg = Get-SentinelConfig -RepoRoot $repoRoot -AllowMissing
$j = if ($cfg.HasJson) { $cfg.Json } else { $null }
$ad = if ($j -and $j.ad) { $j.ad } else { $null }
$dep = if ($j -and $j.deploy) { $j.deploy } else { $null }
$inv = if ($j -and $j.inventory) { $j.inventory } else { $null }

$Server = Resolve-SentinelSetting -ExplicitValue $Server -EnvName 'SENTINEL_AD_SERVER' -JsonValue $(if ($ad) { $ad.server } else { $null }) -SettingLabel 'ad.server' -Required
$DomainDns = Resolve-SentinelSetting -ExplicitValue $DomainDns -EnvName 'SENTINEL_AD_DOMAIN' -JsonValue $(if ($ad) { $ad.domainDns } else { $null }) -SettingLabel 'ad.domainDns' -Required
$DomainDn = Resolve-SentinelSetting -ExplicitValue $DomainDn -EnvName 'SENTINEL_AD_DOMAIN_DN' -JsonValue $(if ($ad) { $ad.domainDn } else { $null }) -SettingLabel 'ad.domainDn' -Required
$ManagedRootOuName = Resolve-SentinelSetting -ExplicitValue $ManagedRootOuName -JsonValue $(if ($ad -and $ad.managedRootOuName) { $ad.managedRootOuName } else { 'Equipos_Gestionados' }) -SettingLabel 'ad.managedRootOuName'
$CredentialPath = Expand-SentinelPath (Resolve-SentinelSetting -ExplicitValue $CredentialPath -EnvName 'SENTINEL_AD_CRED_PATH' -JsonValue $(if ($ad) { $ad.credentialPath } else { $null }) -SettingLabel 'ad.credentialPath' -Required)
$TargetOU = Resolve-SentinelSetting -ExplicitValue $TargetOU -JsonValue $(if ($ad -and $ad.pilotOu) { $ad.pilotOu } else { "OU=Piloto_TI,OU=$ManagedRootOuName,$DomainDn" }) -SettingLabel 'ad.pilotOu'
$ServerBaseDir = Resolve-SentinelSetting -ExplicitValue $ServerBaseDir -JsonValue $(if ($dep -and $dep.serverBaseDir) { $dep.serverBaseDir } else { 'C:\SentinelDeploy' }) -SettingLabel 'deploy.serverBaseDir'
$ShareName = Resolve-SentinelSetting -ExplicitValue $ShareName -EnvName 'SENTINEL_DEPLOY_SHARE' -JsonValue $(if ($dep -and $dep.shareName) { $dep.shareName } else { 'SentinelDeploy$' }) -SettingLabel 'deploy.shareName'
$InventoryWebUrl = Resolve-SentinelSetting -ExplicitValue $InventoryWebUrl -EnvName 'SENTINEL_INV_WEB_URL' -JsonValue $(if ($inv) { $inv.webUrl } else { $null }) -SettingLabel 'inventory.webUrl'
$InstallerName = Resolve-SentinelSetting -ExplicitValue $InstallerName -JsonValue $(if ($inv -and $inv.installerName) { $inv.installerName } else { 'INV_Setup.exe' }) -SettingLabel 'inventory.installerName'
$GpoName = Resolve-SentinelSetting -ExplicitValue $GpoName -JsonValue $(if ($dep -and $dep.gpoInfraName) { $dep.gpoInfraName } else { 'SentinelAD - 01 Infraestructura WinRM y Agente' }) -SettingLabel 'deploy.gpoInfraName'

if (-not (Test-Path $CredentialPath)) {
    throw "No se encontró el archivo de credencial DPAPI en: $CredentialPath"
}

$cred = Import-Clixml -Path $CredentialPath
$reportDir = Join-Path $repoRoot 'reports'
if (-not (Test-Path $reportDir)) { New-Item -ItemType Directory -Path $reportDir -Force -WhatIf:$false | Out-Null }
$managedRootDN = "OU=$ManagedRootOuName,$DomainDn"
$remoteLogsDir = Join-Path $ServerBaseDir 'Logs'

switch ($Action) {
    'AuditAD' {
        Write-Host "[*] Auditando Directorio Activo en $Server..." -ForegroundColor Cyan
        Invoke-Command -ComputerName $Server -Credential $cred -ArgumentList @($managedRootDN) -ScriptBlock {
            param([string]$RootDN)
            Import-Module ActiveDirectory, GroupPolicy
            $vol = Get-Volume C
            $freeGB = [math]::Round($vol.SizeRemaining / 1GB, 2)
            $sizeGB = [math]::Round($vol.Size / 1GB, 2)

            Write-Output "=== SERVIDOR $env:COMPUTERNAME | C: $freeGB GB libres de $sizeGB GB ==="
            Get-ADOrganizationalUnit -Filter * -SearchBase $RootDN -ErrorAction SilentlyContinue |
                ForEach-Object {
                    $cnt = (Get-ADComputer -Filter * -SearchBase $_.DistinguishedName -SearchScope OneLevel).Count
                    [PSCustomObject]@{ OU = $_.Name; Equipos = $cnt; DN = $_.DistinguishedName }
                } | Format-Table -AutoSize

            Write-Output "=== GPOs SENTINELAD ==="
            Get-GPO -All | Where-Object { $_.DisplayName -like 'SentinelAD*' } |
                Select-Object DisplayName, GpoStatus, ModificationTime | Format-Table -AutoSize
        }
    }

    'CollectReports' {
        Write-Host "[*] Recolectando reportes y snapshot AD desde $Server ($remoteLogsDir)..." -ForegroundColor Cyan
        $payload = Invoke-Command -ComputerName $Server -Credential $cred -ArgumentList @($managedRootDN, $DomainDn, $remoteLogsDir) -ScriptBlock {
            param([string]$RootDN, [string]$DomDN, [string]$LogPath)
            Import-Module ActiveDirectory -ErrorAction SilentlyContinue
            $rxRoot = [regex]::Escape(",$RootDN") + '$'
            $rxDom = [regex]::Escape(",$DomDN") + '$'
            $adSnap = Get-ADComputer -Filter * -Properties OperatingSystem, IPv4Address, LastLogonDate, Enabled, DistinguishedName | ForEach-Object {
                $parentDn = ($_.DistinguishedName -split ',', 2)[1]
                $ouClean = ($parentDn -replace $rxRoot, '') -replace $rxDom, ''
                [PSCustomObject]@{
                    Nombre           = [string]$_.Name
                    SistemaOperativo = if ($_.OperatingSystem) { [string]$_.OperatingSystem } else { 'Sin dato' }
                    IP               = if ($_.IPv4Address) { [string]$_.IPv4Address } else { '-' }
                    Habilitado       = [bool]$_.Enabled
                    UltimoLogon      = if ($_.LastLogonDate) { $_.LastLogonDate.ToString('yyyy-MM-dd HH:mm') } else { 'NUNCA' }
                    OU               = $ouClean
                }
            }
            $logs = if (Test-Path $LogPath) {
                Get-ChildItem $LogPath -Filter '*.json' -ErrorAction SilentlyContinue | ForEach-Object {
                    [PSCustomObject]@{
                        FileName = $_.Name
                        Content  = (Get-Content $_.FullName -Raw -Encoding UTF8)
                    }
                }
            } else { @() }
            [PSCustomObject]@{ AdSnap = @($adSnap); Logs = @($logs) }
        }
        if ($payload.AdSnap) {
            $payload.AdSnap | Export-Csv -Path (Join-Path $reportDir 'ad_live_snapshot.csv') -NoTypeInformation -Encoding UTF8
        }
        $rawLogs = $payload.Logs

        $maintList = @()
        $invList = @()
        $cpuList = @()
        foreach ($item in $rawLogs) {
            try {
                $obj = $item.Content | ConvertFrom-Json
                if ($item.FileName -like '*_maintenance.json') { $maintList += $obj }
                elseif ($item.FileName -like '*_inventory.json') { $invList += $obj }
                elseif ($item.FileName -like '*_cpu.json') { $cpuList += $obj }
            } catch {}
        }

        $ts = Get-Date -Format 'yyyyMMdd_HHmmss'
        if ($maintList.Count -gt 0) {
            $mCsv = Join-Path $reportDir "resumen_mantenimiento_$ts.csv"
            $maintList | Export-Csv -Path $mCsv -NoTypeInformation -Encoding UTF8
            Write-Host "[+] Reporte mantenimiento ($($maintList.Count) equipos): $mCsv" -ForegroundColor Green
            $maintList | Select-Object ComputerName, Chassis, FreeBeforeGB, FreeAfterGB, ReclaimedGB, AppXRemovedCount | Format-Table -AutoSize
        } else {
            Write-Host "[!] Aún no hay reportes *_maintenance.json en Logs." -ForegroundColor Yellow
        }

        if ($invList.Count -gt 0) {
            $iCsv = Join-Path $reportDir "resumen_inventario_$ts.csv"
            $invList | Export-Csv -Path $iCsv -NoTypeInformation -Encoding UTF8
            Write-Host "[+] Reporte inventario INV_Setup ($($invList.Count) equipos): $iCsv" -ForegroundColor Green
            $invList | Select-Object ComputerName, Eligible, Status, SerialWMI, WebStatus, Reasons | Format-Table -AutoSize
        } else {
            Write-Host "[!] Aún no hay reportes *_inventory.json en Logs." -ForegroundColor Yellow
        }

        if ($cpuList.Count -gt 0) {
            $cCsv = Join-Path $reportDir "resumen_cpu_$ts.csv"
            $cpuCols = 'ComputerName', 'Timestamp', 'MaintenanceVer', 'CpuName', 'CpuCores', 'CpuLogical', 'BcdNumProcBefore', 'BcdNumProcAfter', 'Action', 'RebootRequired', 'BcdMemoryLimit'
            $cpuList | Select-Object $cpuCols | Export-Csv -Path $cCsv -NoTypeInformation -Encoding UTF8
            Write-Host "[+] Reporte procesadores ($($cpuList.Count) equipos): $cCsv" -ForegroundColor Green
            $cpuList | Select-Object ComputerName, CpuLogical, BcdNumProcBefore, BcdNumProcAfter, Action, RebootRequired | Format-Table -AutoSize
        } else {
            Write-Host "[!] Aún no hay reportes *_cpu.json en Logs." -ForegroundColor Yellow
        }
    }

    'RunRemote' {
        $rawTargets = if ($ComputerName.Count -gt 0) {
            @($ComputerName)
        } else {
            @(Invoke-Command -ComputerName $Server -Credential $cred -ArgumentList $TargetOU -ScriptBlock {
                param($ou)
                Import-Module ActiveDirectory
                Get-ADComputer -Filter 'Enabled -eq $true -and OperatingSystem -notlike "*Server*"' -SearchBase $ou |
                    Select-Object -ExpandProperty DNSHostName
            })
        }

        $targets = @($rawTargets | ForEach-Object {
            if ($_ -match '^\d+\.\d+\.\d+\.\d+$' -or $_ -like '*.*') { $_ } else { "$_.$DomainDns" }
        })

        Write-Host "[*] Equipos objetivo ($($targets.Count)): $($targets -join ', ')" -ForegroundColor Cyan
        foreach ($pc in $targets) {
            $hasWinRM = (Test-NetConnection -ComputerName $pc -Port 5985 -WarningAction SilentlyContinue).TcpTestSucceeded
            if (-not $hasWinRM) {
                Write-Host "[-] $pc : WinRM (5985) aún no disponible (esperar reinicio/GPO o usar red local)." -ForegroundColor Yellow
                continue
            }

            if ($PSCmdlet.ShouldProcess($pc, "Ejecutar tarea remota '$Task' vía WinRM")) {
                try {
                    $res = Invoke-Command -ComputerName $pc -Credential $cred -ArgumentList @($Task, $InstallerName, $InventoryWebUrl) -ScriptBlock {
                        param($t, $instName, $invUrl)
                        Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass -Force
                        $scriptsDir = 'C:\ProgramData\SentinelAD\Scripts'
                        $localSetup = "C:\ProgramData\SentinelAD\Packages\$instName"
                        switch ($t) {
                            'ForceGPUpdate' { & gpupdate.exe /force | Out-Null; "GPUpdate OK en $env:COMPUTERNAME" }
                            'InventoryCheck' {
                                $invParams = @{ SetupPath = $localSetup }
                                if ($invUrl) { $invParams['InventoryWebUrl'] = $invUrl }
                                & (Join-Path $scriptsDir 'Invoke-SentinelInventoryCheck.ps1') @invParams
                            }
                            'Maintenance' {
                                & (Join-Path $scriptsDir 'Invoke-SentinelMaintenance.ps1') -CleanDisk -OptimizeSystem -RemoveBloatware
                            }
                        }
                    }
                    $res
                    # Subir el JSON resultante al repositorio de logs en el DC desde la estación TI (evita double-hop)
                    if ($Task -in @('InventoryCheck', 'Maintenance') -and $res) {
                        $shortName = ($pc -split '\.')[0]
                        $suffix = if ($Task -eq 'InventoryCheck') { 'inventory' } else { 'maintenance' }
                        $jsonText = ($res | ConvertTo-Json -Depth 4)
                        Invoke-Command -ComputerName $Server -Credential $cred -ArgumentList @($remoteLogsDir, $shortName, $suffix, $jsonText) -ScriptBlock {
                            param($logsDir, $comp, $suf, $json)
                            if (-not (Test-Path $logsDir)) { New-Item -ItemType Directory -Path $logsDir -Force | Out-Null }
                            $outFile = Join-Path $logsDir "${comp}_${suf}.json"
                            $json | Set-Content -Path $outFile -Encoding UTF8 -Force
                        }
                    }
                } catch {
                    Write-Host "[!] Error ejecutando en $pc : $($_.Exception.Message)" -ForegroundColor Red
                }
            }
        }
    }

    'UnstickMaintenance' {
        if ($ComputerName.Count -eq 0) {
            throw "La acción UnstickMaintenance requiere -ComputerName."
        }
        foreach ($raw in $ComputerName) {
            $pc = if ($raw -match '^\d+\.\d+\.\d+\.\d+$' -or $raw -like '*.*') { $raw } else { "$raw.$DomainDns" }
            Write-Host "[*] UnstickMaintenance en $pc ..." -ForegroundColor Cyan

            $hasWinRM = (Test-NetConnection -ComputerName $pc -Port 5985 -WarningAction SilentlyContinue).TcpTestSucceeded
            if (-not $hasWinRM) {
                Write-Host "[-] $pc : WinRM (5985) no disponible." -ForegroundColor Yellow
                continue
            }

            try {
                $info = Invoke-Command -ComputerName $pc -Credential $cred -ScriptBlock {
                    [PSCustomObject]@{
                        Name        = $env:COMPUTERNAME
                        ProductType = [int](Get-CimInstance Win32_OperatingSystem).ProductType
                    }
                }
                if ($info.ProductType -ne 1) {
                    Write-Host "[X] $pc ($($info.Name)) tiene ProductType=$($info.ProductType): bloqueado (solo estaciones)." -ForegroundColor Red
                    continue
                }
                $shortRaw = ($raw -split '\.')[0]
                if ($raw -notmatch '^\d+\.\d+\.\d+\.\d+$' -and $info.Name -ne $shortRaw.ToUpperInvariant()) {
                    Write-Host "[X] $pc responde como '$($info.Name)' (posible IP reciclada): omitido." -ForegroundColor Red
                    continue
                }

                if (-not $PSCmdlet.ShouldProcess($pc, 'Detener tareas SentinelAD en ejecución, matar dism/dismhost y relanzar SentinelAD_Maintenance_Weekly')) { continue }

                $res = Invoke-Command -ComputerName $pc -Credential $cred -ScriptBlock {
                    $log = New-Object System.Collections.Generic.List[string]
                    foreach ($tn in 'SentinelAD_Maintenance_Weekly', 'SentinelAD_Inventory_Check') {
                        $t = Get-ScheduledTask -TaskName $tn -ErrorAction SilentlyContinue
                        if (-not $t) { $log.Add("Tarea $tn no existe"); continue }
                        if ($t.State -eq 'Running') {
                            Stop-ScheduledTask -TaskName $tn -ErrorAction SilentlyContinue
                            $log.Add("Tarea $tn detenida (estaba Running)")
                        } else {
                            $log.Add("Tarea $tn en estado $($t.State)")
                        }
                    }
                    foreach ($pn in 'dism', 'dismhost') {
                        $procs = @(Get-Process -Name $pn -ErrorAction SilentlyContinue)
                        foreach ($pr in $procs) {
                            Stop-Process -Id $pr.Id -Force -ErrorAction SilentlyContinue
                            $log.Add("Proceso $pn.exe (PID $($pr.Id)) terminado")
                        }
                        if ($procs.Count -eq 0) { $log.Add("Sin procesos $pn.exe colgados") }
                    }
                    Start-Sleep -Seconds 2
                    $mt = Get-ScheduledTask -TaskName 'SentinelAD_Maintenance_Weekly' -ErrorAction SilentlyContinue
                    if ($mt) {
                        Start-ScheduledTask -TaskName 'SentinelAD_Maintenance_Weekly'
                        $log.Add('SentinelAD_Maintenance_Weekly relanzada')
                    } else {
                        $log.Add('No se pudo relanzar: SentinelAD_Maintenance_Weekly no existe')
                    }
                    $log
                }
                $res | ForEach-Object { Write-Host "    $_" }
            } catch {
                Write-Host "[!] Error en $pc : $($_.Exception.Message)" -ForegroundColor Red
            }
        }
    }

    'PromoteGPO' {
        if ($PSCmdlet.ShouldProcess($TargetOU, "Vincular GPO '$GpoName'")) {
            Invoke-Command -ComputerName $Server -Credential $cred -ArgumentList @($GpoName, $TargetOU) -ScriptBlock {
                param($gName, $ouDN)
                Import-Module GroupPolicy, ActiveDirectory
                if ($ouDN -like '*Servidores*' -or $ouDN -like '*Domain Controllers*') {
                    throw "PROHIBIDO vincular GPOs de estación a servidores o Domain Controllers."
                }
                $existing = (Get-GPInheritance -Target $ouDN).GpoLinks | Where-Object { $_.DisplayName -eq $gName }
                if ($existing) {
                    Write-Output "La GPO '$gName' ya está vinculada a $ouDN"
                } else {
                    New-GPLink -Name $gName -Target $ouDN -LinkEnabled Yes | Out-Null
                    Write-Output "[OK] GPO '$gName' vinculada exitosamente a $ouDN"
                }
            }
        }
    }

    'ForceGPUpdateAll' {
        if ($TargetOU -like '*Servidores*' -or $TargetOU -like '*Domain Controllers*') {
            throw "PROHIBIDO forzar GPO de estación sobre servidores o Domain Controllers."
        }
        if ($PSCmdlet.ShouldProcess($TargetOU, 'Ejecutar Invoke-GPUpdate -Force en equipos encendidos de la OU')) {
            Invoke-Command -ComputerName $Server -Credential $cred -ArgumentList $TargetOU -ScriptBlock {
                param($ouDN)
                Import-Module ActiveDirectory, GroupPolicy
                $comps = Get-ADComputer -Filter 'Enabled -eq $true -and OperatingSystem -notlike "*Server*"' -SearchBase $ouDN -Properties IPv4Address
                $ok = 0; $skip = 0; $err = 0
                foreach ($c in $comps) {
                    $target = if ($c.IPv4Address) { $c.IPv4Address } else { $c.DNSHostName }
                    $alive = $false
                    if ($target) {
                        try {
                            $ping = New-Object System.Net.NetworkInformation.Ping
                            if (($ping.Send($target, 300)).Status -eq 'Success') { $alive = $true }
                        } catch {}
                    }
                    if (-not $alive) { $skip++; continue }
                    try {
                        Invoke-GPUpdate -Computer $c.Name -RandomDelayInMinutes 0 -Force -ErrorAction Stop | Out-Null
                        Write-Output "[OK] GPUpdate enviado a $($c.Name)"
                        $ok++
                    } catch {
                        Write-Output "[WARN] $($c.Name) no permitió Invoke-GPUpdate RPC ($($_.Exception.Message))"
                        $err++
                    }
                }
                Write-Output "=== RESUMEN $ouDN : Enviados=$ok | Apagados/SinPing=$skip | ErrorRPC=$err ==="
            }
        }
    }
}
