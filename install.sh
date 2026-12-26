#!/usr/bin/env bash
# Install or upgrade ArgusTTL from this Git checkout.
# Run: sudo bash ./install.sh
set +x
set -euo pipefail
umask 077
export PATH=/usr/sbin:/usr/bin:/sbin:/bin:/usr/local/sbin:/usr/local/bin

NAME="argusttl"
PROJECT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
SOURCE="$PROJECT_DIR/src/argusttl.sh"
ENGINE_SRC="$PROJECT_DIR/src/lib/engine.py"
NOTIFIER_SRC="$PROJECT_DIR/src/notifiers"
SHARE_DIR="$PROJECT_DIR/src/share"
BIN_DIR="/usr/local/sbin"
TARGET="$BIN_DIR/$NAME"
LIB_DIR="/usr/local/lib/argusttl"
CONFIG_DIR="/etc/$NAME"
CONFIG_FILE="$CONFIG_DIR/config.json"
NOTIFIERS_D="$CONFIG_DIR/notifiers.d"
BIN_LINK="/usr/local/bin/$NAME"
STATE_ROOT="/var/lib/$NAME"
STATE_DIR="$STATE_ROOT/sites"
LOG_DIR="/var/log/$NAME"
CRON_DIR="/etc/cron.d"
CRON_FILE="$CRON_DIR/$NAME"
TMPFILES="/usr/lib/tmpfiles.d/argusttl.conf"
LOCK_FILE="/run/lock/argusttl.lock"
rotate_key=0
test_bark=0
force_test_bark=0
bin_tmp=""
cron_tmp=""
have_flock=1

usage() {
    cat <<'HELP'
Usage: sudo bash ./install.sh [--rotate-key] [--test-bark]

Install or update ArgusTTL and its once-per-minute cron job.
The first installation prompts for Bark device keys until a blank line.
It then asks for optional email settings.

  --rotate-key  Replace DefaultGroup Bark keys and ask to test.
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
[[ -f "$SOURCE" ]] || die "Missing $SOURCE; keep the ArgusTTL files together."
[[ -f "$ENGINE_SRC" ]] || die "Missing $ENGINE_SRC"
bash -n "$SOURCE" || die "The monitor failed Bash syntax validation."

say "Checking dependencies..."
missing=()
for command in curl python3 logger runuser crond find awk hostname useradd getent install sha256sum date mktemp chown chmod mv rm env timeout systemctl; do
    command -v "$command" >/dev/null 2>&1 || missing+=("$command")
done
if (( ${#missing[@]} > 0 )); then
    printf 'ERROR: Missing required commands: %s\n' "${missing[*]}" >&2
    exit 1
fi
if ! command -v flock >/dev/null 2>&1; then
    have_flock=0
    printf '\033[31mWARN: The command "flock" is missing which might cause the cron to spawn multiple monitor processes. To fix this install flock and run the install.sh script again\033[0m\n'
fi
say "Dependencies ready."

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

safe_directory() {
    local path="$1" owner="$2" group="$3" mode="$4"
    if [[ -L "$path" || ( -e "$path" && ! -d "$path" ) ]]; then
        die "Unexpected non-directory or symlink: $path"
    fi
    install -d -o "$owner" -g "$group" -m "$mode" -- "$path"
}
safe_directory "$CONFIG_DIR" root "$NAME" 0750
safe_directory "$NOTIFIERS_D" root "$NAME" 0750
safe_directory "$STATE_ROOT" root "$NAME" 0750
safe_directory "$LIB_DIR" root root 0755
safe_directory "$LIB_DIR/notifiers" root root 0755
safe_directory "$LOG_DIR" root "$NAME" 0750
account_home=$(getent passwd "$NAME" | awk -F: '{print $6}')
if [[ ! -d "$account_home" ]]; then
    usermod -d "$STATE_ROOT" "$NAME"
    say "Set $NAME home to $STATE_ROOT so cron can start the monitor."
fi
safe_directory "$STATE_DIR" "$NAME" "$NAME" 0700
[[ -d "$BIN_DIR" && -d "$CRON_DIR" ]] || die "Expected system executable and cron directories not found."

EXAMPLE="$SHARE_DIR/config.json.example"
[[ -f "$EXAMPLE" ]] || die "Missing $EXAMPLE"

if [[ -L "$CONFIG_FILE" || ( -e "$CONFIG_FILE" && ! -f "$CONFIG_FILE" ) ]]; then
    die "Unexpected non-regular config file: $CONFIG_FILE"
fi

python3 - "$CONFIG_FILE" "$EXAMPLE" "$NAME" <<'PY'
import json, pathlib, secrets, sys
cfg_path, example_path, owner = map(pathlib.Path, sys.argv[1:4])
example_text = example_path.read_text()
try:
    draft = json.loads(example_text)
except json.JSONDecodeError as exc:
    print(f"WARN: Invalid config in {example_path}: invalid JSON at line {exc.lineno} column {exc.colno}: {exc.msg}", file=sys.stderr)
    raise SystemExit(1)
if cfg_path.exists():
    try:
        current = json.loads(cfg_path.read_text())
    except json.JSONDecodeError as exc:
        print(f"WARN: Invalid config in {cfg_path}: invalid JSON at line {exc.lineno} column {exc.colno}: {exc.msg}", file=sys.stderr)
        print("WARN: Existing config is invalid. Fix it before reinstall.", file=sys.stderr)
        raise SystemExit(1)
    if not isinstance(current, dict):
        print(f"WARN: Invalid config in {cfg_path}: root value must be an object", file=sys.stderr)
        raise SystemExit(1)
    for key in ("hostname", "search_paths", "health_hash", "notifiers"):
        if key in current:
            draft[key] = current[key]
else:
    current = {}
if not draft.get("health_hash"):
    draft["health_hash"] = secrets.token_hex(32)
cfg_path.write_text(json.dumps(draft, indent=4) + "\n")
print("config-written")
PY
chown "root:$NAME" "$CONFIG_FILE"
chmod 0640 "$CONFIG_FILE"

prompt_keys() {
    local keys=() key
    say "Bark Notification Setup"
    say "-----------------------"
    say "Paste Bark device keys one per line."
    say "Enter a blank line after at least one key."
    while true; do
        read -r -p "Bark device key (blank when done, at least one key required): " key
        key="${key#"${key%%[![:space:]]*}"}"
        key="${key%"${key##*[![:space:]]}"}"
        if [[ -z "$key" ]]; then
            if (( ${#keys[@]} == 0 )); then
                say "Enter at least one Bark device key before a blank line."
                continue
            fi
            break
        fi
        if [[ "$key" == *://* ]]; then
            key="${key#*://}"
            key="${key#*/}"
            key="${key%%[/?#]*}"
        fi
        [[ -n "$key" && "$key" != *[[:space:]]* ]] || { say "Enter a non-empty Bark device key."; continue; }
        keys+=("$key")
        unset key
    done
    python3 - "$CONFIG_FILE" "${keys[@]}" <<'PY'
import json, pathlib, sys
path = pathlib.Path(sys.argv[1])
keys = sys.argv[2:]
data = json.loads(path.read_text())
notifiers = data.get("notifiers") or []
found = False
for item in notifiers:
    if isinstance(item, dict) and "bark" in item:
        bark = item["bark"]
        bark["doc_url"] = "https://github.com/gbreland/argusttl/blob/main/docs/bark.md"
        bark["url"] = bark.get("url") or "https://api.day.app/push"
        bark["alert_level"] = bark.get("alert_level") or "active"
        bark["recovery_level"] = bark.get("recovery_level") or "passive"
        bark["default_icon"] = bark.get("default_icon") or "https://argusttl.com/icon.png"
        bark["badge_mode"] = bark.get("badge_mode") or "unhealthy_urls"
        groups = bark.get("device_groups") or []
        if not groups:
            groups = [{"name": "DefaultGroup", "device_keys": [], "badge_mode": "unhealthy_urls"}]
        groups[0]["name"] = groups[0].get("name") or "DefaultGroup"
        groups[0]["device_keys"] = keys
        bark["device_groups"] = groups
        found = True
        break
if not found:
    notifiers.insert(0, {"bark": {
        "doc_url": "https://github.com/gbreland/argusttl/blob/main/docs/bark.md",
        "url": "https://api.day.app/push",
        "alert_level": "active",
        "recovery_level": "passive",
        "default_icon": "https://argusttl.com/icon.png",
        "badge_mode": "unhealthy_urls",
        "device_groups": [{"name": "DefaultGroup", "device_keys": keys, "badge_mode": "unhealthy_urls"}],
    }})
    data["notifiers"] = notifiers
path.write_text(json.dumps(data, indent=4) + "\n")
PY
}

need_keys=$(python3 - "$CONFIG_FILE" <<'PY'
import json, pathlib, sys
data = json.loads(pathlib.Path(sys.argv[1]).read_text())
keys = []
for item in data.get("notifiers") or []:
    if isinstance(item, dict) and "bark" in item:
        for grp in (item["bark"].get("device_groups") or []):
            keys.extend(grp.get("device_keys") or [])
print("yes" if not keys else "no")
PY
)
if (( rotate_key )) || [[ "$need_keys" == yes ]]; then
    [[ -t 0 ]] || die "Bark keys are required. Rerun in an interactive terminal."
    prompt_keys
    test_bark=1
else
    say "Existing Bark keys retained."
fi

if [[ -t 0 ]]; then
    read -r -p "Email recipients (comma-separated, blank to skip): " email_to
    email_to="${email_to#"${email_to%%[![:space:]]*}"}"
    email_to="${email_to%"${email_to##*[![:space:]]}"}"
    if [[ -n "$email_to" ]]; then
        read -r -p "From address: " email_from
        email_from="${email_from:-argusttl@$(hostname)}"
        read -r -p "Use SMTP instead of local mail? [y/N]: " use_smtp
        smtp_host=""; smtp_port="587"; smtp_user=""; smtp_pass=""; smtp_tls="true"
        case "$use_smtp" in
            [yY]|[yY][eE][sS])
                read -r -p "SMTP host: " smtp_host
                read -r -p "SMTP port [587]: " smtp_port
                smtp_port="${smtp_port:-587}"
                read -r -p "SMTP user: " smtp_user
                read -r -s -p "SMTP password: " smtp_pass
                printf '\n'
                read -r -p "Use TLS? [Y/n]: " tls_ans
                case "${tls_ans:-Y}" in [nN]|[nN][oO]) smtp_tls="false" ;; esac
                ;;
        esac
        python3 - "$CONFIG_FILE" "$email_to" "$email_from" "$smtp_host" "$smtp_port" "$smtp_user" "$smtp_pass" "$smtp_tls" <<'PY'
import json, pathlib, sys
path = pathlib.Path(sys.argv[1])
to_raw, frm, host, port, user, password, tls = sys.argv[2:9]
to_list = [p.strip() for p in to_raw.split(",") if p.strip()]
data = json.loads(path.read_text())
email = {
    "doc_url": "https://github.com/gbreland/argusttl/blob/main/docs/email.md",
    "to": to_list,
    "from": frm,
}
if host:
    email["smtp_host"] = host
    email["smtp_port"] = int(port or 587)
    email["smtp_user"] = user
    email["smtp_password"] = password
    email["smtp_tls"] = tls != "false"
notifiers = data.get("notifiers") or []
found = False
for item in notifiers:
    if isinstance(item, dict) and "email" in item:
        item["email"] = email
        found = True
        break
if not found:
    notifiers.append({"email": email})
data["notifiers"] = notifiers
path.write_text(json.dumps(data, indent=4) + "\n")
PY
        unset smtp_pass email_to
    else
        python3 - "$CONFIG_FILE" <<'PY'
import json, pathlib, sys
path = pathlib.Path(sys.argv[1])
data = json.loads(path.read_text())
notifiers = data.get("notifiers") or []
found = False
for item in notifiers:
    if isinstance(item, dict) and "email" in item:
        item["email"] = {"doc_url": "https://github.com/gbreland/argusttl/blob/main/docs/email.md"}
        found = True
        break
if not found:
    notifiers.append({"email": {"doc_url": "https://github.com/gbreland/argusttl/blob/main/docs/email.md"}})
data["notifiers"] = notifiers
path.write_text(json.dumps(data, indent=4) + "\n")
PY
        say "Email notifier left blank."
    fi
fi

install -o root -g root -m 0755 "$ENGINE_SRC" "$LIB_DIR/engine.py"
install -o root -g root -m 0755 "$NOTIFIER_SRC/bark" "$LIB_DIR/notifiers/bark"
install -o root -g root -m 0755 "$NOTIFIER_SRC/email" "$LIB_DIR/notifiers/email"
install -o root -g root -m 0644 "$SHARE_DIR/argusttl.conf" "$TMPFILES"
if [[ -f "$PROJECT_DIR/icon.png" ]]; then
    install -d -o root -g root -m 0755 /usr/local/share/argusttl
    install -o root -g root -m 0644 "$PROJECT_DIR/icon.png" /usr/local/share/argusttl/icon.png
fi
install -d -o root -g root -m 0755 /run/lock
touch "$LOCK_FILE"
chown "root:$NAME" "$LOCK_FILE"
chmod 0660 "$LOCK_FILE"
command -v systemd-tmpfiles >/dev/null 2>&1 && systemd-tmpfiles --create "$TMPFILES" || true

bin_tmp=$(mktemp "$BIN_DIR/.$NAME.XXXXXX")
install -o root -g root -m 0755 "$SOURCE" "$bin_tmp"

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
    mv -fT -- "$bin_tmp" "$TARGET"
    bin_tmp=""
    ln -sfn -- "$TARGET" "$BIN_LINK"
    if ! runuser -u "$NAME" -- env -i PATH="$PATH" ARGUSTTL_CONFIG="$CONFIG_FILE" \
            ARGUSTTL_LIB="$LIB_DIR" ARGUSTTL_STATE="$STATE_DIR" ARGUSTTL_LOG="$LOG_DIR/argusttl.log" \
            "$TARGET" --test-bark; then
        die "Bark test failed. Fix the keys and rerun install."
    fi
    say "Bark accepted the notification. Check your phone."
fi

cron_tmp=$(mktemp "$CRON_DIR/.$NAME.XXXXXX")
if (( have_flock )); then
    cat > "$cron_tmp" <<'CRON'
# Managed by argusttl/install.sh
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
MAILTO=""
* * * * * argusttl flock -n /run/lock/argusttl.lock timeout -k 50s 300s /usr/local/sbin/argusttl --quiet >/dev/null 2>&1
CRON
else
    cat > "$cron_tmp" <<'CRON'
# Managed by argusttl/install.sh
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
MAILTO=""
* * * * * argusttl timeout -k 50s 300s /usr/local/sbin/argusttl --quiet >/dev/null 2>&1
CRON
fi
chown root:root "$cron_tmp"
chmod 0644 "$cron_tmp"
systemctl enable --now crond >/dev/null 2>&1 || systemctl enable --now cron >/dev/null 2>&1 || true

if [[ -n "$bin_tmp" ]]; then
    mv -fT -- "$bin_tmp" "$TARGET"
    bin_tmp=""
fi
mv -fT -- "$cron_tmp" "$CRON_FILE"
cron_tmp=""
if [[ -e "$BIN_LINK" && ! -L "$BIN_LINK" ]]; then
    die "Unexpected non-symlink command path: $BIN_LINK"
fi
ln -sfn -- "$TARGET" "$BIN_LINK"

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
say "Installation complete."
say ""
say "A site is monitored only when health/argusttl.config exists"
say "and each URL returns only uppercase OK within its TTL."
say ""
say "Discover enabled websites: sudo $NAME --list"
say "Check website health:      sudo $NAME --check-only"
say "Test Bark:                 sudo $NAME --test-bark"
say "Test all notifiers:        sudo $NAME --test-notify"
say "View logs:                 sudo journalctl -t $NAME -f"
say ""
say "Settings: $CONFIG_FILE"
say "Change Bark keys with: sudo bash ./install.sh --rotate-key"
say ""
