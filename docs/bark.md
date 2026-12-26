# Bark

The Bark notifier lives in `notifiers[].bark`.

Global fields include `url`, `device_groups` (objects with `name`, `device_keys`, `badge_mode`), `alert_level`, `recovery_level`, `volume`, `sound`, `sound_url`, `default_icon`, and `badge_mode`.

Site `bark` may set `device_groups` as names and may override level, volume, sound, markdown, `site_icon`, `image`, and `badge_mode`.

Device keys stay in `/etc`. Never log keys.

Notification titles include the hostname: `web1 Example Site DOWN`.

Badge modes: `disabled`, `unhealthy_sites`, `unhealthy_urls`, `max_severity`, `longest_outage_minutes`. Omit badge when the value is 0. Never send `badge=0`.

Default icon: `https://argusttl.com/icon.png`. Icon order: site `site_icon`, then favicon, then `default_icon`.
