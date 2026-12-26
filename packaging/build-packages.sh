#!/usr/bin/env bash
# Build ArgusTTL RPM, DEB, and pacman packages into dist/.
set -euo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
VER=1.0.0
mkdir -p "$ROOT/dist"
missing=()

if command -v rpmbuild >/dev/null 2>&1; then
    SRC=$(mktemp -d)
    trap 'rm -rf "$SRC"' EXIT
    cp "$ROOT/local-web-monitor/argusttl.sh" "$SRC/argusttl.sh"
    cp "$ROOT/local-web-monitor/lib/engine.py" "$SRC/engine.py"
    cp "$ROOT/local-web-monitor/notifiers/bark" "$SRC/bark"
    cp "$ROOT/local-web-monitor/notifiers/email" "$SRC/email"
    cp "$ROOT/icon.png" "$SRC/icon.png"
    cp "$ROOT/local-web-monitor/share/config.json.example" "$SRC/config.json.example"
    cp "$ROOT/local-web-monitor/share/argusttl.config.example" "$SRC/argusttl.config.example"
    cp "$ROOT/local-web-monitor/share/argusttl.conf" "$SRC/argusttl.conf"
    rpmbuild -bb "$ROOT/packaging/rpm/argusttl.spec" \
        --define "_sourcedir $SRC" \
        --define "_rpmdir $ROOT/dist" \
        --define "_builddir $SRC/build" \
        --define "_srcrpmdir $SRC" \
        --define "_specdir $ROOT/packaging/rpm"
    find "$ROOT/dist" -name "argusttl-${VER}*.rpm" -exec mv -t "$ROOT/dist" {} + 2>/dev/null || true
    find "$ROOT/dist" -type d -name noarch -o -name x86_64 | while read -r d; do
        find "$d" -name "*.rpm" -exec mv -t "$ROOT/dist" {} +
        rmdir "$d" 2>/dev/null || true
    done
    echo "Built RPM"
else
    missing+=("rpmbuild")
    echo "WARN: rpmbuild is missing; skipped RPM"
fi

if command -v dpkg-deb >/dev/null 2>&1; then
    bash "$ROOT/packaging/deb/build-deb.sh"
else
    missing+=("dpkg-deb")
    echo "WARN: dpkg-deb is missing; skipped DEB"
fi

if command -v makepkg >/dev/null 2>&1; then
    (
        cd "$ROOT/packaging/arch"
        ARGUSTTL_SRC="$ROOT" PKGDEST="$ROOT/dist" makepkg -f --noconfirm
    )
else
    missing+=("makepkg")
    echo "WARN: makepkg is missing; skipped pacman package"
fi

# Fallback noarch tarball so dist/ always has an inspectable package layout.
TAR="$ROOT/dist/argusttl-${VER}-linux.tar.gz"
STAGE=$(mktemp -d)
mkdir -p "$STAGE/usr/sbin" "$STAGE/usr/bin" "$STAGE/usr/lib/argusttl/notifiers" \
    "$STAGE/usr/share/argusttl" "$STAGE/usr/lib/tmpfiles.d" "$STAGE/etc/cron.d"
install -m 0755 "$ROOT/local-web-monitor/argusttl.sh" "$STAGE/usr/sbin/argusttl"
install -m 0755 "$ROOT/local-web-monitor/lib/engine.py" "$STAGE/usr/lib/argusttl/engine.py"
install -m 0755 "$ROOT/local-web-monitor/notifiers/bark" "$STAGE/usr/lib/argusttl/notifiers/bark"
install -m 0755 "$ROOT/local-web-monitor/notifiers/email" "$STAGE/usr/lib/argusttl/notifiers/email"
install -m 0644 "$ROOT/icon.png" "$STAGE/usr/share/argusttl/icon.png"
install -m 0644 "$ROOT/local-web-monitor/share/config.json.example" "$STAGE/usr/share/argusttl/config.json.example"
install -m 0644 "$ROOT/local-web-monitor/share/argusttl.config.example" "$STAGE/usr/share/argusttl/argusttl.config.example"
install -m 0644 "$ROOT/local-web-monitor/share/argusttl.conf" "$STAGE/usr/lib/tmpfiles.d/argusttl.conf"
ln -s /usr/sbin/argusttl "$STAGE/usr/bin/argusttl"
cat > "$STAGE/etc/cron.d/argusttl" <<'CRON'
SHELL=/bin/bash
PATH=/usr/sbin:/usr/bin:/sbin:/bin
MAILTO=""
* * * * * argusttl flock -n /run/lock/argusttl.lock timeout -k 50s 300s /usr/sbin/argusttl --quiet >/dev/null 2>&1
CRON
tar -C "$STAGE" -czf "$TAR" usr etc
rm -rf "$STAGE"
echo "Wrote $TAR"

if (( ${#missing[@]} )); then
    echo "Missing build tools: ${missing[*]}"
fi
