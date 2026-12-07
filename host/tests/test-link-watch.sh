#!/bin/bash
# Unit tests for link-watch.sh: fake ifconfig / networksetup, a temp log and state dir.
#   usage: host/tests/test-link-watch.sh   -> "link-watch tests: N passed, M failed"
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
L=$HERE/../link-watch.sh
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
pass=0 fail=0
mkdir -p "$TMP/bin"
cat > "$TMP/bin/ifconfig" <<STUB
#!/bin/sh
echo "en0: flags=8863<UP,BROADCAST,SMART,RUNNING> mtu 1500"
printf '\toptions=6463<TSO4,TSO6,CHANNEL_IO,PARTIAL_CSUM>\n'
if [ "\$(cat $TMP/status)" = active ]; then printf '\tstatus: active\n'; else printf '\tstatus: inactive\n'; fi
if [ "\$(cat $TMP/status)" = active ]; then printf '\tinet 192.168.9.10 netmask 0xffffff00 broadcast 192.168.9.255\n'; fi
exit 0
STUB
cat > "$TMP/bin/networksetup" <<STUB
#!/bin/sh
echo "networksetup \$*" >> $TMP/calls
printf 'Current: %s\nActive: none\n' "\$(cat $TMP/media)"
exit 0
STUB
chmod +x "$TMP/bin/"*
run() { IFCONFIG="$TMP/bin/ifconfig" NETWORKSETUP="$TMP/bin/networksetup" LINK_LOG="$TMP/watch.log" LINK_STATE_DIR="$TMP/state" "$L"; }
check() { if eval "$2"; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL $1"; fi; }
lines() { wc -l < "$TMP/watch.log" | tr -d ' '; }
: > "$TMP/calls"; echo active > "$TMP/status"; echo 2500Base-T > "$TMP/media"
run
check "first run logs one line" "[[ \$(lines) == 1 ]]"
check "ISO-8601 UTC timestamp and the full state" \
  "grep -qE '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z link-watch: en0 status=active media=2500Base-T ip=192.168.9.10 \(was: unknown\)\$' '$TMP/watch.log'"
run; run; run
check "an unchanged link is not logged again" "[[ \$(lines) == 1 ]]"
echo inactive > "$TMP/status"; run
check "link down is logged" "[[ \$(lines) == 2 ]]"
check "link down line shows the previous state" "grep -q 'status=inactive .* (was: status=active' '$TMP/watch.log'"
echo active > "$TMP/status"; echo 1000Base-T > "$TMP/media"; run
check "a speed change is logged" "[[ \$(lines) == 3 ]]"
check "speed change line" "tail -1 '$TMP/watch.log' | grep -q 'media=1000Base-T'"
# Read-only: it asks networksetup for the media and never for anything else.
check "never changes the port" "! grep -qv 'networksetup -getmedia Ethernet' '$TMP/calls'"
echo "link-watch tests: $pass passed, $fail failed"
(( fail == 0 ))
