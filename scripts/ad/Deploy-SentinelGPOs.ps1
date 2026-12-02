<#
.SYNOPSIS
    Prepara el repositorio central en el servidor AD y crea/vincula las GPOs de SentinelAD para Piloto_TI.

.DESCRIPTION
    1. Crea el recurso compartido oculto \\<Server>\<ShareName> (ej. SentinelDeploy$) con permisos mínimos:
       - Scripts y Packages: Lectura para Authenticated Users / Domain Computers.
       - Logs: Escritura controlada para Domain Computers (reportes JSON por equipo).
    2. Sube los scripts cliente de SentinelAD, sentinel_client.json e INV_Setup.exe al recurso compartido.
    3. Crea las 2 GPOs profesionales y las vincula ÚNICAMENTE a la OU piloto configurada:
       - SentinelAD - 01 Infraestructura WinRM y Agente
       - SentinelAD - 02 Politicas Colegio (Updates y Navegadores)
    Soporta -WhatIf para simulación segura previa.

.EXAMPLE
    .\scripts\ad\Deploy-SentinelGPOs.ps1 -WhatIf
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string]$Server = '',
    [string]$CredentialPath = '',
    [string]$TargetOU = '',
    [string]$ShareName = '',
    [string]$ServerBaseDir = '',
    [string[]]$AdminSubnets = @(),
    [string]$InventoryWebUrl = '',
    [string]$InstallerName = '',
    [string]$InstalledExePath = '',
    [string]$GpoInfraName = '',
    [string]$GpoPoliciesName = ''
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
$CredentialPath = Expand-SentinelPath (Resolve-SentinelSetting -ExplicitValue $CredentialPath -EnvName 'SENTINEL_AD_CRED_PATH' -JsonValue $(if ($ad) { $ad.credentialPath } else { $null }) -SettingLabel 'ad.credentialPath' -Required)
$TargetOU = Resolve-SentinelSetting -ExplicitValue $TargetOU -JsonValue $(if ($ad) { $ad.pilotOu } else { $null }) -SettingLabel 'ad.pilotOu' -Required
$ShareName = Resolve-SentinelSetting -ExplicitValue $ShareName -EnvName 'SENTINEL_DEPLOY_SHARE' -JsonValue $(if ($dep -and $dep.shareName) { $dep.shareName } else { 'SentinelDeploy$' }) -SettingLabel 'deploy.shareName'
$ServerBaseDir = Resolve-SentinelSetting -ExplicitValue $ServerBaseDir -JsonValue $(if ($dep -and $dep.serverBaseDir) { $dep.serverBaseDir } else { 'C:\SentinelDeploy' }) -SettingLabel 'deploy.serverBaseDir'
$InventoryWebUrl = Resolve-SentinelSetting -ExplicitValue $InventoryWebUrl -EnvName 'SENTINEL_INV_WEB_URL' -JsonValue $(if ($inv) { $inv.webUrl } else { $null }) -SettingLabel 'inventory.webUrl' -Required
$InstallerName = Resolve-SentinelSetting -ExplicitValue $InstallerName -JsonValue $(if ($inv -and $inv.installerName) { $inv.installerName } else { 'INV_Setup.exe' }) -SettingLabel 'inventory.installerName'
$InstalledExePath = Resolve-SentinelSetting -ExplicitValue $InstalledExePath -JsonValue $(if ($inv -and $inv.installedExePath) { $inv.installedExePath } else { 'C:\Program Files (x86)\GestionINV2\INV.exe' }) -SettingLabel 'inventory.installedExePath'
$GpoInfraName = Resolve-SentinelSetting -ExplicitValue $GpoInfraName -JsonValue $(if ($dep -and $dep.gpoInfraName) { $dep.gpoInfraName } else { 'SentinelAD - 01 Infraestructura WinRM y Agente' }) -SettingLabel 'deploy.gpoInfraName'
$GpoPoliciesName = Resolve-SentinelSetting -ExplicitValue $GpoPoliciesName -JsonValue $(if ($dep -and $dep.gpoPoliciesName) { $dep.gpoPoliciesName } else { 'SentinelAD - 02 Politicas Colegio (Updates y Navegadores)' }) -SettingLabel 'deploy.gpoPoliciesName'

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
    throw "No se encontró el archivo de credencial DPAPI en: $CredentialPath"
}

$cred = Import-Clixml -Path $CredentialPath
$clientScriptsDir = Join-Path $repoRoot 'scripts\client'
$invSetupLocal = Join-Path $repoRoot "packages\$InstallerName"
$isWhatIf = [bool]$WhatIfPreference

if (-not (Test-Path $invSetupLocal)) {
    throw "No se encontró el instalador en: $invSetupLocal"
}

$clientCfgJson = ([PSCustomObject]@{
    shareServer      = $Server
    shareName        = $ShareName
    adminSubnets     = $AdminSubnets
    inventoryWebUrl  = $InventoryWebUrl
    installerName    = $InstallerName
    installedExePath = $InstalledExePath
} | ConvertTo-Json -Depth 3)

Write-Host "[*] Preparando recurso compartido \\$Server\$ShareName y GPOs en $Server (WhatIf=$isWhatIf)..." -ForegroundColor Cyan

$remoteSession = New-PSSession -ComputerName $Server -Credential $cred
try {
    Invoke-Command -Session $remoteSession -ArgumentList @(
        $TargetOU,
        $Server,
        $ShareName,
        $ServerBaseDir,
        ($AdminSubnets -join ','),
        $InventoryWebUrl,
        $InstallerName,
        $InstalledExePath,
        $GpoInfraName,
        $GpoPoliciesName,
        $isWhatIf
    ) -ScriptBlock {
        param(
            [string]$LinkOU,
            [string]$SrvHost,
            [string]$ShName,
            [string]$BaseDir,
            [string]$SubnetsCsv,
            [string]$InvUrl,
            [string]$InstName,
            [string]$InstExe,
            [string]$Gpo1Name,
            [string]$Gpo2Name,
            [bool]$Simulate
        )

        Import-Module ActiveDirectory, GroupPolicy -ErrorAction Stop
        $domainDN = (Get-ADDomain).DistinguishedName
        $dnsDomain = (Get-ADDomain).DNSRoot

        if (-not (Get-ADOrganizationalUnit -Filter "DistinguishedName -eq '$LinkOU'" -ErrorAction SilentlyContinue)) {
            throw "No existe la OU destino: $LinkOU"
        }

        if ($Simulate) {
            Write-Output "[WHATIF] Crearía estructura $BaseDir (Scripts, Packages, Logs) y share $ShName"
        } else {
            foreach ($sub in @('', 'Scripts', 'Packages', 'Logs')) {
                $p = if ($sub) { Join-Path $BaseDir $sub } else { $BaseDir }
                if (-not (Test-Path $p)) { New-Item -ItemType Directory -Path $p -Force | Out-Null }
            }

            $authUsersName = ([System.Security.Principal.SecurityIdentifier]'S-1-5-11').Translate([System.Security.Principal.NTAccount]).Value
            $adminsName = ([System.Security.Principal.SecurityIdentifier]'S-1-5-32-544').Translate([System.Security.Principal.NTAccount]).Value
            $domComputersSid = "$((Get-ADDomain).DomainSID.Value)-515"
            $domComputersName = ([System.Security.Principal.SecurityIdentifier]$domComputersSid).Translate([System.Security.Principal.NTAccount]).Value

            & icacls.exe "$BaseDir" /grant "*S-1-5-11:(OI)(CI)(RX)" /grant "*S-1-5-32-544:(OI)(CI)(F)" | Out-Null
            & icacls.exe "$BaseDir\Logs" /grant "*${domComputersSid}:(OI)(CI)(M)" /grant "*S-1-5-32-544:(OI)(CI)(F)" | Out-Null

            if (-not (Get-SmbShare -Name $ShName -ErrorAction SilentlyContinue)) {
                New-SmbShare -Name $ShName -Path $BaseDir -FullAccess $adminsName -ChangeAccess $domComputersName -ReadAccess $authUsersName -Description 'Repositorio seguro de automatización SentinelAD' | Out-Null
            }
        }

        function Ensure-SentinelGPO {
            param([string]$GpoName, [string]$Comment)
            $gpo = Get-GPO -Name $GpoName -ErrorAction SilentlyContinue
            if (-not $gpo) {
                if ($Simulate) {
                    Write-Output "[WHATIF] Crearía GPO '$GpoName' y la vincularía a $LinkOU"
                    return $null
                }
                $gpo = New-GPO -Name $GpoName -Comment $Comment
            }
            $existingLink = (Get-GPInheritance -Target $LinkOU).GpoLinks | Where-Object { $_.DisplayName -eq $GpoName }
            if (-not $existingLink) {
                if ($Simulate) {
                    Write-Output "[WHATIF] Vincularía GPO '$GpoName' a $LinkOU"
                } else {
                    New-GPLink -Name $GpoName -Target $LinkOU -LinkEnabled Yes | Out-Null
                }
            }
            return $gpo
        }

        # GPO 1: Infraestructura WinRM + Bootstrap de Tareas Programadas
        $gpoInfra = Ensure-SentinelGPO -GpoName $Gpo1Name -Comment 'Habilita WinRM seguro y sincroniza tareas SentinelAD solo en estaciones'
        if ($gpoInfra -and -not $Simulate) {
            Set-GPRegistryValue -Name $gpoInfra.DisplayName -Key 'HKLM\SOFTWARE\Policies\Microsoft\Windows\WinRM\Service' -ValueName 'AllowAutoConfig' -Type DWord -Value 1 | Out-Null
            Set-GPRegistryValue -Name $gpoInfra.DisplayName -Key 'HKLM\SOFTWARE\Policies\Microsoft\Windows\WinRM\Service' -ValueName 'IPv4Filter' -Type String -Value '*' | Out-Null
            Set-GPRegistryValue -Name $gpoInfra.DisplayName -Key 'HKLM\SOFTWARE\Policies\Microsoft\WindowsFirewall\DomainProfile\Services\RemoteAdmin' -ValueName 'Enabled' -Type DWord -Value 1 | Out-Null

            $gpoGuid = $gpoInfra.Id.ToString('B').ToUpperInvariant()
            $sysvolMachineScripts = "\\$dnsDomain\SysVol\$dnsDomain\Policies\$gpoGuid\Machine\Scripts"
            $startupDir = Join-Path $sysvolMachineScripts 'Startup'
            if (-not (Test-Path $startupDir)) { New-Item -ItemType Directory -Path $startupDir -Force | Out-Null }

            $psScriptsIni = Join-Path $sysvolMachineScripts 'psscripts.ini'
            $bootParams = "-ShareServer `"$SrvHost`" -ShareName `"$ShName`" -AdminSubnets `"$SubnetsCsv`" -InventoryWebUrl `"$InvUrl`" -InstallerName `"$InstName`" -InstalledExePath `"$InstExe`""
            $iniContent = @"
[Startup]
0CmdLine=\\$SrvHost\$ShName\Scripts\Sentinel-Bootstrap.ps1
0Parameters=$bootParams
"@
            Set-Content -Path $psScriptsIni -Value $iniContent -Encoding Unicode -Force
            Set-GPRegistryValue -Name $gpoInfra.DisplayName -Key 'HKLM\SOFTWARE\Policies\Microsoft\Windows\System' -ValueName 'RunStartupScriptSync' -Type DWord -Value 0 | Out-Null

            $gpoAdObj = Get-ADObject -Identity "CN=$gpoGuid,CN=Policies,CN=System,$domainDN" -Properties gPCMachineExtensionNames, versionNumber
            $scriptsCse = '[{42B5FAAE-6536-11D2-AE5A-0000F87571E3}{40B6664F-4972-11D1-A7CA-0000F87571E3}]'
            $regCse = '[{35378EAC-683F-11D2-A89A-00C04FBBCFA2}{D02B1F72-3407-48AE-BA88-E8213C6761F1}]'
            $curExt = [string]$gpoAdObj.gPCMachineExtensionNames
            if ($curExt -notlike "*42B5FAAE-6536-11D2-AE5A-0000F87571E3*") { $curExt += $scriptsCse }
            if ($curExt -notlike "*35378EAC-683F-11D2-A89A-00C04FBBCFA2*") { $curExt += $regCse }
            $newVer = ([int]$gpoAdObj.versionNumber) + 65536
            Set-ADObject -Identity $gpoAdObj.DistinguishedName -Replace @{
                gPCMachineExtensionNames = $curExt
                versionNumber            = $newVer
            }

            $gptIniPath = "\\$dnsDomain\SysVol\$dnsDomain\Policies\$gpoGuid\GPT.INI"
            if (Test-Path $gptIniPath) {
                $gptLines = Get-Content $gptIniPath
                $updated = $gptLines | ForEach-Object { if ($_ -match '^Version=') { "Version=$newVer" } else { $_ } }
                Set-Content -Path $gptIniPath -Value $updated -Encoding ASCII -Force
            }

            Write-Output "[OK] GPO 1 configurada (CSE + GPT.INI v$newVer): $($gpoInfra.DisplayName)"
        }

        # GPO 2: Políticas de actualizaciones y navegadores
        $gpoPol = Ensure-SentinelGPO -GpoName $Gpo2Name -Comment 'Evita reinicios en horario laboral, controla Feature Updates y optimiza RAM en navegadores'
        if ($gpoPol -and -not $Simulate) {
            Set-GPRegistryValue -Name $gpoPol.DisplayName -Key 'HKLM\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU' -ValueName 'NoAutoRebootWithLoggedOnUsers' -Type DWord -Value 1 | Out-Null
            Set-GPRegistryValue -Name $gpoPol.DisplayName -Key 'HKLM\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU' -ValueName 'AUOptions' -Type DWord -Value 3 | Out-Null
            Set-GPRegistryValue -Name $gpoPol.DisplayName -Key 'HKLM\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate' -ValueName 'SetActiveHours' -Type DWord -Value 1 | Out-Null
            Set-GPRegistryValue -Name $gpoPol.DisplayName -Key 'HKLM\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate' -ValueName 'ActiveHoursStart' -Type DWord -Value 7 | Out-Null
            Set-GPRegistryValue -Name $gpoPol.DisplayName -Key 'HKLM\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate' -ValueName 'ActiveHoursEnd' -Type DWord -Value 17 | Out-Null
            Set-GPRegistryValue -Name $gpoPol.DisplayName -Key 'HKLM\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate' -ValueName 'DeferFeatureUpdates' -Type DWord -Value 1 | Out-Null
            Set-GPRegistryValue -Name $gpoPol.DisplayName -Key 'HKLM\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate' -ValueName 'DeferFeatureUpdatesPeriodInDays' -Type DWord -Value 365 | Out-Null
            Set-GPRegistryValue -Name $gpoPol.DisplayName -Key 'HKLM\SOFTWARE\Policies\Microsoft\Windows\DeliveryOptimization' -ValueName 'DODownloadMode' -Type DWord -Value 0 | Out-Null
            Set-GPRegistryValue -Name $gpoPol.DisplayName -Key 'HKLM\SOFTWARE\Policies\Microsoft\Edge' -ValueName 'SleepingTabsEnabled' -Type DWord -Value 1 | Out-Null
            Set-GPRegistryValue -Name $gpoPol.DisplayName -Key 'HKLM\SOFTWARE\Policies\Google\Chrome' -ValueName 'HighEfficiencyModeEnabled' -Type DWord -Value 1 | Out-Null

            Write-Output "[OK] GPO 2 configurada: $($gpoPol.DisplayName)"
        }
    }

    if ($isWhatIf) {
        Write-Host "[WHATIF] Copiaría scripts cliente, sentinel_client.json y $InstallerName hacia $ServerBaseDir en $Server" -ForegroundColor Yellow
    } else {
        Copy-Item -Path (Join-Path $clientScriptsDir '*') -Destination "$ServerBaseDir\Scripts" -ToSession $remoteSession -Force
        Copy-Item -Path $invSetupLocal -Destination "$ServerBaseDir\Packages\$InstallerName" -ToSession $remoteSession -Force
        Invoke-Command -Session $remoteSession -ArgumentList @("$ServerBaseDir\Scripts\sentinel_client.json", $clientCfgJson) -ScriptBlock {
            param($p, $content)
            Set-Content -Path $p -Value $content -Encoding UTF8 -Force
        }
        Write-Host "[+] Scripts cliente, sentinel_client.json y $InstallerName sincronizados en \\$Server\$ShareName" -ForegroundColor Green
    }
} finally {
    Remove-PSSession -Session $remoteSession -ErrorAction SilentlyContinue
}
