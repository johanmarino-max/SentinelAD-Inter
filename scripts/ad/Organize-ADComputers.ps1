<#
.SYNOPSIS
    Organiza las cuentas de equipo del Directorio Activo en OUs estructuradas según config\organization.json.

.DESCRIPTION
    Crea la jerarquía de OUs gestionadas en la raíz del dominio (con protección contra borrado accidental),
    mueve los servidores detectados a la OU de Servidores configurada,
    ubica los equipos piloto en Piloto_TI y clasifica el resto de estaciones de trabajo usando
    las reglas regex definidas en config\organization.json (docentesRegex, salasRegex, sinEstandarRegex).
    Soporta -WhatIf para simulación segura previa y genera un reporte CSV de auditoría.

.EXAMPLE
    .\scripts\ad\Organize-ADComputers.ps1 -WhatIf
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
param(
    [string]$Server = '',
    [string]$CredentialPath = '',
    [string]$ServersOU = '',
    [string]$ManagedRootOuName = '',
    [string[]]$PilotComputers = @(),
    [int]$InactiveDaysThreshold = 0,
    [string]$DocentesRegex = '',
    [string]$SalasRegex = '',
    [string]$SinEstandarRegex = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
Import-Module (Join-Path $repoRoot 'scripts\ConfigHelper.psm1') -Force

$cfg = Get-SentinelConfig -RepoRoot $repoRoot -AllowMissing
$j = if ($cfg.HasJson) { $cfg.Json } else { $null }
$ad = if ($j -and $j.ad) { $j.ad } else { $null }
$rules = if ($ad -and $ad.ouClassificationRules) { $ad.ouClassificationRules } else { $null }

$Server = Resolve-SentinelSetting -ExplicitValue $Server -EnvName 'SENTINEL_AD_SERVER' -JsonValue $(if ($ad) { $ad.server } else { $null }) -SettingLabel 'ad.server' -Required
$CredentialPath = Expand-SentinelPath (Resolve-SentinelSetting -ExplicitValue $CredentialPath -EnvName 'SENTINEL_AD_CRED_PATH' -JsonValue $(if ($ad) { $ad.credentialPath } else { $null }) -SettingLabel 'ad.credentialPath' -Required)
$ServersOU = Resolve-SentinelSetting -ExplicitValue $ServersOU -EnvName 'SENTINEL_AD_SERVERS_OU' -JsonValue $(if ($ad) { $ad.serversOu } else { $null }) -SettingLabel 'ad.serversOu' -Required
$ManagedRootOuName = Resolve-SentinelSetting -ExplicitValue $ManagedRootOuName -JsonValue $(if ($ad -and $ad.managedRootOuName) { $ad.managedRootOuName } else { 'Equipos_Gestionados' }) -SettingLabel 'ad.managedRootOuName'
if ($PilotComputers.Count -eq 0 -and $ad -and $ad.pilotComputers) { $PilotComputers = @($ad.pilotComputers) }
if ($InactiveDaysThreshold -le 0) {
    $InactiveDaysThreshold = if ($ad -and $ad.inactiveDaysThreshold) { [int]$ad.inactiveDaysThreshold } else { 90 }
}
if (-not $DocentesRegex) { $DocentesRegex = if ($rules -and $rules.docentesRegex) { [string]$rules.docentesRegex } else { '^(DOC|DOCENTE)' } }
if (-not $SalasRegex) { $SalasRegex = if ($rules -and $rules.salasRegex) { [string]$rules.salasRegex } else { '^(LAB|SALA|AULA)' } }
if (-not $SinEstandarRegex) { $SinEstandarRegex = if ($rules -and $rules.sinEstandarRegex) { [string]$rules.sinEstandarRegex } else { '^(DESKTOP-|LAPTOP-)' } }

if (-not (Test-Path $CredentialPath)) {
    throw "No se encontró el archivo de credencial DPAPI en: $CredentialPath (ejecuta .\scripts\Initialize-SentinelAD.ps1 -CreateCredential)"
}

$cred = Import-Clixml -Path $CredentialPath
$timestamp = Get-Date -Format 'yyyyMMdd_HHmmss'
$reportDir = Join-Path $repoRoot 'reports'
if (-not (Test-Path $reportDir)) {
    New-Item -ItemType Directory -Path $reportDir -Force | Out-Null
}
$reportPath = Join-Path $reportDir "ad_organizacion_$timestamp.csv"
$isWhatIf = [bool]$WhatIfPreference

Write-Host "[*] Conectando a $Server (Simulación WhatIf = $isWhatIf)..." -ForegroundColor Cyan

$results = Invoke-Command -ComputerName $Server -Credential $cred -ArgumentList @(
    $ServersOU,
    $ManagedRootOuName,
    $PilotComputers,
    $InactiveDaysThreshold,
    $DocentesRegex,
    $SalasRegex,
    $SinEstandarRegex,
    $isWhatIf
) -ScriptBlock {
    param(
        [string]$SrvOU,
        [string]$RootOuName,
        [string[]]$Pilots,
        [int]$InactiveDays,
        [string]$DocRx,
        [string]$SalaRx,
        [string]$SinEstRx,
        [bool]$Simulate
    )

    Import-Module ActiveDirectory -ErrorAction Stop
    $domainDN = (Get-ADDomain).DistinguishedName
    $managedRootDN = "OU=$RootOuName,$domainDN"

    $subOUs = @(
        @{ Name = 'Piloto_TI'; Description = 'Equipos piloto para validación de GPOs, mantenimiento SentinelAD e INV_Setup' },
        @{ Name = 'Salas_Informatica'; Description = 'Estaciones de escritorio en salas de informática y laboratorios' },
        @{ Name = 'Docentes'; Description = 'Equipos asignados a docentes' },
        @{ Name = 'Administrativos'; Description = 'Equipos de áreas administrativas y apoyo' },
        @{ Name = 'Sin_Estandar_Por_Revisar'; Description = 'Equipos activos con nombre genérico pendientes de estandarización' },
        @{ Name = 'Inactivos_Por_Depurar'; Description = "Equipos sin actividad en AD hace más de $InactiveDays días o deshabilitados" }
    )

    if (-not (Get-ADOrganizationalUnit -Filter "DistinguishedName -eq '$SrvOU'" -ErrorAction SilentlyContinue)) {
        throw "No existe la OU de servidores esperada: $SrvOU"
    }

    if (-not (Get-ADOrganizationalUnit -Filter "DistinguishedName -eq '$managedRootDN'" -ErrorAction SilentlyContinue)) {
        if ($Simulate) {
            Write-Output "[WHATIF] Crearía OU raíz: $managedRootDN"
        } else {
            New-ADOrganizationalUnit -Name $RootOuName -Path $domainDN -ProtectedFromAccidentalDeletion $true -Description 'Estaciones de trabajo gestionadas por SentinelAD'
        }
    }

    foreach ($ou in $subOUs) {
        $targetDN = "OU=$($ou.Name),$managedRootDN"
        if (-not (Get-ADOrganizationalUnit -Filter "DistinguishedName -eq '$targetDN'" -ErrorAction SilentlyContinue)) {
            if ($Simulate) {
                Write-Output "[WHATIF] Crearía sub-OU: $targetDN"
            } else {
                New-ADOrganizationalUnit -Name $ou.Name -Path $managedRootDN -ProtectedFromAccidentalDeletion $true -Description $ou.Description
            }
        }
    }

    $now = Get-Date
    $pilotSet = @($Pilots | ForEach-Object { $_.ToUpperInvariant() })
    $computers = Get-ADComputer -Filter * -Properties OperatingSystem, LastLogonDate, Enabled

    $output = foreach ($comp in $computers) {
        $name = $comp.Name
        $os = [string]$comp.OperatingSystem
        $currentParent = ($comp.DistinguishedName -split ',', 2)[1]
        $daysInactive = if ($comp.LastLogonDate) { [int]($now - $comp.LastLogonDate).TotalDays } else { 9999 }

        # Regla 1: Nunca mover el Controlador de Dominio fuera de Domain Controllers
        if ($currentParent -eq "OU=Domain Controllers,$domainDN") {
            [PSCustomObject]@{
                Nombre = $name; SO = $os; DiasInactivo = $daysInactive
                OU_Origen = $currentParent; OU_Destino = $currentParent; Estado = 'Omitido_DC'
            }
            continue
        }

        # Determinar OU destino aplicando blindaje estricto para Servidores
        $targetOU = if ($os -like '*Server*' -or $name -match '^SERVER') {
            $SrvOU
        } elseif ($pilotSet -contains $name.ToUpperInvariant()) {
            "OU=Piloto_TI,$managedRootDN"
        } elseif ($daysInactive -gt $InactiveDays -or -not $comp.Enabled) {
            "OU=Inactivos_Por_Depurar,$managedRootDN"
        } elseif ($name -match $DocRx) {
            "OU=Docentes,$managedRootDN"
        } elseif ($name -match $SalaRx) {
            "OU=Salas_Informatica,$managedRootDN"
        } elseif ($name -match $SinEstRx) {
            "OU=Sin_Estandar_Por_Revisar,$managedRootDN"
        } else {
            "OU=Administrativos,$managedRootDN"
        }

        if ($currentParent -eq $targetOU) {
            [PSCustomObject]@{
                Nombre = $name; SO = $os; DiasInactivo = $daysInactive
                OU_Origen = $currentParent; OU_Destino = $targetOU; Estado = 'SinCambios'
            }
            continue
        }

        $estado = if ($Simulate) {
            'Simulado_Mover'
        } else {
            try {
                Move-ADObject -Identity $comp.ObjectGUID -TargetPath $targetOU -ErrorAction Stop
                'Movido'
            } catch {
                "Error: $($_.Exception.Message)"
            }
        }

        [PSCustomObject]@{
            Nombre = $name; SO = $os; DiasInactivo = $daysInactive
            OU_Origen = $currentParent; OU_Destino = $targetOU; Estado = $estado
        }
    }

    $output
}

$records = $results | Where-Object { $_ -is [PSCustomObject] -and $_.PSObject.Properties['Nombre'] }
$messages = $results | Where-Object { $_ -is [string] }
foreach ($m in $messages) { Write-Host $m -ForegroundColor Yellow }

$records | Export-Csv -Path $reportPath -NoTypeInformation -Encoding UTF8
Write-Host "[+] Reporte exportado en: $reportPath" -ForegroundColor Green
$records | Group-Object OU_Destino, Estado | Select-Object Count, Name | Sort-Object Count -Descending | Format-Table -AutoSize
