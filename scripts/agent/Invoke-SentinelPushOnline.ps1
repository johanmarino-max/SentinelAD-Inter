<#
.SYNOPSIS
    Despliega y activa SentinelAD-WinUtil Pro + INV_Setup.exe en todos los equipos encendidos accesibles hoy.

.DESCRIPTION
    Para equipos encendidos en OUs gestionadas (Salas_Informatica, Docentes, Administrativos, Piloto_TI)
    que aún no han reiniciado para tomar el Startup Script de la GPO:
    1. Consulta en AD las estaciones habilitadas y activas (excluyendo Servidores e Inactivos).
    2. Resolución DNS-primero: resuelve el FQDN por DNS (IPv4) y usa esa IP; la IPv4Address de AD solo se
       usa como respaldo. Si la IP DNS responde con otro nombre, se intenta la IP de AD; si tampoco
       coincide se marca Omitido_IP_Reciclada.
    3. Verifica conectividad (SMB 445 + RPC 135 o WinRM 5985).
    4. Valida identidad real del host (Win32_ComputerSystem.Name) y guarda anti-servidor (ProductType = 1).
    5. Sincroniza C:\ProgramData\SentinelAD\Scripts, sentinel_client.json y Packages\INV_Setup.exe y lanza
       Sentinel-Bootstrap.ps1. Solo se omite el lanzamiento (Ya_Actualizado_v2) si existen
       maintenance_status.json (MaintenanceVer 2.0 o 2.1, WhatIf=false) Y cpu_status.json.
    Soporta -WhatIf para simulación segura previa y -ComputerName para limitar a equipos concretos.

.EXAMPLE
    .\scripts\agent\Invoke-SentinelPushOnline.ps1 -WhatIf
    .\scripts\agent\Invoke-SentinelPushOnline.ps1 -WhatIf -ComputerName PC-01,PC-02
    .\scripts\agent\Invoke-SentinelPushOnline.ps1 -Confirm:$false
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
param(
    [string]$Server = '',
    [string]$DomainDns = '',
    [string]$CredentialPath = '',
    [string[]]$TargetOUs = @(),
    [string]$ShareName = '',
    [string[]]$AdminSubnets = @(),
    [string]$InventoryWebUrl = '',
    [string]$InstallerName = '',
    [string]$InstalledExePath = '',
    [int]$MaxThreads = 10,
    [string[]]$ComputerName = @()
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
$CredentialPath = Expand-SentinelPath (Resolve-SentinelSetting -ExplicitValue $CredentialPath -EnvName 'SENTINEL_AD_CRED_PATH' -JsonValue $(if ($ad) { $ad.credentialPath } else { $null }) -SettingLabel 'ad.credentialPath' -Required)
if ($TargetOUs.Count -eq 0) {
    if ($ad -and $ad.targetOUs) { $TargetOUs = @($ad.targetOUs) }
    else { throw "Falta el valor obligatorio 'ad.targetOUs' en config\organization.json o parámetro -TargetOUs." }
}
$ShareName = Resolve-SentinelSetting -ExplicitValue $ShareName -EnvName 'SENTINEL_DEPLOY_SHARE' -JsonValue $(if ($dep -and $dep.shareName) { $dep.shareName } else { 'SentinelDeploy$' }) -SettingLabel 'deploy.shareName'
$InventoryWebUrl = Resolve-SentinelSetting -ExplicitValue $InventoryWebUrl -EnvName 'SENTINEL_INV_WEB_URL' -JsonValue $(if ($inv) { $inv.webUrl } else { $null }) -SettingLabel 'inventory.webUrl' -Required
$InstallerName = Resolve-SentinelSetting -ExplicitValue $InstallerName -JsonValue $(if ($inv -and $inv.installerName) { $inv.installerName } else { 'INV_Setup.exe' }) -SettingLabel 'inventory.installerName'
$InstalledExePath = Resolve-SentinelSetting -ExplicitValue $InstalledExePath -JsonValue $(if ($inv -and $inv.installedExePath) { $inv.installedExePath } else { 'C:\Program Files (x86)\GestionINV2\INV.exe' }) -SettingLabel 'inventory.installedExePath'
if ($AdminSubnets.Count -eq 0) {
    $envSub = [Environment]::GetEnvironmentVariable('SENTINEL_ADMIN_SUBNETS')
    if (-not [string]::IsNullOrWhiteSpace($envSub)) {
        $AdminSubnets = @($envSub -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    } elseif ($dep -and $dep.adminSubnets) {
        $AdminSubnets = @($dep.adminSubnets)
    } else {
        $AdminSubnets = @($Server)
    }
}

if (-not (Test-Path $CredentialPath)) {
    throw "No se encontró la credencial DPAPI en: $CredentialPath"
}

$cred = Import-Clixml -Path $CredentialPath
$scriptsDir = Join-Path $repoRoot 'scripts\client'
$invExe = Join-Path $repoRoot "packages\$InstallerName"
$reportDir = Join-Path $repoRoot 'reports'
if (-not (Test-Path $reportDir)) { New-Item -ItemType Directory -Path $reportDir -Force -WhatIf:$false | Out-Null }

if (-not (Test-Path $invExe)) {
    throw "No se encontró el instalador en: $invExe"
}

$clientCfgJson = ([PSCustomObject]@{
    shareServer      = $Server
    shareName        = $ShareName
    adminSubnets     = $AdminSubnets
    inventoryWebUrl  = $InventoryWebUrl
    installerName    = $InstallerName
    installedExePath = $InstalledExePath
} | ConvertTo-Json -Depth 3)

Write-Host "[*] Consultando estaciones activas en AD ($Server)..." -ForegroundColor Cyan

$computers = @(Invoke-Command -ComputerName $Server -Credential $cred -ArgumentList (,$TargetOUs) -ScriptBlock {
    param([string[]]$OUs)
    Import-Module ActiveDirectory
    $cutoff = (Get-Date).AddDays(-45)
    foreach ($ou in $OUs) {
        Get-ADComputer -Filter 'Enabled -eq $true -and OperatingSystem -notlike "*Server*" -and LastLogonDate -ge $cutoff' `
            -SearchBase $ou -Properties IPv4Address, DNSHostName, OperatingSystem -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -notmatch '^SERVER' } |
            Select-Object Name, DNSHostName, IPv4Address, OperatingSystem, @{N='OU';E={$ou}}
    }
})

if ($ComputerName.Count -gt 0) {
    $wanted = @($ComputerName | ForEach-Object { (($_ -split '\.')[0]).ToUpperInvariant() })
    $computers = @($computers | Where-Object { $wanted -contains ([string]$_.Name).ToUpperInvariant() })
    $missing = @($wanted | Where-Object { $n = $_; -not ($computers | Where-Object { ([string]$_.Name).ToUpperInvariant() -eq $n }) })
    if ($missing.Count -gt 0) {
        Write-Host "[!] No encontrados entre los candidatos de AD: $($missing -join ', ')" -ForegroundColor Yellow
    }
}

Write-Host "[*] Estaciones candidatas: $($computers.Count). Sondeando puertos y desplegando (WhatIf=$WhatIfPreference)..." -ForegroundColor Cyan

$isWhatIf = [bool]$WhatIfPreference
$pool = [runspacefactory]::CreateRunspacePool(1, $MaxThreads)
$pool.Open()

$workerScript = {
    param($comp, $cred, $scriptsDir, $invExe, $installerName, $domainDns, $clientCfgJson, $simulate)

    $name = [string]$comp.Name
    $adIp = [string]$comp.IPv4Address
    $fqdn = [string]$comp.DNSHostName
    if (-not $fqdn) { $fqdn = "$name.$domainDns" }

    $out = [PSCustomObject]@{
        Nombre   = $name
        IP       = $adIp
        IP_Usada = ''
        FuenteIP = ''
        OU       = ($comp.OU -split ',')[0]
        Estado   = 'No_Accesible'
        Detalle  = ''
    }

    $dnsIp = ''
    try {
        $addr = [System.Net.Dns]::GetHostAddresses($fqdn) |
            Where-Object { $_.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork } |
            Select-Object -First 1
        if ($addr) { $dnsIp = $addr.IPAddressToString }
    } catch {}

    $candidates = @()
    if ($dnsIp) { $candidates += [PSCustomObject]@{ Ip = $dnsIp; Fuente = 'DNS' } }
    if ($adIp -and $adIp -ne $dnsIp) { $candidates += [PSCustomObject]@{ Ip = $adIp; Fuente = 'AD' } }

    if ($candidates.Count -eq 0) {
        $out.Detalle = 'Sin resolución DNS ni IP en AD'
        return $out
    }

    $probe = {
        param($h)
        $r = @{ p445 = $false; p135 = $false; p5985 = $false }
        foreach ($pt in 445, 135, 5985) {
            $tcp = $null
            try {
                $tcp = New-Object System.Net.Sockets.TcpClient
                $iar = $tcp.BeginConnect($h, $pt, $null, $null)
                if ($iar.AsyncWaitHandle.WaitOne(400, $false)) { $tcp.EndConnect($iar); $r["p$pt"] = $true }
            } catch {} finally { if ($tcp) { $tcp.Close() } }
        }
        return $r
    }

    $reachable = @()
    $portNotes = @()
    foreach ($cand in $candidates) {
        $pr = & $probe $cand.Ip
        $cand | Add-Member -NotePropertyName Ports -NotePropertyValue $pr -Force
        if (($pr.p445 -and $pr.p135) -or $pr.p5985) {
            $reachable += $cand
        } else {
            $portNotes += "$($cand.Fuente)=$($cand.Ip) (5985=$($pr.p5985), 445=$($pr.p445), 135=$($pr.p135))"
        }
    }

    if ($reachable.Count -eq 0) {
        $out.IP_Usada = $candidates[0].Ip
        $out.FuenteIP = $candidates[0].Fuente
        $out.Detalle = "Apagado o firewall cerrado: " + ($portNotes -join ' | ')
        return $out
    }

    if ($simulate) {
        $first = $reachable[0]
        $out.IP_Usada = $first.Ip
        $out.FuenteIP = $first.Fuente
        $out.Estado = 'Simulado_Listo'
        $out.Detalle = "Accesible vía $($first.Fuente) (5985=$($first.Ports.p5985), 445=$($first.Ports.p445), 135=$($first.Ports.p135))"
        return $out
    }

    $driveName = "SentinelPush_$([guid]::NewGuid().ToString('N').Substring(0,8))"
    $sess = $null
    $mismatches = @()
    $connErrors = @()
    try {
        $chosen = $null
        foreach ($cand in $reachable) {
            $s = $null
            try {
                $opt = if ($cand.Ports.p135) { New-CimSessionOption -Protocol Dcom } else { New-CimSessionOption -Protocol Wsman }
                $s = New-CimSession -ComputerName $cand.Ip -Credential $cred -SessionOption $opt -OperationTimeoutSec 8 -ErrorAction Stop

                $cs = Get-CimInstance Win32_ComputerSystem -CimSession $s -ErrorAction Stop
                $os = Get-CimInstance Win32_OperatingSystem -CimSession $s -ErrorAction Stop
                if ($cs.Name.ToUpperInvariant() -ne $name.ToUpperInvariant()) {
                    $mismatches += "$($cand.Fuente)=$($cand.Ip) responde como '$($cs.Name)'"
                    Remove-CimSession -CimSession $s -ErrorAction SilentlyContinue
                    continue
                }
                $out.IP_Usada = $cand.Ip
                $out.FuenteIP = $cand.Fuente
                if ($os.ProductType -ne 1) {
                    $out.Estado = 'Bloqueado_Servidor'
                    $out.Detalle = "ProductType=$($os.ProductType)"
                    Remove-CimSession -CimSession $s -ErrorAction SilentlyContinue
                    return $out
                }
                $chosen = $cand
                $sess = $s
                break
            } catch {
                $connErrors += "$($cand.Fuente)=$($cand.Ip): $($_.Exception.Message)"
                if ($s) { Remove-CimSession -CimSession $s -ErrorAction SilentlyContinue }
            }
        }

        if (-not $chosen) {
            if ($mismatches.Count -gt 0) {
                $out.IP_Usada = $reachable[0].Ip
                $out.FuenteIP = $reachable[0].Fuente
                $out.Estado = 'Omitido_IP_Reciclada'
                $out.Detalle = "Ninguna IP corresponde a '$name': " + ($mismatches -join ' | ')
            } else {
                $out.IP_Usada = $reachable[0].Ip
                $out.FuenteIP = $reachable[0].Fuente
                $out.Estado = 'Error_Conexion'
                $out.Detalle = ($connErrors -join ' | ')
            }
            return $out
        }

        $targetHost = $chosen.Ip

        New-PSDrive -Name $driveName -PSProvider FileSystem -Root "\\$targetHost\C$" -Credential $cred -ErrorAction Stop | Out-Null
        foreach ($sub in @('ProgramData\SentinelAD\Scripts', 'ProgramData\SentinelAD\Packages', 'ProgramData\SentinelAD\Logs')) {
            $p = "${driveName}:\$sub"
            if (-not (Test-Path $p)) { New-Item -ItemType Directory -Path $p -Force | Out-Null }
        }
        Copy-Item -Path (Join-Path $scriptsDir '*') -Destination "${driveName}:\ProgramData\SentinelAD\Scripts\" -Force
        Set-Content -Path "${driveName}:\ProgramData\SentinelAD\Scripts\sentinel_client.json" -Value $clientCfgJson -Encoding UTF8 -Force
        Copy-Item -Path $invExe -Destination "${driveName}:\ProgramData\SentinelAD\Packages\$installerName" -Force

        $maintJsonPath = "${driveName}:\ProgramData\SentinelAD\Logs\maintenance_status.json"
        $cpuJsonPath = "${driveName}:\ProgramData\SentinelAD\Logs\cpu_status.json"
        $maintOk = $false
        if (Test-Path $maintJsonPath) {
            try {
                $mj = Get-Content $maintJsonPath -Raw | ConvertFrom-Json
                $verOk = $mj.MaintenanceVer -in @('2.0', '2.1')
                $whatIfProp = $mj.PSObject.Properties['WhatIf']
                $isWi = if ($whatIfProp) { [bool]$whatIfProp.Value } else { $false }
                if ($verOk -and -not $isWi) { $maintOk = $true }
            } catch {}
        }
        $cpuOk = Test-Path $cpuJsonPath

        if ($maintOk -and $cpuOk) {
            $out.Estado = 'Ya_Actualizado_v2'
            $out.Detalle = 'Scripts sincronizados; mantenimiento v2.x y estado de procesadores ya existentes'
            return $out
        }

        $cmd = 'powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "C:\ProgramData\SentinelAD\Scripts\Sentinel-Bootstrap.ps1"'
        $procRes = Invoke-CimMethod -CimSession $sess -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = $cmd }
        if ($procRes.ReturnValue -eq 0) {
            $out.Estado = 'Lanzado_OK'
            $motivo = if ($maintOk -and -not $cpuOk) { 'falta cpu_status.json: ProcessorsOnly una vez' } else { 'WinRM + Tareas + Primera corrida' }
            $out.Detalle = "PID=$($procRes.ProcessId) ($motivo en curso)"
        } else {
            $out.Estado = 'Error_Proceso'
            $out.Detalle = "Win32_Process ReturnValue=$($procRes.ReturnValue)"
        }
    } catch {
        $out.Estado = 'Error_Conexion'
        $out.Detalle = $_.Exception.Message
    } finally {
        if (Get-PSDrive -Name $driveName -ErrorAction SilentlyContinue) {
            Remove-PSDrive -Name $driveName -Force -ErrorAction SilentlyContinue
        }
        if ($sess) { Remove-CimSession -CimSession $sess -ErrorAction SilentlyContinue }
    }
    return $out
}

if ($computers.Count -eq 0) {
    Write-Host '[!] No hay estaciones candidatas para procesar.' -ForegroundColor Yellow
    $pool.Close(); $pool.Dispose()
    return
}

if (-not $isWhatIf -and -not $PSCmdlet.ShouldProcess("$($computers.Count) estaciones AD", 'Desplegar y ejecutar Sentinel-Bootstrap v2.x en equipos encendidos')) {
    $pool.Close(); $pool.Dispose()
    return
}

$jobs = foreach ($c in $computers) {
    $ps = [powershell]::Create().AddScript($workerScript).AddArgument($c).AddArgument($cred).AddArgument($scriptsDir).AddArgument($invExe).AddArgument($InstallerName).AddArgument($DomainDns).AddArgument($clientCfgJson).AddArgument($isWhatIf)
    $ps.RunspacePool = $pool
    [PSCustomObject]@{ Pipe = $ps; Handle = $ps.BeginInvoke() }
}

$results = @(foreach ($j in $jobs) {
    $j.Pipe.EndInvoke($j.Handle)
    $j.Pipe.Dispose()
})
$pool.Close(); $pool.Dispose()

$ts = Get-Date -Format 'yyyyMMdd_HHmmss'
$csvPath = Join-Path $reportDir "push_online_$ts.csv"
$results | Sort-Object Estado, OU, Nombre | Export-Csv -Path $csvPath -NoTypeInformation -Encoding UTF8 -WhatIf:$false

Write-Host "[+] Reporte Push guardado en: $csvPath" -ForegroundColor Green
$results | Group-Object Estado | Select-Object Count, Name | Sort-Object Count -Descending | Format-Table -AutoSize
Write-Host '[*] Fuente de IP utilizada:' -ForegroundColor Cyan
$results | Where-Object { $_.FuenteIP } | Group-Object FuenteIP | Select-Object Count, Name | Format-Table -AutoSize
$results | Where-Object { $_.Estado -in @('Lanzado_OK', 'Ya_Actualizado_v2', 'Omitido_IP_Reciclada', 'Error_Conexion') } |
    Select-Object Nombre, IP_Usada, FuenteIP, OU, Estado, Detalle | Format-Table -AutoSize
