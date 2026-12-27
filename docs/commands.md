# Commands

```
argusttl --list
argusttl --check-only
argusttl --test-bark
argusttl --test-notify
argusttl --init DIR
argusttl --hash VALUE
argusttl --quiet
argusttl --verbose
argusttl --help
```

`--help` includes `View logs: sudo journalctl -t argusttl -f`.

`--list` uses the same `search_paths` and `search_depth` walk as cron and `--check-only`. It shows each site and URL. Invalid config shows `WARN: Invalid config in`. An HTTP 3xx response shows `WARN` and the redirected URL. A failed check shows the HTTP status, the slow-response time, or the body between `---------` lines. The end of `--list` prints a discovery summary: sites scanned, correctly configured, invalid or missing config, online, offline, warnings, URLs checked, and URLs that returned OK.

`--check-only` probes the same sites as cron. For each URL it prints the last notification time and the next notification time from saved state. It does not send notifications and it does not write state.

`--init DIR` copies the commented example into `DIR/health/argusttl.config`. It does not overwrite an existing file. It may run without sudo.

`--hash` exits 0 on match and 1 on mismatch. It does not print the stored hash. It may run without sudo.
