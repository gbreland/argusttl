# Email

The email notifier lives in `notifiers[].email`.

A blank object with only `doc_url` is disabled.

Enabled email needs `to` (one or more addresses) and `from`.

If `smtp_host` is empty, send with local `mail` or `sendmail`. If `smtp_host` is set, send with SMTP using `smtp_port`, `smtp_user`, `smtp_password`, and `smtp_tls`.

Subject is the alert title. Body is the alert body, a blank line, then the health URL.
