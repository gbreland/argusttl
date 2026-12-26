# Site config

File: `health/argusttl.config`

Root properties are shared notification metadata. Nested URL and notifier properties have no comment keys.

`hostname` overrides the `/etc` hostname for this site.

`site_group` is metadata for every notifier. Default is the site name.

`notifiers` uses the same object structure as `/etc`. Omit `notifiers` to use the enabled global notifiers. If `notifiers` is present, that list is the full set. A missing type is not used. Defined site fields override global fields.

Site `bark.device_groups` is a list of `/etc` group names, for example `'DefaultGroup'`. Device keys, Bark url, and `smtp_password` stay in `/etc`.

`urls` must be a non-empty array. URLs should be in severity order with the most severe check last. Reject placeholder `'https://YOUR-HOST/health'`.

Invalid site JSON logs `WARN: Invalid config in <path>: <reason>` and skips that site.

Create a commented file in a site directory:

```
argusttl --init /var/www/html/research-ai
```

The example is `src/share/argusttl.config.example`. Keys that start with `_` are comments. The monitor ignores them.
