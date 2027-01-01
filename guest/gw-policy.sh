#!/bin/sh
# Gateway v3 policy routing, canary namespaces and forwarding switch.
#
#   gw-policy.sh up [--lab]  boot (gw-policy.service, after nftables.service, before tailscaled):
#                            fail-closed rules + routes, canary netns, THEN forwarding on.
#                            Refuses to start while $NFT_CONF still carries the shipped
#                            placeholder MINI_TS_IP: with it the host canary sees "tailnet
#                            dead" forever and restarts a healthy VM every 5 minutes.
#                            --lab (the stress lab) skips that one check.
#   gw-policy.sh reapply     gw-watch heal: reload $NFT_CONF + re-add anything missing
#   gw-policy.sh tun-route   gw-mihomo ExecStartPost: the UDP and fake-IP routes die with the TUN device
#   gw-policy.sh down        remove the rules (forwarding off first)
#
# Fail-closed by construction (dual stack):
#   pref 5219  iif LAN_IF / CANARY_IF + fwmark TPROXY_MARK -> table 2023: local default dev lo
#              (TCP -> mihomo). Scoped per interface on purpose: an unscoped rule also catches
#              locally created sockets, and a mihomo `routing-mark` that sets bit 0x20 (255
#              does) would route every one of mihomo's own dials into the loopback table.
#   pref 5220  iif LAN_IF / CANARY_IF  -> table 2022: default dev TUN_IF (UDP -> mihomo), and
#                                         `unreachable default` underneath (v4 + v6)
#   main       FAKE_IP_NET dev TUN_IF: the fake-IP answers mihomo hands to the guest's own
#                                         processes; without the route they die at the output chain
# 5220 outranks tailscaled's 5230 `lookup main suppress_prefixlength 0`, so nothing from
# a client can ever fall through to `main` (home LAN routes, DHCP routes, the WAN). With
# mihomo dead its TUN and route vanish and the unreachable route answers.
# Additions only, never delete-then-add: a re-apply must not open a leak window.
set -eu

ENV=${GW_ENV:-/etc/gw/gw.env}
# shellcheck disable=SC1090
[ -r "$ENV" ] && . "$ENV"
LAN_IF=${LAN_IF:-tailscale0}
WAN_IF=${WAN_IF:-lima0}
CANARY_IF=${CANARY_IF:-gwk0}
TARGET_IF=${TARGET_IF:-gwkt0}
TUN_IF=${TUN_IF:-Meta}
CANARY_TARGET=${CANARY_TARGET:-198.19.254.254}
TPROXY_MARK=${TPROXY_MARK:-0x20}
FAKE_IP_NET=${FAKE_IP_NET:-198.18.0.0/16}   # = mihomo dns.fake-ip-range
NFT_CONF=${NFT_CONF:-/etc/nftables.conf}
MINI_TS_PLACEHOLDER=100.64.0.99             # the value templates/nftables.conf ships with
FAILCLOSED_TABLE=2022
TPROXY_TABLE=2023

has_rule() {  # <-4|-6> <pref> <ERE>...: one rule at that pref where every pattern matches.
  fam=$1 pref=$2   # Patterns one by one: `ip rule` prints mark and interface in either order.
  shift 2
  lines=$(ip "$fam" rule show pref "$pref") || return 1
  for pat in "$@"; do
    lines=$(printf '%s\n' "$lines" | grep -E -- "$pat") || return 1
  done
}

tun_is_up() { ip -o link show "$TUN_IF" 2>/dev/null | grep -q '[<,]UP[,>]'; }

rules() {
  for fam in -4 -6; do
    # unreachable first: there is never a moment with the iif rule pointing at an empty table
    ip "$fam" route replace unreachable default metric 4294967295 table $FAILCLOSED_TABLE
    for ifc in "$LAN_IF" "$CANARY_IF"; do
      # "[detached]" shows while the interface does not exist yet (boot: before tailscaled)
      has_rule "$fam" 5220 "iif $ifc( \[detached\])?( |$)" "lookup $FAILCLOSED_TABLE" \
        || ip "$fam" rule add pref 5220 iif "$ifc" lookup $FAILCLOSED_TABLE
    done
  done
  has_rule -4 5220 "iif $WAN_IF( \[detached\])?( |$)" "to $FAKE_IP_NET( |$)" "lookup $FAILCLOSED_TABLE" \
    || ip -4 rule add pref 5220 iif "$WAN_IF" to "$FAKE_IP_NET" lookup $FAILCLOSED_TABLE
  ip -4 route replace local default dev lo table $TPROXY_TABLE
  tproxy_ok=1
  for ifc in "$LAN_IF" "$CANARY_IF"; do
    has_rule -4 5219 "iif $ifc( \[detached\])?( |$)" "fwmark $TPROXY_MARK/$TPROXY_MARK" "lookup $TPROXY_TABLE" || tproxy_ok=0
  done
  has_rule -4 5219 "iif $WAN_IF( \[detached\])?( |$)" "to $FAKE_IP_NET( |$)" "fwmark $TPROXY_MARK/$TPROXY_MARK" "lookup $TPROXY_TABLE" || tproxy_ok=0
  if [ "$tproxy_ok" -eq 0 ]; then
    # The whole preference is replaced: a rule of an earlier version (mark without mask) or
    # a missing one goes with the rest instead of failing on "file exists". 5220 underneath
    # keeps the path closed while the rules are swapped.
    while ip -4 rule del pref 5219 2>/dev/null; do :; done
    for ifc in "$LAN_IF" "$CANARY_IF"; do
      ip -4 rule add pref 5219 iif "$ifc" fwmark "$TPROXY_MARK/$TPROXY_MARK" lookup $TPROXY_TABLE
    done
    ip -4 rule add pref 5219 iif "$WAN_IF" to "$FAKE_IP_NET" fwmark "$TPROXY_MARK/$TPROXY_MARK" lookup $TPROXY_TABLE
  fi
  tun_route_if_up
}

tun_route_if_up() {
  tun_is_up || return 0
  ip -4 route replace default dev "$TUN_IF" table $FAILCLOSED_TABLE
  ip -4 route replace "$FAKE_IP_NET" dev "$TUN_IF"
}

# gw-watch's canary: netns gwk (client side, behaves like a tailnet client) and gwkt
# (echo target, reachable only by mihomo dialling DIRECT). No WAN, no home LAN involved.
canary() {
  [ -e /run/netns/gwk ] || ip netns add gwk
  [ -e /run/netns/gwkt ] || ip netns add gwkt
  veth gwk k1 "$CANARY_IF" 169.254.77.1/30 169.254.77.2/30
  veth gwkt t1 "$TARGET_IF" 169.254.78.1/30 169.254.78.2/30
  ip -n gwkt addr replace "$CANARY_TARGET/32" dev t1
  ip route replace "$CANARY_TARGET/32" via 169.254.78.2 dev "$TARGET_IF"
}

# veth <netns> <peer> <host-if> <host-addr> <peer-addr>: the pair is counted as present only
# with both ends up (a host-side link outlives its netns end when the netns is deleted); a
# half pair is removed and built again. Addresses and links are replaced/set, so re-running
# never fails on "file exists".
veth() {
  if ! { ip link show "$3" >/dev/null 2>&1 && ip -n "$1" link show "$2" >/dev/null 2>&1; }; then
    ip link del "$3" 2>/dev/null || true
    ip link add "$3" type veth peer name "$2" netns "$1"
  fi
  ip addr replace "$4" dev "$3"
  ip -n "$1" addr replace "$5" dev "$2"
  ip link set "$3" up
  ip -n "$1" link set lo up
  ip -n "$1" link set "$2" up
  ip -n "$1" route replace default via "${4%/*}"
}

forwarding() {  # <0|1>
  sysctl -q -w net.ipv4.ip_forward="$1" net.ipv6.conf.all.forwarding="$1"
}

nic_offload() {
  # Tailscale exit-node UDP GRO forwarding, WAN fq qdisc (BBR pacing + per-flow fairness),
  # and 4-vCPU RPS/RFS on WAN_IF (best-effort).
  if command -v tc >/dev/null 2>&1; then
    tc qdisc replace dev "$WAN_IF" root fq 2>/dev/null || true
  fi
  if command -v ethtool >/dev/null 2>&1; then
    ethtool -K "$WAN_IF" rx-udp-gro-forwarding on rx-gro-list off 2>/dev/null || true
  fi
  if [ -w "/sys/class/net/$WAN_IF/queues/rx-0/rps_cpus" ]; then
    echo f > "/sys/class/net/$WAN_IF/queues/rx-0/rps_cpus" 2>/dev/null || true
  fi
  if [ -w "/sys/class/net/$WAN_IF/queues/rx-0/rps_flow_cnt" ]; then
    echo 4096 > "/sys/class/net/$WAN_IF/queues/rx-0/rps_flow_cnt" 2>/dev/null || true
  fi
}

nft_define() {  # <name>: value of `define <name> = ...` in $NFT_CONF (the first match)
  sed -n "s/^[[:space:]]*define[[:space:]]*$1[[:space:]]*=[[:space:]]*\"\{0,1\}\([0-9a-fA-F.:]\{1,45\}\).*/\1/p" "$NFT_CONF" | head -n 1
}

check_mini_ts_ip() {  # production only: the host canary needs the Mac mini's real tailnet address
  ip4=$(nft_define MINI_TS_IP)
  case $ip4 in
    "$MINI_TS_PLACEHOLDER")
      echo "gw-policy: MINI_TS_IP in $NFT_CONF is still the placeholder $MINI_TS_PLACEHOLDER." >&2
      echo "gw-policy: set it to the Mac mini host's own tailnet address (tailscale ip -4 on the mini), then: systemctl restart gw-policy.service" >&2
      exit 1 ;;
    100.6[4-9].*|100.[7-9][0-9].*|100.1[01][0-9].*|100.12[0-7].*) ;;
    *)
      echo "gw-policy: MINI_TS_IP in $NFT_CONF is '${ip4:-missing}', not a tailnet address (100.64.0.0/10). gw stays closed." >&2
      exit 1 ;;
  esac
}

case ${1:-} in
  up)
    [ "${2:-}" = --lab ] || check_mini_ts_ip
    nft list table inet gateway >/dev/null 2>&1 || { echo "gw-policy: firewall not loaded, refusing" >&2; exit 1; }
    rules
    canary
    nic_offload
    forwarding 1 ;;
  reapply)
    nft -f "$NFT_CONF"
    rules
    canary
    nic_offload ;;
  tun-route)
    i=0
    until tun_is_up; do
      i=$((i + 1)); [ $i -le 200 ] || { echo "gw-policy: $TUN_IF never came up" >&2; exit 1; }
      sleep 0.05
    done
    ip -4 route replace unreachable default metric 4294967295 table $FAILCLOSED_TABLE
    tun_route_if_up ;;
  down)
    forwarding 0
    for fam in -4 -6; do
      while ip "$fam" rule del pref 5220 2>/dev/null; do :; done
    done
    while ip -4 rule del pref 5219 2>/dev/null; do :; done ;;
  *) echo "usage: gw-policy.sh up [--lab]|reapply|tun-route|down" >&2; exit 2 ;;
esac
