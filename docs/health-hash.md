# Health hash

Install creates `health_hash` in `/etc/argusttl/config.json`.

The monitor adds `hash=` on every health URL (`?hash=` or `&hash=`). If the hash is empty, it does not add the param.

A health script can ignore a request without the secret hash:

```
argusttl --hash "$hash"
```

Exit 0 means the value matches. Exit 1 means it does not. The command does not print the stored hash.
