# ArgusTTL

ArgusTTL watches website health URLs and sends alerts when a check fails.

Domain: [argusttl.com](https://argusttl.com)

A site is monitored only after it has `health/argusttl.config`. Each URL must return HTTP 200 and body `OK` within its TTL.

## Quick install

```
cd local-web-monitor
sudo bash ./install.sh
```

View logs:

```
sudo journalctl -t argusttl -f
```

## Docs

- [Installation](docs/installation.md)
- [Uninstall](docs/uninstall.md)
- [Global config](docs/global-config.md)
- [Site config](docs/site-config.md)
- [Bark](docs/bark.md)
- [Email](docs/email.md)
- [Custom programs](docs/custom-programs.md)
- [Commands](docs/commands.md)
- [Health hash](docs/health-hash.md)
- [Testing](docs/testing.md)
- [Packages](docs/packages.md)
