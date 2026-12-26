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
```

Invalid JSON sites: `invalid-json`, `invalid-global-json`, `invalid-site-schema`.
