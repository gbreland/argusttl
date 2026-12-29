# Installation

Source install from the repo root:

```
sudo bash ./install.sh
```

The installer checks dependencies first. It does not install packages. Each check prints `<command> - Passed` or `<command> - Failed`. Python includes the version, for example `Python 3.9.16 - Passed`. If a required command failed, the installer exits.

Checked commands: `python3`, `flock`, `curl`, `logger`, `runuser`, `crond`, `find`, `awk`, `hostname`, `useradd`, `getent`, `install`, `sha256sum`, `timeout`, `systemctl`. The installer does not check `chown`, `chmod`, `mv`, or `rm`.

`flock` is optional. If it is missing, the installer prints `flock - Failed` and this red warning, then continues:

```
WARN: The command "flock" is missing which might cause the cron to spawn multiple monitor processes. To fix this install flock and run the install.sh script again
```

System Setup writes `/etc/argusttl/config.json`. First install prints `Wrote /etc/argusttl/config.json`. Reinstall prints `Updated /etc/argusttl/config.json`.

Site Search prompt asks for search paths, then search depth. The first path starts as `/var/www/html/` in the input. Edit it or press Enter to keep it, then add more paths. A later blank path ends the list. Blank depth uses `2`. A path that is not a directory prints `WARN: Directory does not exist` and is still stored.

Bark prompt is optional. Enter keys separated by a space, tab, or comma. A blank line with no keys leaves Bark disabled and prints `No Bark keys so Bark notifier will not be active.` Keys go to `DefaultGroup`. `--rotate-key` replaces those keys.

Email prompt is optional. Enter addresses separated by a space, tab, or comma. A blank list leaves the email notifier with only `doc_url` and prints `No recipients so Email notifier will not be active.` If Bark and email are both skipped, the installer prints an Incomplete Setup section: `No notification methods were defined so ArgusTTL will not work.` Then: `You must manually configure ArgusTTL or run the installer again.`

Every install rebuilds `/etc/cron.d/argusttl`.

Cron with flock:

```
* * * * * argusttl flock -n /run/lock/argusttl.lock timeout -k 50s 300s /usr/local/sbin/argusttl --quiet >/dev/null 2>&1
```

Package install uses `/usr/sbin/argusttl`. See [packages.md](packages.md).
