# Custom programs

The `program` notifier runs each absolute path in `paths`. Each program receives the alert JSON on stdin. Exit 0 means success.

Custom notifiers are executable files in `/etc/argusttl/notifiers.d/`. The file name is the notifier name. The file must be a regular executable, not a symlink.

One alert can run Bark, email, and a program together.

Example:

```
#!/usr/bin/env bash
# Read one JSON alert from stdin. Exit 0 on success.
python3 -c 'import json,sys; json.load(sys.stdin)'
```
