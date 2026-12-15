#!/bin/sh

if [ "$#" -ne 1 ]; then
    printf '%s\n' 'Usage: install-hooks.sh /path/to/Chatterbox' >&2
    exit 2
fi

result=0
"$1" install-hook claude || result=1
"$1" install-hook codex || result=1
exit "$result"
