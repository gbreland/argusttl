# Installation

Source install from `local-web-monitor/`:

```
sudo bash ./install.sh
```

The installer checks dependencies first. It does not install packages. If a critical command is missing, it prints the names and exits.

Critical commands: `curl`, `python3`, `logger`, `runuser`, `crond`, `find`, `awk`, `hostname`, `useradd`, `getent`, `install`, `sha256sum`, `date`, `mktemp`, `chown`, `chmod`, `mv`, `rm`, `env`, `timeout`, `systemctl`.

`flock` is optional. If it is missing, the installer prints this red warning and continues:

```
WARN: The command "flock" is missing which might cause the cron to spawn multiple monitor processes. To fix this install flock and run the install.sh script again
```

Bark prompt: paste device keys one per line. A blank line ends the list after at least one key. Keys go to `DefaultGroup`. `--rotate-key` replaces those keys.

Email prompt is optional. A blank recipient list leaves the email notifier with only `doc_url`.

Every install rebuilds `/etc/cron.d/argusttl`.

Cron with flock:

```
* * * * * argusttl flock -n /run/lock/argusttl.lock timeout -k 50s 300s /usr/local/sbin/argusttl --quiet >/dev/null 2>&1
```

Package install uses `/usr/sbin/argusttl`. See [packages.md](packages.md).
