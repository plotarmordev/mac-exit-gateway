#!/bin/bash
# link-watch: 30 s macOS LaunchDaemon (com.mac-exit-gateway.link-watch) for the Mac's wired Ethernet.
# Writes one line to the log whenever the link's status, speed or address changes, and nothing
# else. It never touches the port: a bounce issued from far away would cut the only way in.
#
#   usage: link-watch.sh
#   env:   LINK_IF=en0  LINK_SERVICE="Ethernet" (the name `networksetup -listallhardwareports` shows)
#          LINK_LOG=/var/log/link-watch.log  LINK_STATE_DIR=/var/db/link-watch
#   test seams (default = the real macOS command): IFCONFIG NETWORKSETUP
set -euo pipefail

IF=${LINK_IF:-en0}
SERVICE=${LINK_SERVICE:-Ethernet}
LOG=${LINK_LOG:-/var/log/link-watch.log}   # rotated by gateway.newsyslog.conf
STATE_DIR=${LINK_STATE_DIR:-/var/db/link-watch}
IFCONFIG=${IFCONFIG:-ifconfig}
NETWORKSETUP=${NETWORKSETUP:-networksetup}

# (awk never exits early: with pipefail a writer killed by SIGPIPE would fail the whole line)
status=$($IFCONFIG "$IF" 2>/dev/null | awk '$1=="status:" && !s {s=$2} END{print s}')
status=${status:-absent}
ip=$($IFCONFIG "$IF" 2>/dev/null | awk '$1=="inet" && !s {s=$2} END{print s}')
ip=${ip:-none}
# (`networksetup -getmedia` prints "Current: <media>" on macOS 27, older systems "Current Settings: <media>")
media=$($NETWORKSETUP -getmedia "$SERVICE" 2>/dev/null | awk '$1=="Current:" || $1=="Current" {if (!s) {sub(/^(Current:|Current Settings:) ?/,""); s=$0}} END{print s}')
media=${media:-unknown}
cur="status=$status media=$media ip=$ip"

mkdir -p "$(dirname "$LOG")" "$STATE_DIR" 2>/dev/null || true
prev=$(cat "$STATE_DIR/last" 2>/dev/null || true)
if [[ $prev != "$cur" ]]; then
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) link-watch: $IF $cur (was: ${prev:-unknown})" >> "$LOG"
  echo "$cur" > "$STATE_DIR/last" 2>/dev/null || true
fi
