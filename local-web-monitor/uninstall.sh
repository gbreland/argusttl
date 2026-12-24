#!/usr/bin/env bash
# Remove localwebmonitor installed by install.sh.
# Supported: Amazon Linux 2023 and compatible systemd/dnf-based distributions.
# Run: sudo bash ./uninstall.sh
set +x
set -euo pipefail
umask 077
export PATH=/usr/sbin:/usr/bin:/sbin:/bin:/usr/local/sbin:/usr/local/bin

NAME="localwebmonitor"
BIN_DIR="/usr/local/sbin"
TARGET="$BIN_DIR/$NAME"
BIN_LINK="/usr/local/bin/$NAME"
CONFIG_DIR="/etc/$NAME"
KEY_FILE="$CONFIG_DIR/bark-key"
STATE_ROOT="/var/lib/$NAME"
STATE_DIR="$STATE_ROOT/sites"
LOCK_FILE="$STATE_DIR/monitor.lock"
CRON_DIR="/etc/cron.d"
CRON_FILE="$CRON_DIR/$NAME"
assume_yes=0

usage() {
    cat <<'HELP'
Usage: sudo bash ./uninstall.sh [--yes]

Remove the localwebmonitor cron job, program, Bark key, outage state,
and dedicated service account.

Website health/localwebmonitor.url files are left in place.
System packages and crond are left in place.

  --yes     Do not prompt for confirmation.
  --help    Show this help.
HELP
}

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
say() { printf '%s\n' "$*"; }

while (( $# )); do
    case "$1" in
        --yes|-y) assume_yes=1 ;;
        --help|-h) usage; exit 0 ;;
        *) usage >&2; die "Unknown option: $1" ;;
    esac
    shift
done

(( EUID == 0 )) || die "Run with: sudo bash ./uninstall.sh"

remove_path() {
    local path="$1"
    if [[ -L "$path" ]]; then
        die "Refusing to remove unexpected symlink: $path"
    fi
    if [[ -e "$path" ]]; then
        rm -rf -- "$path"
        say "Removed $path"
    fi
}

account_is_dedicated() {
    local uid gid shell home
    getent passwd "$NAME" >/dev/null || return 1
    uid=$(id -u "$NAME")
    gid=$(id -g "$NAME")
    shell=$(getent passwd "$NAME" | awk -F: '{print $7}')
    home=$(getent passwd "$NAME" | awk -F: '{print $6}')
    [[ "$uid" != 0 && "$(id -gn "$NAME")" == "$NAME" ]] || return 1
    [[ "$shell" == /sbin/nologin || "$shell" == /usr/sbin/nologin || "$shell" == /bin/false ]] || return 1
    [[ ! -d "$home" || "$home" == "$STATE_ROOT" ]] || return 1
    [[ "$gid" == "$(getent group "$NAME" | awk -F: '{print $3}')" ]] || return 1
    return 0
}

say "This will remove:"
say "  $CRON_FILE"
say "  $TARGET"
say "  $BIN_LINK"
say "  $CONFIG_DIR"
say "  $STATE_ROOT"
say "  service account $NAME, if it is the dedicated monitor account"
say ""
say "Website health files, system packages, and crond will stay."
say ""

if (( ! assume_yes )); then
    [[ -t 0 ]] || die "Rerun with --yes in a non-interactive shell."
    read -r -p "Uninstall Local Web Monitor? [y/N]: " answer
    [[ "$answer" == [yY] || "$answer" == [yY][eE][sS] ]] || die "Uninstall cancelled."
fi

# Stop new cron runs before removing files or the service account.
if [[ -L "$CRON_FILE" ]]; then
    die "Refusing to remove unexpected symlink: $CRON_FILE"
fi
if [[ -e "$CRON_FILE" ]]; then
    [[ -f "$CRON_FILE" ]] || die "Unexpected non-regular cron file: $CRON_FILE"
    rm -f -- "$CRON_FILE"
    say "Removed $CRON_FILE"
fi

# Wait for a running check to finish, if the lock is present and usable.
if [[ -f "$LOCK_FILE" && ! -L "$LOCK_FILE" ]] && command -v flock >/dev/null 2>&1; then
    if exec 9>>"$LOCK_FILE"; then
        if ! flock -w 30 9; then
            say "WARNING: A monitoring run is still active. Continuing uninstall."
        fi
    fi
fi

if [[ -L "$TARGET" ]]; then
    die "Refusing to remove unexpected symlink: $TARGET"
fi
if [[ -e "$TARGET" ]]; then
    [[ -f "$TARGET" ]] || die "Unexpected non-regular program file: $TARGET"
    rm -f -- "$TARGET"
    say "Removed $TARGET"
fi
if [[ -L "$BIN_LINK" ]]; then
    rm -f -- "$BIN_LINK"
    say "Removed $BIN_LINK"
elif [[ -e "$BIN_LINK" ]]; then
    say "WARNING: Left $BIN_LINK in place because it is not the monitor symlink."
fi

# Remove leftover atomic-install temp files from a failed or interrupted install.
shopt -s nullglob
for leftover in "$BIN_DIR/.$NAME."* "$CRON_DIR/.$NAME."* "$CONFIG_DIR/.bark-key."*; do
    if [[ -L "$leftover" ]]; then
        die "Refusing to remove unexpected symlink: $leftover"
    fi
    rm -f -- "$leftover"
    say "Removed $leftover"
done
shopt -u nullglob

if [[ -L "$KEY_FILE" || ( -e "$KEY_FILE" && ! -f "$KEY_FILE" ) ]]; then
    die "Unexpected Bark key path: $KEY_FILE"
fi
if [[ -L "$CONFIG_DIR" || ( -e "$CONFIG_DIR" && ! -d "$CONFIG_DIR" ) ]]; then
    die "Unexpected config path: $CONFIG_DIR"
fi
if [[ -L "$STATE_ROOT" || ( -e "$STATE_ROOT" && ! -d "$STATE_ROOT" ) ]]; then
    die "Unexpected state path: $STATE_ROOT"
fi
remove_path "$CONFIG_DIR"
remove_path "$STATE_ROOT"

if getent passwd "$NAME" >/dev/null; then
    if account_is_dedicated; then
        userdel "$NAME"
        say "Removed service account: $NAME"
        if getent group "$NAME" >/dev/null; then
            groupdel "$NAME" || say "WARNING: Could not remove group $NAME"
        fi
    else
        say "WARNING: Left account $NAME in place because it does not match the dedicated monitor account."
    fi
fi

if [[ -e "$CRON_DIR/checkweb" ]]; then
    say "WARNING: Found $CRON_DIR/checkweb. Remove that old job separately if needed."
fi

say ""
say "Uninstall complete."
say "Website files named health/localwebmonitor.url were not removed."
