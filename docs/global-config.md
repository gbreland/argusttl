# Global config

File: `/etc/argusttl/config.json`

Mode `0640`, owner `root:argusttl`.

Keys that start with `_` are comments. The monitor ignores them. Each root `_comment_<property>` sits above the property. A blank line sits above every `_comment` other than the root `_comment`. Nested notifier details use `doc_url`.

`hostname` is the server name in notifications. Empty uses the system hostname command. A site `hostname` overrides this value.

`--list`, `--check-only`, and cron all walk `search_paths` with `search_depth`. A `health/` directory deeper than that depth is not monitored.

`max_ttl` is the actual wait for one HTTP response. Default 60 seconds. `url_ttl` is the expected response time. Default 10 seconds. If the response is slower than `ttl`, the check fails even when the body is `OK`.

A notifier with only `doc_url` is blank and disabled. `program.paths` holds absolute executables.

Invalid JSON logs `WARN: Invalid config in /etc/argusttl/config.json: <reason>` and exits 2. The reason includes the JSON line and column when the parser reports them.

See `src/share/config.json.example`.
