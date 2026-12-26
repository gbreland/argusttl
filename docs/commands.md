# Commands

```
argusttl --list
argusttl --check-only
argusttl --test-bark
argusttl --test-notify
argusttl --hash VALUE
argusttl --quiet
argusttl --verbose
argusttl --help
```

`--help` includes `View logs: sudo journalctl -t argusttl -f`.

`--list` shows each site and URL. Invalid config shows `WARN: Invalid config in`. A wrong OK body shows `Problem: The page responded but did not return "OK"`.

`--hash` exits 0 on match and 1 on mismatch. It does not print the stored hash. It may run without sudo.
