"""Generador de Informes PDF institucionales para el Panel SentinelAD (sin dependencias externas)."""

import html
import os
import shutil
import subprocess
import tempfile
from datetime import datetime
from pathlib import Path


def find_chromium_executable() -> str:
    """Busca localmente Microsoft Edge o Google Chrome para renderizado headless offline."""
    candidates = [
        Path(os.environ.get("ProgramFiles(x86)", r"C:\Program Files (x86)")) / "Microsoft" / "Edge" / "Application" / "msedge.exe",
        Path(os.environ.get("ProgramFiles", r"C:\Program Files")) / "Microsoft" / "Edge" / "Application" / "msedge.exe",
        Path(os.environ.get("ProgramFiles", r"C:\Program Files")) / "Google" / "Chrome" / "Application" / "chrome.exe",
        Path(os.environ.get("ProgramFiles(x86)", r"C:\Program Files (x86)")) / "Google" / "Chrome" / "Application" / "chrome.exe",
        Path(os.environ.get("LocalAppData", "")) / "Google" / "Chrome" / "Application" / "chrome.exe",
    ]
    for path in candidates:
        if path and path.exists():
            return str(path)

    for exe in ("msedge.exe", "chrome.exe"):
        found = shutil.which(exe)
        if found:
            return found

    raise RuntimeError("No se encontró Microsoft Edge ni Google Chrome instalado para generar el informe PDF.")


def _e(value) -> str:
    """Escapa texto para inserción segura en HTML."""
    if value is None:
        return "-"
    text = str(value).strip()
    return html.escape(text if text else "-")


def _badge_cpu(eq: dict) -> str:
    """Retorna insignia HTML para el estado de procesadores (Sin límite / Límite eliminado / Pendiente)."""
    estado = eq.get("cpu_estado") or "Pendiente"
    if estado == "Sin límite":
        return "<span class='badge b-ok'>Sin límite</span>"
    if estado == "Límite eliminado":
        return "<span class='badge b-info'>Límite eliminado</span>"
    if estado == "Protegido":
        return "<span class='badge b-warn'>Servidor Protegido</span>"
    return "<span class='badge b-muted'>Pendiente</span>"


def _format_cpu_cell(eq: dict) -> str:
    """Formatea modelo de CPU, núcleos físicos/lógicos y estado BCD numproc."""
    cpu = str(eq.get("cpu") or "-").strip()
    cores = str(eq.get("cpu_nucleos") or "-").strip()
    logical = str(eq.get("cpu_logicos") or "-").strip()
    bcd_before = str(eq.get("bcd_numproc_antes") or "-").strip()
    bcd_after = str(eq.get("bcd_numproc_despues") or eq.get("bcd_numproc") or "-").strip()
    cpu_badge = _badge_cpu(eq)

    details = []
    if cores not in ("-", "", "0") and logical not in ("-", "", "0"):
        details.append(f"{cores}C / {logical}H")
    elif logical not in ("-", "", "0"):
        details.append(f"{logical} lógicos")
    elif cores not in ("-", "", "0"):
        details.append(f"{cores} núcleos")

    if eq.get("cpu_estado") == "Límite eliminado" and bcd_before not in ("-", ""):
        target_lbl = logical if logical not in ("-", "", "0") else bcd_after
        details.append(f"numproc {bcd_before}→{target_lbl}")
    elif bcd_after not in ("-", "SinLimite", ""):
        details.append(f"numproc={bcd_after}")

    if eq.get("reinicio_requerido"):
        details.append("Reinicio req.")

    if cpu == "-" and not details:
        return cpu_badge

    cpu_short = cpu.replace("(R)", "").replace("(TM)", "").replace("  ", " ").strip() if cpu != "-" else ""
    parts = []
    if cpu_short:
        parts.append(_e(cpu_short))
    if details:
        parts.append(f"<span class='sub'>{_e(' • '.join(details))}</span>")
    parts.append(cpu_badge)
    return "<br>".join(parts)


def _format_disk_cell(eq: dict) -> str:
    """Formatea tipo de disco (SSD/HDD) y capacidad total en GB."""
    dtype = str(eq.get("disco_tipo") or "-").strip()
    total = str(eq.get("disco_total_gb") or "-").strip()
    if dtype == "-" and total == "-":
        return "-"
    if total not in ("-", "", "0"):
        return f"<b>{_e(dtype)}</b><br><span class='sub'>{_e(total)} GB</span>"
    return _e(dtype)


def _format_space_cell(eq: dict) -> str:
    """Formatea espacio libre antes, después y ganancia en GB."""
    before = str(eq.get("libre_antes_gb") or "-").strip()
    after = str(eq.get("libre_despues_gb") or "-").strip()
    gain = eq.get("ganancia_gb", 0)
    if before == "-" and after == "-":
        return "-"
    try:
        gain_num = float(gain)
        sign = "+" if gain_num > 0 else ""
        gain_cls = "txt-ok" if gain_num > 0 else "txt-muted"
        gain_str = f"<span class='{gain_cls}'>({sign}{gain_num:.2f} GB)</span>"
    except (TypeError, ValueError):
        gain_str = ""
    return f"{_e(before)} &rarr; <b>{_e(after)} GB</b><br>{gain_str}"


def _badge_maint(estado: str) -> str:
    """Retorna insignia HTML para estado de mantenimiento."""
    if estado == "Completado":
        return "<span class='badge b-ok'>Completado</span>"
    if estado == "Protegido":
        return "<span class='badge b-warn'>Servidor Protegido</span>"
    return "<span class='badge b-muted'>Pendiente</span>"


def _badge_inv(estado: str) -> str:
    """Retorna insignia HTML para estado de INV_Setup."""
    if estado in ("Instalado_Listo", "Ya_Instalado_Apto"):
        return f"<span class='badge b-ok'>{_e(estado)}</span>"
    if estado == "No_Apto_Para_Carga":
        return "<span class='badge b-err'>No Apto</span>"
    if estado == "Protegido":
        return "<span class='badge b-warn'>Protegido</span>"
    return f"<span class='badge b-muted'>{_e(estado)}</span>"


def _maintenance_actions_html(inv_web_url: str) -> str:
    """Bloque descriptivo en español con todas las fases técnicas ejecutadas por SentinelAD."""
    return f"""
    <section class="section avoid-break">
      <h2>Detalle Técnico de Acciones de Mantenimiento (SentinelAD-WinUtil Pro v2.1)</h2>
      <div class="actions-grid">
        <div class="action-box">
          <h3>1. Limpieza Profunda de Disco (<code>-CleanDisk</code>)</h3>
          <ul>
            <li>Purga segura (&gt;24h) de <code>C:\\Windows\\Temp</code>, temporales de perfiles en <code>C:\\Users\\*\\AppData\\Local\\Temp</code> y reportes de error WER (<code>ReportArchive</code> / <code>ReportQueue</code>).</li>
            <li>Depuración de volcados <code>Minidump</code>, logs <code>CBS</code> y cachés temporales de navegación de Edge y Chrome (&gt;7 días, sin afectar cookies ni sesiones activas).</li>
            <li>Limpieza de descargas de Windows Update (<code>SoftwareDistribution\\Download</code> deteniendo/reanudando <code>wuauserv</code>), caché DNS, Papelera y componentes WinSxS (<code>DISM /StartComponentCleanup</code> con timeout anti-bloqueo de 180 s).</li>
            <li>Desactivación de hibernación (<code>powercfg -h off</code>) únicamente en equipos <b>Desktop</b> (se conserva en portátiles) y optimización inteligente de volumen (<code>TRIM</code> en SSD / <code>Defrag</code> en HDD).</li>
          </ul>
        </div>
        <div class="action-box">
          <h3>2. Optimización del Sistema y Procesadores (<code>-OptimizeSystem</code>)</h3>
          <ul>
            <li>Creación previa de Punto de Restauración del sistema (<code>New-SentinelRestorePoint</code>) y soporte completo de reversión (<code>-Undo</code>).</li>
            <li><b>Política segura de procesadores (BCD <code>numproc</code>)</b>: compara <code>bcdedit /enum &#123;current&#125;</code> contra el total real de procesadores lógicos; si existe un límite inferior, exporta respaldo del BCD y elimina <code>numproc</code> para habilitar todos los hilos al reiniciar.</li>
            <li>Reducción de telemetría (<code>AllowTelemetry=0</code>), desactivación de historial de actividad, sugerencias consumidor, P2P (<code>DODownloadMode=0</code>), apps UWP en segundo plano y Fast Startup (<code>HiberbootEnabled=0</code>).</li>
            <li>Paso seguro a inicio <code>Manual</code> de servicios opcionales (<code>DiagTrack</code>, <code>dmwappushservice</code>, <code>MapsBroker</code>, <code>RetailDemo</code>, Xbox, <code>WerSvc</code>) y ajuste del plan de energía según chasis.</li>
          </ul>
        </div>
        <div class="action-box">
          <h3>3. Depuración AppX e Integridad (<code>-RemoveBloatware</code> / <code>-CheckIntegrity</code>)</h3>
          <ul>
            <li>Desinstalación controlada (<code>AllUsers</code> y paquetes provisionados) de bloatware no productivo (Bing, Copilot, Xbox, Clipchamp, Solitaire, QuickAssist, FeedbackHub, GetHelp), preservando aplicaciones corporativas.</li>
            <li>Verificación profunda mensual con timeouts seguros mediante <code>DISM /RestoreHealth</code> (1800 s) y <code>sfc /scannow</code> (600 s), más actualización silenciosa opcional con <code>WinGet</code> (600 s).</li>
          </ul>
        </div>
        <div class="action-box">
          <h3>4. Tareas Programadas, Seguridad y Despliegue INV_Setup</h3>
          <ul>
            <li><b><code>SentinelAD_Maintenance_Weekly</code></b>: Domingos 02:00 AM como <code>SYSTEM</code> (con <code>StartWhenAvailable</code> para equipos apagados en la ventana).</li>
            <li><b><code>SentinelAD_DeepHealth_Monthly</code></b>: Cada 30 días a las 03:00 AM para reparación profunda de imagen y disco.</li>
            <li><b><code>SentinelAD_Inventory_Check</code></b>: Al arranque; valida <code>.NET &gt;= 4.7.2</code>, Serial WMI válido y conectividad HTTPS hacia <code>{_e(inv_web_url)}</code> antes de instalar <code>INV_Setup.exe</code> (<code>/ALLUSERS</code>).</li>
            <li><b>Guardas anti-servidor / anti-BD</b>: Aborta automáticamente si <code>ProductType != 1</code>, SO Servidor o servicios SQL/MySQL/PostgreSQL/Oracle/Firebird/MongoDB activos.</li>
          </ul>
        </div>
      </div>
    </section>
    """


def _base_css(landscape: bool = True) -> str:
    """Estilos CSS limpios y optimizados para impresión PDF en Chromium."""
    page_size = "A4 landscape" if landscape else "A4 portrait"
    return f"""
    @page {{
      size: {page_size};
      margin: 10mm 10mm 12mm 10mm;
    }}
    * {{ box-sizing: border-box; }}
    body {{
      margin: 0;
      font-family: 'Segoe UI', Arial, sans-serif;
      color: #0f172a;
      font-size: 9pt;
      line-height: 1.38;
      background: #ffffff;
    }}
    .cover-header {{
      display: flex;
      justify-content: space-between;
      align-items: center;
      border-bottom: 3px solid #1d4ed8;
      padding-bottom: 10px;
      margin-bottom: 14px;
    }}
    .brand-wrap {{ display: flex; align-items: center; gap: 12px; }}
    .logo-box {{
      width: 44px; height: 44px; border-radius: 10px;
      background: linear-gradient(135deg, #1d4ed8, #6d28d9);
      color: #ffffff; font-weight: 800; font-size: 20px;
      display: flex; align-items: center; justify-content: center;
    }}
    .cover-title h1 {{ margin: 0; font-size: 16pt; color: #0f172a; }}
    .cover-title p {{ margin: 2px 0 0; font-size: 8.5pt; color: #475569; }}
    .meta-box {{
      text-align: right;
      font-size: 8pt;
      color: #334155;
      background: #f8fafc;
      border: 1px solid #cbd5e1;
      border-radius: 6px;
      padding: 6px 10px;
    }}
    .section {{ margin-bottom: 14px; }}
    .avoid-break {{ page-break-inside: avoid; break-inside: avoid; }}
    .page-break {{ page-break-before: always; break-before: page; }}
    h2 {{
      font-size: 11pt;
      color: #1e3a8a;
      border-left: 4px solid #2563eb;
      padding-left: 8px;
      margin: 0 0 8px;
      text-transform: uppercase;
      letter-spacing: .03em;
    }}
    h3 {{ font-size: 9.2pt; margin: 0 0 4px; color: #0f172a; }}
    .kpi-grid {{
      display: grid;
      grid-template-columns: repeat(4, 1fr);
      gap: 8px;
      margin-bottom: 10px;
    }}
    .kpi-card {{
      background: #f8fafc;
      border: 1px solid #cbd5e1;
      border-top: 3px solid #2563eb;
      border-radius: 6px;
      padding: 7px 8px;
    }}
    .kpi-card.ok {{ border-top-color: #059669; }}
    .kpi-card.warn {{ border-top-color: #d97706; }}
    .kpi-card.purple {{ border-top-color: #7c3aed; }}
    .kpi-label {{ font-size: 7pt; color: #475569; text-transform: uppercase; font-weight: 700; }}
    .kpi-val {{ font-size: 14pt; font-weight: 800; color: #0f172a; margin: 2px 0; }}
    .kpi-sub {{ font-size: 6.8pt; color: #64748b; }}
    .actions-grid {{
      display: grid;
      grid-template-columns: repeat(2, 1fr);
      gap: 8px;
    }}
    .action-box {{
      background: #f8fafc;
      border: 1px solid #cbd5e1;
      border-radius: 6px;
      padding: 8px 10px;
    }}
    .action-box ul {{ margin: 4px 0 0; padding-left: 15px; font-size: 7.8pt; color: #334155; }}
    .action-box li {{ margin-bottom: 3px; }}
    code {{
      font-family: Consolas, monospace;
      font-size: 7.5pt;
      background: #e2e8f0;
      padding: 0 3px;
      border-radius: 3px;
      color: #0f172a;
    }}
    table {{
      width: 100%;
      border-collapse: collapse;
      font-size: 7.4pt;
    }}
    thead {{ display: table-header-group; }}
    tr {{ page-break-inside: avoid; break-inside: avoid; }}
    th, td {{
      border: 1px solid #cbd5e1;
      padding: 4px 5px;
      text-align: left;
      vertical-align: top;
      word-break: break-word;
    }}
    th {{
      background: #1e293b;
      color: #ffffff;
      font-size: 7pt;
      text-transform: uppercase;
      letter-spacing: .02em;
      font-weight: 700;
    }}
    tbody tr:nth-child(even) {{ background: #f8fafc; }}
    .badge {{
      display: inline-block;
      padding: 1px 5px;
      border-radius: 99px;
      font-size: 6.8pt;
      font-weight: 700;
      white-space: nowrap;
    }}
    .b-ok {{ background: #dcfce7; color: #166534; border: 1px solid #86efac; }}
    .b-info {{ background: #dbeafe; color: #1e40af; border: 1px solid #93c5fd; }}
    .b-warn {{ background: #fef3c7; color: #92400e; border: 1px solid #fcd34d; }}
    .b-err {{ background: #fee2e2; color: #991b1b; border: 1px solid #fca5a5; }}
    .b-muted {{ background: #e2e8f0; color: #475569; border: 1px solid #cbd5e1; }}
    .sub {{ font-size: 6.7pt; color: #64748b; }}
    .txt-ok {{ color: #059669; font-weight: 700; font-size: 7pt; }}
    .txt-muted {{ color: #64748b; font-size: 7pt; }}
    .bar-bg {{
      width: 72px; height: 7px; background: #e2e8f0; border-radius: 99px;
      overflow: hidden; display: inline-block; vertical-align: middle; margin-right: 4px;
    }}
    .bar-fill {{ height: 100%; background: #10b981; }}
    .detail-grid {{
      display: grid;
      grid-template-columns: repeat(2, 1fr);
      gap: 10px;
      margin-bottom: 12px;
    }}
    .detail-card {{
      border: 1px solid #cbd5e1;
      border-radius: 6px;
      padding: 9px 11px;
      background: #f8fafc;
    }}
    .kv-table td {{ border: none; border-bottom: 1px solid #e2e8f0; padding: 4px 6px; font-size: 8.5pt; }}
    .kv-table td:first-child {{ font-weight: 700; color: #334155; width: 42%; }}
    .footer-note {{
      margin-top: 10px;
      padding-top: 6px;
      border-top: 1px solid #cbd5e1;
      font-size: 7.2pt;
      color: #64748b;
      display: flex;
      justify-content: space-between;
    }}
    """


def build_fleet_report_html(state: dict) -> str:
    """Construye el HTML completo del informe institucional de flota para SentinelAD."""
    meta = state.get("meta", {})
    domain = meta.get("domain", "corp.local")
    dc_host = meta.get("dc_host", "DC01")
    server = meta.get("server", "10.0.0.10")
    inv_web_url = meta.get("inv_web_url", "https://tu-web-inventario.example.com/")

    k = state.get("kpis", {})
    ous = state.get("ous", [])
    equipos = state.get("equipos", [])
    fuentes = k.get("fuentes", {})

    activos_y_serv = [e for e in equipos if not e.get("es_inactivo")]
    activos_y_serv.sort(
        key=lambda e: (
            0 if e.get("mantenimiento_estado") == "Completado" else (2 if e.get("es_servidor") else 1),
            e.get("ou", ""),
            e.get("nombre", ""),
        )
    )
    inactivos = [e for e in equipos if e.get("es_inactivo")]

    os_inactivos = {}
    for eq in inactivos:
        so = eq.get("so") or "Sin dato"
        os_inactivos[so] = os_inactivos.get(so, 0) + 1
    inactivos_resumen = ", ".join(f"{_e(so)}: <b>{cnt}</b>" for so, cnt in sorted(os_inactivos.items(), key=lambda x: -x[1]))

    ou_rows_html = []
    for o in sorted(ous, key=lambda x: x.get("total", 0), reverse=True):
        total = o.get("total", 0)
        serv = o.get("servidores", 0)
        gestionables = max(total - serv, 0)
        mant = o.get("mantenidos", 0)
        pend = o.get("pendientes", max(gestionables - mant, 0))
        pct = round((mant / gestionables) * 100) if gestionables > 0 else 0
        cobertura = (
            "<span class='badge b-warn'>Blindados (100%)</span>"
            if gestionables == 0 and serv > 0
            else f"<div class='bar-bg'><div class='bar-fill' style='width:{pct}%'></div></div><b>{pct}%</b>"
        )
        ou_rows_html.append(
            f"<tr>"
            f"<td><b>{_e(o.get('ou'))}</b></td>"
            f"<td>{total}</td>"
            f"<td>{serv}</td>"
            f"<td>{o.get('online', 0)}</td>"
            f"<td><b>{mant}</b></td>"
            f"<td>{pend}</td>"
            f"<td>{cobertura}</td>"
            f"<td>{o.get('inv_ok', 0)}</td>"
            f"<td>{o.get('gb_liberados', 0):.2f} GB</td>"
            f"</tr>"
        )

    eq_rows_html = []
    for e in activos_y_serv:
        inv_extra = f"<br><span class='sub'>{_e(e.get('inv_motivo'))}</span>" if e.get("inv_motivo") else ""
        ram_txt = f"{_e(e.get('ram_gb'))} GB" if str(e.get("ram_gb") or "-") != "-" else "-"
        fecha_txt = e.get("fecha_reporte") or e.get("ultimo_logon") or "-"
        eq_rows_html.append(
            f"<tr>"
            f"<td><b>{_e(e.get('nombre'))}</b><br>{_badge_maint(e.get('mantenimiento_estado', ''))}</td>"
            f"<td>{_e(e.get('ou'))}</td>"
            f"<td>{_e(e.get('so'))}</td>"
            f"<td>{_e(e.get('ip'))}</td>"
            f"<td>{_e(e.get('chasis'))}</td>"
            f"<td>{_format_cpu_cell(e)}</td>"
            f"<td>{ram_txt}</td>"
            f"<td>{_format_disk_cell(e)}</td>"
            f"<td><code>{_e(e.get('inv_serial'))}</code></td>"
            f"<td>{_format_space_cell(e)}</td>"
            f"<td>{_e(e.get('antivirus'))}</td>"
            f"<td>{_badge_inv(e.get('inv_estado', ''))}{inv_extra}</td>"
            f"<td>{_e(fecha_txt)}</td>"
            f"</tr>"
        )

    now_str = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    fuente_txt = f"AD: {fuentes.get('ad', '-')} | Mant: {fuentes.get('maint', '-')} | CPU: {fuentes.get('cpu', '-')} | INV: {fuentes.get('inv', '-')}"
    cpu_ok_total = (k.get('cpu_sin_limite', 0) or 0) + (k.get('cpu_limite_eliminado', 0) or 0)

    return f"""<!DOCTYPE html>
<html lang="es">
<head>
  <meta charset="UTF-8" />
  <title>Informe Técnico de Mantenimiento — SentinelAD</title>
  <style>{_base_css(landscape=True)}</style>
</head>
<body>
  <header class="cover-header">
    <div class="brand-wrap">
      <div class="logo-box">S</div>
      <div class="cover-title">
        <h1>Informe Integral de Mantenimiento y Salud — SentinelAD</h1>
        <p>Dominio corporativo <b>{_e(domain)}</b> (Controlador DC: <code>{_e(dc_host)} / {_e(server)}</code>) • Suite WinUtil Pro + INV_Setup</p>
      </div>
    </div>
    <div class="meta-box">
      <div><b>Fecha de emisión:</b> {_e(now_str)}</div>
      <div><b>Última actualización de datos:</b> {_e(k.get('actualizado'))}</div>
      <div><b>Alcance:</b> Flota Completa AD ({k.get('total_ad', 0)} equipos)</div>
    </div>
  </header>

  <section class="section avoid-break">
    <h2>Resumen Ejecutivo (KPIs Globales)</h2>
    <div class="kpi-grid">
      <div class="kpi-card">
        <div class="kpi-label">Total AD</div>
        <div class="kpi-val">{k.get('total_ad', 0)}</div>
        <div class="kpi-sub">{k.get('inactivos_90d', 0)} inactivos (&gt;90d)</div>
      </div>
      <div class="kpi-card">
        <div class="kpi-label">Estaciones Activas</div>
        <div class="kpi-val">{k.get('gestionados_activos', 0)}</div>
        <div class="kpi-sub">{k.get('en_linea_ahora', 0)} en línea / {k.get('winrm_listos', 0)} WinRM</div>
      </div>
      <div class="kpi-card ok">
        <div class="kpi-label">Mantenidos</div>
        <div class="kpi-val">{k.get('mantenidos', 0)}</div>
        <div class="kpi-sub">AppX removidos: {k.get('appx_total_removidos', 0)}</div>
      </div>
      <div class="kpi-card warn">
        <div class="kpi-label">Pendientes</div>
        <div class="kpi-val">{k.get('pendientes', 0)}</div>
        <div class="kpi-sub">Aplicarán al encender vía GPO</div>
      </div>
      <div class="kpi-card ok">
        <div class="kpi-label">Procesadores (BCD)</div>
        <div class="kpi-val">{cpu_ok_total} / {k.get('gestionados_activos', 0)}</div>
        <div class="kpi-sub">Sin límite: {k.get('cpu_sin_limite', 0)} | Límite eliminado: {k.get('cpu_limite_eliminado', 0)} | Pendiente: {k.get('cpu_pendientes', 0)}</div>
      </div>
      <div class="kpi-card ok">
        <div class="kpi-label">GB Liberados</div>
        <div class="kpi-val">{k.get('gb_liberados', 0)} GB</div>
        <div class="kpi-sub">Espacio recuperado en C:</div>
      </div>
      <div class="kpi-card purple">
        <div class="kpi-label">INV_Setup Listos</div>
        <div class="kpi-val">{k.get('inv_listos', 0)}</div>
        <div class="kpi-sub">No aptos: {k.get('inv_no_aptos', 0)} | Pend: {k.get('inv_pendientes', 0)}</div>
      </div>
      <div class="kpi-card warn">
        <div class="kpi-label">Servidores Protegidos</div>
        <div class="kpi-val">{k.get('servidores_protegidos', 0)}</div>
        <div class="kpi-sub">Blindados contra scripts cliente</div>
      </div>
    </div>
  </section>

  <section class="section avoid-break">
    <h2>Resumen por Unidad Organizativa (OU)</h2>
    <table>
      <thead>
        <tr>
          <th>Unidad Organizativa (OU)</th>
          <th>Total Equipos</th>
          <th>Servidores Protegidos</th>
          <th>En Línea</th>
          <th>Mantenidos</th>
          <th>Pendientes</th>
          <th>Cobertura Mantenimiento</th>
          <th>INV_Setup OK</th>
          <th>GB Liberados</th>
        </tr>
      </thead>
      <tbody>{"".join(ou_rows_html)}</tbody>
    </table>
  </section>

  {_maintenance_actions_html(inv_web_url)}

  <section class="section page-break">
    <h2>Inventario y Detalle Técnico por Equipo ({len(activos_y_serv)} Estaciones Activas y Servidores)</h2>
    <table>
      <thead>
        <tr>
          <th>Nombre / Estado</th>
          <th>OU</th>
          <th>Sistema Operativo</th>
          <th>IP</th>
          <th>Chasis</th>
          <th>CPU / Procesadores</th>
          <th>RAM</th>
          <th>Disco</th>
          <th>Serial WMI</th>
          <th>Libre Antes / Después / Ganancia</th>
          <th>Antivirus</th>
          <th>Estado INV_Setup</th>
          <th>Fecha Reporte / Logon</th>
        </tr>
      </thead>
      <tbody>{"".join(eq_rows_html)}</tbody>
    </table>
  </section>

  <section class="section avoid-break">
    <h2>Anexo de Depuración AD — Equipos Inactivos &gt;90 Días ({len(inactivos)} equipos)</h2>
    <p style="font-size:8pt;color:#334155;margin:0;">
      Los <b>{len(inactivos)}</b> objetos ubicados en <code>OU=Inactivos_Por_Depurar</code> llevan más de 90 días sin conexión al dominio y quedan excluidos de las políticas de mantenimiento activo hasta su depuración o reincorporación.
      Distribución por Sistema Operativo: {inactivos_resumen or 'Sin registros'}.
    </p>
  </section>

  <footer class="footer-note">
    <span>SentinelAD • Sistema Automatizado de Mantenimiento e Inventario ({_e(domain)})</span>
    <span>Fuentes: {_e(fuente_txt)}</span>
  </footer>
</body>
</html>"""


def build_computer_report_html(state: dict, eq: dict) -> str:
    """Construye la ficha técnica PDF individual para un equipo específico."""
    now_str = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    meta = state.get("meta", {})
    domain = meta.get("domain", "corp.local")
    inv_web_url = meta.get("inv_web_url", "https://tu-web-inventario.example.com/")
    k = state.get("kpis", {})
    fuentes = k.get("fuentes", {})
    fuente_txt = f"AD: {fuentes.get('ad', '-')} | Mant: {fuentes.get('maint', '-')} | CPU: {fuentes.get('cpu', '-')} | INV: {fuentes.get('inv', '-')}"

    ram_txt = f"{_e(eq.get('ram_gb'))} GB" if str(eq.get("ram_gb") or "-") != "-" else "-"
    reinicio_txt = "Sí (Pendiente de reinicio)" if eq.get("reinicio_pendiente") else "No"
    reinicio_cpu_txt = "Sí (Requerido para activar todos los procesadores)" if eq.get("reinicio_requerido") else "No"
    bcd_detalle = (
        f"{_badge_cpu(eq)} "
        f"<span class='sub'>(Antes: {_e(eq.get('bcd_numproc_antes'))} &rarr; Después: {_e(eq.get('bcd_numproc_despues'))} "
        f"• Acción: {_e(eq.get('bcd_accion'))} • Reinicio BCD: {_e(reinicio_cpu_txt)})</span>"
    )
    limp_txt = "Ejecutada" if eq.get("limpieza_ok") else "Pendiente / Sin reporte"
    opt_txt = "Ejecutada" if eq.get("optimizacion_ok") else "Pendiente / Sin reporte"
    red_txt = "WinRM 5985 Listo" if eq.get("winrm") else ("En línea" if eq.get("en_linea") else "Offline / Sin respuesta")

    return f"""<!DOCTYPE html>
<html lang="es">
<head>
  <meta charset="UTF-8" />
  <title>Ficha Técnica SentinelAD — {_e(eq.get('nombre'))}</title>
  <style>{_base_css(landscape=False)}</style>
</head>
<body>
  <header class="cover-header">
    <div class="brand-wrap">
      <div class="logo-box">S</div>
      <div class="cover-title">
        <h1>Ficha Técnica Individual — {_e(eq.get('nombre'))}</h1>
        <p>Dominio <b>{_e(domain)}</b> • OU: <code>{_e(eq.get('ou'))}</code></p>
      </div>
    </div>
    <div class="meta-box">
      <div><b>Fecha de emisión:</b> {_e(now_str)}</div>
      <div><b>Estado Mantenimiento:</b> {_badge_maint(eq.get('mantenimiento_estado', ''))}</div>
      <div><b>Estado Procesadores:</b> {_badge_cpu(eq)}</div>
      <div><b>Estado INV_Setup:</b> {_badge_inv(eq.get('inv_estado', ''))}</div>
    </div>
  </header>

  <section class="detail-grid avoid-break">
    <div class="detail-card">
      <h2>Identificación y Red en Directorio Activo</h2>
      <table class="kv-table">
        <tr><td>Nombre de Equipo</td><td><b>{_e(eq.get('nombre'))}</b></td></tr>
        <tr><td>Unidad Organizativa</td><td>{_e(eq.get('ou'))}</td></tr>
        <tr><td>Sistema Operativo</td><td>{_e(eq.get('so'))}</td></tr>
        <tr><td>Dirección IP</td><td>{_e(eq.get('ip'))}</td></tr>
        <tr><td>Conectividad / WinRM</td><td>{_e(red_txt)} (SMB 445: {"Sí" if eq.get("smb") else "No"})</td></tr>
        <tr><td>Último Logon AD</td><td>{_e(eq.get('ultimo_logon'))}</td></tr>
        <tr><td>Fecha Último Reporte</td><td>{_e(eq.get('fecha_reporte'))}</td></tr>
      </table>
    </div>

    <div class="detail-card">
      <h2>Hardware, Procesadores y Seguridad</h2>
      <table class="kv-table">
        <tr><td>Tipo de Chasis</td><td>{_e(eq.get('chasis'))}</td></tr>
        <tr><td>Procesador / Hilos Lógicos</td><td>{_format_cpu_cell(eq)}</td></tr>
        <tr><td>Estado BCD (numproc)</td><td>{bcd_detalle}</td></tr>
        <tr><td>Memoria RAM</td><td>{ram_txt}</td></tr>
        <tr><td>Disco del Sistema (C:)</td><td>{_format_disk_cell(eq)}</td></tr>
        <tr><td>Serial WMI</td><td><code>{_e(eq.get('inv_serial'))}</code></td></tr>
        <tr><td>Antivirus Detectado</td><td>{_e(eq.get('antivirus'))}</td></tr>
      </table>
    </div>
  </section>

  <section class="detail-grid avoid-break">
    <div class="detail-card">
      <h2>Resultados del Mantenimiento SentinelAD v2.1</h2>
      <table class="kv-table">
        <tr><td>Versión Protocolo</td><td>{_e(eq.get('mant_ver'))}</td></tr>
        <tr><td>Espacio Libre Antes / Después</td><td>{_format_space_cell(eq)}</td></tr>
        <tr><td>Fase Limpieza Profunda</td><td>{_e(limp_txt)}</td></tr>
        <tr><td>Fase Optimización Sistema</td><td>{_e(opt_txt)}</td></tr>
        <tr><td>Paquetes AppX Eliminados</td><td>{_e(eq.get('appx_removidos'))}</td></tr>
        <tr><td>Integridad (DISM + SFC)</td><td>{_e(eq.get('integridad'))}</td></tr>
        <tr><td>Actualización WinGet</td><td>{_e(eq.get('winget'))}</td></tr>
        <tr><td>Reinicio Pendiente / Arranque</td><td>{_e(reinicio_txt)} • Último arranque: {_e(eq.get('ultimo_arranque'))}</td></tr>
      </table>
    </div>

    <div class="detail-card">
      <h2>Validación y Despliegue INV_Setup</h2>
      <table class="kv-table">
        <tr><td>Estado INV_Setup</td><td>{_badge_inv(eq.get('inv_estado', ''))}</td></tr>
        <tr><td>Equipo Apto para Carga</td><td>{_e(eq.get('inv_apto'))}</td></tr>
        <tr><td>Conectividad Web Inventario</td><td>{_e(eq.get('inv_web'))}</td></tr>
        <tr><td>Serial WMI Validado</td><td><code>{_e(eq.get('inv_serial'))}</code></td></tr>
        <tr><td>Observación / Motivo</td><td>{_e(eq.get('inv_motivo') or 'Sin observaciones')}</td></tr>
      </table>
    </div>
  </section>

  {_maintenance_actions_html(inv_web_url)}

  <footer class="footer-note">
    <span>SentinelAD • Ficha Individual de Estación ({_e(domain)})</span>
    <span>Fuentes: {_e(fuente_txt)}</span>
  </footer>
</body>
</html>"""


def render_html_to_pdf(html_content: str, timeout_sec: int = 45) -> bytes:
    """Convierte HTML a bytes PDF usando Edge/Chrome headless localmente sin conexión a internet."""
    browser_exe = find_chromium_executable()
    with tempfile.TemporaryDirectory(prefix="sentinel_pdf_") as tmpdir:
        tmp = Path(tmpdir)
        html_path = tmp / "reporte.html"
        pdf_path = tmp / "reporte.pdf"
        profile_dir = tmp / "edge_profile"
        html_path.write_text(html_content, encoding="utf-8")

        file_url = html_path.resolve().as_uri()
        cmd = [
            browser_exe,
            "--headless=new",
            "--disable-gpu",
            "--no-sandbox",
            "--disable-extensions",
            "--disable-background-networking",
            f"--user-data-dir={profile_dir}",
            f"--print-to-pdf={pdf_path}",
            "--no-pdf-header-footer",
            file_url,
        ]
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout_sec, encoding="utf-8", errors="replace")
        if not pdf_path.exists() or pdf_path.stat().st_size == 0:
            raise RuntimeError(f"El motor PDF falló (código {proc.returncode}): {proc.stderr or proc.stdout}")
        return pdf_path.read_bytes()
