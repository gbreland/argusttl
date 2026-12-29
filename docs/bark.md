# Bark

The Bark notifier lives in `notifiers[].bark`.

Global fields include `url`, `device_groups` (objects with `name`, `device_keys`, `badge_mode`), `alert_level`, `recovery_level`, `volume`, `sound`, `sound_url`, `default_icon`, and `badge_mode`.

Site `bark` may set `device_groups` as names and may override level, volume, sound, markdown, `site_icon`, `image`, and `badge_mode`.

Bark `markdown` is the message text, not a boolean. Site `"markdown": true` sends the notification body as that markdown text. Do not send `markdown: true` to the API; Bark then ignores `body` and the phone shows `true`.

Device keys stay in `/etc`. Never log keys.

Notification titles include the hostname: `web1 Example Site DOWN`.

Notifications for the same `site_group` in one monitor run are sent as one message. The body starts with the local date and time, then a blank line, then each site as `name - DOWN` and a `|` line with the fail reason. When the body is not `OK`, that line ends with `Returned:` and the raw response follows with no label. In markdown mode the raw response is a fenced code block. Empty or null site fields do not count as set. The first real value in path order wins (`sound`, icon, level).

Badge modes: `disabled`, `unhealthy_sites`, `unhealthy_urls`, `max_severity`, `longest_outage_minutes`. Omit badge when the value is 0. Never send `badge=0`.

Default icon: `https://argusttl.com/icon.png`. Icon order: site `site_icon`, then favicon, then `default_icon`.
