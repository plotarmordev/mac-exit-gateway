#!/bin/bash
# Checks gw-policy.sh (POSIX sh, so it runs here too) with stubbed commands.
#
# 1. The MINI_TS_IP guard: the gateway must refuse to start on the shipped placeholder, and
#    the lab must be able to skip that check. After the guard the script needs nftables, which
#    macOS lacks: "firewall not loaded" is the expected next stop and proves the guard let it
#    through.
# 2. The policy rules and the canary links, against a stub `ip` that keeps rules the way the
#    kernel does and refuses a duplicate: a second start must add nothing, a rule of an earlier
#    version is replaced, the field order of `ip rule show` does not matter, rules for an
#    interface that does not exist yet are kept, and a canary veth that lost its netns end is
#    built again.
#
#   usage: host/tests/test-gw-policy.sh   -> "gw-policy tests: N passed, M failed"
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
P=$HERE/../../guest/gw-policy.sh
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
pass=0 fail=0
conf() {  # <define line>
  printf '#!/usr/sbin/nft -f\ndefine LAN_IF = "tailscale0"\n%s\ndefine TPROXY_PORT = 7893\n' "$1" > "$TMP/nftables.conf"
}
run() { GW_ENV=/dev/null NFT_CONF="$TMP/nftables.conf" sh "$P" up "$@" 2>&1; rc=$?; echo "rc=$rc"; return 0; }
check() { if [[ $2 == *"$3"* ]]; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL $1: wanted '$3' in: $2"; fi; }
check_not() { if [[ $2 != *"$3"* ]]; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL $1: did not want '$3' in: $2"; fi; }
o=$(conf 'define MINI_TS_IP = 100.64.0.99'; run)
check "the shipped placeholder is refused" "$o" "still the placeholder 100.64.0.99"
check "the operator is told what to do" "$o" "tailscale ip -4"
check "refused before anything else" "$o" "rc=1"
check_not "refused: no firewall step" "$o" "firewall not loaded"
o=$(conf 'define MINI_TS_IP = 192.168.9.5'; run)
check "a LAN address is refused" "$o" "not a tailnet address"
o=$(conf 'define SOMETHING_ELSE = 1'; run)
check "a missing MINI_TS_IP is refused" "$o" "'missing'"
o=$(conf 'define MINI_TS_IP = 100.101.5.6'; run)
check "a real tailnet address passes the guard" "$o" "firewall not loaded"
o=$(conf 'define MINI_TS_IP = 100.100.100.101'; run)
check "the whole 100.64.0.0/10 range passes" "$o" "firewall not loaded"
o=$(conf 'define MINI_TS_IP = 100.64.0.99'; run --lab)
check "--lab skips the guard (the stress lab ships the placeholder)" "$o" "firewall not loaded"
o=$(conf 'define MINI_TS_IP = 100.64.0.99'; sh "$P" reapply 2>&1; true)
check_not "reapply never runs the guard" "$o" "placeholder"
o=$(sh "$P" bogus 2>&1; true)
check "usage" "$o" "usage: gw-policy.sh up [--lab]|reapply|tun-route|down"

# ---- policy rules and canary links, with a stub iproute2
mkdir -p "$TMP/bin" "$TMP/state"
export IP_STATE="$TMP/state"
cat > "$TMP/bin/ip" <<'EOF'
#!/bin/bash
# Stub of iproute2's `ip` for this test. Rules live in $IP_STATE/rule-<family>-<pref>, one per
# line, in the kernel's field order (or with iif first when IP_ORDER=iif-first, as other
# iproute2 versions print). A duplicate is refused like the kernel does. Everything the script
# only calls for its effect succeeds; rules and links are logged to $IP_STATE/calls.
S=$IP_STATE
a=("$@")
case " $* " in
  *" rule show pref "*)
    f=$S/rule-${a[0]}-${a[4]}; [[ -f $f ]] && cat "$f"; exit 0 ;;
  *" rule add pref "*)
    f=$S/rule-${a[0]}-${a[4]}; ifc=${a[6]}
    if [[ -f $f ]] && grep -q " iif $ifc " "$f"; then echo "RTNETLINK answers: File exists" >&2; exit 2; fi
    if [[ ${a[7]} == to && ${a[9]} == fwmark ]]; then
      if [[ ${IP_ORDER:-} == iif-first ]]; then line="${a[4]}:	from all to ${a[8]} iif $ifc fwmark ${a[10]} lookup ${a[12]}"
      else line="${a[4]}:	from all to ${a[8]} fwmark ${a[10]} iif $ifc lookup ${a[12]}"; fi
    elif [[ ${a[7]} == to ]]; then
      line="${a[4]}:	from all to ${a[8]} iif $ifc lookup ${a[10]}"
    elif [[ ${a[7]} == fwmark ]]; then
      if [[ ${IP_ORDER:-} == iif-first ]]; then line="${a[4]}:	from all iif $ifc fwmark ${a[8]} lookup ${a[10]}"
      else line="${a[4]}:	from all fwmark ${a[8]} iif $ifc lookup ${a[10]}"; fi
    else line="${a[4]}:	from all iif $ifc lookup ${a[8]}"; fi
    echo "$line" >> "$f"; echo "rule-add ${a[0]} ${a[4]} $ifc" >> "$S/calls"; exit 0 ;;
  *" rule del pref "*)
    f=$S/rule-${a[0]}-${a[4]}
    if [[ -f $f ]]; then rm -f "$f"; echo "rule-del ${a[0]} ${a[4]}" >> "$S/calls"; exit 0; fi
    exit 2 ;;
  *" link show "*)
    if [[ ${a[0]} == -n ]]; then [[ -e $S/peer-${a[1]}-${a[4]} ]]
    else name=${a[@]: -1}; [[ $name != Meta && -e $S/link-$name ]]; fi
    exit $? ;;
  *" link add "*)
    touch "$S/link-${a[2]}" "$S/peer-${a[9]}-${a[7]}"; echo "link-add ${a[2]}" >> "$S/calls"; exit 0 ;;
  *" link del "*)
    rm -f "$S/link-${a[2]}"; exit 0 ;;
  *) exit 0 ;;
esac
EOF
printf '#!/bin/sh\nexit 0\n' > "$TMP/bin/nft"          # "nft list table inet gateway": loaded
cp "$TMP/bin/nft" "$TMP/bin/sysctl"
chmod +x "$TMP/bin/"*
printf 'LAN_IF=tailscale0\nCANARY_IF=gwk0\nTARGET_IF=gwkt0\nTUN_IF=Meta\nCANARY_TARGET=198.19.254.254\nTPROXY_MARK=0x20\nFAKE_IP_NET=198.18.0.0/16\n' > "$TMP/gw.env"
lab() { PATH="$TMP/bin:$PATH" GW_ENV="$TMP/gw.env" NFT_CONF="$TMP/nftables.conf" sh "$P" up --lab 2>&1; echo "rc=$?"; }
count() { grep -c "^$1" "$TMP/state/calls" 2>/dev/null || true; }   # <log prefix> -> n (0 when no log)
r5219() { cat "$TMP/state/rule--4-5219" 2>/dev/null; }
wipe_rules() { rm -f "$TMP/state"/rule-* "$TMP/state/calls"; }

o=$(lab)
check "first start (--lab): rules, canary links, forwarding on" "$o" "rc=0"
check_not "first start: no kernel refusal" "$o" "File exists"
check "first start adds exactly the eight policy rules (2 interfaces x 5220 v4+v6, 1 x 5220 WAN fake-IP, 3 x 5219)" "n=$(count rule-add)" "n=8"
check "all three TPROXY rules carry the mask" "n=$(r5219 | grep -c 'fwmark 0x20/0x20')" "n=3"
check "WAN TPROXY rule is strictly scoped to 198.18.0.0/16" "$(r5219)" "to 198.18.0.0/16"
check "WAN 5220 fail-closed/TUN rule is strictly scoped to 198.18.0.0/16" "$(cat "$TMP/state/rule--4-5220" 2>/dev/null)" "to 198.18.0.0/16"
o=$(lab)
check "second start adds nothing (was: 'file exists' on the TPROXY rule)" "n=$(count rule-add)|$o" "n=8|rc=0"
check_not "second start: no kernel refusal" "$o" "File exists"
check "both canary veths are kept on a second start, none rebuilt" "n=$(count link-add)" "n=2"

wipe_rules; export IP_ORDER=iif-first
o=$(lab); o="$o $(lab)"
check "rules that 'ip rule show' prints with iif before fwmark are recognised too" "n=$(count rule-add)|$o" "n=8|rc=0"
unset IP_ORDER

wipe_rules
printf '5219:\tfrom all iif tailscale0 fwmark 0x20 lookup 2023\n' > "$TMP/state/rule--4-5219"
o=$(lab)
check "a v2 TPROXY rule (mark without mask) is replaced, never duplicated" "n=$(count rule-add)|$o" "n=8|rc=0"
check "after it exactly the three v3 rules are left" "n=$(r5219 | grep -c 'fwmark 0x20/0x20'), total $(r5219 | grep -c .)" "n=3, total 3"

wipe_rules
printf '5219:\tfrom all fwmark 0x20/0x20 iif tailscale0 [detached] lookup 2023\n5219:\tfrom all fwmark 0x20/0x20 iif gwk0 [detached] lookup 2023\n5219:\tfrom all to 198.18.0.0/16 fwmark 0x20/0x20 iif lima0 [detached] lookup 2023\n' > "$TMP/state/rule--4-5219"
o=$(lab)
check "rules for an interface that does not exist yet (boot, before tailscaled) are kept" "n=$(count rule-add)|$o" "n=5|rc=0"

rm -f "$TMP/state/peer-gwk-k1" "$TMP/state/calls"   # the netns end of the client veth is gone
o=$(lab)
check "a canary veth that lost its netns end is built again (was: 'file exists')" "n=$(count link-add)|$o" "n=1|rc=0"

echo "gw-policy tests: $pass passed, $fail failed"
(( fail == 0 ))
