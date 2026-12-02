# SentinelAD — Suite Portátil de Automatización, Mantenimiento e Inventario para Active Directory

**SentinelAD** es una plataforma centralizada, portátil y multi-institución para la administración, mantenimiento preventivo y despliegue de inventario en flotas Windows 10/11 unidas a Active Directory, diseñada para operar desde una estación de TI sin instalar software ni agentes pesados en los Controladores de Dominio.

---

## Arquitectura General

```text
Estación TI (Admin) ──(WinRM + Credencial DPAPI)──► DC del Dominio (corp.local / 10.0.0.10)
   │                                                    ├── OUs organizadas (Equipos_Gestionados)
   │                                                    ├── GPOs vinculadas solo a Workstations
   │                                                    └── Share \\<Server>\SentinelDeploy$
   ├── scripts/agent/Invoke-SentinelOrchestrator.ps1
   ├── scripts/agent/Invoke-SentinelPushOnline.ps1
   └── dashboard/Start-SentinelDashboard.ps1 (http://127.0.0.1:8765/)
```

### Arquitectura On-Premise vs. Plataforma Externa (Webhook/Web)
- **Operación On-Premise (100% LAN):** Toda la orquestación AD, recolección de reportes JSON (`\\<Server>\SentinelDeploy$\Logs`), generación del tablero HTML y exportación de informes PDF (vía Edge/Chrome headless) funciona completamente en la red local sin depender de internet ni servicios en la nube.
- **Integración con Web de Inventario Externa:** El módulo cliente `Invoke-SentinelInventoryCheck.ps1` valida conectividad HTTPS hacia la URL configurada en `inventory.webUrl` (por ejemplo, una API/web de inventario institucional) antes de instalar `packages/INV_Setup.exe` con `/ALLUSERS`. Si tu institución no usa plataforma web externa, puedes apuntar `inventory.webUrl` a un endpoint interno de salud HTTP 200 en tu intranet.

---

## Estructura del Repositorio

- `config/organization.example.json`: Plantilla parametrizable de dominio, OUs, reglas regex de clasificación, subredes TI y URL de inventario.
- `.env.example`: Variables de entorno opcionales para sobrescribir la configuración en tiempo de ejecución.
- `packages/INV_Setup.exe`: Instalador corporativo de inventario (`GestionINV2`), desplegado silenciosamente con `/ALLUSERS`.
- `scripts/Initialize-SentinelAD.ps1`: Asistente inicial que crea `config/organization.json`, verifica requisitos (PS 5.1, Python 3.10+, Edge/Chrome) y genera la credencial DPAPI.
- `scripts/ConfigHelper.psm1`: Módulo cargador de configuración (`organization.json` / `.env` / parámetros).
- `scripts/ad/`:
  - `Organize-ADComputers.ps1`: Clasifica cuentas de equipo en `OU=Servidores` (protegida) y `OU=Equipos_Gestionados` (`Piloto_TI`, `Salas_Informatica`, `Docentes`, `Administrativos`, `Sin_Estandar_Por_Revisar`, `Inactivos_Por_Depurar`).
  - `Deploy-SentinelGPOs.ps1`: Crea el share `SentinelDeploy$` con permisos mínimos, sube scripts + `INV_Setup.exe` y vincula las 2 GPOs base a `OU=Piloto_TI`.
  - `Cleanup-InactiveADComputers.ps1`: Depuración segura (`-Mode Disable` o `Remove`) exclusiva sobre `OU=Inactivos_Por_Depurar` con respaldo CSV previo.
- `scripts/client/`:
  - `Sentinel-ClientCore.psm1`: Guardas anti-servidor/anti-BD, detección `Desktop` vs `Laptop`, logs diarios y política segura de procesadores BCD (`numproc`).
  - `Invoke-SentinelMaintenance.ps1`: Suite v2.1 (limpieza profunda, optimización, remoción AppX, `DISM`/`SFC` con timeouts anti-bloqueo, `WinGet`, `-ProcessorsOnly` y `-Undo`).
  - `Invoke-SentinelInventoryCheck.ps1`: Pre-chequeo (`.NET >= 4.7.2`, serial WMI válido y HTTP 200) + instalación `/ALLUSERS`.
  - `Sentinel-Bootstrap.ps1`: Script de inicio por GPO que habilita WinRM restringido, sincroniza archivos locales y registra tareas programadas.
- `scripts/agent/`:
  - `Invoke-SentinelOrchestrator.ps1`: Consola central (`AuditAD`, `CollectReports`, `RunRemote`, `UnstickMaintenance`, `PromoteGPO`, `ForceGPUpdateAll`).
  - `Invoke-SentinelPushOnline.ps1`: Despliegue paralelo inmediato en equipos encendidos hoy (resolución DNS-primero y validación de identidad anti-IP reciclada).
- `dashboard/`:
  - `Start-SentinelDashboard.ps1`, `server.py`, `index.html`, `pdf_report.py`: Panel Web local y generador de informes PDF institucionales (flota completa y ficha individual).

---

## Instalación Rápida en una Nueva Institución

### 1. Requisitos en la Estación de TI
- Windows 10/11 con **PowerShell 5.1+** y acceso WinRM al Controlador de Dominio.
- **Python 3.10+** (solo librería estándar, sin paquetes `pip` externos).
- **Microsoft Edge o Google Chrome** (para renderizado headless de informes PDF).

### 2. Inicialización y Configuración
```powershell
# 1. Clonar el repositorio
git clone https://github.com/johanmarino-max/SentinelAD-Inter.git
cd SentinelAD-Inter

# 2. Ejecutar asistente inicial (crea config\organization.json y verifica requisitos)
.\scripts\Initialize-SentinelAD.ps1 -CreateCredential
```

Edita `config\organization.json` con los datos reales de tu dominio (`ad.server`, `ad.domainDns`, `ad.domainDn`, `ad.serversOu`, `deploy.adminSubnets`, `inventory.webUrl`, `ad.ouClassificationRules`).

### 3. Variables de Entorno Soportadas (`.env` o sistema)
| Variable | Descripción | Ejemplo |
| :--- | :--- | :--- |
| `SENTINEL_ORG_NAME` | Nombre de la institución | `Mi Institución` |
| `SENTINEL_AD_SERVER` | IP o FQDN del Controlador de Dominio | `10.0.0.10` |
| `SENTINEL_AD_DC_HOST` | Hostname del DC | `DC01` |
| `SENTINEL_AD_DOMAIN` | Dominio DNS | `corp.local` |
| `SENTINEL_AD_DOMAIN_DN` | Distinguished Name del dominio | `DC=corp,DC=local` |
| `SENTINEL_AD_SERVERS_OU` | OU protegida de servidores | `OU=Servidores,DC=corp,DC=local` |
| `SENTINEL_AD_CRED_PATH` | Ruta de la credencial DPAPI | `%USERPROFILE%\.sentinel-secrets\ad_cred.xml` |
| `SENTINEL_DEPLOY_SHARE` | Nombre del recurso compartido | `SentinelDeploy$` |
| `SENTINEL_ADMIN_SUBNETS` | IPs/subredes TI permitidas en WinRM | `10.0.0.10,10.0.1.0/24` |
| `SENTINEL_INV_WEB_URL` | URL HTTPS de validación de inventario | `https://tu-web-inventario.example.com/` |
| `SENTINEL_DASHBOARD_HOST` | Host de escucha del panel web | `127.0.0.1` |
| `SENTINEL_DASHBOARD_PORT` | Puerto del panel web | `8765` |

---

## Operación Diaria y Panel Web

```powershell
# 1. Simular organización de OUs en AD (siempre con -WhatIf primero)
.\scripts\ad\Organize-ADComputers.ps1 -WhatIf

# 2. Simular creación de share y GPOs en Piloto_TI
.\scripts\ad\Deploy-SentinelGPOs.ps1 -WhatIf

# 3. Auditar estado actual del AD y recolectar reportes JSON
.\scripts\agent\Invoke-SentinelOrchestrator.ps1 -Action AuditAD
.\scripts\agent\Invoke-SentinelOrchestrator.ps1 -Action CollectReports

# 4. Desplegar en equipos encendidos hoy (simulación previa)
.\scripts\agent\Invoke-SentinelPushOnline.ps1 -WhatIf

# 5. Iniciar Panel Web de Control
.\dashboard\Start-SentinelDashboard.ps1
```

### Funciones del Panel Web (`http://127.0.0.1:8765/`)
- **Sincronizar Logs AD**: Ejecuta `CollectReports` y actualiza KPIs, avance por OU y tabla de estaciones.
- **Activar Encendidos Hoy**: Lanza `Invoke-SentinelPushOnline.ps1` sobre equipos accesibles que aún no han reiniciado.
- **Descargar Informe PDF**: Genera el informe ejecutivo de toda la flota o la ficha técnica individual (**PDF** por fila).
- **Exportar Vista CSV**: Descarga la vista filtrada actual en formato CSV UTF-8 con BOM.
- **Acciones por equipo**: `Mantener` (mantenimiento remoto WinRM), `INV` (validación/instalación `INV_Setup.exe`) y `PDF`.

---

## Calendario Automático y Seguridad

1. **`SentinelAD_Maintenance_Weekly`**: Domingos **02:00 AM** como `SYSTEM` (`StartWhenAvailable` para laptops o salas apagadas).
2. **`SentinelAD_DeepHealth_Monthly`**: Cada **30 días a las 03:00 AM** (`DISM /RestoreHealth` + `sfc /scannow` con timeouts).
3. **`SentinelAD_Inventory_Check`**: Al arranque (retardo aleatorio de 3 min).
4. **Guardas anti-servidor/anti-BD**: `Test-SentinelWorkstationGuard` aborta si `ProductType -ne 1`, si el SO es Windows Server o si detecta servicios SQL/MySQL/PostgreSQL/Oracle/Firebird/MongoDB.
5. **Reversión**: Ejecuta `C:\ProgramData\SentinelAD\Scripts\Invoke-SentinelMaintenance.ps1 -Undo` o restaura el Punto de Restauración creado automáticamente.

---

## Licencia

Este proyecto se distribuye bajo la licencia **MIT**. Consulta el archivo [LICENSE](LICENSE) para más detalles.
