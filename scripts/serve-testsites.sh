#!/usr/bin/env bash
# Serve testsites/ on 127.0.0.1 for ArgusTTL fixtures.
set -euo pipefail
PORT="${1:-8765}"
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "$ROOT"
exec python3 - "$ROOT/testsites" "$PORT" <<'PY'
import os, subprocess, sys, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

ROOT = Path(sys.argv[1]).resolve()
PORT = int(sys.argv[2])
ICON = Path(__file__).resolve().parents[1] / "icon.png" if False else ROOT.parent / "icon.png"


def send(handler, code, body=b"", headers=None):
    handler.send_response(code)
    for key, val in (headers or {}).items():
        handler.send_header(key, val)
    handler.send_header("Content-Length", str(len(body)))
    handler.end_headers()
    if handler.command != "HEAD":
        handler.wfile.write(body)


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        sys.stderr.write("%s - %s\n" % (self.address_string(), fmt % args))

    def do_HEAD(self):
        self.do_GET()

    def do_GET(self):
        parsed = urlparse(self.path)
        parts = [p for p in parsed.path.split("/") if p]
        qs = parse_qs(parsed.query)
        if len(parts) >= 2 and parts[-1] == "favicon.ico":
            data = ICON.read_bytes() if ICON.is_file() else b"\x00"
            send(self, 200, data, {"Content-Type": "image/x-icon"})
            return
        if not parts:
            send(self, 200, b"ArgusTTL testsites\n", {"Content-Type": "text/plain"})
            return
        site = parts[0]
        rest = parts[1:]
        if rest == ["health"] or rest[:1] == ["health"] and rest[-1] in {"ok", "mail", "db", "one", "two", "three", "u1", "u2", "u3", "u4", "u5", "u6", "check", "main"}:
            name = rest[-1] if len(rest) > 1 else "ok"
            self.handle_health(site, name, qs)
            return
        if rest == ["health", "slow"]:
            time.sleep(12)
            send(self, 200, b"OK\n", {"Content-Type": "text/plain"})
            return
        if rest == ["health", "hash"]:
            value = (qs.get("hash") or [""])[0]
            env = os.environ.copy()
            cmd = ["python3", str(ROOT.parent / "local-web-monitor/lib/engine.py"), "--hash", value]
            rc = subprocess.run(cmd, env=env).returncode
            if rc == 0:
                send(self, 200, b"OK\n", {"Content-Type": "text/plain"})
            else:
                send(self, 403, b"NO\n", {"Content-Type": "text/plain"})
            return
        send(self, 404, b"", {"Content-Type": "text/plain"})

    def handle_health(self, site, name, qs):
        failing = {
            "fail-body": (200, b"Failed to connect to DB\n"),
            "fail-404": (404, b""),
            "fail-302": (302, b""),
            "markdown-on": (500, b"down\n"),
            "unknown-device-group": (500, b"down\n"),
            "badge-disabled": (500, b"down\n"),
            "badge-max-severity": (500, b"down\n"),
            "badge-longest-outage": (500, b"down\n"),
            "critical-db": (500, b"down\n"),
            "icon-image-sound": (500, b"down\n"),
            "email-only": (500, b"down\n"),
            "custom-notifier": (500, b"down\n"),
            "bark-email-program": (500, b"down\n"),
            "hostname-override": (500, b"down\n"),
        }
        if site == "multi-url":
            if name == "two":
                send(self, 500, b"db down\n", {"Content-Type": "text/plain"})
                return
            send(self, 200, b"OK\n", {"Content-Type": "text/plain"})
            return
        if site in failing:
            code, body = failing[site]
            headers = {"Content-Type": "text/plain"}
            if code == 302:
                headers["Location"] = "/"
            send(self, code, body, headers)
            return
        send(self, 200, b"OK\n", {"Content-Type": "text/plain"})


httpd = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
print(f"Serving testsites on http://127.0.0.1:{PORT}/", flush=True)
httpd.serve_forever()
PY
