#!/bin/bash
# both-shells.sh: the offline suite under macOS /bin/bash 3.2 and a current bash,
# at the same time. The pre-push hook runs it; each shell takes about 5 minutes.
# Every test writes to its own mktemp directory, so the two runs do not collide.
#   bash .dev/tests/both-shells.sh /opt/homebrew/bin/bash
set -uo pipefail
modern_bash="$1"
logs=$(mktemp -d)
trap 'rm -r -f "$logs"' EXIT

SLACKER_SKIP_LIVE=1 /bin/bash ./.dev/tests/run.sh >"$logs/bash3" 2>&1 &
old=$!
SLACKER_SKIP_LIVE=1 "$modern_bash" ./.dev/tests/run.sh >"$logs/bash5" 2>&1 &
new=$!

status=0
# A failing shell prints its whole log; a passing one prints its tally.
report() {
    local name="$1" pid="$2"
    if wait "$pid"; then
        tail -1 "$logs/$name" | sed "s/^/$name: /"
    else
        echo "== $name failed:"
        cat "$logs/$name"
        status=1
    fi
}
report bash3 "$old"
report bash5 "$new"
exit "$status"
