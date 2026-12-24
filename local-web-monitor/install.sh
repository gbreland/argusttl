#!/usr/bin/env bash
# Install or upgrade localwebmonitor from this Git checkout.
# Supported: Amazon Linux 2023 and compatible systemd/dnf-based distributions.
# Run: sudo bash ./install.sh
set +x
set -euo pipefail
umask 077
export PATH=/usr/sbin:/usr/bin:/sbin:/bin:/usr/local/sbin:/usr/local/bin

NAME="localwebmonitor"
PROJECT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
SOURCE="$PROJECT_DIR/$NAME.sh"
BIN_DIR="/usr/local/sbin"
TARGET="$BIN_DIR/$NAME"
CONFIG_DIR="/etc/$NAME"
CONFIG_FILE="$CONFIG_DIR/config"
KEY_FILE="$CONFIG_DIR/bark-key"
BIN_LINK="/usr/local/bin/$NAME"
STATE_ROOT="/var/lib/$NAME"
STATE_DIR="$STATE_ROOT/sites"
CRON_DIR="/etc/cron.d"
CRON_FILE="$CRON_DIR/$NAME"
rotate_key=0
test_bark=0
force_test_bark=0
key_tmp=""
bin_tmp=""
cron_tmp=""

usage() {
    cat <<'HELP'
Usage: sudo bash ./install.sh [--rotate-key] [--test-bark]

Install or update localwebmonitor and its once-per-minute cron job.
The first installation prompts for the Bark device key.
It then asks whether to send a recommended Bark test notification.
Reinstallations retain the existing key and outage state.

  --rotate-key  Prompt for a replacement Bark key and ask to test it.
  --test-bark   Send a Bark test notification during installation.
  --help        Show this help.
HELP
}

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
say() { printf '%s\n' "$*"; }
pause() {
    local prompt="$1"
    if [[ -t 0 ]]; then
        printf '%s' "$prompt"
        read -r -n 1 -s
        printf '\n'
    fi
}
cleanup() {
    if [[ -n "$key_tmp" ]]; then rm -f -- "$key_tmp"; fi
    if [[ -n "$bin_tmp" ]]; then rm -f -- "$bin_tmp"; fi
    if [[ -n "$cron_tmp" ]]; then rm -f -- "$cron_tmp"; fi
}
trap cleanup EXIT

while (( $# )); do
    case "$1" in
        --rotate-key) rotate_key=1 ;;
        --test-bark) test_bark=1; force_test_bark=1 ;;
        --help|-h) usage; exit 0 ;;
        *) usage >&2; die "Unknown option: $1" ;;
    esac
    shift
done

(( EUID == 0 )) || die "Run with: sudo bash ./install.sh"
[[ -f "$SOURCE" ]] || die "Missing $SOURCE; keep both scripts in the same directory."
bash -n "$SOURCE" || die "The monitor failed Bash syntax validation."
if grep -Eq '/etc/checkweb/|/var/lib/checkweb/|health/checkweb\.url' "$SOURCE"; then
    die "The monitor still uses the old checkweb names. Update localwebmonitor.sh before installing."
fi

default_search_path=""
default_search_depth=""
while IFS= read -r line; do
    case "$line" in
        DEFAULT_SEARCH_PATH=*)
            default_search_path="${line#DEFAULT_SEARCH_PATH=}"
            default_search_path="${default_search_path#\"}"
            default_search_path="${default_search_path%\"}"
            ;;
        DEFAULT_SEARCH_DEPTH=*)
            default_search_depth="${line#DEFAULT_SEARCH_DEPTH=}"
            ;;
    esac
done < "$SOURCE"
[[ "$default_search_path" == /* && "$default_search_depth" =~ ^(0|[1-9][0-9]?)$ ]] ||
    die "Could not read DEFAULT_SEARCH_PATH and DEFAULT_SEARCH_DEPTH from $SOURCE."

# Install ONLY missing dependencies. On AL2023, the preinstalled curl-minimal
# provides the required curl features; never try to replace it with full curl.
declare -A missing=()
require_command() {
    command -v "$1" >/dev/null 2>&1 || missing["$2"]=1
}
curl_package=curl
if [[ -r /etc/os-release ]] && grep -Eq '^ID="?amzn"?$' /etc/os-release; then
    curl_package=curl-minimal
fi
require_command curl "$curl_package"
require_command python3 python3
for command in flock logger runuser; do require_command "$command" util-linux; done
require_command crond cronie
require_command find findutils
require_command awk gawk
require_command hostname hostname
require_command useradd shadow-utils
require_command getent glibc-common
for command in install sha256sum date mktemp chown chmod mv rm env; do
    require_command "$command" coreutils
done
command -v systemctl >/dev/null 2>&1 || die "A systemd host with systemctl is required."
if (( ${#missing[@]} > 0 )); then
    say "Installing missing dependencies: ${!missing[*]}"
    command -v dnf >/dev/null 2>&1 || die "Install the listed dependencies manually and rerun."
    dnf install -y "${!missing[@]}"
fi
for command in curl python3 flock logger runuser crond find awk hostname useradd getent install sha256sum date mktemp chown chmod mv rm env; do
    command -v "$command" >/dev/null 2>&1 || die "Required command not available: $command"
done
say "Dependencies ready."

# Reuse an existing dedicated account, or create it. Never modify or delete
# an unrelated account or user group.
if ! getent passwd "$NAME" >/dev/null; then
    if getent group "$NAME" >/dev/null; then
        useradd --system --gid "$NAME" --home-dir "$STATE_ROOT" --no-create-home --shell /sbin/nologin "$NAME"
    else
        useradd --system --user-group --home-dir "$STATE_ROOT" --no-create-home --shell /sbin/nologin "$NAME"
    fi
    say "Created service account: $NAME"
else
    say "Using existing service account: $NAME"
fi
[[ "$(id -u "$NAME")" != 0 && "$(id -gn "$NAME")" == "$NAME" ]] ||
    die "Existing $NAME account must be non-root and have primary group $NAME."

# Root owns the parent directories, the script and the key. The monitor can
# read the key and can write only its own persistent state.
safe_directory() {
    local path="$1" owner="$2" group="$3" mode="$4"
    if [[ -L "$path" || ( -e "$path" && ! -d "$path" ) ]]; then
        die "Unexpected non-directory or symlink: $path"
    fi
    install -d -o "$owner" -g "$group" -m "$mode" -- "$path"
}
safe_directory "$CONFIG_DIR" root "$NAME" 0750
safe_directory "$STATE_ROOT" root "$NAME" 0750
# Cron changes to the account home before it runs the job. The default
# /home path does not exist for this no-home service account.
account_home=$(getent passwd "$NAME" | awk -F: '{print $6}')
if [[ ! -d "$account_home" ]]; then
    usermod -d "$STATE_ROOT" "$NAME"
    say "Set $NAME home to $STATE_ROOT so cron can start the monitor."
fi
safe_directory "$STATE_DIR" "$NAME" "$NAME" 0700
[[ -d "$BIN_DIR" && -d "$CRON_DIR" ]] || die "Expected system executable and cron directories not found."

if [[ -L "$CONFIG_FILE" || ( -e "$CONFIG_FILE" && ! -f "$CONFIG_FILE" ) ]]; then
    die "Unexpected non-regular config file: $CONFIG_FILE"
fi
if [[ ! -e "$CONFIG_FILE" ]]; then
    cat > "$CONFIG_FILE" <<CONFIG
# Local Web Monitor configuration.
# Changes apply on the next cron run. No restart is required.
# Environment variables with the same names override these values.

# Directories to search for health/localwebmonitor.url.
# Add another SEARCH_PATHS line for each directory search path.
# Example:
# SEARCH_PATHS="/var/www/html"
# SEARCH_PATHS="/var/www/devsite"
# SEARCH_PATHS="/var/www/prodsite"
SEARCH_PATHS="$default_search_path"

# Directory levels before health/: site/health = 1, site/source/health = 2
SEARCH_DEPTH=$default_search_depth

# Consecutive failed checks before the first DOWN notification
FAILURE_THRESHOLD=2

# Seconds between STILL DOWN reminders
REMINDER_SECONDS=3600

CONNECT_TIMEOUT=5
REQUEST_TIMEOUT=10
MAX_PARALLEL=8

# Expected health response body. Empty means check only the HTTP status.
EXPECTED_BODY=OK

BARK_URL=https://api.day.app/push
BARK_GROUP="Web Health"
CONFIG
fi
# Keep existing search paths, but refresh the help text so extra directories
# are added by repeating the SEARCH_PATHS line.
config_tmp=$(mktemp "$CONFIG_DIR/.config.XXXXXX")
python3 - "$CONFIG_FILE" "$config_tmp" <<'PY'
import pathlib, sys
src = pathlib.Path(sys.argv[1]).read_text()
help_lines = [
    "# Directories to search for health/localwebmonitor.url.",
    "# Add another SEARCH_PATHS line for each directory search path.",
    "# Example:",
    '# SEARCH_PATHS="/var/www/html"',
    '# SEARCH_PATHS="/var/www/devsite"',
    '# SEARCH_PATHS="/var/www/prodsite"',
]
out = []
inserted = False
for line in src.splitlines():
    stripped = line.strip()
    if stripped.startswith("#") and (
        "SEARCH_PATHS" in stripped
        or "Space-separated absolute directories" in stripped
        or "Space-seperated absolute directories" in stripped
        or stripped.startswith("# Directories to search")
        or stripped.startswith("# Add one SEARCH_PATHS")
        or stripped.startswith("# Add the SEARCH_PATHS")
        or stripped == "# Example:"
        or stripped.startswith('# SEARCH_PATHS=')
    ):
        continue
    if not inserted and stripped.startswith("SEARCH_PATHS="):
        out.extend(help_lines)
        inserted = True
    out.append(line)
if not inserted:
    out.extend([""] + help_lines + ['SEARCH_PATHS="/var/www/html"'])
pathlib.Path(sys.argv[2]).write_text("\n".join(out) + "\n")
PY
mv -fT -- "$config_tmp" "$CONFIG_FILE"
chown "root:$NAME" "$CONFIG_FILE"
chmod 0640 "$CONFIG_FILE"

if [[ -L "$KEY_FILE" || ( -e "$KEY_FILE" && ! -f "$KEY_FILE" ) ]]; then
    die "Unexpected non-regular Bark key file: $KEY_FILE"
fi
if [[ -f "$KEY_FILE" ]]; then
    chown "root:$NAME" "$KEY_FILE"
    chmod 0640 "$KEY_FILE"
fi

# Stage the executable in its destination directory, so publishing it is
# atomic and cron never executes a partially written script.
bin_tmp=$(mktemp "$BIN_DIR/.$NAME.XXXXXX")
install -o root -g root -m 0755 "$SOURCE" "$bin_tmp"

if (( rotate_key )) || [[ ! -s "$KEY_FILE" ]]; then
    [[ -t 0 ]] || die "A Bark key is required. Rerun in an interactive terminal."
    say "Bark Notification Setup"
    say "-----------------------"
    say "1. Open Bark on your iPhone."
    say "2. Enable notifications from the home screen if prompted."
    say "3. Copy one of the example push URLs containing your device key."
    say ""
    read -r -p "Paste your Bark URL or device key: " key
    printf '\n'
    key="${key#"${key%%[![:space:]]*}"}"
    key="${key%"${key##*[![:space:]]}"}"
    if [[ "$key" == *://* ]]; then
        # Bark example URLs look like https://api.day.app/DEVICE_KEY/...
        key="${key#*://}"
        key="${key#*/}"
        key="${key%%[/?#]*}"
    fi
    [[ -n "$key" && "$key" != *[[:space:]]* && "$key" != */* && "$key" != *://* ]] ||
        die "Enter a non-empty Bark URL or device key."

    key_tmp=$(mktemp "$CONFIG_DIR/.bark-key.XXXXXX")
    printf '%s\n' "$key" > "$key_tmp"
    unset key
    chown "root:$NAME" "$key_tmp"
    chmod 0640 "$key_tmp"
    candidate="$key_tmp"
    test_bark=1
else
    candidate="$KEY_FILE"
    say "Existing Bark key retained."
fi

# Test as the service account, not root. A failed new/rotated key never
# overwrites the old key or enables a new cron job.
if (( test_bark )); then
    if (( ! force_test_bark )); then
        [[ -t 0 ]] || die "A Bark test needs confirmation. Rerun with --test-bark or in an interactive terminal."
        while true; do
            read -r -p "Send a Bark test notification now? [Y/n]: " answer
            answer="${answer:-Y}"
            case "$answer" in
                [yY]|[yY][eE][sS]) break ;;
                [nN]|[nN][oO]) test_bark=0; break ;;
                *) say "Enter Y or N." ;;
            esac
        done
    fi
fi
if (( test_bark )); then
    say "Sending a Bark test notification..."
    if ! runuser -u "$NAME" -- env -i PATH="$PATH" BARK_KEY_FILE="$candidate" \
            BARK_TEST_REASON="Installation Complete Test Message" "$bin_tmp" --test-bark; then
        die "Bark test failed. No new key or monitor has been activated."
    fi
    say "Bark accepted the notification. Check your phone."
elif [[ -n "$key_tmp" ]]; then
    say "Skipped the Bark test notification."
fi

# Prepare the cron file. Names beginning with a dot are ignored by crond.
cron_tmp=$(mktemp "$CRON_DIR/.$NAME.XXXXXX")
cat > "$cron_tmp" <<'CRON'
# Managed by localwebmonitor/install.sh
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
MAILTO=""
* * * * * localwebmonitor /usr/local/sbin/localwebmonitor --quiet >/dev/null 2>&1
CRON
chown root:root "$cron_tmp"
chmod 0644 "$cron_tmp"

# Confirm cron is enabled before publishing the new schedule.
systemctl enable --now crond

if [[ -n "$key_tmp" ]]; then
    mv -fT -- "$key_tmp" "$KEY_FILE"
    key_tmp=""
fi
mv -fT -- "$bin_tmp" "$TARGET"
bin_tmp=""
mv -fT -- "$cron_tmp" "$CRON_FILE"
cron_tmp=""

if [[ -e "$BIN_LINK" && ! -L "$BIN_LINK" ]]; then
    die "Unexpected non-symlink command path: $BIN_LINK"
fi
ln -sfn -- "$TARGET" "$BIN_LINK"

# Preserve any earlier differently named installation; don't silently delete
# a cron job that might belong to another tool.
if [[ -e "$CRON_DIR/checkweb" ]]; then
    say "WARNING: Found $CRON_DIR/checkweb. If this is the old monitor, remove that job to avoid duplicates."
fi

say ""
say "Installed $TARGET"
say "Scheduled every minute: $CRON_FILE"
say ""
pause "Press any key to discover enabled websites: "
say ""
if ! "$TARGET" --list; then
    say "WARNING: Some website discovery failed. Review the paths and permissions above."
fi
say ""
pause "Press any key to continue: "
say ""
say "Installation complete. Existing outage state has been preserved."
say ""
say "Enable a site:"
say "  Create health/localwebmonitor.url in the site folder."
say "  Put the health-check URL on the first line. The page must return only an uppercase \"OK\" or an alert will be sent."
say ""
say "Discover enabled websites: sudo $NAME --list"
say "Check website health:      sudo $NAME --check-only"
say "Test Bark:                 sudo $NAME --test-bark"
say "View logs:                 sudo journalctl -t $NAME -f"
say ""
say "Settings: $CONFIG_FILE"
say "Bark key: $KEY_FILE"
say "Change the Bark key with: sudo bash ./install.sh --rotate-key"
say ""
say "By default, Local Web Monitor runs once per minute."
say "It searches $default_search_path for a health/ directory, no more than $default_search_depth levels deep."
say "A site is monitored only if its health/ directory contains localwebmonitor.url."
say "The first line of that file is the URL to check."
say ""
