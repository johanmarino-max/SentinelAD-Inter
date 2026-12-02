"""Servidor web local del Panel de Control SentinelAD (sin dependencias externas)."""

import csv
import glob
import json
import os
import re
import subprocess
import threading
from datetime import datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

import pdf_report

REPO_ROOT = Path(__file__).resolve().parent.parent
REPORTS_DIR = REPO_ROOT / "reports"
DASHBOARD_DIR = Path(__file__).resolve().parent
CONFIG_JSON = REPO_ROOT / "config" / "organization.json"
ENV_FILE = REPO_ROOT / ".env"
ORCHESTRATOR_PS1 = REPO_ROOT / "scripts" / "agent" / "Invoke-SentinelOrchestrator.ps1"
PUSH_PS1 = REPO_ROOT / "scripts" / "agent" / "Invoke-SentinelPushOnline.ps1"

# Bloqueo para evitar colisiones si el usuario lanza dos acciones simultáneas
ACTION_LOCK = threading.Lock()


def _load_dotenv() -> dict:
    """Lee pares clave=valor desde .env en la raíz del repositorio si existe."""
    values = {}
    if not ENV_FILE.exists():
        return values
    for raw_line in ENV_FILE.read_text(encoding="utf-8").splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        values[k.strip()] = v.strip().strip('"').strip("'")
    return values


def load_runtime_settings() -> dict:
    """Carga configuración dinámica desde variables de entorno, .env y config/organization.json."""
    dotenv = _load_dotenv()
    org_cfg = {}
    if CONFIG_JSON.exists():
        try:
            org_cfg = json.loads(CONFIG_JSON.read_text(encoding="utf-8"))
        except Exception:
            org_cfg = {}

    ad_cfg = org_cfg.get("ad", {})
    inv_cfg = org_cfg.get("inventory", {})
    dash_cfg = org_cfg.get("dashboard", {})

    def pick(env_key: str, json_val, default_val):
        val = os.environ.get(env_key) or dotenv.get(env_key)
        if val is not None and str(val).strip() != "":
            return str(val).strip()
        if json_val is not None and str(json_val).strip() != "":
            return str(json_val).strip()
        return default_val

    port_raw = pick("SENTINEL_DASHBOARD_PORT", dash_cfg.get("port"), "8765")
    try:
        port = int(port_raw)
    except ValueError:
        port = 8765

    return {
        "org_name": pick("SENTINEL_ORG_NAME", org_cfg.get("organizationName"), "Institución Educativa"),
        "server": pick("SENTINEL_AD_SERVER", ad_cfg.get("server"), "10.0.0.10"),
        "dc_host": pick("SENTINEL_AD_DC_HOST", ad_cfg.get("dcHostName"), "DC01"),
        "domain": pick("SENTINEL_AD_DOMAIN", ad_cfg.get("domainDns"), "corp.local"),
        "domain_dn": pick("SENTINEL_AD_DOMAIN_DN", ad_cfg.get("domainDn"), "DC=corp,DC=local"),
        "managed_root_ou": str(ad_cfg.get("managedRootOuName") or "Equipos_Gestionados").strip(),
        "inv_web_url": pick("SENTINEL_INV_WEB_URL", inv_cfg.get("webUrl"), "https://tu-web-inventario.example.com/"),
        "host": pick("SENTINEL_DASHBOARD_HOST", dash_cfg.get("host"), "127.0.0.1"),
        "port": port,
    }


def latest_file(pattern: str):
    """Retorna el archivo más reciente que coincida con el patrón en reports/."""
    matches = sorted(glob.glob(str(REPORTS_DIR / pattern)), key=os.path.getmtime, reverse=True)
    return Path(matches[0]) if matches else None


def read_csv_rows(path: Path):
    """Lee un archivo CSV en UTF-8 (con o sin BOM) y devuelve una lista de diccionarios."""
    if not path or not path.exists():
        return []
    with path.open("r", encoding="utf-8-sig", newline="") as f:
        return list(csv.DictReader(f))


def _resolve_cpu_fields(mt: dict, cp: dict, is_server: bool) -> dict:
    """Unifica datos de procesadores y BCD desde resumen_cpu_*.csv con respaldo retrocompatible a mantenimiento."""
    mt_ts = (mt.get("Timestamp") or "").strip()
    cp_ts = (cp.get("Timestamp") or "").strip()
    mt_action = (mt.get("BcdAction") or "").strip()
    cp_action = (cp.get("Action") or "").strip()

    mt_has_bcd = bool(mt_action and mt_action != "Omitido")
    prefer_mt = mt_has_bcd and (not cp_action or mt_ts > cp_ts)

    primary_action = (mt_action if prefer_mt else cp_action) or (cp_action if prefer_mt else (mt_action if mt_has_bcd else ""))
    bcd_accion = primary_action or "-"

    if prefer_mt:
        bcd_antes = (mt.get("BcdNumProcBefore") or cp.get("BcdNumProcBefore") or mt.get("BcdNumProc") or "-").strip() or "-"
        bcd_despues = (mt.get("BcdNumProcAfter") or cp.get("BcdNumProcAfter") or mt.get("BcdNumProc") or "-").strip() or "-"
    else:
        bcd_antes = (cp.get("BcdNumProcBefore") or mt.get("BcdNumProcBefore") or mt.get("BcdNumProc") or "-").strip() or "-"
        bcd_despues = (cp.get("BcdNumProcAfter") or mt.get("BcdNumProcAfter") or mt.get("BcdNumProc") or "-").strip() or "-"

    cpu_logicos = (cp.get("CpuLogical") or mt.get("CpuLogical") or "-").strip() or "-"
    cpu_nucleos = (mt.get("CpuCores") or cp.get("CpuCores") or "-").strip() or "-"
    cpu_nombre = (mt.get("CPU") or cp.get("CpuName") or "-").strip() or "-"

    if cp and "RebootRequired" in cp and not prefer_mt:
        reinicio_req = cp.get("RebootRequired") == "True"
    else:
        reinicio_req = (bcd_accion == "LimiteEliminado") or (cp.get("RebootRequired") == "True")

    if is_server:
        cpu_estado = "Protegido"
    elif bcd_accion == "LimiteEliminado":
        cpu_estado = "Límite eliminado"
    elif bcd_accion == "SinCambios" or (bcd_accion == "-" and bcd_despues == "SinLimite"):
        cpu_estado = "Sin límite"
    else:
        cpu_estado = "Pendiente"

    return {
        "cpu": cpu_nombre,
        "cpu_nucleos": cpu_nucleos,
        "cpu_logicos": cpu_logicos,
        "bcd_numproc": bcd_despues if bcd_despues != "-" else bcd_antes,
        "bcd_numproc_antes": bcd_antes,
        "bcd_numproc_despues": bcd_despues,
        "bcd_accion": bcd_accion,
        "reinicio_requerido": reinicio_req,
        "cpu_estado": cpu_estado,
    }


def build_consolidated_state():
    """Combina el inventario AD, el escaneo de red, el push remoto y los reportes de mantenimiento/INV_Setup/CPU."""
    settings = load_runtime_settings()
    domain_dn = settings["domain_dn"]
    managed_root_dn = f"OU={settings['managed_root_ou']},{domain_dn}"

    ad_path = latest_file("ad_live_snapshot.csv") or latest_file("estado_equipos_actual.csv") or latest_file("inventario_ad_propuesto.csv")
    scan_path = latest_file("scan_conectividad_actual.csv")
    push_path = latest_file("push_online_*.csv")
    maint_path = latest_file("resumen_mantenimiento_*.csv")
    inv_path = latest_file("resumen_inventario_*.csv")
    cpu_path = latest_file("resumen_cpu_*.csv")

    ad_rows = read_csv_rows(ad_path)
    scan_rows = read_csv_rows(scan_path)
    push_rows = read_csv_rows(push_path)
    maint_rows = read_csv_rows(maint_path)
    inv_rows = read_csv_rows(inv_path)
    cpu_rows = read_csv_rows(cpu_path)

    scan_map = {r.get("Nombre", "").upper(): r for r in scan_rows if r.get("Nombre")}
    push_map = {r.get("Nombre", "").upper(): r for r in push_rows if r.get("Nombre")}
    maint_map = {r.get("ComputerName", "").upper(): r for r in maint_rows if r.get("ComputerName")}
    inv_map = {r.get("ComputerName", "").upper(): r for r in inv_rows if r.get("ComputerName")}
    cpu_map = {r.get("ComputerName", "").upper(): r for r in cpu_rows if r.get("ComputerName")}

    equipos = []
    total_reclaimed = 0.0
    appx_total = 0
    ou_stats = {}

    for row in ad_rows:
        name = (row.get("Nombre") or "").strip()
        key = name.upper()
        ou = row.get("OU") or row.get("OU_Sugerida") or "Sin OU"
        ou_short = ou.replace(f",{managed_root_dn}", "").replace(f",{domain_dn}", "")

        sc = scan_map.get(key, {})
        ps = push_map.get(key, {})
        mt = maint_map.get(key, {})
        iv = inv_map.get(key, {})
        cp = cpu_map.get(key, {})

        is_server = ("Servidores" in ou_short) or ("Domain Controllers" in ou_short) or ("Server" in (row.get("SistemaOperativo") or ""))
        is_inactive = "Inactivos_Por_Depurar" in ou_short
        push_state = ps.get("Estado") or ""
        online_now = (
            (sc.get("Ping") == "True")
            or (sc.get("WinRM_5985") == "True")
            or (row.get("EnLineaAhora") == "True")
            or (push_state in ("Lanzado_OK", "Ya_Actualizado_v2", "Simulado_Listo"))
        )
        winrm_ok = (sc.get("WinRM_5985") == "True") or (push_state in ("Lanzado_OK", "Ya_Actualizado_v2")) or bool(mt) or bool(cp)
        smb_ok = sc.get("SMB_445") == "True"

        maint_done = bool(mt) and (mt.get("WhatIf", "False") != "True")
        reclaimed = 0.0
        try:
            reclaimed = float(mt.get("ReclaimedGB") or 0)
        except ValueError:
            reclaimed = 0.0
        if maint_done and not is_inactive:
            total_reclaimed += reclaimed
            try:
                appx_total += int(float(mt.get("AppXRemovedCount") or 0))
            except ValueError:
                pass

        inv_status = iv.get("Status") or ("Protegido" if is_server else "Pendiente")
        cpu_info = _resolve_cpu_fields(mt, cp, is_server)
        effective_ip = (ps.get("IP_Usada") or sc.get("IP") or row.get("IP") or row.get("IPv4") or "-").strip() or "-"

        item = {
            "nombre": name,
            "ou": ou_short,
            "so": row.get("SistemaOperativo") or "",
            "ip": effective_ip,
            "fuente_ip": ps.get("FuenteIP") or "-",
            "ultimo_logon": row.get("UltimoLogon") or "",
            "en_linea": online_now,
            "winrm": winrm_ok,
            "smb": smb_ok,
            "es_servidor": is_server,
            "es_inactivo": is_inactive,
            "mantenimiento_estado": "Protegido" if is_server else ("Completado" if maint_done else "Pendiente"),
            "mant_ver": mt.get("MaintenanceVer") or cp.get("MaintenanceVer") or "-",
            "chasis": mt.get("Chassis") or "-",
            "cpu": cpu_info["cpu"],
            "cpu_nucleos": cpu_info["cpu_nucleos"],
            "cpu_logicos": cpu_info["cpu_logicos"],
            "bcd_numproc": cpu_info["bcd_numproc"],
            "bcd_numproc_antes": cpu_info["bcd_numproc_antes"],
            "bcd_numproc_despues": cpu_info["bcd_numproc_despues"],
            "bcd_accion": cpu_info["bcd_accion"],
            "reinicio_requerido": cpu_info["reinicio_requerido"],
            "cpu_estado": cpu_info["cpu_estado"],
            "ram_gb": mt.get("RAM_GB") or "-",
            "disco_tipo": mt.get("DiskMediaType") or "-",
            "disco_total_gb": mt.get("DiskTotalGB") or "-",
            "libre_antes_gb": mt.get("FreeBeforeGB") or "-",
            "libre_despues_gb": mt.get("FreeAfterGB") or "-",
            "ganancia_gb": round(reclaimed, 2) if maint_done else 0,
            "limpieza_ok": mt.get("CleanDiskDone") == "True",
            "optimizacion_ok": mt.get("OptimizeDone") == "True",
            "integridad": mt.get("IntegrityResult") or "-",
            "winget": mt.get("WinGetResult") or "-",
            "reinicio_pendiente": (mt.get("PendingReboot") == "True") or cpu_info["reinicio_requerido"],
            "ultimo_arranque": mt.get("LastBoot") or "-",
            "appx_removidos": mt.get("AppXRemovedCount") or "0",
            "antivirus": mt.get("Antivirus") or "-",
            "inv_estado": inv_status,
            "inv_apto": iv.get("Eligible") or "-",
            "inv_serial": iv.get("SerialWMI") or mt.get("SerialWMI") or "-",
            "inv_web": iv.get("WebStatus") or "-",
            "inv_motivo": iv.get("Reasons") or "",
            "fecha_reporte": mt.get("Timestamp") or cp.get("Timestamp") or iv.get("Timestamp") or "",
        }
        equipos.append(item)

        if not is_inactive:
            st = ou_stats.setdefault(
                ou_short,
                {
                    "ou": ou_short,
                    "total": 0,
                    "servidores": 0,
                    "online": 0,
                    "mantenidos": 0,
                    "pendientes": 0,
                    "inv_ok": 0,
                    "cpu_ok": 0,
                    "cpu_corregidos": 0,
                    "gb_liberados": 0.0,
                },
            )
            st["total"] += 1
            if is_server:
                st["servidores"] += 1
            if online_now:
                st["online"] += 1
            if maint_done:
                st["mantenidos"] += 1
                st["gb_liberados"] = round(st["gb_liberados"] + reclaimed, 2)
            elif not is_server:
                st["pendientes"] += 1
            if inv_status in ("Instalado_Listo", "Ya_Instalado_Apto"):
                st["inv_ok"] += 1
            if cpu_info["cpu_estado"] in ("Sin límite", "Límite eliminado"):
                st["cpu_ok"] += 1
            if cpu_info["cpu_estado"] == "Límite eliminado":
                st["cpu_corregidos"] += 1

    gestionados = [e for e in equipos if not e["es_servidor"] and not e["es_inactivo"]]
    mantenidos_cnt = sum(1 for e in gestionados if e["mantenimiento_estado"] == "Completado")
    cpu_sin_limite = sum(1 for e in gestionados if e["cpu_estado"] == "Sin límite")
    cpu_limite_eliminado = sum(1 for e in gestionados if e["cpu_estado"] == "Límite eliminado")
    cpu_pendientes = sum(1 for e in gestionados if e["cpu_estado"] == "Pendiente")
    kpis = {
        "total_ad": len(equipos),
        "servidores_protegidos": sum(1 for e in equipos if e["es_servidor"]),
        "gestionados_activos": len(gestionados),
        "inactivos_90d": sum(1 for e in equipos if e["es_inactivo"]),
        "en_linea_ahora": sum(1 for e in gestionados if e["en_linea"]),
        "winrm_listos": sum(1 for e in gestionados if e["winrm"]),
        "mantenidos": mantenidos_cnt,
        "pendientes": len(gestionados) - mantenidos_cnt,
        "cpu_sin_limite": cpu_sin_limite,
        "cpu_limite_eliminado": cpu_limite_eliminado,
        "cpu_pendientes": cpu_pendientes,
        "cpu_reinicio_requerido": sum(1 for e in gestionados if e["reinicio_requerido"]),
        "inv_listos": sum(1 for e in gestionados if e["inv_estado"] in ("Instalado_Listo", "Ya_Instalado_Apto")),
        "inv_no_aptos": sum(1 for e in gestionados if e["inv_estado"] == "No_Apto_Para_Carga"),
        "inv_pendientes": sum(1 for e in gestionados if e["inv_estado"] == "Pendiente"),
        "appx_total_removidos": appx_total,
        "gb_liberados": round(total_reclaimed, 2),
        "actualizado": datetime.now().strftime("%Y-%m-%d %H:%M:%S"),
        "fuentes": {
            "ad": ad_path.name if ad_path else "-",
            "maint": maint_path.name if maint_path else "-",
            "inv": inv_path.name if inv_path else "-",
            "cpu": cpu_path.name if cpu_path else "-",
            "scan": scan_path.name if scan_path else "-",
        },
    }

    return {
        "meta": {
            "org_name": settings["org_name"],
            "server": settings["server"],
            "dc_host": settings["dc_host"],
            "domain": settings["domain"],
            "inv_web_url": settings["inv_web_url"],
        },
        "kpis": kpis,
        "ous": list(ou_stats.values()),
        "equipos": equipos,
    }


def run_powershell(cmd_args: list[str], timeout_sec: int = 180):
    """Ejecuta un comando PowerShell de forma segura y retorna salida y código."""
    full_cmd = ["powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File"] + cmd_args
    proc = subprocess.run(full_cmd, capture_output=True, text=True, timeout=timeout_sec, encoding="utf-8", errors="replace")
    return {"ok": proc.returncode == 0, "returncode": proc.returncode, "stdout": proc.stdout, "stderr": proc.stderr}


class SentinelHandler(BaseHTTPRequestHandler):
    """Manejador HTTP para la interfaz y API del Panel de Control SentinelAD."""

    def _send_json(self, payload: dict, status: int = 200):
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        parsed = urlparse(self.path)
        if parsed.path in ("/", "/index.html"):
            html_bytes = (DASHBOARD_DIR / "index.html").read_bytes()
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(html_bytes)))
            self.end_headers()
            self.wfile.write(html_bytes)
            return

        if parsed.path == "/api/state":
            self._send_json(build_consolidated_state())
            return

        if parsed.path == "/api/report.pdf":
            params = parse_qs(parsed.query)
            computer = (params.get("computer") or [""])[0].strip()
            state = build_consolidated_state()
            date_tag = datetime.now().strftime("%Y%m%d_%H%M")
            try:
                if computer:
                    target = next((e for e in state["equipos"] if e["nombre"].upper() == computer.upper()), None)
                    if not target:
                        self._send_json({"error": f"No se encontró el equipo '{computer}' en el inventario."}, 404)
                        return
                    html_doc = pdf_report.build_computer_report_html(state, target)
                    safe_name = re.sub(r"[^A-Za-z0-9_-]", "_", target["nombre"])
                    filename = f"SentinelAD_Informe_{safe_name}_{date_tag}.pdf"
                else:
                    html_doc = pdf_report.build_fleet_report_html(state)
                    filename = f"SentinelAD_Informe_Flota_{date_tag}.pdf"

                pdf_bytes = pdf_report.render_html_to_pdf(html_doc)
            except Exception as exc:
                self._send_json({"error": f"Error al generar el informe PDF: {exc}"}, 500)
                return

            self.send_response(200)
            self.send_header("Content-Type", "application/pdf")
            self.send_header("Content-Disposition", f'attachment; filename="{filename}"')
            self.send_header("Content-Length", str(len(pdf_bytes)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(pdf_bytes)
            return

        self._send_json({"error": "Ruta no encontrada"}, 404)

    def do_POST(self):
        parsed = urlparse(self.path)
        try:
            length = int(self.headers.get("Content-Length", 0) or 0)
        except ValueError:
            length = 0
        raw = self.rfile.read(length).decode("utf-8", errors="replace") if length > 0 else "{}"
        try:
            body = json.loads(raw)
        except json.JSONDecodeError:
            body = {}

        if not ACTION_LOCK.acquire(blocking=False):
            self._send_json({"ok": False, "stderr": "Hay otra operación ejecutándose en este momento. Espera unos segundos."}, 409)
            return

        try:
            if parsed.path == "/api/sync":
                res = run_powershell([str(ORCHESTRATOR_PS1), "-Action", "CollectReports"], timeout_sec=60)
                state = build_consolidated_state()
                self._send_json({"ok": res["ok"], "log": res["stdout"] + res["stderr"], "state": state})
                return

            if parsed.path == "/api/run":
                computer = (body.get("computer") or "").strip()
                task = body.get("task") or "Maintenance"
                if task not in ("Maintenance", "InventoryCheck", "ForceGPUpdate"):
                    self._send_json({"ok": False, "stderr": "Tarea no permitida"}, 400)
                    return
                if not computer:
                    self._send_json({"ok": False, "stderr": "Debe indicar el nombre del equipo"}, 400)
                    return
                res = run_powershell(
                    [str(ORCHESTRATOR_PS1), "-Action", "RunRemote", "-ComputerName", computer, "-Task", task, "-Confirm:$false"],
                    timeout_sec=300,
                )
                run_powershell([str(ORCHESTRATOR_PS1), "-Action", "CollectReports"], timeout_sec=60)
                self._send_json({"ok": res["ok"], "log": res["stdout"] + res["stderr"], "state": build_consolidated_state()})
                return

            if parsed.path == "/api/push-online":
                if not PUSH_PS1.exists():
                    self._send_json({"ok": False, "stderr": "No existe Invoke-SentinelPushOnline.ps1"}, 404)
                    return
                res = run_powershell([str(PUSH_PS1), "-Confirm:$false"], timeout_sec=300)
                self._send_json({"ok": res["ok"], "log": res["stdout"] + res["stderr"], "state": build_consolidated_state()})
                return

            self._send_json({"error": "Endpoint POST no encontrado"}, 404)
        finally:
            ACTION_LOCK.release()

    def log_message(self, format, *args):
        """Silencia logs ruidosos de consola HTTP."""
        return


def main():
    """Inicia el servidor web local de SentinelAD."""
    settings = load_runtime_settings()
    host = settings["host"]
    port = settings["port"]
    server = ThreadingHTTPServer((host, port), SentinelHandler)
    print(f"[*] Panel SentinelAD escuchando en http://{host}:{port}/ (Ctrl+C para detener)")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\n[*] Panel detenido.")
        server.server_close()


if __name__ == "__main__":
    main()
