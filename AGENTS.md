# Reglas de Operación del Agente — Proyecto SentinelAD

## Reglas Obligatorias de Seguridad
1. **Idioma:** Toda la documentación, comentarios en scripts, mensajes de consola y respuestas al usuario deben redactarse en **español**.
2. **Protección de Servidores y BDs:** Nunca ejecutar scripts de cliente (`scripts/client/*`) ni vincular GPOs de escritorio sobre `OU=Domain Controllers`, la OU de servidores configurada en `config/organization.json` (`ad.serversOu`) ni sobre equipos con servicios de base de datos.
3. **Simulación previa:** Todo cambio masivo en AD (`Organize-ADComputers.ps1`, `Deploy-SentinelGPOs.ps1`, `Cleanup-InactiveADComputers.ps1`, `PromoteGPO`, `RunRemote`) debe ejecutarse primero con `-WhatIf` y validarse en `OU=Piloto_TI` antes de promover a otras OUs.
4. **Cero secretos o datos institucionales en el repositorio:** No almacenar contraseñas, tokens, claves API ni IPs/dominios reales en archivos versionados. Usar `config/organization.json`, `.env` y `%USERPROFILE%\.sentinel-secrets\ad_cred.xml` (DPAPI), todos excluidos en `.gitignore`.
