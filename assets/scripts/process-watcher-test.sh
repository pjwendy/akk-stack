#!/usr/bin/env bash
# Tests process-watcher.pl in dry-run mode against three CPU burners of its own (no server needed):
#   a busy process          -> flagged (over 30% for the grace time)
#   a busy "./zone"         -> flagged (over the zone threshold, 95%)
#   one busy, then idle     -> NOT flagged, although its lifetime average is high (what killed eq1's
#                              Great Divide in the Ring War, 30 Dec 2026: ps's pcpu is a lifetime average)
#   a "./zone" at about 50% -> NOT flagged (busy, not a runaway)
set -u
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'kill $B $Z $W $H 2>/dev/null; rm -rf "$tmp"' EXIT

perl -e '$0="pwtest-busy"; while(1){}' & B=$!
bash -c 'exec -a ./zone perl -e "while(1){} # pwtest-zone"' & Z=$!
perl -e '$0="pwtest-wasbusy"; my $t=time+4; while(time<$t){} sleep 60' & W=$!
# about half a core: 50 ms busy, 50 ms asleep
bash -c 'exec -a ./zone perl -MTime::HiRes=time,sleep -e "while(1){ my \$t=time+0.05; while(time<\$t){} sleep 0.05 } # pwtest-half"' & H=$!
sleep 4

PROCESS_WATCHER_DRY_RUN=1 PROCESS_WATCHER_INTERVAL=1 PROCESS_WATCHER_SECONDS=3 PROCESS_WATCHER_ZONE_SECONDS=3 \
PROCESS_WATCHER_IGNORE='^(?!.*pwtest)' PROCESS_WATCHER_LOG="$tmp/kill.log" \
    timeout 8 perl "$here/process-watcher.pl" >/dev/null

fail=0
check() {  # pattern, expected count (0 or more than 0)
    local n; n=$(grep -c -- "$1" "$tmp/kill.log" 2>/dev/null); n=${n:-0}
    if { [ "$2" = 0 ] && [ "$n" != 0 ]; } || { [ "$2" != 0 ] && [ "$n" = 0 ]; }; then
        echo "FAIL: $1 flagged $n times (wanted ${2/1/some})"; fail=1
    else
        echo "ok: $1 flagged $n times"
    fi
}
check 'pwtest-busy\]' 1
check 'pwtest-zone\]' 1
check 'pwtest-wasbusy' 0
check 'pwtest-half' 0
exit $fail
