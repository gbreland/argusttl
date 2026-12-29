#!/usr/bin/env bash
# Install a testsites/*/health/config.json into /etc/argusttl/config.json.
set -euo pipefail
umask 077

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

(( EUID == 0 )) || die "Run with: sudo bash scripts/use-test-config.sh <site-name>"
(( $# == 1 )) || die "Usage: sudo bash scripts/use-test-config.sh <site-name>"

SITE="$1"
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
SITE_DIR="$ROOT/testsites/$SITE"
SITE_CFG="$SITE_DIR/health/argusttl.config"
GLOBAL_SRC="$SITE_DIR/health/config.json"
EXAMPLE="$ROOT/src/share/config.json.example"
DEST="/etc/argusttl/config.json"
TESTSITES="$ROOT/testsites"

[[ -d "$SITE_DIR" ]] || die "Unknown test site: $SITE"
if [[ -e "$SITE_CFG" ]]; then
    python3 - "$SITE_CFG" <<'PY' || exit 1
import json, pathlib, sys
path = pathlib.Path(sys.argv[1])
if path.is_symlink() or not path.is_file():
    print(f"WARN: Invalid config in {path}: not a regular file")
    raise SystemExit(1)
try:
    data = json.loads(path.read_text())
except json.JSONDecodeError as exc:
    print(f"WARN: Invalid config in {path}: invalid JSON at line {exc.lineno} column {exc.colno}: {exc.msg}")
    raise SystemExit(1)
if not isinstance(data, dict):
    print(f"WARN: Invalid config in {path}: root value must be an object")
    raise SystemExit(1)
urls = data.get("urls")
if not isinstance(urls, list) or not urls:
    print(f"WARN: Invalid config in {path}: urls must be a non-empty array")
    raise SystemExit(1)
PY
fi

if [[ -f "$GLOBAL_SRC" ]]; then
    SRC="$GLOBAL_SRC"
else
    SRC="$EXAMPLE"
fi

python3 - "$SRC" "$DEST" "$TESTSITES" "$EXAMPLE" <<'PY'
import json, pathlib, sys
src, dest, testsites, example = map(pathlib.Path, sys.argv[1:5])
if src.is_symlink() or not src.is_file():
    print(f"WARN: Invalid config in {src}: not a regular file")
    raise SystemExit(1)
try:
    data = json.loads(src.read_text())
except json.JSONDecodeError as exc:
    print(f"WARN: Invalid config in {src}: invalid JSON at line {exc.lineno} column {exc.colno}: {exc.msg}")
    raise SystemExit(1)
if not isinstance(data, dict):
    print(f"WARN: Invalid config in {src}: root value must be an object")
    raise SystemExit(1)
keys = []
old_hash = ""
if dest.exists():
    try:
        old = json.loads(dest.read_text())
        old_hash = old.get("health_hash") or ""
        for item in old.get("notifiers") or []:
            if isinstance(item, dict) and "bark" in item:
                for grp in item["bark"].get("device_groups") or []:
                    keys.extend(grp.get("device_keys") or [])
    except Exception:
        pass
if old_hash:
    data["health_hash"] = old_hash
if "search_paths" not in data or data.get("search_paths") in (["/var/www/html"], ["/var/www/html/"]):
    data["search_paths"] = [str(testsites)]
if keys:
    for item in data.get("notifiers") or []:
        if isinstance(item, dict) and "bark" in item:
            groups = item["bark"].get("device_groups") or [{"name": "DefaultGroup", "device_keys": []}]
            if groups:
                groups[0]["device_keys"] = keys
            item["bark"]["device_groups"] = groups
dest.parent.mkdir(parents=True, exist_ok=True)
dest.write_text(json.dumps(data, indent=4) + "\n")
print(f"Installed {src} -> {dest}")
PY

chown root:argusttl "$DEST" 2>/dev/null || chown root:root "$DEST"
chmod 0640 "$DEST"

if [[ ! -e /etc/cron.d/argusttl ]]; then
    echo "WARN: /etc/cron.d/argusttl is missing. Run sudo bash ./install.sh from the repo root first."
fi
if command -v systemctl >/dev/null 2>&1; then
    if ! systemctl is-active --quiet crond 2>/dev/null && ! systemctl is-active --quiet cron 2>/dev/null; then
        systemctl start crond 2>/dev/null || systemctl start cron 2>/dev/null || true
    fi
fi

echo
echo "sudo argusttl --list"
echo "sudo argusttl --check-only"
