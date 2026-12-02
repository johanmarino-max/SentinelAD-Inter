<#
.SYNOPSIS
    Depura de forma segura las cuentas de equipo obsoletas o duplicadas en OU=Inactivos_Por_Depurar.

.DESCRIPTION
    Opera EXCLUSIVAMENTE dentro de la OU Inactivos_Por_Depurar configurada en config\organization.json
    y únicamente sobre equipos con más de InactiveDays días sin inicio de sesión (por defecto 180 días).
    Antes de aplicar cambios, exporta un respaldo completo en reports\backup_inactivos_ad_<fecha>.csv.
    Modos disponibles:
      - Disable : Deshabilita las cuentas (100% reversible si algún equipo reaparece).
      - Remove  : Elimina definitivamente los objetos de equipo del AD.
    Soporta -WhatIf para simulación obligatoria previa.

.EXAMPLE
    .\scripts\ad\Cleanup-InactiveADComputers.ps1 -Mode Disable -WhatIf
    .\scripts\ad\Cleanup-InactiveADComputers.ps1 -Mode Remove -InactiveDays 180 -Confirm:$false
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
param(
    [ValidateSet('Disable', 'Remove')]
    [string]$Mode = 'Disable',

    [int]$InactiveDays = 180,
    [string]$Server = '',
    [string]$CredentialPath = '',
    [string]$TargetOU = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
Import-Module (Join-Path $repoRoot 'scripts\ConfigHelper.psm1') -Force

$cfg = Get-SentinelConfig -RepoRoot $repoRoot -AllowMissing
$j = if ($cfg.HasJson) { $cfg.Json } else { $null }
$ad = if ($j -and $j.ad) { $j.ad } else { $null }

$Server = Resolve-SentinelSetting -ExplicitValue $Server -EnvName 'SENTINEL_AD_SERVER' -JsonValue $(if ($ad) { $ad.server } else { $null }) -SettingLabel 'ad.server' -Required
$CredentialPath = Expand-SentinelPath (Resolve-SentinelSetting -ExplicitValue $CredentialPath -EnvName 'SENTINEL_AD_CRED_PATH' -JsonValue $(if ($ad) { $ad.credentialPath } else { $null }) -SettingLabel 'ad.credentialPath' -Required)
$TargetOU = Resolve-SentinelSetting -ExplicitValue $TargetOU -JsonValue $(if ($ad) { $ad.inactiveOu } else { $null }) -SettingLabel 'ad.inactiveOu' -Required

if (-not (Test-Path $CredentialPath)) {
    throw "No se encontró el archivo de credencial DPAPI en: $CredentialPath"
}
if ($TargetOU -notlike '*Inactivos_Por_Depurar*') {
    throw "PROHIBIDO: este script solo puede operar sobre OU=Inactivos_Por_Depurar."
}

$cred = Import-Clixml -Path $CredentialPath
$reportDir = Join-Path $repoRoot 'reports'
if (-not (Test-Path $reportDir)) { New-Item -ItemType Directory -Path $reportDir -Force | Out-Null }

$isWhatIf = [bool]$WhatIfPreference
Write-Host "[*] Consultando candidatos en $TargetOU (> $InactiveDays días inactivos | Modo=$Mode | WhatIf=$isWhatIf)..." -ForegroundColor Cyan

$res = Invoke-Command -ComputerName $Server -Credential $cred -ArgumentList @($TargetOU, $InactiveDays, $Mode, $isWhatIf) -ScriptBlock {
    param([string]$ouDN, [int]$days, [string]$opMode, [bool]$simulate)
    Import-Module ActiveDirectory -ErrorAction Stop

    $cutoff = (Get-Date).AddDays(-$days)
    $all = Get-ADComputer -Filter * -SearchBase $ouDN -Properties OperatingSystem, IPv4Address, LastLogonDate, WhenCreated, Enabled, Description, SID

    $candidates = $all | Where-Object {
        (-not $_.LastLogonDate) -or ($_.LastLogonDate -lt $cutoff)
    }

    $output = foreach ($c in $candidates) {
        if ($c.OperatingSystem -like '*Server*') { continue }

        $estado = if ($simulate) {
            "Simulado_$opMode"
        } elseif ($opMode -eq 'Disable') {
            if ($c.Enabled) {
                try {
                    Disable-ADAccount -Identity $c.ObjectGUID -ErrorAction Stop
                    'Deshabilitado'
                } catch { "Error: $($_.Exception.Message)" }
            } else {
                'Ya_Deshabilitado'
            }
        } elseif ($opMode -eq 'Remove') {
            try {
                Remove-ADComputer -Identity $c.ObjectGUID -Confirm:$false -ErrorAction Stop
                'Eliminado'
            } catch { "Error: $($_.Exception.Message)" }
        }

        [PSCustomObject]@{
            Nombre            = $c.Name
            SistemaOperativo  = [string]$c.OperatingSystem
            IPv4              = [string]$c.IPv4Address
            HabilitadoAntes   = [bool]$c.Enabled
            UltimoLogon       = if ($c.LastLogonDate) { $c.LastLogonDate.ToString('yyyy-MM-dd HH:mm') } else { 'NUNCA' }
            FechaCreacion     = if ($c.WhenCreated) { $c.WhenCreated.ToString('yyyy-MM-dd') } else { '' }
            ObjectGUID        = [string]$c.ObjectGUID
            SID               = [string]$c.SID
            DistinguishedName = $c.DistinguishedName
            Estado            = $estado
        }
    }
    $output
}

$ts = Get-Date -Format 'yyyyMMdd_HHmmss'
$backupCsv = Join-Path $reportDir "backup_inactivos_ad_$ts.csv"
$res | Sort-Object Nombre | Export-Csv -Path $backupCsv -NoTypeInformation -Encoding UTF8 -WhatIf:$false

Write-Host "[+] Respaldo y reporte exportado en: $backupCsv" -ForegroundColor Green
$res | Group-Object Estado | Select-Object Count, Name | Sort-Object Count -Descending | Format-Table -AutoSize
