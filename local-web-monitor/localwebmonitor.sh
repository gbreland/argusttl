#!/usr/bin/env bash
# Discover opt-in website health checks and send Bark outage notifications.
# Run once per minute via cron as a dedicated, unprivileged localwebmonitor user.
# Requires Bash, curl, python3, findutils, coreutils and flock (util-linux).
set -u
set -o pipefail
umask 077
export LC_ALL=C

SERVICE_USER="localwebmonitor"
CONFIG_FILE="${CONFIG_FILE:-/etc/localwebmonitor/config}"

# Defaults. Environment variables override the config file.
# Count directory levels BEFORE health/: site/health = 1, site/source/health = 2.
# A health/ directly in a configured search root is also included (depth 0).
DEFAULT_SEARCH_PATH="/var/www/html"
DEFAULT_SEARCH_DEPTH=2
DEFAULT_FAILURE_THRESHOLD=2
DEFAULT_REMINDER_SECONDS=3600
DEFAULT_CONNECT_TIMEOUT=5
DEFAULT_REQUEST_TIMEOUT=10
DEFAULT_MAX_PARALLEL=8
DEFAULT_EXPECTED_BODY=OK
DEFAULT_BARK_URL="https://api.day.app/push"
DEFAULT_BARK_GROUP="Web Health"
BARK_KEY_FILE="${BARK_KEY_FILE:-/etc/localwebmonitor/bark-key}"
STATE_DIR="${STATE_DIR:-/var/lib/localwebmonitor/sites}"

report() {
    printf '%s\n' "$*"
    logger -t localwebmonitor -- "$*" || true
}

notify() {
    local title="$1" body="$2" url="${3:-}"
    # Read the device key directly from its file; do not expose it in a URL,
    # command-line argument, log or the website's public document root.
    if ! python3 - "$BARK_KEY_FILE" "$title" "$body" "$url" "$BARK_GROUP" <<'PY' |
import json, pathlib, sys
key = pathlib.Path(sys.argv[1]).read_text().strip()
if not key:
    raise SystemExit("Bark key file is empty")
payload = {"device_key": key, "title": sys.argv[2], "body": sys.argv[3],
           "group": sys.argv[5]}
if sys.argv[4]:
    payload["url"] = sys.argv[4]
print(json.dumps(payload))
PY
        curl -q --silent --show-error --fail --proto '=http,https' \
            --connect-timeout "$CONNECT_TIMEOUT" --max-time "$REQUEST_TIMEOUT" \
            -H 'Content-Type: application/json' --data-binary @- --url "$BARK_URL" |
        python3 -c 'import json,sys; sys.exit(0 if json.load(sys.stdin).get("code")==200 else 1)'
    then
        report "ERROR: Bark notification not accepted: $title"
        return 1
    fi
    report "Bark accepted: $title — $body"
}

usage() {
    echo "Usage: $0 [--list | --check-only | --test-bark | --quiet | --verbose | --help]"
    echo "Without options, discover and monitor every enabled site."
    echo "Interactive runs show discovery warnings. Cron should use --quiet."
    echo "View logs: sudo journalctl -t localwebmonitor -f"
}

# Run as the dedicated service account when it exists. Root drops privileges.
# Other users must use sudo so key, state, and discovery permissions stay consistent.
if [[ "${1:-}" != --help && "${1:-}" != -h ]] && getent passwd "$SERVICE_USER" >/dev/null; then
    if [[ "$(id -un)" != "$SERVICE_USER" ]]; then
        if (( EUID == 0 )); then
            command -v runuser >/dev/null 2>&1 || {
                echo "ERROR: runuser is required to switch to $SERVICE_USER" >&2
                exit 2
            }
            self=$(readlink -f -- "$0" 2>/dev/null || printf '%s' "$0")
            exec runuser -u "$SERVICE_USER" -- "$self" "$@"
        fi
        printf 'Run with: sudo %s\n' "${0##*/}" >&2
        exit 2
    fi
fi

load_config() {
    local file="$1" line key value
    [[ -e "$file" ]] || return 0
    if [[ -L "$file" || ! -f "$file" ]]; then
        report "ERROR: Invalid config file: $file"
        exit 2
    fi
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        [[ -z "$line" || "$line" == \#* ]] && continue
        if [[ "$line" != *=* ]]; then
            report "ERROR: Invalid config line in $file: $line"
            exit 2
        fi
        key="${line%%=*}"
        value="${line#*=}"
        key="${key%"${key##*[![:space:]]}"}"
        value="${value#"${value%%[![:space:]]*}"}"
        if [[ "$value" == \"*\" && "$value" == *\" ]]; then
            value="${value:1:${#value}-2}"
        elif [[ "$value" == \'*\' && "$value" == *\' ]]; then
            value="${value:1:${#value}-2}"
        fi
        case "$key" in
            SEARCH_PATHS)
                [[ -n "${LOCALWEBMONITOR_SEARCH_ROOT:-}" ]] && continue
                read -r -a extra_paths <<< "$value"
                SEARCH_PATHS+=("${extra_paths[@]}")
                ;;
            SEARCH_DEPTH|FAILURE_THRESHOLD|REMINDER_SECONDS|CONNECT_TIMEOUT|REQUEST_TIMEOUT|MAX_PARALLEL|EXPECTED_BODY|BARK_URL|BARK_GROUP)
                [[ -n "${!key+x}" ]] && continue
                printf -v "$key" '%s' "$value"
                ;;
            *)
                report "ERROR: Unknown config key in $file: $key"
                exit 2
                ;;
        esac
    done < "$file"
}

declare -a SEARCH_PATHS=()
load_config "$CONFIG_FILE"
if [[ -n "${LOCALWEBMONITOR_SEARCH_ROOT:-}" ]]; then
    SEARCH_PATHS=("$LOCALWEBMONITOR_SEARCH_ROOT")
elif (( ${#SEARCH_PATHS[@]} == 0 )); then
    SEARCH_PATHS=("$DEFAULT_SEARCH_PATH")
fi
SEARCH_DEPTH="${SEARCH_DEPTH:-$DEFAULT_SEARCH_DEPTH}"
FAILURE_THRESHOLD="${FAILURE_THRESHOLD:-$DEFAULT_FAILURE_THRESHOLD}"
REMINDER_SECONDS="${REMINDER_SECONDS:-$DEFAULT_REMINDER_SECONDS}"
CONNECT_TIMEOUT="${CONNECT_TIMEOUT:-$DEFAULT_CONNECT_TIMEOUT}"
REQUEST_TIMEOUT="${REQUEST_TIMEOUT:-$DEFAULT_REQUEST_TIMEOUT}"
MAX_PARALLEL="${MAX_PARALLEL:-$DEFAULT_MAX_PARALLEL}"
EXPECTED_BODY="${EXPECTED_BODY-$DEFAULT_EXPECTED_BODY}"
BARK_URL="${BARK_URL:-$DEFAULT_BARK_URL}"
BARK_GROUP="${BARK_GROUP:-$DEFAULT_BARK_GROUP}"

mode=""
quiet=0
verbose=0
while (( $# )); do
    case "$1" in
        --help|-h) usage; exit 0 ;;
        --list|--survey|--check-only|--test-bark)
            # --survey remains an alias for the same site discovery report.
            [[ -z "$mode" ]] || { usage >&2; exit 2; }
            mode="$1"
            ;;
        --quiet) quiet=1 ;;
        --verbose) verbose=1 ;;
        *) usage >&2; exit 2 ;;
    esac
    shift
done
if (( quiet && verbose )); then
    echo "ERROR: Use either --quiet or --verbose" >&2
    exit 2
fi

# Interactive diagnostics show discovery warnings. The minute cron uses --quiet.
show_warnings=0
if (( verbose )) || [[ "$mode" == --list || "$mode" == --survey || "$mode" == --check-only || "$mode" == --test-bark ]]; then
    show_warnings=1
elif (( ! quiet )) && [[ -t 1 || -t 2 ]]; then
    show_warnings=1
fi

if ! [[ "$SEARCH_DEPTH" =~ ^(0|[1-9][0-9]?)$ ]]; then
    report "ERROR: SEARCH_DEPTH must be an integer between 0 and 99"
    exit 2
fi
for setting in FAILURE_THRESHOLD REMINDER_SECONDS CONNECT_TIMEOUT REQUEST_TIMEOUT MAX_PARALLEL; do
    if ! [[ "${!setting}" =~ ^[1-9][0-9]{0,5}$ ]]; then
        report "ERROR: $setting must be a positive integer"
        exit 2
    fi
done

if [[ "$mode" == --test-bark ]]; then
    notify "Local Web Monitor: ${BARK_TEST_REASON:-Test Message}" \
        "Notifications from $(hostname) are working."
    exit $?
fi

# Normal cron invocations alone take the state lock. Diagnostics never
# change outage state, and no notification is sent by --list or --check-only.
if [[ -z "$mode" ]]; then
    if ! mkdir -p -- "$STATE_DIR"; then
        report "ERROR: Cannot create state directory: $STATE_DIR"
        exit 2
    fi
    exec 9>"$STATE_DIR/monitor.lock" || { report "ERROR: Cannot open monitor lock"; exit 2; }
    if ! flock -n 9; then
        report "WARN: Previous monitoring run still active; skipping overlapping run"
        exit 0
    fi
fi

tmp=$(mktemp -d) || { report "ERROR: Cannot create temporary directory"; exit 2; }
trap 'rm -rf -- "$tmp"' EXIT

# Read the manifest strictly as data, not shell code. Never follow redirects
# during checks. Use only trusted deployment folders; the monitor makes
# outbound requests to whatever HTTP(S) URLs are configured there.
read_manifest() {
    python3 - "$1" <<'PY'
import sys
from urllib.parse import urlsplit

def fail(reason):
    print(reason, file=sys.stderr)
    raise SystemExit(1)

try:
    with open(sys.argv[1], "rb") as f:
        raw = f.read(4097)
except OSError:
    fail("The file cannot be read")
if len(raw) > 4096:
    fail("The file is too large")
try:
    url = raw.decode("utf-8").strip()
except UnicodeError:
    fail("The file is not valid UTF-8 text")
if not url:
    fail("The file is empty")
if any(ord(ch) < 33 or ord(ch) > 126 for ch in url) or "\\" in url:
    fail("The first line is not a single URL")
parts = urlsplit(url)
if parts.scheme not in ("http", "https"):
    fail("The URL must start with http:// or https://")
if not parts.hostname:
    fail("The URL has no host name")
if parts.username is not None or parts.password is not None:
    fail("The URL must not contain a username or password")
if "#" in url:
    fail("The URL must not contain a fragment")
try:
    port = parts.port
except ValueError:
    fail("The URL has an invalid port")
if port == 0:
    fail("The URL has an invalid port")
print(url + "\t" + parts.netloc)
PY
}

# If the file has a host/path but no scheme, suggest the same value with https://.
suggest_https_url() {
    python3 - "$1" <<'PY'
import sys
from urllib.parse import urlsplit

try:
    with open(sys.argv[1], "rb") as f:
        raw = f.read(4097)
    if len(raw) > 4096:
        raise SystemExit(1)
    value = raw.decode("utf-8").strip()
except (OSError, UnicodeError):
    raise SystemExit(1)
if not value or "://" in value or value.startswith("//"):
    raise SystemExit(1)
if any(ord(ch) < 33 or ord(ch) > 126 for ch in value) or "\\" in value:
    raise SystemExit(1)
candidate = "https://" + value
parts = urlsplit(candidate)
if parts.scheme != "https" or not parts.hostname:
    raise SystemExit(1)
if parts.username is not None or parts.password is not None or "#" in candidate:
    raise SystemExit(1)
try:
    port = parts.port
except ValueError:
    raise SystemExit(1)
if port == 0:
    raise SystemExit(1)
print(candidate)
PY
}

shell_quote() {
    printf "'%s'" "${1//\'/\'\\\'\'}"
}

short_url() {
    local value="$1" max=72
    if (( ${#value} > max )); then
        printf '%s...' "${value:0:max-3}"
    else
        printf '%s' "$value"
    fi
}

print_url_file_command() {
    printf '%s  Create Health URL file: printf '"'"'%%s\\n'"'"' %s > %s\n' \
        "${survey_pad:-}" \
        "$(shell_quote 'https://YOUR-HOST/health')" \
        "$(shell_quote "$1")"
}

print_change_url_command() {
    local url="${2:-https://YOUR-REAL-HOST/health}"
    printf '%s  Change Health URL file: printf '"'"'%%s\\n'"'"' %s > %s\n' \
        "${survey_pad:-}" \
        "$(shell_quote "$url")" \
        "$(shell_quote "$1")"
}

is_placeholder_url() {
    [[ "$1" == "https://YOUR-HOST/health" || "$1" == "http://YOUR-HOST/health" ||
       "$1" == "https://YOUR-HOST/health/" || "$1" == "http://YOUR-HOST/health/" ]]
}

# Site name is the host from the URL in localwebmonitor.url.
# Example: https://3.209.75.205/av/health/ → 3.209.75.205
site_name_from_url() {
    local url="$1" host
    host="${url#*://}"
    host="${host%%/*}"
    host="${host%%:*}"
    printf '%s' "$host"
}

one_line_text() {
    python3 - "$1" <<'PY'
import pathlib, sys
path = pathlib.Path(sys.argv[1])
if not path.is_file():
    raise SystemExit(0)
raw = path.read_bytes()[:4096]
text = " ".join(raw.decode("utf-8", "replace").split())
if len(text) > 200:
    text = text[:197] + "..."
print(text)
PY
}

use_color=0
if [[ -t 1 && -z "${NO_COLOR:-}" && "${TERM:-}" != dumb ]]; then
    use_color=1
fi

print_status() {
    local kind="$1" text="$2"
    local pad="${survey_pad:-}"
    if (( ! use_color )); then
        printf '%s%s\n' "$pad" "$text"
        return
    fi
    case "$kind" in
        good) printf '%s\033[32m%s\033[0m\n' "$pad" "$text" ;;
        warn) printf '%s\033[33m%s\033[0m\n' "$pad" "$text" ;;
        bad)  printf '%s\033[31m%s\033[0m\n' "$pad" "$text" ;;
        *)    printf '%s%s\n' "$pad" "$text" ;;
    esac
}

probe() {
    local url="$1" out="$2" code seconds rc body
    local metrics
    metrics=$(curl -q --silent --show-error --proto '=http,https' \
        --connect-timeout "$CONNECT_TIMEOUT" --max-time "$REQUEST_TIMEOUT" \
        --max-filesize 65536 -H 'Cache-Control: no-cache' \
        -o "$out" -w '%{http_code} %{time_total}' --url "$url" 2>"$out.err")
    rc=$?
    read -r code seconds <<< "$metrics"
    duration=$(awk -v t="${seconds:-0}" 'BEGIN {printf "%.0f", t*1000}')
    probe_code="${code:-000}"
    body=$(one_line_text "$out")
    if [[ -n "$body" ]]; then
        probe_detail="$body"
    else
        probe_detail="$probe_code"
    fi
    if (( rc != 0 )); then
        reason="curl error $rc (HTTP ${code:-000})"
        notify_reason="The health check request failed."
        return 1
    elif [[ "$code" != 200 ]]; then
        reason="HTTP $code"
        notify_reason="Page returned HTTP $code."
        return 1
    elif [[ -n "$EXPECTED_BODY" ]] && ! python3 - "$out" "$EXPECTED_BODY" <<'PY'
import pathlib, sys
sys.exit(0 if pathlib.Path(sys.argv[1]).read_bytes().rstrip(b"\r\n")==sys.argv[2].encode() else 1)
PY
    then
        reason="HTTP 200 but response body did not match"
        notify_reason="Page responded but did not return \"OK\"."
        return 1
    fi
    reason="HTTP 200, healthy"
    notify_reason="Page returned OK."
}

survey_one_site() {
    local site="$1" health_dir manifest url reason
    local -a health_dirs=()

    found_site=1
    printf '\n'
    printf '%s============================================================\n' "$survey_pad"
    printf '%s%s\n' "$survey_pad" "$site"

    if [[ ! -r "$site" || ! -x "$site" ]]; then
        print_status bad 'Status: directory is not readable'
        return
    fi

    while IFS= read -r -d '' health_dir; do
        local other keep=1
        for other in "${sites[@]}"; do
            [[ "$other" == "$site" || "$other" != "$site"/* ]] && continue
            if [[ "$health_dir" == "$other" || "$health_dir" == "$other"/* ]]; then
                keep=0
                break
            fi
        done
        (( keep )) && health_dirs+=("$health_dir")
    done < <(find -P "$site" -maxdepth "$SEARCH_DEPTH" \
        \( -type d \( ! -readable -o ! -executable \) -prune \) -o \
        \( -type d -name health -print0 \) 2>/dev/null)

    if (( ${#health_dirs[@]} == 0 )); then
        print_status bad 'Status: no health/ directory, no localwebmonitor.url file'
        printf '%s  Create health directory: mkdir -p %s\n' "$survey_pad" "$(shell_quote "$site/health")"
        print_url_file_command "$site/health/localwebmonitor.url"
        return
    fi

    for health_dir in "${health_dirs[@]}"; do
        manifest="$health_dir/localwebmonitor.url"
        if [[ ! -e "$manifest" ]]; then
            print_status warn 'Status: health/ exists, localwebmonitor.url missing'
            print_url_file_command "$manifest"
        elif [[ ! -f "$manifest" || -L "$manifest" ]]; then
            print_status warn 'Status: health/ exists, localwebmonitor.url is not a regular file'
            print_url_file_command "$manifest"
        elif url=$(read_manifest "$manifest" 2>"$tmp/manifest-error"); then
            url="${url%%$'\t'*}"
            if is_placeholder_url "$url"; then
                print_status warn 'Status: health/ exists, localwebmonitor.url exists, placeholder URL'
                printf '%sURL: %s\n' "$survey_pad" "$url"
                print_change_url_command "$manifest"
            else
                if probe "$url" "$tmp/survey-body"; then
                    print_status good 'Status: health/ exists, localwebmonitor.url exists, valid URL, check returned OK'
                else
                    print_status bad 'Status: health/ exists, localwebmonitor.url exists, valid URL, check did not return OK'
                    if [[ "$reason" == "HTTP 200 but response body did not match" ]]; then
                        printf '%sProblem: The page responded but did not return "OK"\n' "$survey_pad"
                    else
                        printf '%sProblem: %s\n' "$survey_pad" "$reason"
                    fi
                fi
                printf '%sURL: %s\n' "$survey_pad" "$(short_url "$url")"
                printf '%s  Check site: curl -fsS --max-time %s --url %s\n' \
                    "$survey_pad" "$REQUEST_TIMEOUT" "$(shell_quote "$url")"
            fi
        else
            reason=$(tr '\n' ' ' < "$tmp/manifest-error")
            reason="${reason%"${reason##*[![:space:]]}"}"
            [[ -n "$reason" ]] || reason="No valid URL was found"
            print_status warn 'Status: health/ exists, localwebmonitor.url exists, URL is not valid'
            printf '%sProblem: %s\n' "$survey_pad" "$reason"
            if suggested=$(suggest_https_url "$manifest"); then
                printf '%sSuggestion: add https:// to the URL.\n' "$survey_pad"
                print_change_url_command "$manifest" "$suggested"
            else
                print_url_file_command "$manifest"
            fi
        fi
    done
}

# Type 1: health/ only at the search-path root → that root is the only site.
# Type 2: no health/ at the root → each child directory is a site.
# Type 3: health/ at the root and below it → root plus each child directory.
search_path_sites() {
    local root="$1" child nested=0
    local -n _sites="$2"
    _sites=()

    if [[ -d "$root/health" && ! -L "$root/health" ]]; then
        if find -P "$root" -mindepth 2 -maxdepth "$((SEARCH_DEPTH + 1))" \
                \( -type d \( ! -readable -o ! -executable \) -prune \) -o \
                \( -type d -name health -print -quit \) 2>/dev/null | grep -q .; then
            nested=1
        fi
        if (( ! nested )); then
            _sites=("$root")
            return
        fi
        _sites+=("$root")
    fi

    while IFS= read -r -d '' child; do
        [[ "$child" == "$root/health" ]] && continue
        _sites+=("$child")
    done < <(find -P "$root" -mindepth 1 -maxdepth 1 -type d -print0 2>/dev/null | sort -z)
}

survey_sites() {
    local root site skipped
    local found_site=0
    local -a sites=()

    survey_pad="  "
    printf 'Site survey\n'
    printf 'Search depth: %s\n' "$SEARCH_DEPTH"
    for root in "${SEARCH_PATHS[@]}"; do
        root="${root%/}"
        printf '\n'
        printf '============================================================\n'
        printf 'Search path: %s\n' "$root"
        printf '============================================================\n'
        if [[ "$root" != /* || ! -d "$root" ]]; then
            print_status bad "WARN: SEARCH_PATHS directory does not exist: $root"
            printf '%sCorrect SEARCH_PATHS in /etc/localwebmonitor/config.\n' "$survey_pad"
            logger -t localwebmonitor -- "WARN: SEARCH_PATHS directory does not exist: $root" || true
            continue
        fi
        if [[ ! -r "$root" || ! -x "$root" ]]; then
            print_status bad "WARN: SEARCH_PATHS directory is not readable: $root"
            logger -t localwebmonitor -- "WARN: SEARCH_PATHS directory is not readable: $root" || true
            continue
        fi
        while IFS= read -r -d '' skipped; do
            [[ -n "$skipped" ]] && printf '%sWARN: Skipping unreadable directory: %s\n' "$survey_pad" "$skipped"
        done < <(find -P "$root" -mindepth 1 -maxdepth "$((SEARCH_DEPTH + 2))" \
            -type d \( ! -readable -o ! -executable \) -print -prune 2>/dev/null)

        search_path_sites "$root" sites
        for site in "${sites[@]}"; do
            survey_one_site "$site"
        done
    done
    survey_pad=""

    if (( ! found_site )); then
        printf '\nNo site directories were found in the search path.\n'
    fi
}

if [[ "$mode" == --list || "$mode" == --survey ]]; then
    survey_sites
    exit 0
fi

declare -a urls=() hosts=() names=() manifests=() ids=()
declare -A seen=()
discovery_error=0

for root in "${SEARCH_PATHS[@]}"; do
    if [[ "$root" != /* || ! -d "$root" ]]; then
        report "WARN: SEARCH_PATHS directory does not exist: $root"
        discovery_error=1
        continue
    fi
    # Manifest depth is the number of parent directories + health + filename.
    # Do not follow directory symlinks; add their real targets as search roots.
    # Skip directories this unprivileged account cannot enter, such as private
    # backup folders. Those are not website health paths.
    # Keep GNU find global options before tests; otherwise find writes warnings.
    maxdepth=$((SEARCH_DEPTH + 2))
    : > "$tmp/skipped"
    : > "$tmp/find-errors"
    find_failed=0
    if ! find -P "$root" -mindepth 1 -maxdepth "$maxdepth" \
            -type d \( ! -readable -o ! -executable \) -print -prune \
            > "$tmp/skipped" 2>>"$tmp/find-errors"; then
        find_failed=1
    fi
    if ! find -P "$root" -maxdepth "$maxdepth" \
            \( -type d \( ! -readable -o ! -executable \) -prune \) -o \
            \( -type f -name localwebmonitor.url -path '*/health/localwebmonitor.url' -print0 \) \
            > "$tmp/discovery" 2>>"$tmp/find-errors"; then
        find_failed=1
    fi
    if (( show_warnings )); then
        while IFS= read -r line; do
            [[ -n "$line" ]] && report "WARN: Skipping unreadable directory: $line"
        done < "$tmp/skipped"
    fi
    if (( find_failed )) || [[ -s "$tmp/find-errors" ]]; then
        other_find_error=0
        saw_find_error=0
        while IFS= read -r line; do
            [[ -z "$line" ]] && continue
            saw_find_error=1
            if [[ "$line" == *'Permission denied'* || "$line" == find:\ warning:* ]]; then
                if (( show_warnings )); then
                    report "WARN: $line"
                fi
            else
                report "$line"
                other_find_error=1
            fi
        done < "$tmp/find-errors"
        if (( other_find_error )) || (( find_failed && ! saw_find_error )); then
            report "ERROR: Incomplete discovery in $root"
            discovery_error=1
        fi
    fi
    # Help unfinished setups: a health/ directory is an opt-in attempt.
    health_maxdepth=$((SEARCH_DEPTH + 1))
    if ! find -P "$root" -maxdepth "$health_maxdepth" \
            \( -type d \( ! -readable -o ! -executable \) -prune \) -o \
            \( -type d -name health -print0 \) \
            > "$tmp/health-dirs" 2>>"$tmp/find-errors"; then
        :
    fi
    while IFS= read -r -d '' health_dir; do
        manifest="$health_dir/localwebmonitor.url"
        if [[ ! -e "$manifest" ]]; then
            if (( show_warnings )); then
                report "WARN: Found health directory $health_dir but no localwebmonitor.url file. Create that file and put the health-check URL on the first line."
            fi
        elif [[ ! -f "$manifest" || -L "$manifest" ]]; then
            if (( show_warnings )); then
                report "WARN: $manifest exists but is not a regular file. Replace it with a file that contains the health-check URL on the first line."
            fi
        fi
    done < "$tmp/health-dirs"
    while IFS= read -r -d '' manifest; do
        if ! parsed=$(read_manifest "$manifest" 2>"$tmp/manifest-error"); then
            reason=$(tr '\n' ' ' < "$tmp/manifest-error")
            reason="${reason%"${reason##*[![:space:]]}"}"
            [[ -n "$reason" ]] || reason="No valid URL was found"
            if (( show_warnings )); then
                if suggested=$(suggest_https_url "$manifest"); then
                    report "WARN: Found $manifest but no valid URL. ${reason}. Add https:// so the URL is ${suggested}."
                else
                    report "WARN: Found $manifest but no valid URL. ${reason}. Put one http or https URL on the first line."
                fi
            fi
            continue
        fi
        IFS=$'\t' read -r url host <<< "$parsed"
        if is_placeholder_url "$url"; then
            if (( show_warnings )); then
                report "WARN: Found $manifest but the URL is still the placeholder https://YOUR-HOST/health. Replace it with the real health-check URL."
            fi
            continue
        fi
        if ! sum=$(printf '%s' "$url" | sha256sum); then
            report "ERROR: Cannot calculate URL identity: $url"
            discovery_error=1
            continue
        fi
        id="${sum%% *}"
        if [[ -n "${seen[$id]+yes}" ]]; then continue; fi
        seen[$id]=1
        urls+=("$url")
        hosts+=("$host")
        names+=("$(site_name_from_url "$url")")
        manifests+=("$manifest")
        ids+=("$id")
    done < "$tmp/discovery"
done

count="${#urls[@]}"
if (( count == 0 )); then
    # Quiet cron stays silent except for this case. An empty monitor is
    # otherwise indistinguishable from a service that is not running.
    report "WARN: No enabled websites found. Create health/localwebmonitor.url or run localwebmonitor --list to debug."
    (( discovery_error )) && exit 2
    exit 0
fi

save_state() {
    local file="$1" data="$2" staging
    staging=$(mktemp "$STATE_DIR/state.XXXXXX") || return 1
    if ! printf '%s\n' "$data" > "$staging" || ! mv -f -- "$staging" "$file"; then
        rm -f -- "$staging"
        return 1
    fi
}

check_site() {
    # This runs in a background subshell; the parent owns the temp directory.
    trap - EXIT
    local i="$1" url="${urls[$1]}" host="${hosts[$1]}" id="${ids[$1]}"
    local name="${names[$1]}"
    local reason="" duration=0 healthy=0
    local notify_reason="" probe_code="" probe_detail=""
    if probe "$url" "$tmp/body-$id"; then healthy=1; fi

    if [[ "$mode" == --check-only ]]; then
        if (( healthy )); then
            printf 'OK   %s — %s (%s ms)\n' "$url" "$reason" "$duration"
            return 0
        else
            printf 'FAIL %s — %s (%s ms)\n' "$url" "$reason" "$duration"
            return 1
        fi
    fi

    # Independent state for each exact URL. Preserve it across reboots.
    # Do not delete state when a site disappears temporarily during deployment.
    local state="$STATE_DIR/$id.state"
    local failures=0 first_failure=0 down=0 last_alert=0 extra=""
    local now minutes result=0
    if [[ -f "$state" ]]; then
        if ! read -r failures first_failure down last_alert extra < "$state" ||
           ! [[ "$failures" =~ ^(0|[1-9][0-9]{0,5})$ &&
                "$first_failure" =~ ^(0|[1-9][0-9]{0,11})$ &&
                "$down" =~ ^[01]$ && "$last_alert" =~ ^(0|[1-9][0-9]{0,11})$ &&
                -z "$extra" ]]; then
            report "ERROR: Invalid state file for $url: $state"
            return 2
        fi
    fi
    now=$(date +%s)
    if (( healthy )); then
        failures=0
        if (( down )); then
            minutes=$(( (now - first_failure) / 60 ))
            if (( minutes < 0 )); then minutes=0; fi
            if notify "$name RECOVERED" "$(printf 'Healthy again after approximately %s min.\n%s' "$minutes" "$probe_detail")" "$url"; then
                down=0; first_failure=0; last_alert=0
            else
                # Retain pending recovery and retry at the next healthy check.
                result=2
            fi
        else
            first_failure=0; last_alert=0
        fi
    else
        if (( failures == 0 && ! down )); then first_failure=$now; fi
        if (( failures < FAILURE_THRESHOLD )); then failures=$((failures + 1)); fi
        report "FAIL: $url — $reason (consecutive failures: $failures)"
        if (( failures >= FAILURE_THRESHOLD || down )); then
            down=1
            if (( last_alert == 0 )); then
                if notify "$name DOWN" "$(printf '%s\n%s' "$notify_reason" "$probe_detail")" "$url"; then
                    last_alert=$(date +%s)
                fi
            elif (( now - last_alert >= REMINDER_SECONDS || now < last_alert )); then
                minutes=$(( (now - first_failure) / 60 ))
                if (( minutes < 0 )); then minutes=0; fi
                if notify "$name STILL DOWN" "$(printf 'Down approximately %s min.\n%s' "$minutes" "$probe_detail")" "$url"; then
                    last_alert=$(date +%s)
                fi
            fi
        fi
        result=1
    fi
    if ! save_state "$state" "$failures $first_failure $down $last_alert"; then
        report "ERROR: Cannot persist state for $url"
        return 2
    fi
    return "$result"
}

# Check independent sites in parallel, limiting concurrent requests. Waiting
# for a batch avoids one failing/slow site blocking all the other checks.
result=0
if (( discovery_error )); then result=2; fi
pids=()
wait_batch() {
    local pid rc
    for pid in "${pids[@]}"; do
        wait "$pid"; rc=$?
        if (( rc > result )); then result=$rc; fi
    done
    pids=()
}
for ((i=0; i<count; i++)); do
    check_site "$i" &
    pids+=("$!")
    if (( ${#pids[@]} >= MAX_PARALLEL )); then wait_batch; fi
done
wait_batch
exit "$result"
