# Testing

Fixtures live in `testsites/`. See `testsites/README`.

Apache serves them at `http://127.0.0.1/argusttl/testsites/`.

Install a site global config:

```
sudo bash scripts/use-test-config.sh <site-name>
```

Then:

```
sudo argusttl --list
sudo argusttl --check-only
sudo argusttl --reset-state
```

`--reset-state` clears the last notification time so the next monitor run can notify again without waiting for `reminder_seconds`. Optional names match a site, `site_group`, or URL:

```
sudo argusttl --reset-state ArgusTTL-testsites
```

Invalid JSON sites: `invalid-json`, `invalid-global-json`, `invalid-site-schema`.
