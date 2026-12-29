#!/usr/bin/env python3
"""ArgusTTL monitor engine: config, discovery, checks, and alerts."""
from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor, as_completed
from pathlib import Path
from typing import Any
from urllib.parse import urlsplit, urlencode, parse_qsl, urlunsplit

JOURNAL_TAG = "argusttl"
SITE_FILE = "argusttl.config"
LEVELS = {"active", "timeSensitive", "passive", "critical"}
BADGE_MODES = {
    "disabled",
    "unhealthy_sites",
    "unhealthy_urls",
    "max_severity",
    "longest_outage_minutes",
}
BARK_SITE_FIELDS = {
    "device_groups",
    "alert_level",
    "recovery_level",
    "volume",
    "sound",
    "sound_url",
    "markdown",
    "site_icon",
    "image",
    "badge_mode",
}
INT_KEYS = {
    "search_depth",
    "failure_threshold",
    "reminder_seconds",
    "connect_timeout",
    "max_ttl",
    "url_ttl",
    "max_parallel",
}
DEFAULTS = {
    "hostname": "",
    "search_paths": ["/var/www/html/"],
    "search_depth": 2,
    "failure_threshold": 2,
    "reminder_seconds": 3600,
    "connect_timeout": 5,
    "max_ttl": 60,
    "url_ttl": 10,
    "max_parallel": 8,
    "expected_body": "OK",
    "health_hash": "",
}
DEFAULT_ICON = "https://argusttl.com/icon.png"
NOTIFIER_LIMIT = 30


def env_path(name: str, default: str) -> str:
    return os.environ.get(name, default)


CONFIG_FILE = env_path("ARGUSTTL_CONFIG", "/etc/argusttl/config.json")
STATE_DIR = env_path("ARGUSTTL_STATE", "/var/lib/argusttl/sites")
LOG_FILE = env_path("ARGUSTTL_LOG", "/var/log/argusttl/argusttl.log")
NOTIFIERS_D = env_path("ARGUSTTL_NOTIFIERS_D", "/etc/argusttl/notifiers.d")
LIB_DIR = env_path("ARGUSTTL_LIB", "/usr/local/lib/argusttl")
USE_COLOR = sys.stdout.isatty() and not os.environ.get("NO_COLOR") and os.environ.get("TERM") != "dumb"
USAGE = "Usage: argusttl [--list | --check-only | --test-bark | --test-notify | --reset-state [NAME ...] | --init DIR | --hash VALUE | --quiet | --verbose | --help]"


def report(msg: str) -> None:
    print(msg, flush=True)
    try:
        subprocess.run(["logger", "-t", JOURNAL_TAG, "--", msg], check=False, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    except OSError:
        pass
    try:
        Path(LOG_FILE).parent.mkdir(parents=True, exist_ok=True)
        with open(LOG_FILE, "a", encoding="utf-8") as fh:
            fh.write(msg + "\n")
    except OSError:
        pass


def strip_underscore(obj: Any) -> Any:
    if isinstance(obj, dict):
        return {k: strip_underscore(v) for k, v in obj.items() if not str(k).startswith("_")}
    if isinstance(obj, list):
        return [strip_underscore(v) for v in obj]
    return obj


def json_reason(exc: json.JSONDecodeError) -> str:
    return f"invalid JSON at line {exc.lineno} column {exc.colno}: {exc.msg}"


def read_json_file(path: str) -> tuple[Any | None, str | None]:
    p = Path(path)
    if p.is_symlink() or not p.is_file():
        return None, "not a regular file"
    try:
        text = p.read_text(encoding="utf-8")
    except OSError as exc:
        return None, f"cannot read file: {exc}"
    try:
        data = json.loads(text)
    except json.JSONDecodeError as exc:
        return None, json_reason(exc)
    return data, None


def warn_invalid(path: str, reason: str) -> None:
    report(f"WARN: Invalid config in {path}: {reason}")


def notifier_entries(arr: Any) -> list[tuple[str, dict]]:
    out: list[tuple[str, dict]] = []
    if not isinstance(arr, list):
        return out
    for item in arr:
        if not isinstance(item, dict) or len(item) != 1:
            continue
        name, body = next(iter(item.items()))
        if not isinstance(body, dict):
            continue
        out.append((str(name), body))
    return out


def notifier_is_blank(body: dict) -> bool:
    keys = [k for k in body if not str(k).startswith("_")]
    return keys == ["doc_url"]


def is_enabled_notifier(name: str, body: dict) -> bool:
    if notifier_is_blank(body):
        return False
    if name == "email":
        to_val = body.get("to")
        if isinstance(to_val, list):
            return any(str(x).strip() for x in to_val)
        return bool(str(to_val or "").strip())
    if name == "program":
        paths = body.get("paths")
        return isinstance(paths, list) and any(str(x).strip() for x in paths)
    if name == "custom":
        return False
    return True


def keys_beyond_doc(body: dict) -> bool:
    return any(not str(k).startswith("_") and k != "doc_url" for k in body)


def is_unset(val: Any) -> bool:
    return val is None or val == ""


def deep_merge(base: dict, override: dict) -> dict:
    out = dict(base)
    for key, val in override.items():
        if str(key).startswith("_"):
            continue
        if key in out and isinstance(out[key], dict) and isinstance(val, dict):
            out[key] = deep_merge(out[key], val)
        else:
            out[key] = val
    return out


def fill_unset_fields(base: dict, extra: dict) -> dict:
    out = dict(base)
    for key, val in extra.items():
        if str(key).startswith("_"):
            continue
        cur = out.get(key)
        if isinstance(cur, dict) and isinstance(val, dict):
            out[key] = fill_unset_fields(cur, val)
        elif key not in out or is_unset(cur):
            if not is_unset(val):
                out[key] = val
    return out


def require_int(value: Any, name: str, minimum: int = 0) -> int:
    if not isinstance(value, int) or isinstance(value, bool):
        raise ValueError(f"{name} must be an integer")
    if value < minimum:
        raise ValueError(f"{name} must be >= {minimum}")
    return value


def validate_global(data: Any) -> dict:
    if not isinstance(data, dict):
        raise ValueError("root value must be an object")
    cfg = strip_underscore(data)
    for key in INT_KEYS:
        if key in cfg:
            cfg[key] = require_int(cfg[key], key, 0 if key == "search_depth" else 1)
    if "hostname" in cfg and not isinstance(cfg["hostname"], str):
        raise ValueError("hostname must be a string")
    if "search_paths" in cfg:
        if not isinstance(cfg["search_paths"], list) or not all(isinstance(x, str) for x in cfg["search_paths"]):
            raise ValueError("search_paths must be an array of strings")
    if "expected_body" in cfg and not isinstance(cfg["expected_body"], str):
        raise ValueError("expected_body must be a string")
    if "health_hash" in cfg and not isinstance(cfg["health_hash"], str):
        raise ValueError("health_hash must be a string")
    if "notifiers" in cfg:
        if not isinstance(cfg["notifiers"], list):
            raise ValueError("notifiers must be an array")
        for item in cfg["notifiers"]:
            if not isinstance(item, dict) or len(item) != 1:
                raise ValueError("each notifiers item must be an object with one notifier name key")
            name, body = next(iter(item.items()))
            if not isinstance(body, dict):
                raise ValueError(f"notifier {name} must be an object")
            if name == "bark":
                validate_global_bark(body)
            if name == "program" and "paths" in body:
                if not isinstance(body["paths"], list) or not all(isinstance(x, str) and x.startswith("/") for x in body["paths"]):
                    raise ValueError("program.paths must be an array of absolute path strings")
    out = dict(DEFAULTS)
    out.update({k: cfg[k] for k in cfg if k != "notifiers"})
    out["notifiers"] = cfg.get("notifiers", default_notifiers())
    if os.environ.get("ARGUSTTL_SEARCH_ROOT"):
        out["search_paths"] = [os.environ["ARGUSTTL_SEARCH_ROOT"]]
    return out


def default_notifiers() -> list:
    return [
        {"bark": {"doc_url": "https://github.com/gbreland/argusttl/blob/main/docs/bark.md",
                  "url": "https://api.day.app/push", "alert_level": "active",
                  "recovery_level": "passive", "volume": None, "sound": "",
                  "sound_url": "", "default_icon": DEFAULT_ICON,
                  "badge_mode": "unhealthy_urls",
                  "device_groups": [{"name": "DefaultGroup", "device_keys": [], "badge_mode": "unhealthy_urls"}]}},
        {"email": {"doc_url": "https://github.com/gbreland/argusttl/blob/main/docs/email.md"}},
        {"custom": {"doc_url": "https://github.com/gbreland/argusttl/blob/main/docs/custom-programs.md"}},
        {"program": {"doc_url": "https://github.com/gbreland/argusttl/blob/main/docs/custom-programs.md"}},
    ]


def validate_global_bark(body: dict) -> None:
    if "device_groups" in body:
        groups = body["device_groups"]
        if not isinstance(groups, list):
            raise ValueError("bark.device_groups must be an array of objects")
        for grp in groups:
            if not isinstance(grp, dict):
                raise ValueError("bark.device_groups must be an array of objects")
            if "device_keys" in grp:
                keys = grp["device_keys"]
                if not isinstance(keys, list) or not all(isinstance(x, str) for x in keys):
                    raise ValueError("device_keys must be an array of strings")
            if grp.get("badge_mode") not in (None, "") and grp.get("badge_mode") not in BADGE_MODES:
                raise ValueError("invalid badge_mode")
    for field in ("alert_level", "recovery_level"):
        if field in body and body[field] not in LEVELS:
            raise ValueError(f"bark.{field} must be one of {sorted(LEVELS)}")
    if body.get("badge_mode") not in (None, "") and body.get("badge_mode") not in BADGE_MODES:
        raise ValueError("bark.badge_mode must be one of the documented badge modes")
    if "volume" in body and body["volume"] is not None:
        if not isinstance(body["volume"], int) or isinstance(body["volume"], bool) or not (0 <= body["volume"] <= 10):
            raise ValueError("bark.volume must be null or an integer from 0 to 10")


def load_global(path: str) -> dict:
    if not os.path.exists(path):
        cfg = dict(DEFAULTS)
        cfg["notifiers"] = default_notifiers()
        if os.environ.get("ARGUSTTL_SEARCH_ROOT"):
            cfg["search_paths"] = [os.environ["ARGUSTTL_SEARCH_ROOT"]]
        return cfg
    data, err = read_json_file(path)
    if err:
        warn_invalid(path, err)
        raise SystemExit(2)
    try:
        return validate_global(data)
    except ValueError as exc:
        warn_invalid(path, str(exc))
        raise SystemExit(2)


def host_from_url(url: str) -> str:
    host = urlsplit(url).hostname or ""
    return host


def validate_http_url(url: str) -> str | None:
    if url in {"https://YOUR-HOST/health", "http://YOUR-HOST/health",
               "https://YOUR-HOST/health/", "http://YOUR-HOST/health/"}:
        return "placeholder URL"
    parts = urlsplit(url)
    if parts.scheme not in ("http", "https"):
        return "The URL must start with http:// or https://"
    if not parts.hostname:
        return "The URL has no host name"
    if parts.username is not None or parts.password is not None:
        return "The URL must not contain a username or password"
    if "#" in url:
        return "The URL must not contain a fragment"
    try:
        port = parts.port
    except ValueError:
        return "The URL has an invalid port"
    if port == 0:
        return "The URL has an invalid port"
    return None


def validate_site(data: Any, path: str) -> dict:
    if not isinstance(data, dict):
        raise ValueError("root value must be an object")
    site = strip_underscore(data)
    for key in ("name", "hostname", "site_group"):
        if key in site and not isinstance(site[key], str):
            raise ValueError(f"{key} must be a string")
    if "ttl" in site:
        site["ttl"] = require_int(site["ttl"], "ttl", 1)
    if "notifiers" in site:
        if not isinstance(site["notifiers"], list):
            raise ValueError("notifiers must be an array")
        for item in site["notifiers"]:
            if not isinstance(item, dict) or len(item) != 1:
                raise ValueError("each notifiers item must be an object with one notifier name key")
            name, body = next(iter(item.items()))
            if not isinstance(body, dict):
                raise ValueError(f"notifier {name} must be an object")
            dump = json.dumps(body)
            if "device_keys" in body or '"device_keys"' in dump:
                raise ValueError("device_keys stay in /etc")
            if name == "bark" and body.get("url"):
                raise ValueError("Bark url stays in /etc")
            if "smtp_password" in body:
                raise ValueError("smtp_password stays in /etc")
            if name == "bark":
                extra = set(k for k in body if not str(k).startswith("_")) - BARK_SITE_FIELDS - {"doc_url"}
                if extra:
                    raise ValueError(f"unsupported site bark fields: {sorted(extra)}")
                if "device_groups" in body:
                    groups = body["device_groups"]
                    if not isinstance(groups, list) or not all(isinstance(x, str) for x in groups):
                        raise ValueError("site bark.device_groups must be an array of group name strings")
                for field in ("alert_level", "recovery_level"):
                    if body.get(field) not in (None, "") and body.get(field) not in LEVELS:
                        raise ValueError(f"{field} must be one of {sorted(LEVELS)}")
                if body.get("badge_mode") not in (None, "") and body.get("badge_mode") not in BADGE_MODES:
                    raise ValueError("invalid badge_mode")
                if "volume" in body and body["volume"] is not None:
                    if not isinstance(body["volume"], int) or isinstance(body["volume"], bool) or not (0 <= body["volume"] <= 10):
                        raise ValueError("volume must be null or an integer from 0 to 10")
    urls = site.get("urls")
    if not isinstance(urls, list) or not urls:
        raise ValueError("urls must be a non-empty array")
    for item in urls:
        if not isinstance(item, dict) or "url" not in item:
            raise ValueError("each urls item must be an object with url")
        if not isinstance(item["url"], str):
            raise ValueError("url must be a string")
        reason = validate_http_url(item["url"])
        if reason:
            raise ValueError(reason)
        if "ttl" in item:
            item["ttl"] = require_int(item["ttl"], "url ttl", 1)
    return site


def resolve_hostname(site: dict, cfg: dict) -> str:
    for val in (site.get("hostname") or "", cfg.get("hostname") or ""):
        if str(val).strip():
            return str(val).strip()
    try:
        return socket.gethostname()
    except OSError:
        return "localhost"


def format_ts(ts: int) -> str:
    if not ts:
        return "never"
    return time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(int(ts)))


def alert_clock() -> str:
    return time.strftime("%m/%d/%Y %I:%M:%S %p")


def stamp_body(body: str) -> str:
    text = (body or "").strip("\n")
    ts = alert_clock()
    if not text:
        return ts
    return f"{ts}\n\n{text}"


def failure_detail(result: dict) -> str:
    reason = str(result.get("reason") or "").strip()
    notify = str(result.get("notify_reason") or "").strip()
    detail = str(result.get("detail") or "").strip()
    if "seconds to respond" in reason:
        return reason
    if result.get("redirect_url"):
        return notify or reason
    code = str(result.get("code") or "")
    if detail and detail != code and not detail.lower().startswith("<") and detail.lower() != "empty":
        return detail
    if code and code != "200":
        return notify or reason or f"HTTP {code}"
    return notify or reason or detail or "check failed"


def md_code_block(text: str) -> str:
    fence = "```"
    while fence in text:
        fence += "`"
    return f"{fence}\n" + text.rstrip("\n") + f"\n{fence}"


def digest_block(row: dict, markdown: bool = False) -> str:
    result = row["result"]
    label = {"down": "DOWN", "still_down": "STILL DOWN", "recovered": "RECOVERED"}.get(row["event"], row["event"].upper())
    site_name = result["site"]["name"]
    url_name = result["entry"]["item"].get("name") or ""
    name = f"{site_name} / {url_name}" if url_name else site_name
    if row["event"] == "recovered":
        detail = (row.get("body") or "").split("\n", 1)[0].strip() or "Healthy again."
        return f"{name} - {label}\n  | {detail}"
    notify = str(result.get("notify_reason") or "").strip()
    raw = str(result.get("body_text") or "")
    if "did not return" in notify:
        head = notify
        if not head.endswith("Returned:"):
            head = head.rstrip(".") + ". Returned:"
        out = f"{name} - {label}\n  | {head}"
        if raw.strip():
            raw_out = raw.rstrip("\n")
            if markdown:
                out += "\n\n" + md_code_block(raw_out)
            else:
                out += "\n" + raw_out
        return out
    detail = failure_detail(result)
    pipes = "\n".join(f"  | {line}" for line in (detail.splitlines() or [detail]))
    return f"{name} - {label}\n{pipes}"


def notify_times(state: dict, cfg: dict, now: int, ok: bool) -> tuple[str, str]:
    last = int(state.get("last_alert") or 0)
    down = bool(state.get("down"))
    failures = int(state.get("failures") or 0)
    threshold = int(cfg["failure_threshold"])
    reminder = int(cfg["reminder_seconds"])
    last_s = format_ts(last)
    if down:
        if ok:
            return last_s, "next monitor run (RECOVERED)"
        if last == 0:
            return last_s, "next monitor run (DOWN)"
        nxt = last + reminder
        if nxt <= now or last > now:
            return last_s, "next monitor run (STILL DOWN)"
        return last_s, f"{format_ts(nxt)} (STILL DOWN)"
    if ok:
        return last_s, "none (healthy)"
    remain = max(0, threshold - failures)
    if remain <= 0:
        return last_s, "next monitor run (DOWN)"
    unit = "check" if remain == 1 else "checks"
    return last_s, f"after {remain} more failed {unit}"


def format_duration(minutes: int) -> str:
    if minutes < 0:
        minutes = 0
    if minutes < 60:
        return f"{minutes}m"
    days = minutes // 1440
    hours = (minutes % 1440) // 60
    mins = minutes % 60
    if days:
        return f"{days}d {hours}h {mins}m"
    return f"{hours}h {mins}m"


def color(kind: str, text: str) -> str:
    if not USE_COLOR:
        return text
    codes = {"good": "32", "warn": "33", "bad": "31"}
    code = codes.get(kind)
    if not code:
        return text
    return f"\033[{code}m{text}\033[0m"


def print_status(kind: str, text: str, pad: str = "  ") -> None:
    print(f"{pad}{color(kind, text)}")


def walk_health_dirs(root: str, search_depth: int) -> list[str]:
    found: list[str] = []
    root = os.path.abspath(root)
    max_depth = search_depth + 1

    def walk(path: str, depth: int) -> None:
        if depth > max_depth:
            return
        try:
            names = os.listdir(path)
        except OSError:
            return
        if os.path.basename(path) == "health" and os.path.isdir(path) and not os.path.islink(path):
            found.append(path)
        if depth == max_depth:
            return
        for name in names:
            child = os.path.join(path, name)
            if os.path.islink(child) or not os.path.isdir(child):
                continue
            if not os.access(child, os.R_OK | os.X_OK):
                continue
            walk(child, depth + 1)

    walk(root, 0)
    return found


def first_bark_group_name(cfg: dict) -> str:
    for name, body in notifier_entries(cfg.get("notifiers")):
        if name != "bark":
            continue
        groups = body.get("device_groups") or []
        if groups and isinstance(groups[0], dict):
            return str(groups[0].get("name") or "DefaultGroup")
    return "DefaultGroup"


def global_notifier_map(cfg: dict) -> dict[str, dict]:
    return {name: body for name, body in notifier_entries(cfg.get("notifiers"))}


def enabled_global_names(cfg: dict) -> list[str]:
    names = []
    for name, body in notifier_entries(cfg.get("notifiers")):
        if is_enabled_notifier(name, body):
            names.append(name)
    return names


def merge_site_notifiers(site: dict, cfg: dict) -> list[tuple[str, dict]]:
    global_map = global_notifier_map(cfg)
    if "notifiers" not in site:
        return [(n, global_map[n]) for n in enabled_global_names(cfg) if n in global_map]
    merged: list[tuple[str, dict]] = []
    for name, body in notifier_entries(site.get("notifiers")):
        base = dict(global_map.get(name) or {})
        combined = deep_merge(base, body)
        merged.append((name, combined))
    return merged


def site_example_path() -> Path | None:
    env = os.environ.get("ARGUSTTL_SITE_EXAMPLE")
    if env:
        p = Path(env)
        if p.is_file():
            return p
    here = Path(__file__).resolve()
    for p in (
        Path("/usr/local/share/argusttl/argusttl.config.example"),
        Path("/usr/share/argusttl/argusttl.config.example"),
        here.parent.parent / "share" / "argusttl.config.example",
    ):
        if p.is_file():
            return p
    return None


def print_init_hint(site_dir: str, pad: str = "  ") -> None:
    print(f"{pad}Create a commented config: argusttl --init {site_dir}")


def init_site(site_dir: str) -> int:
    root = Path(site_dir).expanduser()
    try:
        root = root.resolve(strict=True)
    except OSError:
        print(f"ERROR: Directory does not exist: {site_dir}", file=sys.stderr)
        return 2
    if not root.is_dir():
        print(f"ERROR: Not a directory: {root}", file=sys.stderr)
        return 2
    example = site_example_path()
    if example is None:
        print("ERROR: Commented site config example is missing.", file=sys.stderr)
        return 2
    health = root / "health"
    dest = health / SITE_FILE
    if dest.exists():
        print(f"ERROR: {dest} already exists", file=sys.stderr)
        return 2
    try:
        health.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(example, dest)
        os.chmod(dest, 0o644)
        if os.geteuid() == 0:
            st = root.stat()
            os.chown(health, st.st_uid, st.st_gid)
            os.chown(dest, st.st_uid, st.st_gid)
    except OSError as exc:
        print(f"ERROR: Cannot write {dest}: {exc}", file=sys.stderr)
        return 2
    print(f"Wrote commented config: {dest}")
    print("Edit the URLs, then run: sudo argusttl --list")
    return 0


def append_hash(url: str, health_hash: str) -> str:
    if not health_hash:
        return url
    parts = urlsplit(url)
    query = dict(parse_qsl(parts.query, keep_blank_values=True))
    query["hash"] = health_hash
    return urlunsplit((parts.scheme, parts.netloc, parts.path, urlencode(query), parts.fragment))


def strip_query(url: str) -> str:
    if not url:
        return url
    parts = urlsplit(url)
    return urlunsplit((parts.scheme, parts.netloc, parts.path, "", ""))


def url_id(url: str) -> str:
    return hashlib.sha256(url.encode()).hexdigest()


def check_id(manifest: str, item: dict, index: int) -> str:
    key = str(item.get("name") or "").strip() or f"#{index}"
    return hashlib.sha256(f"{manifest}\0{key}".encode()).hexdigest()


def resolve_state_id(manifest: str, item: dict, index: int) -> str:
    cid = check_id(manifest, item, index)
    new_path = os.path.join(STATE_DIR, cid + ".state")
    if os.path.isfile(new_path):
        return cid
    uid = url_id(item.get("url") or "")
    old_path = os.path.join(STATE_DIR, uid + ".state")
    if os.path.isfile(old_path):
        try:
            os.rename(old_path, new_path)
        except OSError:
            return uid
        return cid
    return cid


def load_state(path: str) -> dict:
    default = {"failures": 0, "first_failure": 0, "down": 0, "last_alert": 0}
    p = Path(path)
    if not p.is_file():
        return default
    try:
        text = p.read_text(encoding="utf-8").strip()
        parts = text.split()
        if len(parts) != 4:
            raise ValueError("bad state")
        return {
            "failures": int(parts[0]),
            "first_failure": int(parts[1]),
            "down": int(parts[2]),
            "last_alert": int(parts[3]),
        }
    except (OSError, ValueError):
        report(f"ERROR: Invalid state file: {path}")
        return default


def reset_state(cfg: dict, filters: list[str]) -> int:
    root = Path(STATE_DIR)
    if not root.is_dir():
        print("Cleared last notification time for 0 URL(s).")
        return 0
    targets: set[Path] = set()
    if filters:
        sites, _err = discover_sites(cfg, show_warnings=False)
        ids: set[str] = set()
        for site in sites:
            name = site["name"]
            group = site["site_group"]
            for entry in site["urls"]:
                url = entry["item"]["url"]
                if any(f == name or f == group or f == url or f in url for f in filters):
                    ids.add(entry["id"])
        if not ids:
            print("No matching site for: " + ", ".join(filters))
            return 1
        for uid in ids:
            path = root / f"{uid}.state"
            if path.is_file() and not path.is_symlink():
                targets.add(path)
    else:
        for path in root.glob("*.state"):
            if path.is_file() and not path.is_symlink():
                targets.add(path)
    changed = 0
    for path in sorted(targets):
        state = load_state(str(path))
        if state["last_alert"] == 0:
            continue
        state["last_alert"] = 0
        try:
            save_state(str(path), state)
        except OSError:
            report(f"ERROR: Cannot persist state for {path}")
            return 2
        changed += 1
    print(f"Cleared last notification time for {changed} URL(s).")
    return 0


def save_state(path: str, state: dict) -> None:
    Path(path).parent.mkdir(parents=True, exist_ok=True)
    data = f"{state['failures']} {state['first_failure']} {state['down']} {state['last_alert']}\n"
    fd, tmp = tempfile.mkstemp(dir=str(Path(path).parent), prefix="state.")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(data)
        os.replace(tmp, path)
    except OSError:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


BODY_FENCE = "---------"
BODY_PREVIEW_LIMIT = 2000


def one_line(raw: bytes) -> str:
    text = " ".join(raw.decode("utf-8", "replace").split())
    if len(text) > 200:
        text = text[:197] + "..."
    return text


def body_preview(raw: bytes) -> str:
    text = raw.decode("utf-8", "replace").replace("\r\n", "\n").replace("\r", "\n").strip("\n")
    if len(text) > BODY_PREVIEW_LIMIT:
        text = text[: BODY_PREVIEW_LIMIT - 3] + "..."
    return text


def body_block(raw: bytes) -> str:
    text = body_preview(raw)
    if not text.strip():
        return "empty"
    if text.lstrip().startswith("#!"):
        return "a script"
    return f"{BODY_FENCE}\n{text}\n{BODY_FENCE}"


def print_problem(reason: str, pad: str = "  ") -> None:
    lines = reason.splitlines() or [reason]
    print(f"{pad}Problem: {lines[0]}")
    for line in lines[1:]:
        print(f"{pad}{line}")


def probe(url: str, cfg: dict, ttl: int) -> dict:
    max_ttl = int(cfg["max_ttl"])
    connect = int(cfg["connect_timeout"])
    expected = cfg.get("expected_body", "OK")
    out = tempfile.NamedTemporaryFile(delete=False)
    err = out.name + ".err"
    out.close()
    start = time.time()
    cmd = [
        "curl", "-q", "--silent", "--show-error", "--proto", "=http,https",
        "--connect-timeout", str(connect), "--max-time", str(max_ttl),
        "--max-filesize", "65536", "-H", "Cache-Control: no-cache",
        "-o", out.name, "-w", "%{http_code}\t%{time_total}\t%{redirect_url}", "--url", url,
    ]
    try:
        proc = subprocess.run(cmd, capture_output=True, text=True)
        metrics = proc.stdout.strip()
        metric_parts = metrics.split("\t", 2)
        code_s = metric_parts[0] if metric_parts else ""
        seconds_s = metric_parts[1] if len(metric_parts) > 1 else ""
        redirect_url = metric_parts[2].strip() if len(metric_parts) > 2 else ""
        elapsed = time.time() - start
        try:
            curl_s = float(seconds_s) if seconds_s else elapsed
        except ValueError:
            curl_s = elapsed
        elapsed_s = int(round(max(elapsed, curl_s)))
        http_code = code_s or "000"
        body = b""
        try:
            body = Path(out.name).read_bytes()
        except OSError:
            pass
        block = body_block(body)
        body_text = body_preview(body)
        detail = one_line(body) or http_code
        if proc.returncode != 0 and not seconds_s:
            elapsed_s = int(round(elapsed))
        if elapsed_s > ttl:
            msg = f'Site took {elapsed_s} seconds to respond instead of the expected {ttl} seconds'
            return {
                "ok": False,
                "reason": msg,
                "notify_reason": msg,
                "detail": detail,
                "body_text": body_text,
                "code": http_code,
                "elapsed_ms": elapsed_s * 1000,
                "elapsed_s": elapsed_s,
            }
        if proc.returncode != 0:
            return {
                "ok": False,
                "reason": f"curl error {proc.returncode} (HTTP {http_code})",
                "notify_reason": "The health check request failed.",
                "detail": detail,
                "body_text": body_text,
                "code": http_code,
                "elapsed_ms": elapsed_s * 1000,
                "elapsed_s": elapsed_s,
            }
        if http_code != "200":
            if len(http_code) == 3 and http_code.startswith("3") and http_code.isdigit() and redirect_url:
                redirect_url = strip_query(redirect_url)
                reason = f"HTTP {http_code} redirected to {redirect_url}"
                notify = f"Page returned HTTP {http_code} and redirected to {redirect_url}."
            else:
                text = one_line(body)
                lower = text.lower()
                html = "<html" in lower or lower.startswith("<!doctype")
                if not text or html:
                    reason = f"HTTP {http_code}"
                else:
                    reason = f"HTTP {http_code}, body was {block}"
                notify = f"Page returned HTTP {http_code}."
            return {
                "ok": False,
                "reason": reason,
                "notify_reason": notify,
                "detail": detail,
                "body_text": body_text,
                "code": http_code,
                "redirect_url": redirect_url,
                "elapsed_ms": elapsed_s * 1000,
                "elapsed_s": elapsed_s,
            }
        if expected:
            if body.rstrip(b"\r\n") != expected.encode():
                reason = f'HTTP 200, body was {block} (expected "{expected}")'
                return {
                    "ok": False,
                    "reason": reason,
                    "notify_reason": f'Page responded but did not return "{expected}". Returned:',
                    "detail": detail,
                    "body_text": body_text,
                    "code": http_code,
                    "elapsed_ms": elapsed_s * 1000,
                    "elapsed_s": elapsed_s,
                }
        return {
            "ok": True,
            "reason": "HTTP 200, healthy",
            "notify_reason": "Page returned OK.",
            "detail": detail,
            "body_text": body_text,
            "code": http_code,
            "elapsed_ms": elapsed_s * 1000,
            "elapsed_s": elapsed_s,
        }
    finally:
        try:
            os.unlink(out.name)
        except OSError:
            pass
        try:
            os.unlink(err)
        except OSError:
            pass


def pick(url_item: dict, site_bark: dict, global_bark: dict, field: str, default: Any = None) -> Any:
    if field in url_item and not is_unset(url_item[field]):
        return url_item[field]
    if field in site_bark and not is_unset(site_bark[field]):
        return site_bark[field]
    if field in global_bark and not is_unset(global_bark[field]):
        return global_bark[field]
    return default


def truthy(val: Any) -> bool:
    return val in (True, 1, "1", "true", "True")


def favicon_url(page_url: str) -> str:
    parts = urlsplit(page_url)
    return urlunsplit((parts.scheme, parts.netloc, "/favicon.ico", "", ""))


def favicon_ok(url: str, connect: int) -> bool:
    cmd = [
        "curl", "-q", "--silent", "--show-error", "--proto", "=http,https",
        "--connect-timeout", str(connect), "--max-time", "10",
        "-D", "-", "-o", "/dev/null", "--url", url,
    ]
    proc = subprocess.run(cmd, capture_output=True, text=True)
    if proc.returncode != 0:
        return False
    headers = proc.stdout.lower()
    return "content-type: image/" in headers


def resolve_icon(site_bark: dict, global_bark: dict, page_url: str, connect: int) -> str:
    site_icon = str(site_bark.get("site_icon") or "").strip()
    if site_icon:
        return site_icon
    fav = favicon_url(page_url)
    if favicon_ok(fav, connect):
        return fav
    return str(global_bark.get("default_icon") or DEFAULT_ICON)


def bark_group_keys(global_bark: dict, names: list[str]) -> tuple[list[str], str | None, list[str]]:
    groups = [g for g in (global_bark.get("device_groups") or []) if isinstance(g, dict)]
    by_name = {str(g.get("name")): g for g in groups}
    keys: list[str] = []
    seen: set[str] = set()
    missing: list[str] = []
    badge_override = None
    for name in names:
        grp = by_name.get(name)
        if not grp:
            missing.append(name)
            continue
        if grp.get("badge_mode"):
            badge_override = grp.get("badge_mode")
        for key in grp.get("device_keys") or []:
            if key and key not in seen:
                seen.add(key)
                keys.append(key)
    return keys, badge_override, missing


def compute_badge(mode: str, results: list[dict], now: int) -> int | None:
    if mode == "disabled":
        return None
    failing = [r for r in results if not r["ok"] and r.get("counted")]
    if mode == "unhealthy_sites":
        sites = {r["site_name"] for r in failing}
        return len(sites)
    if mode == "unhealthy_urls":
        return len(failing)
    if mode == "max_severity":
        return max((r["index"] for r in failing), default=0)
    if mode == "longest_outage_minutes":
        ages = []
        for r in failing:
            first = int(r.get("first_failure") or 0)
            if first:
                ages.append(max(0, (now - first) // 60))
        return max(ages, default=0)
    return None


def builtin_notifier_path(name: str) -> str | None:
    for base in (os.path.join(LIB_DIR, "notifiers"), os.path.join(os.path.dirname(__file__), "..", "notifiers")):
        path = os.path.abspath(os.path.join(base, name))
        if os.path.isfile(path) and not os.path.islink(path) and os.access(path, os.X_OK):
            return path
    return None


def custom_notifier_path(name: str) -> str | None:
    path = os.path.join(NOTIFIERS_D, name)
    if os.path.isfile(path) and not os.path.islink(path) and os.access(path, os.X_OK):
        return path
    return None


def run_notifier(path: str, alert: dict, settings: dict | None = None) -> int:
    env = os.environ.copy()
    tmp = None
    if settings:
        fd, tmp = tempfile.mkstemp(prefix="argusttl-n.")
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(settings, fh)
        os.chmod(tmp, 0o600)
        env["ARGUSTTL_SETTINGS_FILE"] = tmp
    try:
        proc = subprocess.run(
            [path],
            input=json.dumps(alert).encode(),
            env=env,
            timeout=NOTIFIER_LIMIT,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        return proc.returncode
    except subprocess.TimeoutExpired:
        report(f"ERROR: notifier timed out: {path}")
        return 1
    except OSError as exc:
        report(f"ERROR: cannot run notifier {path}: {exc}")
        return 1
    finally:
        if tmp:
            try:
                os.unlink(tmp)
            except OSError:
                pass


def dispatch_alert(alert: dict, selected: list[tuple[str, dict]], global_bark: dict) -> bool:
    sent = False
    for name, body in selected:
        if name == "program":
            for prog in body.get("paths") or []:
                if not isinstance(prog, str) or not prog.startswith("/"):
                    continue
                if os.path.islink(prog) or not os.path.isfile(prog) or not os.access(prog, os.X_OK):
                    report(f"WARN: program path is not a regular executable: {prog}")
                    continue
                rc = run_notifier(prog, alert)
                if rc != 0:
                    report(f"ERROR: program notifier failed: {prog}")
                else:
                    sent = True
            continue
        if name == "bark":
            path = builtin_notifier_path("bark")
            if not path:
                report("WARN: bark notifier program is missing")
                continue
            names = body.get("device_groups")
            if isinstance(names, list) and names and isinstance(names[0], str):
                group_names = names
            else:
                group_names = [first_bark_group_name({"notifiers": [{"bark": global_bark}]})]
            keys, _, missing = bark_group_keys(global_bark, group_names)
            if missing:
                report(f"WARN: Bark device group not found: {', '.join(missing)}")
                continue
            settings = {"url": global_bark.get("url") or "https://api.day.app/push", "device_keys": keys}
            rc = run_notifier(path, alert, settings)
            if rc != 0:
                report(f"ERROR: bark notifier failed: {alert.get('title')}")
            else:
                sent = True
            continue
        if name == "email":
            if notifier_is_blank(body) or not is_enabled_notifier("email", body):
                continue
            path = builtin_notifier_path("email")
            if not path:
                report("WARN: email notifier program is missing")
                continue
            rc = run_notifier(path, alert, {"email": body})
            if rc != 0:
                report(f"ERROR: email notifier failed: {alert.get('title')}")
            else:
                sent = True
            continue
        path = custom_notifier_path(name) or builtin_notifier_path(name)
        if not path:
            report(f"WARN: unknown notifier: {name}")
            continue
        rc = run_notifier(path, alert)
        if rc != 0:
            report(f"ERROR: notifier {name} failed")
        else:
            sent = True
    return sent


def discover_sites(cfg: dict, show_warnings: bool) -> tuple[list[dict], int]:
    sites: list[dict] = []
    error = 0
    seen: set[str] = set()
    for root in cfg["search_paths"]:
        root = str(root).rstrip("/")
        if not root.startswith("/") or not os.path.isdir(root):
            report(f"WARN: SEARCH_PATHS directory does not exist: {root}")
            error = 1
            continue
        if not os.access(root, os.R_OK | os.X_OK):
            report(f"WARN: SEARCH_PATHS directory is not readable: {root}")
            error = 1
            continue
        for health in walk_health_dirs(root, int(cfg["search_depth"])):
            manifest = os.path.join(health, SITE_FILE)
            if not os.path.exists(manifest):
                if show_warnings:
                    report(
                        f"WARN: Found health directory {health} but no {SITE_FILE} file. "
                        f"Create a commented config: argusttl --init {os.path.dirname(health)}"
                    )
                continue
            data, err = read_json_file(manifest)
            if err:
                warn_invalid(manifest, err)
                continue
            try:
                site = validate_site(data, manifest)
            except ValueError as exc:
                warn_invalid(manifest, str(exc))
                continue
            urls = []
            for idx, item in enumerate(site["urls"], start=1):
                uid = resolve_state_id(manifest, item, idx)
                if uid in seen:
                    continue
                seen.add(uid)
                ttl = int(item.get("ttl") or site.get("ttl") or cfg["url_ttl"])
                if ttl > 300 and show_warnings:
                    report("WARN: ttl above 300 seconds requires a cron job change")
                urls.append({"index": idx, "item": item, "ttl": ttl, "id": uid})
            if not urls:
                continue
            name = site.get("name") or host_from_url(urls[0]["item"]["url"])
            site_group = site.get("site_group") or name
            sites.append({
                "path": manifest,
                "site": site,
                "name": name,
                "site_group": site_group,
                "urls": urls,
                "hostname": resolve_hostname(site, cfg),
            })
    return sites, error


def build_alert(event: str, title: str, body: str, url: str, site: dict, url_item: dict,
                cfg: dict, selected: list[tuple[str, dict]], badge: int | None,
                duration: str = "") -> dict:
    global_map = global_notifier_map(cfg)
    global_bark = global_map.get("bark") or {}
    site_bark = {}
    for name, body_n in selected:
        if name == "bark":
            site_bark = body_n
            break
    level_field = "recovery_level" if event == "recovered" else "alert_level"
    default_level = "passive" if event == "recovered" else "active"
    level = pick(url_item, site_bark, global_bark, level_field, default_level)
    volume = pick(url_item, site_bark, global_bark, "volume", None)
    sound = pick(url_item, site_bark, global_bark, "sound", "")
    sound_url = pick(url_item, site_bark, global_bark, "sound_url", "")
    markdown = pick(url_item, site_bark, global_bark, "markdown", False)
    image = pick(url_item, site_bark, global_bark, "image", "")
    icon = resolve_icon(site_bark, global_bark, url, int(cfg["connect_timeout"]))
    alert = {
        "event": event,
        "title": title,
        "body": stamp_body(body),
        "markdown": truthy(markdown),
        "url": url,
        "site_name": site["name"],
        "url_name": url_item.get("name") or "",
        "hostname": site["hostname"],
        "group": site["site_group"],
        "level": level,
        "icon": icon,
        "image": image,
        "sound": sound,
        "sound_url": sound_url,
        "volume": volume,
        "duration": duration,
        "device_groups": site_bark.get("device_groups") if isinstance(site_bark.get("device_groups"), list) and site_bark.get("device_groups") and isinstance(site_bark.get("device_groups")[0], str) else [first_bark_group_name(cfg)],
    }
    if badge is not None and badge != 0:
        alert["badge"] = badge
    return alert


def event_title(hostname: str, site_name: str, event: str) -> str:
    label = {"down": "DOWN", "still_down": "STILL DOWN", "recovered": "RECOVERED", "test": "TEST", "updates": "UPDATES"}.get(event, event.upper())
    return f"{hostname} {site_name} {label}"


def dispatch_grouped(pending: list[dict], cfg: dict, global_bark: dict, badge: int | None) -> set[str]:
    sent_groups: set[str] = set()
    groups: dict[str, list[dict]] = {}
    for item in pending:
        group = item["result"]["site"]["site_group"]
        groups.setdefault(group, []).append(item)
    for group, rows in groups.items():
        first = rows[0]["result"]
        selected_map: dict[str, dict] = {}
        for row in rows:
            for name, body in row["result"]["selected"]:
                if name not in selected_map:
                    selected_map[name] = dict(body)
                else:
                    selected_map[name] = fill_unset_fields(selected_map[name], body)
        selected = list(selected_map.items())
        md = False
        for name, body in selected:
            if name == "bark":
                md = truthy(body.get("markdown"))
                break
        events = {row["event"] for row in rows}
        if len(rows) == 1:
            row = rows[0]
            result = row["result"]
            alert = build_alert(
                row["event"], row["title"], digest_block(row, md), result["url"],
                result["site"], result["entry"]["item"], cfg, selected, badge, row.get("duration") or "",
            )
            if dispatch_alert(alert, selected, global_bark):
                sent_groups.add(group)
            continue
        if events == {"down"}:
            event = "down"
        elif events == {"still_down"}:
            event = "still_down"
        elif events == {"recovered"}:
            event = "recovered"
        else:
            event = "updates"
        hostname = first["site"]["hostname"]
        title = event_title(hostname, group, event)
        body = "\n\n".join(digest_block(row, md) for row in rows)
        dummy_item = first["entry"]["item"]
        alert = build_alert(event if event != "updates" else "down", title, body, "", first["site"], dummy_item, cfg, selected, badge)
        alert["title"] = title
        alert["group"] = group
        alert["markdown"] = md
        if dispatch_alert(alert, selected, global_bark):
            sent_groups.add(group)
    return sent_groups


def collect_results(sites: list[dict], cfg: dict) -> list[dict]:
    jobs = []
    for site in sites:
        selected = merge_site_notifiers(site["site"], cfg)
        for entry in site["urls"]:
            jobs.append((site, entry, selected))

    def run_one(job):
        site, entry, selected = job
        url = append_hash(entry["item"]["url"], cfg.get("health_hash") or "")
        result = probe(url, cfg, entry["ttl"])
        result.update({
            "site": site,
            "entry": entry,
            "selected": selected,
            "url": entry["item"]["url"],
            "check_url": url,
            "site_name": site["name"],
            "index": entry["index"],
            "id": entry["id"],
            "counted": True,
        })
        return result

    results = []
    workers = max(1, int(cfg["max_parallel"]))
    with ThreadPoolExecutor(max_workers=workers) as pool:
        futures = [pool.submit(run_one, job) for job in jobs]
        for fut in as_completed(futures):
            results.append(fut.result())
    results.sort(key=lambda r: (r["site"]["path"], r["index"]))
    return results


def apply_states_and_alert(results: list[dict], cfg: dict, mode: str) -> int:
    now = int(time.time())
    exit_code = 0
    global_map = global_notifier_map(cfg)
    global_bark = global_map.get("bark") or {}
    prepared = []
    for result in results:
        state_path = os.path.join(STATE_DIR, result["id"] + ".state")
        state = load_state(state_path)
        result["first_failure"] = state["first_failure"]
        result["state"] = state
        result["state_path"] = state_path
        prepared.append(result)

    badge_mode = global_bark.get("badge_mode") or "unhealthy_urls"
    for result in prepared:
        site_bark = {}
        for name, body in result["selected"]:
            if name == "bark":
                site_bark = body
                break
        mode_override = site_bark.get("badge_mode") or ""
        names = site_bark.get("device_groups")
        group_names = names if isinstance(names, list) and names and isinstance(names[0], str) else [first_bark_group_name(cfg)]
        _, group_badge, _ = bark_group_keys(global_bark, group_names)
        if mode_override:
            badge_mode = mode_override
        elif group_badge:
            badge_mode = group_badge

    down_like = []
    for result in prepared:
        state = result["state"]
        if mode == "check-only":
            result["counted"] = bool(state["down"]) and not result["ok"]
            result["first_failure"] = state["first_failure"]
            continue
        ok = result["ok"]
        counted = True
        if not ok:
            if state["failures"] == 0 and not state["down"]:
                state["first_failure"] = now
            if state["failures"] < int(cfg["failure_threshold"]):
                state["failures"] += 1
            counted = state["failures"] >= int(cfg["failure_threshold"]) or bool(state["down"])
            result["counted"] = counted
            if counted:
                down_like.append(result)
                state["down"] = 1
        else:
            result["counted"] = False
            state["failures"] = 0
        result["first_failure"] = state["first_failure"]

    badge = compute_badge(badge_mode, prepared, now)

    pending: list[dict] = []
    for result in prepared:
        site = result["site"]
        item = result["entry"]["item"]
        state = result["state"]
        hostname = site["hostname"]
        name = site["name"]
        url = result["url"]
        selected = result["selected"]
        if mode == "check-only":
            status = "OK  " if result["ok"] else "FAIL"
            last_s, next_s = notify_times(state, cfg, now, result["ok"])
            kind = "good" if result["ok"] else "bad"
            if (
                not result["ok"]
                and result.get("redirect_url")
                and str(result.get("code") or "").startswith("3")
            ):
                kind = "warn"
            block = (
                f"{status} {url} — {result['reason']} ({result['elapsed_ms']} ms)\n"
                f"     Last notified: {last_s}\n"
                f"     Next notify:   {next_s}"
            )
            for line in block.splitlines():
                print_status(kind, line, pad="")
            continue
        recovering = False
        if result["ok"]:
            if state["down"]:
                recovering = True
                minutes = max(0, (now - int(state["first_failure"] or now)) // 60)
                duration = format_duration(minutes)
                title = event_title(hostname, name, "recovered")
                body = f"Healthy again after {duration}.\n{result['detail']}"
                pending.append({"event": "recovered", "result": result, "title": title, "body": body, "duration": duration})
            else:
                state["first_failure"] = 0
                state["last_alert"] = 0
        else:
            report(f"FAIL: {url} — {result['reason']} (consecutive failures: {state['failures']})")
            exit_code = max(exit_code, 1)
            if state["down"]:
                if state["last_alert"] == 0:
                    title = event_title(hostname, name, "down")
                    body = f"{result['notify_reason']}\n{result['detail']}"
                    pending.append({"event": "down", "result": result, "title": title, "body": body, "duration": ""})
                    state["last_alert"] = now
                elif now - state["last_alert"] >= int(cfg["reminder_seconds"]) or now < state["last_alert"]:
                    minutes = max(0, (now - int(state["first_failure"] or now)) // 60)
                    duration = format_duration(minutes)
                    title = event_title(hostname, name, "still_down")
                    body = f"Down {duration}.\n{result['detail']}"
                    pending.append({"event": "still_down", "result": result, "title": title, "body": body, "duration": duration})
                    state["last_alert"] = now
        if not recovering:
            try:
                save_state(result["state_path"], state)
            except OSError:
                report(f"ERROR: Cannot persist state for {url}")
                exit_code = max(exit_code, 2)
    sent = dispatch_grouped(pending, cfg, global_bark, badge)
    for item in pending:
        if item["event"] != "recovered":
            continue
        result = item["result"]
        group = result["site"]["site_group"]
        if group not in sent:
            continue
        state = result["state"]
        state["down"] = 0
        state["first_failure"] = 0
        state["last_alert"] = 0
        try:
            save_state(result["state_path"], state)
        except OSError:
            report(f"ERROR: Cannot persist state for {result['url']}")
            exit_code = max(exit_code, 2)
    return exit_code


def list_sites(cfg: dict) -> int:
    pad = "  "
    print("Site survey")
    print(f"Search depth: {cfg['search_depth']}")
    found = 0
    exit_code = 0
    scanned = 0
    valid = 0
    invalid = 0
    online = 0
    offline = 0
    warnings = 0
    urls_n = 0
    urls_ok = 0
    for root in cfg["search_paths"]:
        root = str(root).rstrip("/")
        print()
        print("=" * 60)
        print(f"Search path: {root}")
        print("=" * 60)
        if not root.startswith("/") or not os.path.isdir(root):
            print_status("bad", f"WARN: SEARCH_PATHS directory does not exist: {root}")
            exit_code = 1
            continue
        if not os.access(root, os.R_OK | os.X_OK):
            print_status("bad", f"WARN: SEARCH_PATHS directory is not readable: {root}")
            exit_code = 1
            continue
        health_dirs = walk_health_dirs(root, int(cfg["search_depth"]))
        if health_dirs:
            found = 1
        for health in health_dirs:
            scanned += 1
            site_root = os.path.dirname(health)
            print()
            print(f"{pad}{'=' * 60}")
            print(f"{pad}{site_root}")
            manifest = os.path.join(health, SITE_FILE)
            if not os.path.exists(manifest):
                invalid += 1
                warnings += 1
                print_status("warn", "Status: health/ exists, argusttl.config missing")
                print_init_hint(site_root, pad)
                continue
            data, err = read_json_file(manifest)
            if err:
                invalid += 1
                warnings += 1
                print_status("warn", f"WARN: Invalid config in {manifest}: {err}")
                continue
            try:
                site = validate_site(data, manifest)
            except ValueError as exc:
                invalid += 1
                warnings += 1
                print_status("warn", f"WARN: Invalid config in {manifest}: {exc}")
                continue
            valid += 1
            site_warned = False
            all_ok = True
            name = site.get("name") or host_from_url(site["urls"][0]["url"])
            print(f"{pad}Site: {name}")
            for item in site["urls"]:
                ttl = int(item.get("ttl") or site.get("ttl") or cfg["url_ttl"])
                if ttl > 300:
                    site_warned = True
                    print_status("warn", "WARN: ttl above 300 seconds requires a cron job change")
                url = append_hash(item["url"], cfg.get("health_hash") or "")
                result = probe(url, cfg, ttl)
                urls_n += 1
                url_name = str(item.get("name") or "").strip()
                if url_name:
                    print(f"{pad}{url_name} URL: {item['url']}")
                else:
                    print(f"{pad}URL: {item['url']}")
                if result["ok"]:
                    urls_ok += 1
                    print_status("good", "Status: returned OK")
                elif result.get("redirect_url") and str(result.get("code") or "").startswith("3"):
                    all_ok = False
                    site_warned = True
                    print_status("warn", f"WARN: HTTP {result['code']} redirected to {result['redirect_url']}")
                    print(f"{pad}In {manifest} use:")
                    print(f"{pad}{result['redirect_url']}")
                    print(f"{pad}rather than")
                    print(f"{pad}{item['url']}")
                else:
                    all_ok = False
                    print_status("bad", "Status: check failed")
                    print_problem(result["reason"], pad)
            if all_ok:
                online += 1
            else:
                offline += 1
            if site_warned:
                warnings += 1
    if not found:
        print()
        print("No site directories were found in the search path.")
    print()
    print("=" * 60)
    print("Discovery summary")
    print("=" * 60)
    print(f"{pad}Sites scanned: {scanned}")
    print(f"{pad}Correctly configured: {valid}")
    print(f"{pad}Invalid or missing config: {invalid}")
    print(f"{pad}Online: {online}")
    print(f"{pad}Offline: {offline}")
    print(f"{pad}Warnings: {warnings}")
    print(f"{pad}URLs checked: {urls_n}")
    print(f"{pad}URLs returned OK: {urls_ok}")
    return exit_code


def check_hash(cfg: dict, value: str) -> int:
    stored = cfg.get("health_hash") or ""
    return 0 if value == stored and stored != "" else (0 if value == stored else 1)


def test_alert(cfg: dict, bark_only: bool) -> int:
    hostname = resolve_hostname({}, cfg)
    title = f"Notifications from {hostname} are working."
    if bark_only:
        title_full = f"{hostname} ArgusTTL TEST"
        body = title
        event = "test"
    else:
        title_full = f"{hostname} ArgusTTL TEST"
        body = title
        event = "test"
    global_map = global_notifier_map(cfg)
    global_bark = global_map.get("bark") or {}
    selected = [(n, global_map[n]) for n in enabled_global_names(cfg)]
    if bark_only:
        selected = [(n, b) for n, b in selected if n == "bark"]
        if not selected and "bark" in global_map:
            selected = [("bark", global_map["bark"])]
    dummy_site = {"name": "ArgusTTL", "site_group": "ArgusTTL", "hostname": hostname, "site": {}}
    dummy_item: dict = {}
    alert = build_alert(event, title_full, body, "", dummy_site, dummy_item, cfg, selected, None)
    alert["title"] = title_full
    alert["body"] = body
    dispatch_alert(alert, selected, global_bark)
    return 0


def main(argv: list[str] | None = None) -> int:
    argv = list(sys.argv[1:] if argv is None else argv)
    mode = ""
    quiet = False
    verbose = False
    hash_value = None
    init_dir = None
    reset_filters: list[str] = []
    i = 0
    while i < len(argv):
        arg = argv[i]
        if arg in ("--help", "-h"):
            print(USAGE)
            print("Without options, discover and monitor every enabled site.")
            print("--init DIR copies a commented health/argusttl.config into DIR.")
            print("--reset-state clears last notification time so the next run can notify again.")
            print("Interactive runs show discovery warnings. Cron should use --quiet.")
            print("View logs: sudo journalctl -t argusttl -f")
            return 0
        if arg in ("--list", "--survey", "--check-only", "--test-bark", "--test-notify", "--reset-state"):
            if mode:
                print(USAGE, file=sys.stderr)
                return 2
            mode = arg
        elif mode == "--reset-state" and not arg.startswith("-"):
            reset_filters.append(arg)
        elif arg == "--hash":
            i += 1
            if i >= len(argv):
                print("ERROR: --hash requires a value", file=sys.stderr)
                return 2
            hash_value = argv[i]
            mode = "--hash"
        elif arg == "--init":
            i += 1
            if i >= len(argv):
                print("ERROR: --init requires a site directory", file=sys.stderr)
                return 2
            if mode:
                print(USAGE, file=sys.stderr)
                return 2
            init_dir = argv[i]
            mode = "--init"
        elif arg == "--quiet":
            quiet = True
        elif arg == "--verbose":
            verbose = True
        else:
            print(USAGE, file=sys.stderr)
            return 2
        i += 1
    if quiet and verbose:
        print("ERROR: Use either --quiet or --verbose", file=sys.stderr)
        return 2
    if mode == "--init":
        return init_site(init_dir or "")
    cfg = load_global(CONFIG_FILE)
    if mode == "--hash":
        return check_hash(cfg, hash_value or "")
    show_warnings = verbose or mode in {"--list", "--survey", "--check-only", "--test-bark", "--test-notify"} or (not quiet and (sys.stdout.isatty() or sys.stderr.isatty()))
    if mode in ("--list", "--survey"):
        return list_sites(cfg)
    if mode == "--reset-state":
        return reset_state(cfg, reset_filters)
    if mode == "--test-bark":
        return test_alert(cfg, bark_only=True)
    if mode == "--test-notify":
        return test_alert(cfg, bark_only=False)
    sites, disc_err = discover_sites(cfg, show_warnings)
    if not sites:
        report("WARN: No enabled websites found. Create a commented config with argusttl --init /path/to/site or run argusttl --list to debug.")
        return 2 if disc_err else 0
    results = collect_results(sites, cfg)
    check_mode = "check-only" if mode == "--check-only" else "monitor"
    code = apply_states_and_alert(results, cfg, check_mode)
    if disc_err:
        return max(code, 2)
    return code


if __name__ == "__main__":
    sys.exit(main())
