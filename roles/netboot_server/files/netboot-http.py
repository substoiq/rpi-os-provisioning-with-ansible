#!/usr/bin/env python3
"""HTTP server for route B (network installation).

Runs on the netboot server. Serves the OS image and the cloud-init files to
the installer, and implements the release ("arm") check:

  GET /files/<path>                    file from the HTTP root (read-only)
  GET /api/claim?host=<name>&mac=<mac> 200 "OK" when the host is armed and
                                       the release has not expired; the
                                       release is consumed (one-shot).
                                       403 "NOT_ARMED" otherwise.
  GET /api/report?host=<name>&status=<status>&msg=<text>
                                       progress report from the installer;
                                       only accepted for a claimed host.
  GET /                                read-only status page (auto-refresh)
  GET /status.json                     the same information as JSON

The status page shows services, image, installer, open releases and the last
status per Pi. It has no buttons and never shows the content of the
cloud-init files (they contain user names and keys).

State lives in plain files below --state:
  armed/<host>    "expires=<unix time>"   written by arm.yml / reinstall.yml
  claimed/<host>  claim time and MAC      written here
  status/<host>   "<status> <unix time> <message>"

Only the Python standard library is used.
"""

import argparse
import html
import json
import os
import re
import subprocess
import sys
import time
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, unquote, urlparse

HOSTNAME_RE = re.compile(r"^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$")
MAC_RE = re.compile(r"^[0-9a-f]{2}(:[0-9a-f]{2}){5}$")
STATUSES = {"claimed", "writing", "written", "done", "failed"}
CHUNK = 1024 * 1024
UNITS = ("rpi-netboot-tftp.service", "rpi-netboot-http.service")
TFTP_SUBDIR = "rpi-installer"


def write_atomic(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.tmp")
    tmp.write_text(text)
    os.replace(tmp, path)


def read_expiry(armed_file: Path) -> int:
    for line in armed_file.read_text().splitlines():
        if line.startswith("expires="):
            return int(line.split("=", 1)[1].strip())
    raise ValueError("no expires= line")


class NetbootState:
    def __init__(self, state_dir: Path):
        self.armed = state_dir / "armed"
        self.claimed = state_dir / "claimed"
        self.status = state_dir / "status"
        for d in (self.armed, self.claimed, self.status):
            d.mkdir(parents=True, exist_ok=True)

    def claim(self, host: str, mac: str, now: int) -> tuple[bool, str]:
        armed_file = self.armed / host
        try:
            expiry = read_expiry(armed_file)
        except FileNotFoundError:
            return False, "not armed"
        except (OSError, ValueError):
            return False, "invalid arm file"
        if now > expiry:
            armed_file.unlink(missing_ok=True)
            return False, "release expired"
        # Consume the release: move armed -> claimed (one-shot).
        try:
            os.replace(armed_file, self.claimed / host)
        except FileNotFoundError:
            return False, "not armed"
        write_atomic(self.claimed / host, f"claimed={now}\nmac={mac}\n")
        self.set_status(host, "claimed", now, f"mac {mac}")
        return True, "ok"

    def report(self, host: str, status: str, msg: str, now: int) -> bool:
        if not (self.claimed / host).exists():
            return False
        self.set_status(host, status, now, msg)
        return True

    def set_status(self, host: str, status: str, now: int, msg: str) -> None:
        clean = " ".join(msg.split())[:300]
        write_atomic(self.status / host, f"{status} {now} {clean}\n")


def unit_state(unit: str) -> str:
    systemctl = os.environ.get("SYSTEMCTL_BIN", "systemctl")
    try:
        out = subprocess.run([systemctl, "is-active", unit], capture_output=True,
                             text=True, timeout=5)
        return out.stdout.strip() or "unknown"
    except (OSError, subprocess.SubprocessError):
        return "unknown"


def file_info(path: Path) -> dict:
    try:
        st = path.stat()
        return {"present": True, "size": st.st_size, "mtime": int(st.st_mtime)}
    except OSError:
        return {"present": False}


def read_meta(path: Path) -> dict:
    meta = {}
    try:
        for line in path.read_text().splitlines():
            if "=" in line:
                key, value = line.split("=", 1)
                meta[key] = value
    except OSError:
        pass
    return meta


def collect_status(http_root: Path, state: NetbootState, tftp_root: Path | None, now: int) -> dict:
    releases = []
    for f in sorted(state.armed.iterdir()):
        if f.name.startswith(".") or not HOSTNAME_RE.match(f.name):
            continue
        try:
            expiry = read_expiry(f)
        except (OSError, ValueError):
            expiry = 0
        releases.append({"host": f.name, "expires": expiry, "expired": now > expiry})

    hosts = []
    for f in state.status.iterdir():
        if f.name.startswith(".") or not HOSTNAME_RE.match(f.name):
            continue
        try:
            parts = f.read_text().strip().split(" ", 2)
        except OSError:
            continue
        status = parts[0] if parts else "unknown"
        ts = int(parts[1]) if len(parts) > 1 and parts[1].isdigit() else 0
        msg = parts[2] if len(parts) > 2 else ""
        hosts.append({"host": f.name, "status": status, "time": ts, "message": msg})
    hosts.sort(key=lambda h: h["time"], reverse=True)

    installer = {"present": False}
    if tftp_root is not None:
        installer = file_info(tftp_root / TFTP_SUBDIR / "installer.cpio.gz")

    meta = read_meta(http_root / "image" / "image.meta")
    return {
        "time": now,
        "services": {unit: unit_state(unit) for unit in UNITS},
        "image": {**file_info(http_root / "image" / "current.img.xz"),
                  "name": meta.get("name", ""),
                  "uncompressed_size": int(meta.get("size", "0") or 0)},
        "cloud_init": file_info(http_root / "cloud-init" / "user-data"),
        "installer": installer,
        "releases": releases,
        "hosts": hosts,
    }


def fmt_time(ts: int) -> str:
    return time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(ts)) if ts else "-"


def render_status_page(st: dict) -> str:
    e = html.escape
    badge = {"active": "ok", "done": "ok", "failed": "bad", "inactive": "bad"}

    def cell(value: str, cls: str = "") -> str:
        return f'<td class="{cls}">{e(value)}</td>' if cls else f"<td>{e(value)}</td>"

    svc_rows = "".join(
        f"<tr>{cell(unit)}{cell(state, badge.get(state, 'warn'))}</tr>"
        for unit, state in st["services"].items())

    img = st["image"]
    content_rows = "".join([
        f"<tr>{cell('Image')}"
        + (cell(f"{img['name']} ({img['uncompressed_size'] / 1e9:.1f} GB uncompressed)", "ok")
           if img["present"] else cell("missing: run content.yml", "bad"))
        + "</tr>",
        f"<tr>{cell('cloud-init files')}"
        + (cell(f"rendered {fmt_time(st['cloud_init']['mtime'])}", "ok")
           if st["cloud_init"]["present"] else cell("missing: run content.yml", "bad"))
        + "</tr>",
        f"<tr>{cell('Installer (TFTP)')}"
        + (cell(f"built {fmt_time(st['installer']['mtime'])}", "ok")
           if st["installer"]["present"] else cell("missing: run netboot-server.yml", "bad"))
        + "</tr>",
    ])

    rel_rows = "".join(
        f"<tr>{cell(r['host'])}"
        + (cell("expired", "warn") if r["expired"] else cell(f"valid until {fmt_time(r['expires'])}", "ok"))
        + "</tr>"
        for r in st["releases"]) or '<tr><td colspan="2">none</td></tr>'

    host_rows = "".join(
        f"<tr>{cell(h['host'])}{cell(h['status'], badge.get(h['status'], 'warn'))}"
        f"{cell(fmt_time(h['time']))}{cell(h['message'])}</tr>"
        for h in st["hosts"]) or '<tr><td colspan="4">none</td></tr>'

    return f"""<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta http-equiv="refresh" content="10">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>rpi-netboot status</title>
<style>
  body {{ font-family: -apple-system, system-ui, sans-serif; margin: 2rem; color: #222; background: #fafafa; }}
  h1 {{ font-size: 1.4rem; margin-bottom: 0.2rem; }}
  h2 {{ font-size: 1.05rem; margin-top: 1.8rem; }}
  p.sub {{ color: #666; margin-top: 0; }}
  table {{ border-collapse: collapse; min-width: 32rem; background: #fff; }}
  td, th {{ border: 1px solid #ddd; padding: 0.35rem 0.7rem; text-align: left; font-size: 0.92rem; }}
  th {{ background: #f0f0f0; }}
  td.ok {{ color: #116b2e; font-weight: 600; }}
  td.bad {{ color: #b3261e; font-weight: 600; }}
  td.warn {{ color: #8a5a00; font-weight: 600; }}
</style>
</head>
<body>
<h1>rpi-netboot status</h1>
<p class="sub">Read-only. Refreshes every 10 seconds. Updated {e(fmt_time(st['time']))}.</p>
<h2>Services</h2>
<table>{svc_rows}</table>
<h2>Content</h2>
<table>{content_rows}</table>
<h2>Open releases</h2>
<table><tr><th>Host</th><th>Release</th></tr>{rel_rows}</table>
<h2>Last installation status</h2>
<table><tr><th>Host</th><th>Status</th><th>Time</th><th>Message</th></tr>{host_rows}</table>
</body>
</html>
"""


def make_handler(http_root: Path, state: NetbootState, tftp_root: Path | None = None):
    http_root = http_root.resolve()

    class Handler(BaseHTTPRequestHandler):
        server_version = "rpi-netboot/1"

        def log_message(self, fmt, *args):  # to stdout -> journal
            sys.stdout.write("%s %s\n" % (self.address_string(), fmt % args))
            sys.stdout.flush()

        def send_text(self, code: int, text: str) -> None:
            body = text.encode()
            self.send_response(code)
            self.send_header("Content-Type", "text/plain; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def send_body(self, code: int, body: bytes, content_type: str) -> None:
            self.send_response(code)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self):
            url = urlparse(self.path)
            if url.path in ("/", "/index.html"):
                st = collect_status(http_root, state, tftp_root, int(time.time()))
                return self.send_body(HTTPStatus.OK, render_status_page(st).encode(),
                                      "text/html; charset=utf-8")
            if url.path == "/status.json":
                st = collect_status(http_root, state, tftp_root, int(time.time()))
                return self.send_body(HTTPStatus.OK, json.dumps(st, indent=2).encode(),
                                      "application/json")
            if url.path.startswith("/files/"):
                return self.serve_file(unquote(url.path[len("/files/"):]))
            query = {k: v[0] for k, v in parse_qs(url.query).items()}
            host = query.get("host", "")
            if url.path in ("/api/claim", "/api/report") and not HOSTNAME_RE.match(host):
                return self.send_text(HTTPStatus.BAD_REQUEST, "BAD_HOST\n")
            now = int(time.time())
            if url.path == "/api/claim":
                mac = query.get("mac", "").lower()
                if mac and not MAC_RE.match(mac):
                    return self.send_text(HTTPStatus.BAD_REQUEST, "BAD_MAC\n")
                ok, reason = state.claim(host, mac or "unknown", now)
                self.log_message("claim host=%s mac=%s -> %s", host, mac, reason)
                if ok:
                    return self.send_text(HTTPStatus.OK, "OK\n")
                return self.send_text(HTTPStatus.FORBIDDEN, "NOT_ARMED\n")
            if url.path == "/api/report":
                status = query.get("status", "")
                if status not in STATUSES:
                    return self.send_text(HTTPStatus.BAD_REQUEST, "BAD_STATUS\n")
                if state.report(host, status, query.get("msg", ""), now):
                    self.log_message("report host=%s status=%s", host, status)
                    return self.send_text(HTTPStatus.OK, "OK\n")
                return self.send_text(HTTPStatus.FORBIDDEN, "NOT_CLAIMED\n")
            return self.send_text(HTTPStatus.NOT_FOUND, "NOT_FOUND\n")

        def serve_file(self, rel: str) -> None:
            target = (http_root / rel).resolve()
            if http_root not in target.parents or not target.is_file():
                return self.send_text(HTTPStatus.NOT_FOUND, "NOT_FOUND\n")
            size = target.stat().st_size
            self.send_response(HTTPStatus.OK)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", str(size))
            self.end_headers()
            with target.open("rb") as fh:
                while chunk := fh.read(CHUNK):
                    self.wfile.write(chunk)

    return Handler


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--http-root", required=True, type=Path)
    parser.add_argument("--state", required=True, type=Path)
    parser.add_argument("--tftp-root", type=Path, default=None,
                        help="TFTP root, to show whether the installer is built")
    parser.add_argument("--bind", default="0.0.0.0")
    parser.add_argument("--port", type=int, default=8090)
    args = parser.parse_args()

    state = NetbootState(args.state)
    server = ThreadingHTTPServer((args.bind, args.port), make_handler(args.http_root, state, args.tftp_root))
    print(f"netboot-http listening on {args.bind}:{args.port}, root {args.http_root}", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
