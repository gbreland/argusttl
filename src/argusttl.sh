#!/usr/bin/env bash
# Discover opt-in website health checks and send ArgusTTL notifications.
# Run once per minute via cron as a dedicated, unprivileged argusttl user.
set -u
set -o pipefail
umask 077
export LC_ALL=C

SERVICE_USER="argusttl"
CONFIG_FILE="${ARGUSTTL_CONFIG:-/etc/argusttl/config.json}"
STATE_DIR="${ARGUSTTL_STATE:-/var/lib/argusttl/sites}"
LOG_FILE="${ARGUSTTL_LOG:-/var/log/argusttl/argusttl.log}"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"

find_lib_dir() {
    local d
    for d in "$SCRIPT_DIR/lib" /usr/local/lib/argusttl /usr/lib/argusttl; do
        if [[ -f "$d/engine.py" ]]; then
            printf '%s' "$d"
            return 0
        fi
    done
    return 1
}

LIB_DIR="$(find_lib_dir || true)"
ENGINE="${LIB_DIR:-}/engine.py"

report() {
    printf '%s\n' "$*"
    logger -t argusttl -- "$*" || true
    if [[ -n "${LOG_FILE:-}" ]]; then
        mkdir -p -- "$(dirname -- "$LOG_FILE")" 2>/dev/null || true
        printf '%s\n' "$*" >> "$LOG_FILE" 2>/dev/null || true
    fi
}

usage() {
    echo "Usage: argusttl [--list | --check-only | --test-bark | --test-notify | --reset-state [NAME ...] | --init DIR | --hash VALUE | --quiet | --verbose | --help]"
    echo "Without options, discover and monitor every enabled site."
    echo "--init DIR copies a commented health/argusttl.config into DIR."
    echo "--reset-state clears last notification time so the next run can notify again."
    echo "Interactive runs show discovery warnings. Cron should use --quiet."
    echo "View logs: sudo journalctl -t argusttl -f"
}

need_engine() {
    if [[ ! -f "$ENGINE" ]]; then
        echo "ERROR: ArgusTTL engine is missing" >&2
        exit 2
    fi
}

is_help=0
is_hash=0
is_init=0
for arg in "$@"; do
    case "$arg" in
        --help|-h) is_help=1 ;;
        --hash) is_hash=1 ;;
        --init) is_init=1 ;;
    esac
done

if (( is_help )); then
    usage
    exit 0
fi

# --help, --hash, and --init may run without sudo. Other modes drop to the service account.
if (( ! is_hash && ! is_init )) && getent passwd "$SERVICE_USER" >/dev/null; then
    if [[ "$(id -un)" != "$SERVICE_USER" ]]; then
        if (( EUID == 0 )); then
            command -v runuser >/dev/null 2>&1 || {
                echo "ERROR: runuser is required to switch to $SERVICE_USER" >&2
                exit 2
            }
            self=$(readlink -f -- "$0" 2>/dev/null || printf '%s' "$0")
            exec runuser -u "$SERVICE_USER" -- env ARGUSTTL_CONFIG="$CONFIG_FILE" \
                ARGUSTTL_STATE="$STATE_DIR" ARGUSTTL_LOG="$LOG_FILE" \
                ARGUSTTL_LIB="$LIB_DIR" ARGUSTTL_NOTIFIERS_D="${ARGUSTTL_NOTIFIERS_D:-/etc/argusttl/notifiers.d}" \
                ARGUSTTL_SEARCH_ROOT="${ARGUSTTL_SEARCH_ROOT:-}" \
                "$self" "$@"
        fi
        printf 'Run with: sudo %s\n' "${0##*/}" >&2
        exit 2
    fi
fi

need_engine
export ARGUSTTL_CONFIG="$CONFIG_FILE"
export ARGUSTTL_STATE="$STATE_DIR"
export ARGUSTTL_LOG="$LOG_FILE"
export ARGUSTTL_LIB="${LIB_DIR:-/usr/local/lib/argusttl}"
export ARGUSTTL_NOTIFIERS_D="${ARGUSTTL_NOTIFIERS_D:-/etc/argusttl/notifiers.d}"

mode=""
quiet=0
for arg in "$@"; do
    case "$arg" in
        --list|--survey|--check-only|--test-bark|--test-notify|--reset-state|--hash|--init) mode="$arg" ;;
        --quiet) quiet=1 ;;
    esac
done

if [[ -z "$mode" || "$mode" == "--reset-state" ]]; then
    if ! mkdir -p -- "$STATE_DIR"; then
        report "ERROR: Cannot create state directory: $STATE_DIR"
        exit 2
    fi
    exec 9>"$STATE_DIR/monitor.lock" || { report "ERROR: Cannot open monitor lock"; exit 2; }
    if command -v flock >/dev/null 2>&1; then
        if ! flock -n 9; then
            report "WARN: Previous monitoring run still active; skipping overlapping run"
            exit 0
        fi
    fi
fi

exec python3 "$ENGINE" "$@"
