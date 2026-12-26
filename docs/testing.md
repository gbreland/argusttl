# Testing

Fixtures live in `testsites/`. See `testsites/README`.

Serve them:

```
bash scripts/serve-testsites.sh
```

Install a site global config:

```
sudo bash scripts/use-test-config.sh <site-name>
```

Then:

```
sudo argusttl --list
sudo argusttl --check-only
```

Invalid JSON sites: `invalid-json`, `invalid-global-json`, `invalid-site-schema`.
