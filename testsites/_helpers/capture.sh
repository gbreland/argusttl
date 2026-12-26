#!/usr/bin/env bash
python3 -c 'import json,sys,pathlib; pathlib.Path("/tmp/argusttl-capture.json").write_text(sys.stdin.read())'
