#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
VER=1.0.0
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
PKG="$STAGE/argusttl_${VER}_all"
mkdir -p "$PKG/DEBIAN" \
    "$PKG/usr/sbin" "$PKG/usr/bin" \
    "$PKG/usr/lib/argusttl/notifiers" \
    "$PKG/usr/share/argusttl" \
    "$PKG/usr/lib/tmpfiles.d" \
    "$PKG/etc/cron.d"

install -m 0755 "$ROOT/local-web-monitor/argusttl.sh" "$PKG/usr/sbin/argusttl"
install -m 0755 "$ROOT/local-web-monitor/lib/engine.py" "$PKG/usr/lib/argusttl/engine.py"
install -m 0755 "$ROOT/local-web-monitor/notifiers/bark" "$PKG/usr/lib/argusttl/notifiers/bark"
install -m 0755 "$ROOT/local-web-monitor/notifiers/email" "$PKG/usr/lib/argusttl/notifiers/email"
install -m 0644 "$ROOT/icon.png" "$PKG/usr/share/argusttl/icon.png"
install -m 0644 "$ROOT/local-web-monitor/share/config.json.example" "$PKG/usr/share/argusttl/config.json.example"
install -m 0644 "$ROOT/local-web-monitor/share/argusttl.config.example" "$PKG/usr/share/argusttl/argusttl.config.example"
install -m 0644 "$ROOT/local-web-monitor/share/argusttl.conf" "$PKG/usr/lib/tmpfiles.d/argusttl.conf"
ln -s /usr/sbin/argusttl "$PKG/usr/bin/argusttl"
cat > "$PKG/etc/cron.d/argusttl" <<'CRON'
SHELL=/bin/bash
PATH=/usr/sbin:/usr/bin:/sbin:/bin
MAILTO=""
* * * * * argusttl flock -n /run/lock/argusttl.lock timeout -k 50s 300s /usr/sbin/argusttl --quiet >/dev/null 2>&1
CRON

cat > "$PKG/DEBIAN/control" <<EOF
Package: argusttl
Version: $VER
Section: admin
Priority: optional
Architecture: all
Depends: bash, curl, python3, cron, util-linux, findutils, gawk, coreutils, passwd
Maintainer: ArgusTTL <noreply@argusttl.com>
Description: Website health monitor with TTL checks and pluggable notifiers
EOF

cat > "$PKG/DEBIAN/postinst" <<'EOF'
#!/bin/sh
set -e
getent group argusttl >/dev/null || groupadd -r argusttl
getent passwd argusttl >/dev/null || useradd -r -g argusttl -d /var/lib/argusttl -s /usr/sbin/nologin argusttl
mkdir -p /etc/argusttl/notifiers.d /var/lib/argusttl/sites /var/log/argusttl
chown root:argusttl /etc/argusttl /etc/argusttl/notifiers.d /var/lib/argusttl /var/log/argusttl
chmod 0750 /etc/argusttl /etc/argusttl/notifiers.d /var/lib/argusttl /var/log/argusttl
chown argusttl:argusttl /var/lib/argusttl/sites
chmod 0700 /var/lib/argusttl/sites
if [ ! -f /etc/argusttl/config.json ]; then
  python3 - <<'PY'
import json, pathlib, secrets
src = pathlib.Path("/usr/share/argusttl/config.json.example")
data = json.loads(src.read_text())
data["health_hash"] = secrets.token_hex(32)
path = pathlib.Path("/etc/argusttl/config.json")
path.write_text(json.dumps(data, indent=4) + "\n")
PY
  chown root:argusttl /etc/argusttl/config.json
  chmod 0640 /etc/argusttl/config.json
fi
touch /run/lock/argusttl.lock
chown root:argusttl /run/lock/argusttl.lock
chmod 0660 /run/lock/argusttl.lock
systemd-tmpfiles --create /usr/lib/tmpfiles.d/argusttl.conf >/dev/null 2>&1 || true
systemctl enable --now cron >/dev/null 2>&1 || true
echo "Edit /etc/argusttl/config.json and add Bark device keys to DefaultGroup."
EOF
chmod 0755 "$PKG/DEBIAN/postinst"

cat > "$PKG/DEBIAN/prerm" <<'EOF'
#!/bin/sh
set -e
rm -f /etc/cron.d/argusttl
EOF
chmod 0755 "$PKG/DEBIAN/prerm"

cat > "$PKG/DEBIAN/postrm" <<'EOF'
#!/bin/sh
set -e
if [ "$1" = remove ] || [ "$1" = purge ]; then
  rm -rf /var/lib/argusttl /var/log/argusttl /run/lock/argusttl.lock
fi
EOF
chmod 0755 "$PKG/DEBIAN/postrm"

mkdir -p "$ROOT/dist"
dpkg-deb --build "$PKG" "$ROOT/dist/argusttl_${VER}_all.deb"
echo "Wrote $ROOT/dist/argusttl_${VER}_all.deb"
