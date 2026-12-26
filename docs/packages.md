# Packages

Package name: `argusttl` 1.0.0

Build:

```
bash packaging/build-packages.sh
```

Output is in `dist/`.

Distro packages install `/usr/sbin/argusttl` and symlink `/usr/bin/argusttl`. Built-in notifiers go to `/usr/lib/argusttl/notifiers/`. Example configs go to `/usr/share/argusttl/`. Cron uses `/usr/sbin/argusttl` with `timeout -k 50s 300s` and `flock` when `util-linux` is a dependency.

Package install does not prompt for Bark keys. It prints: `Edit /etc/argusttl/config.json and add Bark device keys to DefaultGroup.`

Source install still uses `/usr/local/sbin/argusttl`.
