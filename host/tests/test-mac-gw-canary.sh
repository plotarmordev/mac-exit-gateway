#!/bin/bash
# Unit tests for mac-gw-canary.sh: fake curl / nc / ssh / launchctl / tailscale / ifconfig (and a
# limactl trap), a fake clock, a temp state dir. Nothing real is probed or restarted.
#   usage: host/tests/test-mac-gw-canary.sh   -> "mac-gw-canary tests: N passed, M failed"
#          CANARY=<file> tests another copy (an older one, to see a regression test fail)
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
C=${CANARY:-$HERE/../mac-gw-canary.sh}
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
pass=0 fail=0
mkdir -p "$TMP/bin"
# curl: 204 or 000 per probe. T = proxy 100.64.9.9, L = proxy 192.168.9.9 + internal URL,
# W = proxy 192.168.9.9 + the external URL, E = no proxy.
cat > "$TMP/bin/curl" <<EOF
#!/bin/bash
proxy=""; url=""
while [ \$# -gt 0 ]; do
  case \$1 in --proxy) proxy=\$2; shift ;; http*) url=\$1 ;; esac
  shift
done
case "\$proxy \$url" in
  "http://100.64.9.9:7890 "*) p=T ;;
  "http://192.168.9.9:7890 "*gstatic*) p=W ;;
  "http://192.168.9.9:7890 "*) p=L ;;
  "http://192.168.9.10:7890 "*) p=MOVED ;;
  " "*) p=E ;;
esac
[ "\$(cat $TMP/\$p 2>/dev/null)" = ok ] && printf 204 || printf 000
EOF
printf '#!/bin/sh\n[ "$(cat %s/V)" = ok ]\n' "$TMP" > "$TMP/bin/nc"
printf '#!/bin/sh\necho "ssh $*" >> %s/calls\ncat %s/ssh_out 2>/dev/null\n[ "$(cat %s/ssh_rc 2>/dev/null || echo 0)" = 0 ]\n' "$TMP" "$TMP" "$TMP" > "$TMP/bin/ssh"
printf '#!/bin/sh\necho "launchctl $*" >> %s/calls\n' "$TMP" > "$TMP/bin/launchctl"
printf '#!/bin/sh\necho "limactl $*" >> %s/calls\nexit 1\n' "$TMP" > "$TMP/bin/limactl"
cat > "$TMP/bin/ts" <<EOF
#!/bin/sh
echo "tailscale \$*" >> $TMP/calls
case \$(cat $TMP/TS) in
  Running) echo '{"BackendState": "Running", "Self": {}}' ;;
  Running-big)  # a big tailnet: the state comes first, then more than a pipe holds
    echo '{"BackendState": "Running", "Self": {},'
    exec awk 'BEGIN { for (i = 0; i < 6000; i++) printf "\"peer%d\": \"online, relay, 9 routes\",\n", i; print "}" }' ;;
  *) echo '{"BackendState": "Stopped"}' ;;
esac
EOF
cat > "$TMP/bin/ifconfig" <<EOF
#!/bin/sh
echo "en0: flags=8863<UP,BROADCAST,SMART,RUNNING> mtu 1500"
if [ "\$(cat $TMP/LINK 2>/dev/null)" = up ]; then
  printf "\tstatus: active\n"
  hip=\$(cat $TMP/HOST_IP 2>/dev/null)
  [ -n "\$hip" ] && printf "\tinet %s netmask 0xffffff00\n" "\$hip"
else
  printf "\tstatus: inactive\n"
fi
EOF
cat > "$TMP/bin/route" <<EOF
#!/bin/sh
rif=\$(cat $TMP/ROUTE_IF 2>/dev/null)
if [ -n "\$rif" ]; then
  printf "   interface: %s\n" "\$rif"
  exit 0
fi
exit 1
EOF
cat > "$TMP/bin/sysctl" <<EOF
#!/bin/sh
bsec=\$(cat $TMP/BOOT_SEC 2>/dev/null || echo 0)
printf "{ sec = %s, usec = 0 }\n" "\$bsec"
EOF
chmod +x "$TMP/bin/"*

set_planes() { echo "$1" > "$TMP/T"; echo "$2" > "$TMP/L"; echo "$3" > "$TMP/V"; echo "${4:-ok}" > "$TMP/W"; echo "${5:-ok}" > "$TMP/E"; }
host() { echo "$1" > "$TMP/LINK"; echo "$2" > "$TMP/TS"; echo "${3:-192.168.9.5}" > "$TMP/HOST_IP"; echo "${4:-en0}" > "$TMP/ROUTE_IF"; }
tick() {  # <now> [extra env assignments...]
  local n=$1
  shift
  # live mode against the stubs, so the commands really run and land in the call log;
  # DRY=1 in the caller's environment adds --dry-run instead
  env ${DRY:+DRY=1} "$@" PATH="$TMP/bin:$PATH" GW_TS_IP=100.64.9.9 GW_LAN_IP=192.168.9.9 GW_SSH=gwadmin@192.168.9.9 \
    GW_LABEL=system/io.lima-vm.daemon.gw STATE_DIR="$TMP/state" NOW=$n TS="$TMP/bin/ts" IFCONFIG="$TMP/bin/ifconfig" \
    ROUTE="$TMP/bin/route" SYSCTL="$TMP/bin/sysctl" \
    CURL="$TMP/bin/curl" NC="$TMP/bin/nc" SSH="$TMP/bin/ssh" LAUNCHCTL="$TMP/bin/launchctl" "$C" ${DRY:+--dry-run}
}
check() { if [[ $2 == *"$3"* ]]; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL $1: wanted '$3' in: $2"; fi; }
check_not() { if [[ $2 != *"$3"* ]]; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL $1: did not want '$3' in: $2"; fi; }
calls() { cat "$TMP/calls" 2>/dev/null; }
ts_calls() { grep -c '^tailscale' "$TMP/calls" 2>/dev/null || true; }
stage() { cat "$TMP/state/stage" 2>/dev/null || echo 0; }
reset() { rm -rf "$TMP/state" "$TMP/calls"; echo 0 > "$TMP/BOOT_SEC"; host up Running; }
ISO='^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z mac-gw-canary: '

# 1. healthy: one line on the first tick (state change), then silence; no action
reset; set_planes ok ok ok
o=$(tick 1000)
check "healthy" "$o" "T=ok L=ok V=ok E=na healthy"
[[ $o =~ $ISO ]] && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL ISO-8601 UTC timestamp: $o"; }
o=$(tick 1010)
[[ -z $o ]] && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL healthy tick should be silent: $o"; }
[[ -z $(calls | grep -v '^tailscale') ]] && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL healthy made calls: $(calls)"; }
reset; set_planes ok ok ok
o=$(tick 1000 GW_EXIT_CHECK=1)
check "healthy with the exit path on" "$o" "T=ok L=ok V=ok E=ok healthy"

# 2. an unedited plist fails cleanly: nothing probed, nothing restarted
reset; set_planes bad bad bad
o=$(GW_TS_IP=100.x.y.z GW_LAN_IP=192.168.9.9 PATH="$TMP/bin:$PATH" STATE_DIR="$TMP/state" "$C" --dry-run 2>&1); rc=$?
check "placeholder GW_TS_IP refused" "$o" "config error"
[[ $rc == 2 ]] && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL placeholder rc=$rc"; }
o=$(GW_TS_IP=100.64.9.9 GW_LAN_IP=192.0.2.1 PATH="$TMP/bin:$PATH" STATE_DIR="$TMP/state" "$C" --dry-run 2>&1); rc=$?
check "placeholder GW_LAN_IP refused" "$o" "config error"
o=$(GW_TS_IP=not-an-ip GW_LAN_IP=192.168.9.9 PATH="$TMP/bin:$PATH" STATE_DIR="$TMP/state" "$C" --dry-run 2>&1); rc=$?
check "a GW_TS_IP that is not an address is refused" "$o" "config error"
[[ -z $(calls) ]] && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL config error made calls: $(calls)"; }

# 3. router reboot / cable: the host's own link is down. Nothing is the gateway's fault.
reset; set_planes bad bad bad; host down Running
o=$(tick 2000; tick 2010; tick 2020; tick 2030)
check "host link down: no action, ever" "$o" "host-link-down"
check_not "host link down: no VM restart" "$o" "vm-restart"
[[ -z $(calls | grep -v '^tailscale') ]] && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL link-down made calls: $(calls)"; }

# 4. the host's own tailscaled is down: T cannot be judged, never blamed on the gateway
reset; set_planes bad ok ok; host up Stopped
o=$(tick 3000; tick 3010; tick 3020; tick 3030)
check "host tailscaled down: T not judged" "$o" "T=na"
check_not "host tailscaled down: no action" "$o" "action=ts-"
check_not "host tailscaled down: no VM restart" "$o" "action=vm-restart"

# 4b. a big tailnet: Running is on the first line, 200 KB follow. The old `status | grep -q` read
#     that as "host tailscaled down" (SIGPIPE + pipefail): T was never judged, a wedge never healed.
reset; host up Running-big; set_planes ok ok ok
if bash -o pipefail -c '"$1" status --json 2>/dev/null | grep -q Running' _ "$TMP/bin/ts"; then
  fail=$((fail + 1)); echo "FAIL the stand-in no longer triggers the pipe race, so 4b proves nothing"
else pass=$((pass + 1)); fi
check "big tailnet: healthy, T judged" "$(tick 3100)" "T=ok L=ok V=ok E=na healthy"
set_planes bad ok ok
o=$(tick 3110; tick 3120; tick 3130)
check "big tailnet: a wedge is still healed" "$o" "action=ts-rebind ok=true"

# 5. tailscaled wedge (T bad, L ok): 3 ticks -> snapshot + rebind, 3 -> restart, 3 -> VM restart
reset; set_planes bad ok ok
tick 4000 >/dev/null; tick 4010 >/dev/null
[[ -z $(calls | grep -v '^tailscale') ]] && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL acted before 3 bad ticks: $(calls)"; }
o=$(tick 4020)
check "3rd bad tick: stall snapshot of the host side" "$o" "stall snapshot: host tailscale status"
check "3rd bad tick: stall snapshot of the gateway" "$o" "stall snapshot: gateway services"
check "3rd bad tick: rebind" "$o" "action=ts-rebind ok=true"
check "rebind over LAN ssh, the host key looked up by name" "$(calls)" "ssh -o BatchMode=yes -o ConnectTimeout=5 -o HostKeyAlias=exit-gateway gwadmin@192.168.9.9 sudo -n tailscale debug rebind"
[[ $(stage) == 1 ]] && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL stage after rebind: $(stage)"; }
o=$(tick 4030; tick 4040; tick 4050); check "then restart tailscaled" "$o" "action=ts-restart ok=true"
[[ $(stage) == 2 ]] && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL stage after ts-restart: $(stage)"; }
o=$(tick 4060; tick 4070; tick 4080); check "then VM restart" "$o" "action=vm-restart ok=true"
check "VM restart via launchctl kickstart" "$(calls)" "launchctl kickstart -k system/io.lima-vm.daemon.gw"
[[ $(stage) == 0 ]] && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL stage after vm-restart: $(stage)"; }
o=$(tick 4090; tick 4100; tick 4110); check "ladder wraps to rebind" "$o" "action=ts-rebind ok=true"

# 6. on the ts-restart cooldown the step is retried, never skipped towards the VM
o=$(tick 4120; tick 4130; tick 4140); check "ts-restart cooldown honoured" "$o" "reason=ts-restart-cooldown"
[[ $(stage) == 1 ]] && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL stage advanced on cooldown: $(stage)"; }
o=$(tick 4150; tick 4160; tick 4170); check "still on cooldown: retried, not the VM" "$o" "reason=ts-restart-cooldown"
check_not "still on cooldown: no VM restart" "$o" "action=vm-restart"
o=$(tick 5020; tick 5030; tick 5040); check "after the cooldown the step runs" "$o" "action=ts-restart ok=true"
[[ $(stage) == 2 ]] && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL stage after post-cooldown restart: $(stage)"; }
o=$(tick 5050; tick 5060; tick 5070); check "then the VM, its own cooldown long over" "$o" "action=vm-restart ok=true"
set_planes ok ok ok
o=$(tick 5080); check "recovery resets" "$o" "T=ok L=ok V=ok E=na healthy"
[[ $(stage) == 0 ]] && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL state reset: $(stage)"; }
# the VM step on its own cooldown: the ladder starts over at rebind instead
reset; set_planes bad ok ok; mkdir -p "$TMP/state"; echo 2 > "$TMP/state/stage"; echo $((9000 - 100)) > "$TMP/state/last_vm"
o=$(tick 9000; tick 9010; tick 9020); check "VM restart cooldown honoured" "$o" "reason=vm-restart-cooldown"
check_not "VM restart cooldown: no kickstart" "$o" "action=vm-restart"
[[ $(stage) == 0 ]] && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL stage after VM cooldown: $(stage)"; }
o=$(tick 9300; tick 9310; tick 9320; tick 9330; tick 9340; tick 9350; tick 9360; tick 9370; tick 9380); check "and again later once allowed" "$o" "action=vm-restart ok=true"

# 6b. the gateway is signed out of Tailscale (an expired key), the LAN proxy works: the VM is left alone
reset; set_planes bad ok ok; mkdir -p "$TMP/state"; echo 2 > "$TMP/state/stage"
printf '{\n  "BackendState": "NeedsLogin",\n' > "$TMP/ssh_out"
o=$(tick 9500; tick 9510; tick 9520)
check "gateway signed out: says what is needed" "$o" "reason=gateway-needs-login"
check_not "gateway signed out: the VM is not restarted" "$(calls)" "kickstart"
echo 2 > "$TMP/state/stage"; printf '{\n  "BackendState": "Running",\n' > "$TMP/ssh_out"
o=$(tick 9530; tick 9540; tick 9550)
check "gateway signed in, still wedged: the VM is restarted" "$o" "action=vm-restart ok=true"
rm -f "$TMP/ssh_out"

# 7. mihomo / upstream down (T bad, L bad, VM up): never acts, and the ladder starts over
reset; set_planes bad ok ok
tick 6000 >/dev/null; tick 6010 >/dev/null; tick 6020 >/dev/null      # rebind done, stage 1
set_planes bad bad ok
o=$(tick 6030; tick 6040; tick 6050; tick 6060; tick 6070; tick 6080; tick 6090)
check "mihomo down: no action" "$o" "reason=mihomo-plane-also-down"
[[ $(stage) == 0 ]] && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL stage not reset when L is bad: $(stage)"; }
check_not "mihomo down: never the VM" "$o" "action=vm-restart"
check_not "mihomo down: never tailscaled" "$o" "action=ts-restart"

# 8. VM dead (host link up): 3 ticks -> kickstart, then cooldown
reset; set_planes bad bad bad
o=$(tick 7000; tick 7010); [[ -z $(calls | grep -v '^tailscale') ]] && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL VM-dead acted before 3 ticks"; }
o=$(tick 7020); check "VM dead: kickstart" "$o" "action=vm-restart ok=true"
o=$(tick 7030; tick 7040; tick 7050); check "VM dead: cooldown" "$o" "reason=vm-restart-cooldown"
o=$(tick 7400; tick 7410; tick 7420); check "VM dead: after cooldown again" "$o" "action=vm-restart ok=true"

# 8b. sshd down while the proxy answers on the LAN address: the VM is alive, nothing is restarted
reset; set_planes ok ok bad
o=$(tick 7500; tick 7510; tick 7520; tick 7530; tick 7540; tick 7550)
check "ssh down, proxy up: reported as alive" "$o" "reason=vm-alive-ssh-down"
check_not "ssh down, proxy up: no VM restart" "$o" "action=vm-restart"
check_not "ssh down, proxy up: nothing else either" "$o" "action=ts-"
reset; set_planes bad ok bad; echo 255 > "$TMP/ssh_rc"
o=$(tick 7600; tick 7610; tick 7620)
check "ssh down and tailnet wedged: skips ssh deadlock and escalates to vm-restart" "$o" "sshd-down-skip-ssh"
check "ssh down and tailnet wedged: restarts VM" "$o" "action=vm-restart ok=true"
check_not "ssh down and tailnet wedged: never hangs on ts-rebind" "$o" "action=ts-rebind"
rm -f "$TMP/ssh_rc"

# 8c. DHCP moved the VM: its MAC is found in the ARP table, and a long table (the match first, more
#     than a pipe holds after it) does not end the tick (SIGPIPE + pipefail + set -e)
cat > "$TMP/bin/arp" <<'EOF'
#!/bin/sh
echo '? (192.168.9.10) at 52:55:55:0:0:1 on en0 ifscope [ethernet]'
exec awk 'BEGIN { for (i = 0; i < 4000; i++) print "? (192.168.9.255) at ff:ff:ff:ff:ff:ff on en0 ifscope [ethernet]" }'
EOF
chmod +x "$TMP/bin/arp"; echo ok > "$TMP/MOVED"
reset; set_planes ok bad bad
o=$(for n in 7700 7710 7720; do tick "$n" GW_VM_MAC=52:55:55:00:00:01; done)
check "DHCP moved the VM: found by its MAC in a long ARP table" "$o" "lan-ip-shifted old=192.168.9.9 new=192.168.9.10"
check_not "DHCP moved the VM: not restarted" "$o" "action=vm-restart"
rm -f "$TMP/bin/arp"

# 9. a failing ssh command aborts the escalation and does not advance the stage
reset; set_planes bad ok ok; echo 255 > "$TMP/ssh_rc"
o=$(tick 8000; tick 8010; tick 8020)
check "ssh failure: escalation aborted" "$o" "escalation aborted: ts-rebind failed"
check "ssh failure: reported as failed" "$o" "action=ts-rebind ok=false"
[[ $(stage) == 0 ]] && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL stage advanced after ssh failure: $(stage)"; }
o=$(tick 8030; tick 8040; tick 8050; tick 8060; tick 8070; tick 8080; tick 8090)
check "ssh still failing: retries rebind, never reaches the VM" "$o" "action=ts-rebind ok=false"
check_not "ssh failing: no VM restart" "$o" "action=vm-restart"

# 9b. an ssh that never returns (a frozen tailscaled on the gateway): cut at its deadline, the step
#     counts as failed and the next ticks still run
reset; set_planes bad ok ok
printf '#!/bin/sh\nexec sleep 30\n' > "$TMP/bin/ssh"; chmod +x "$TMP/bin/ssh"
t0=$SECONDS
o=$(tick 8100 SSH_DEADLINE=1; tick 8110 SSH_DEADLINE=1; tick 8120 SSH_DEADLINE=1)
(( SECONDS - t0 <= 6 )) && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL a hanging ssh blocked the ticks for $((SECONDS - t0))s"; }
check "hanging ssh: cut at its deadline" "$o" "hit its 1s deadline"
check "hanging ssh: the step counts as failed" "$o" "action=ts-rebind ok=false"
check "hanging ssh: escalation aborted" "$o" "escalation aborted: ts-rebind failed"
printf '#!/bin/sh\necho "ssh $*" >> %s/calls\n[ "$(cat %s/ssh_rc 2>/dev/null || echo 0)" = 0 ]\n' "$TMP" "$TMP" > "$TMP/bin/ssh"; chmod +x "$TMP/bin/ssh"
echo 0 > "$TMP/ssh_rc"
o=$(tick 9000; tick 9010; tick 9020)
check "ssh works again: rebind succeeds and advances" "$o" "action=ts-rebind ok=true"
[[ $(stage) == 1 ]] && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL stage after good rebind: $(stage)"; }
check_not "live mode is not dry-run" "$o" "dry_run"

# 10. exit path (a Mac that uses the gateway as its exit node)
reset; set_planes ok ok ok bad bad         # E fails and W (mihomo's own upstream) fails too: ISP outage
o=$(tick 10000 GW_EXIT_CHECK=1; tick 10010 GW_EXIT_CHECK=1; tick 10020 GW_EXIT_CHECK=1; tick 10030 GW_EXIT_CHECK=1)
check "ISP outage (E and W down): no action" "$o" "reason=upstream-down"
check_not "ISP outage: no ladder" "$o" "action=ts-"
set_planes ok ok ok ok bad                 # E fails while mihomo's upstream answers: forwarding wedge
o=$(tick 10100 GW_EXIT_CHECK=1; tick 10110 GW_EXIT_CHECK=1)
o=$(tick 10120 GW_EXIT_CHECK=1)
check "exit-path wedge detected" "$o" "exit-path-wedge"
check "exit-path wedge: rebind" "$o" "action=ts-rebind ok=true"
o=$(tick 10130 GW_EXIT_CHECK=1; tick 10140 GW_EXIT_CHECK=1; tick 10150 GW_EXIT_CHECK=1)
check "exit-path wedge: then tailscaled restart" "$o" "action=ts-restart ok=true"

# 11. dry-run: decisions printed, nothing executed
reset; set_planes bad ok ok
o=$(DRY=1 tick 11000; DRY=1 tick 11010; DRY=1 tick 11020)
check "dry-run prints the action" "$o" "action=ts-rebind dry_run=true"
[[ -z $(calls | grep -v '^tailscale\|^ssh ') ]] && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL dry-run executed: $(calls)"; }
[[ $(stage) == 0 ]] && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL dry-run advanced the stage: $(stage)"; }

# 12. never limactl
[[ $(cat "$TMP/calls" 2>/dev/null) != *limactl* ]] && ! grep -q '^[^#]*limactl' "$C" && pass=$((pass + 1)) \
  || { fail=$((fail + 1)); echo "FAIL limactl used"; }
grep -q 'gstatic' "$C" && ! grep -q 'http_ok "\$GW_TS_IP" "\$EXIT_URL"\|http_ok "\$GW_TS_IP" "\$CANARY_URL"' "$C" && { fail=$((fail + 1)); echo "FAIL external URL used for T"; } || pass=$((pass + 1))

# 13. P1.2: broken -> good -> broken resets streak on EVERY healthy interval, even when `last` already matches
reset; set_planes bad bad bad
tick 12000 >/dev/null; tick 12010 >/dev/null
set_planes ok ok ok
tick 12020 >/dev/null
set_planes bad bad bad
o=$(tick 12030; tick 12040)
check_not "broken->good->broken vstreak reset prevents premature VM restart" "$o" "action=vm-restart"
o=$(tick 12050)
check "3rd consecutive post-recovery bad tick restarts VM" "$o" "action=vm-restart ok=true"
# Same healthy `last` status already recorded on disk, with non-zero stale streaks seeded:
reset; set_planes ok ok ok
tick 12100 >/dev/null
echo 2 > "$TMP/state/vstreak"; echo 2 > "$TMP/state/tsstreak"; echo 2 > "$TMP/state/stage"
o=$(tick 12110)
[[ -z $o ]] && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL unchanged healthy tick should stay silent: $o"; }
[[ $(cat "$TMP/state/vstreak") == 0 && $(cat "$TMP/state/tsstreak") == 0 && $(stage) == 0 ]] \
  && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL healthy tick did not clear streaks when last matched"; }
set_planes bad bad bad
o=$(tick 12120; tick 12130)
check_not "stale streak with matching last was cleared before next broken burst" "$o" "action=vm-restart"

# 14. P1.2: 90s cold-boot grace window skips destructive VM restarts and holds vstreak at 0
reset; echo 13000 > "$TMP/BOOT_SEC"; set_planes bad bad bad
o=$(tick 13010; tick 13020; tick 13030; tick 13050; tick 13089)
check "cold-boot grace window logged" "$o" "reason=boot-grace"
check_not "cold-boot grace window skips VM restart across 5 bad ticks" "$o" "action=vm-restart"
[[ $(cat "$TMP/state/vstreak") == 0 ]] && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL vstreak accumulated during boot grace"; }
o=$(tick 13090; tick 13100)
check_not "post-grace requires a fresh 3-tick streak" "$o" "action=vm-restart"
o=$(tick 13110)
check "3rd tick after 90s boot grace restarts dead VM" "$o" "action=vm-restart ok=true"
# Stage-2 and sshd-down VM restarts are also held during boot grace:
reset; echo 13500 > "$TMP/BOOT_SEC"; set_planes bad ok bad
o=$(tick 13510; tick 13520; tick 13530)
check "sshd-down vm-restart skipped during boot grace" "$o" "reason=boot-grace"
check_not "no kickstart during sshd-down boot grace" "$(calls)" "kickstart"

# 15. P1.2: host IPv4 address + active default route required before counting any VM failure
reset; set_planes bad bad bad; : > "$TMP/HOST_IP"
o=$(tick 14000; tick 14010; tick 14020; tick 14030)
check "missing host DHCP IP refuses to blame gateway" "$o" "host-net-not-ready"
check_not "missing host DHCP IP never restarts VM" "$o" "action=vm-restart"
reset; set_planes bad bad bad; echo 169.254.78.2 > "$TMP/HOST_IP"
o=$(tick 14100; tick 14110; tick 14120; tick 14130)
check "link-local 169.254.x.x host IP refuses to blame gateway" "$o" "host-net-not-ready"
check_not "link-local host IP never restarts VM" "$o" "action=vm-restart"
reset; set_planes bad bad bad; host up Running 192.168.9.5 en1
o=$(tick 14200; tick 14210; tick 14220; tick 14230)
check "default route on en1 instead of en0 refuses to blame gateway" "$o" "host-net-not-ready"
check_not "wrong host default route never restarts VM" "$o" "action=vm-restart"

echo "mac-gw-canary tests: $pass passed, $fail failed"
(( fail == 0 ))
