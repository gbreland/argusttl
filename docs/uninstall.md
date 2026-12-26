# Uninstall

```
sudo bash ./uninstall.sh
```

`--yes` skips the confirm prompt.

Removed: cron, binary, symlink, built-in notifiers, `/etc/argusttl`, `/var/lib/argusttl`, `/var/log/argusttl`, lock file, tmpfiles rule, and the dedicated `argusttl` account when it is the dedicated service account.

Left in place: every `health/argusttl.config` file.
