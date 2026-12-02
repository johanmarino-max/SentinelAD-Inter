# Módulo auxiliar para cargar configuración de SentinelAD desde config\organization.json y .env.
# Garantiza que no existan valores quemados de ninguna institución en los scripts.

Set-StrictMode -Version Latest

function Import-SentinelDotEnv {
    <#
    .SYNOPSIS
        Carga variables de entorno desde el archivo .env en la raíz del repositorio si existe.
    #>
    param([Parameter(Mandatory = $true)][string]$RepoRoot)

    $envFile = Join-Path $RepoRoot '.env'
    $map = @{}
    if (-not (Test-Path $envFile)) { return $map }

    foreach ($line in (Get-Content -Path $envFile -Encoding UTF8)) {
        $trimmed = $line.Trim()
        if (-not $trimmed -or $trimmed.StartsWith('#')) { continue }
        $idx = $trimmed.IndexOf('=')
        if ($idx -gt 0) {
            $k = $trimmed.Substring(0, $idx).Trim()
            $v = $trimmed.Substring($idx + 1).Trim().Trim('"').Trim("'")
            $map[$k] = $v
        }
    }
    return $map
}

function Expand-SentinelPath {
    <#
    .SYNOPSIS
        Expande variables de entorno Windows (%USERPROFILE%, etc.) en rutas de configuración.
    #>
    param([string]$PathValue)
    if (-not $PathValue) { return '' }
    return [Environment]::ExpandEnvironmentVariables($PathValue)
}

function Get-SentinelConfig {
    <#
    .SYNOPSIS
        Carga config\organization.json y .env. Retorna $null si AllowMissing está activo y no existe.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [switch]$AllowMissing
    )

    $cfgPath = Join-Path $RepoRoot 'config\organization.json'
    $envMap = Import-SentinelDotEnv -RepoRoot $RepoRoot
    $jsonCfg = $null

    if (Test-Path $cfgPath) {
        try {
            $jsonCfg = Get-Content -Path $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
        } catch {
            throw "Error leyendo '$cfgPath': $($_.Exception.Message)"
        }
    } elseif (-not $AllowMissing -and $envMap.Count -eq 0) {
        throw "No se encontró 'config\organization.json' ni '.env'. Ejecuta primero .\scripts\Initialize-SentinelAD.ps1 o pasa los parámetros requeridos explícitamente."
    }

    return [PSCustomObject]@{
        ConfigPath = $cfgPath
        HasJson    = ($null -ne $jsonCfg)
        Json       = $jsonCfg
        Env        = $envMap
    }
}

function Resolve-SentinelSetting {
    <#
    .SYNOPSIS
        Resuelve un parámetro de configuración con prioridad: Parámetro > Variable de entorno/.env > organization.json.
    #>
    param(
        $ExplicitValue,
        [string]$EnvName = '',
        $JsonValue = $null,
        [string]$SettingLabel = 'Configuración',
        [switch]$Required
    )

    if ($null -ne $ExplicitValue) {
        if ($ExplicitValue -is [array] -and $ExplicitValue.Count -gt 0) { return $ExplicitValue }
        if ($ExplicitValue -is [string] -and -not [string]::IsNullOrWhiteSpace($ExplicitValue)) { return $ExplicitValue }
        if ($ExplicitValue -is [int] -and $ExplicitValue -gt 0) { return $ExplicitValue }
    }

    if ($EnvName) {
        $procEnv = [Environment]::GetEnvironmentVariable($EnvName)
        if (-not [string]::IsNullOrWhiteSpace($procEnv)) { return $procEnv }
    }

    if ($null -ne $JsonValue) {
        if ($JsonValue -is [array] -and $JsonValue.Count -gt 0) { return $JsonValue }
        if ($JsonValue -is [string] -and -not [string]::IsNullOrWhiteSpace($JsonValue)) { return $JsonValue }
        if ($JsonValue -is [int] -or $JsonValue -is [long]) { return [int]$JsonValue }
    }

    if ($Required) {
        throw "Falta el valor obligatorio '$SettingLabel'. Configúralo en config\organization.json (ejecuta .\scripts\Initialize-SentinelAD.ps1) o pásalo como parámetro."
    }
    return $null
}

Export-ModuleMember -Function @(
    'Import-SentinelDotEnv',
    'Expand-SentinelPath',
    'Get-SentinelConfig',
    'Resolve-SentinelSetting'
)
