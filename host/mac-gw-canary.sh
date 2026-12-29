#!/bin/bash
# mac-gw-canary: host-side canary for the gateway VM, one tick per run (LaunchDaemon
# com.mac-exit-gateway.canary, StartInterval 10, runs as root). Catches what the in-guest gw-watch
# cannot see: a wedged tailscaled on either side of the tunnel.
#
#   Probes. T and L ask for a target inside the gateway VM (gw-watch's canary listener, reached
#   through mihomo): no WAN request, so ISP trouble can never look like a dead gateway.
#     V  VM alive:      TCP connect to the gateway's LAN sshd
#     T  tailnet path:  HTTP through the gateway's mihomo :7890 via its TAILNET IP (host tailscaled
#                       -> WireGuard -> gateway tailscaled -> tailscale0 -> mihomo)
#     L  LAN path:      the same request via the gateway's LAN IP (no tailscaled involved)
#     E  exit path:     only on a Mac that itself uses the gateway as its exit node (a copy of
#                       this daemon there with GW_EXIT_CHECK=1; never the Mac mini itself): a plain
#                       request to EXIT_URL, i.e. real exit-node forwarding. An E failure counts
#                       only while mihomo's own upstream still works (the same URL through the
#                       LAN proxy, W): an ISP outage takes E and W down together and is ignored.
#
#   Before anything is blamed on the gateway, the host's own link must be active and its own
#   tailscaled Running: a router reboot or a host tailscaled glitch must never restart a healthy
#   VM. A tick taken while the host link is down counts for nothing.
#
#   T ok (and E ok or off)     -> healthy, ladder reset
#   T bad, L ok, V ok          -> tailscaled ingress wedged: after 3 ticks `tailscale debug rebind`
#                                 -> restart tailscaled (15 min cooldown) -> restart the VM (never
#                                 while the gateway waits for a Tailscale sign-in: that needs you)
#   E bad with W ok, T ok, L ok -> exit-node forwarding wedged: the same ladder
#   T bad, L bad, V ok         -> mihomo down: gw-watch inside the VM owns it, no host action
#   V, L and T all bad x3      -> VM dead: launchctl kickstart -k (5 min cooldown). V bad while a
#     (host link up)              proxy path still answers: the VM is alive and only SSH to it is
#                                 down. Nothing is restarted for that.
# A ladder step only advances when its command succeeded, and never past a step that is on
# cooldown. Never uses `limactl shell` (vmhost owns the VM; nobody else reaches it).
#
#   usage: mac-gw-canary.sh [--dry-run]
#   env:   GW_TS_IP (the gateway's tailnet IP, required)  GW_LAN_IP (its home-LAN IP, required)
#          GW_SSH=gwadmin@<lan-ip>  GW_LABEL=system/io.lima-vm.daemon.gw
#          (root's known_hosts holds the gateway's host key under the name exit-gateway, not its address)
#          CANARY_URL=http://198.19.254.254:7/canary  EXIT_URL=http://www.gstatic.com/generate_204
#          GW_EXIT_CHECK=0|1  GW_TIMEOUT=4  SSH_DEADLINE=20  HOST_IF=en0  STREAK=3  BOOT_GRACE=90
#          STATE_DIR=/var/db/mac-gw-canary
#   test seams: CURL SSH NC LAUNCHCTL NOW BOOT_TIME TS IFCONFIG ROUTE SYSCTL
set -euo pipefail

DRY=0
[[ ${1:-} == --dry-run ]] && DRY=1
: "${GW_TS_IP:?set GW_TS_IP (the tailnet IP of the gateway)}"
: "${GW_LAN_IP:?set GW_LAN_IP (the home-LAN IP of the gateway)}"
GW_SSH=${GW_SSH:-gwadmin@$GW_LAN_IP}
GW_VM_MAC=${GW_VM_MAC:-}
GW_LABEL=${GW_LABEL:-system/io.lima-vm.daemon.gw}
CANARY_URL=${CANARY_URL:-http://198.19.254.254:7/canary}
EXIT_URL=${EXIT_URL:-http://www.gstatic.com/generate_204}
GW_EXIT_CHECK=${GW_EXIT_CHECK:-0}
GW_TIMEOUT=${GW_TIMEOUT:-4}
HOST_IF=${HOST_IF:-en0}
STATE_DIR=${STATE_DIR:-/var/db/mac-gw-canary}
STREAK=${STREAK:-3}
BOOT_GRACE=${BOOT_GRACE:-90}
BOOT_TIME=${BOOT_TIME:-}
CD_TS_RESTART=900
CD_VM=300
SSH_DEADLINE=${SSH_DEADLINE:-20}   # hard limit on one ssh call; ConnectTimeout does not bound the remote command
CURL=${CURL:-curl}
SSH=${SSH:-ssh}
NC=${NC:-nc}
LAUNCHCTL=${LAUNCHCTL:-launchctl}
TS=${TS:-tailscale}
IFCONFIG=${IFCONFIG:-ifconfig}
ROUTE=${ROUTE:-route}
SYSCTL=${SYSCTL:-sysctl}
now=${NOW:-$(date +%s)}

say() { echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) mac-gw-canary: $*"; }
valid4() {  # a real unicast IPv4 address
  local o
  [[ $1 =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  for o in ${1//./ }; do (( o <= 255 )) || return 1; done
  [[ $1 != 127.* && $1 != 0.* ]]
}

# An unedited plist must fail loudly and do nothing: with a placeholder address every tick
# looked like "tailnet dead" and restarted a healthy VM every 5 minutes.
if [[ $GW_TS_IP == 100.x.y.z ]] || ! valid4 "$GW_TS_IP"; then
  say "config error: GW_TS_IP='$GW_TS_IP' is not an address (normally the gateway's tailnet IP, 100.64.0.0/10). Fill it in in the plist. Nothing is probed, nothing is restarted."
  exit 2
fi
if [[ $GW_LAN_IP == 192.0.2.1 ]] || ! valid4 "$GW_LAN_IP"; then
  say "config error: GW_LAN_IP='$GW_LAN_IP' is not a real address. Fill in the gateway's home-LAN IP in the plist. Nothing is probed, nothing is restarted."
  exit 2
fi

mkdir -p "$STATE_DIR" 2>/dev/null || true
get() { cat "$STATE_DIR/$1" 2>/dev/null || echo 0; }
put() { echo "$2" > "$STATE_DIR/$1" 2>/dev/null || true; }
step() { (( DRY )) || put "$1" "$2"; }   # a dry run decides out loud and moves nothing (also not the ladder)
reset_ladder() { put tsstreak 0; put stage 0; put vstreak 0; }

http_ok() {  # <proxy ip> <url>: 2xx/3xx through the gateway's mihomo :7890
  local code
  code=$($CURL -s -o /dev/null -w '%{http_code}' --connect-timeout 3 --max-time "$GW_TIMEOUT" --proxy "http://$1:7890" "$2" 2>/dev/null || true)
  [[ $code =~ ^[23][0-9][0-9]$ ]]
}
direct_ok() {  # <url>: a plain request, this host's own routing (through the exit node if it uses one)
  local code
  code=$($CURL -s -o /dev/null -w '%{http_code}' --max-time "$GW_TIMEOUT" "$1" 2>/dev/null || true)
  [[ $code =~ ^[23][0-9][0-9]$ ]]
}
vm_ok() { $NC -z -G 2 "$GW_LAN_IP" 22 >/dev/null 2>&1; }

act() {  # <name> <cmd...>: runs it (or just says so in dry-run) and returns its status
  local name=$1
  shift
  if (( DRY )); then
    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) mac-gw-canary: action=$name dry_run=true cmd=$*"
    return 0
  fi
  if "$@"; then
    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) mac-gw-canary: action=$name ok=true"
    return 0
  fi
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) mac-gw-canary: action=$name ok=false"
  return 1
}

ssh_gw() {  # <cmd...>: SSH with a hard deadline on the whole call. A frozen tailscaled can leave
  # `tailscale debug rebind` running forever on the gateway, and a tick that never returns would
  # stop every later tick with it, i.e. the whole escalation ladder.
  local out pid watcher rc t0
  out=$(mktemp "${TMPDIR:-/tmp}/mac-gw-canary.XXXXXX") || return 1
  "$SSH" -o BatchMode=yes -o ConnectTimeout=5 -o HostKeyAlias=exit-gateway "$GW_SSH" "$@" >"$out" 2>&1 &
  pid=$!
  # The timer keeps no pipe of this script (a caller reading our output waits for every writer).
  ( sleep "$SSH_DEADLINE"; kill "$pid" 2>/dev/null ) >/dev/null 2>&1 &
  watcher=$!
  t0=$SECONDS
  wait "$pid" 2>/dev/null && rc=0 || rc=$?   # stderr: bash's own notice for a job cut by the timer
  pkill -P "$watcher" 2>/dev/null || true   # its `sleep` first, then the timer itself
  kill "$watcher" 2>/dev/null || true
  wait "$watcher" 2>/dev/null || true
  cat "$out"
  rm -f "$out"
  if (( rc != 0 && SECONDS - t0 >= SSH_DEADLINE )); then
    say "ssh to the gateway hit its ${SSH_DEADLINE}s deadline and was closed (rc=$rc)"
    return 124
  fi
  return "$rc"
}

snapshot() {  # both ends of the tunnel, before the first heal of a ladder: the evidence a stall needs
  # (`|| true`: a missing answer is part of the evidence, never a reason to abort the tick)
  say "stall snapshot: host tailscale status (first 12 lines):"
  { $TS status 2>&1 || true; } | head -12 | sed 's/^/    /'
  say "stall snapshot: gateway services, routes, nft, gw-watch tail (via LAN ssh):"
  # One `sudo -n <command>` per line with fixed arguments: that is all the gwadmin sudoers file
  # allows (guest/sudoers.d/gwadmin), and every stall diagnosis needs.
  { ssh_gw 'for c in "systemctl is-active tailscaled gw-mihomo gw-watch gw-policy" "ip rule show" "ip route show table 2022" "ip route show default" "nft list chain inet gateway divert" "journalctl -u gw-watch -n 12 --no-pager"; do echo "--- $c"; sudo -n $c; done' 2>&1 || true; } \
    | head -70 | sed 's/^/    /'
  return 0
}

# --- boot-aware state & cold-start grace window (skip destructive VM restarts during first 90s of host uptime).
boot_sec=$BOOT_TIME
if [[ -z $boot_sec ]]; then
  boot_raw=$($SYSCTL -n kern.boottime 2>/dev/null || true)
  boot_sec=$(awk 'match($0, /sec[[:space:]]*=[[:space:]]*[0-9]+/) { s = substr($0, RSTART, RLENGTH); gsub(/[^0-9]/, "", s); out = s } END { print out }' <<< "$boot_raw")
fi
in_boot_grace=0
uptime_s=
if [[ $boot_sec =~ ^[0-9]+$ ]]; then
  if [[ -f $STATE_DIR/boot_sec && $(get boot_sec) != "$boot_sec" ]]; then
    reset_ladder
    put last_vm 0
    put last_ts_restart 0
    put last "boot"
  fi
  (( DRY )) || put boot_sec "$boot_sec"
  if (( now >= boot_sec )); then
    uptime_s=$(( now - boot_sec ))
    (( uptime_s < BOOT_GRACE )) && in_boot_grace=1
  elif (( boot_sec - now <= 300 )); then
    uptime_s=0
    (( BOOT_GRACE > 0 )) && in_boot_grace=1
  fi
fi

# --- the host itself first: no link, address, or route -> no judgement.
# (awk never exits early: with pipefail a writer killed by SIGPIPE would fail the whole line)
if_out=$($IFCONFIG "$HOST_IF" 2>/dev/null || true)
link=$(awk '$1=="status:" && !s {s=$2} END{print s}' <<< "$if_out")
link=${link:-absent}
if [[ $link != active ]]; then
  say "host-link-down if=$HOST_IF status=$link (router, switch or cable): not the gateway's fault, nothing done"
  reset_ladder
  put last "host-link-down"
  exit 0
fi
host_ip=$(awk '$1=="inet" && $2 !~ /^(127\.|169\.254\.|0\.)/ && !ip {ip=$2} END{print ip}' <<< "$if_out")
lan_route_out=$($ROUTE -n get "$GW_LAN_IP" 2>/dev/null || true)
lan_if=$(awk '$1=="interface:" && !s {s=$2} END{print s}' <<< "$lan_route_out")
if (( GW_EXIT_CHECK )); then
  route_if=$lan_if
else
  def_route_out=$($ROUTE -n get default 2>/dev/null || true)
  route_if=$(awk '$1=="interface:" && !s {s=$2} END{print s}' <<< "$def_route_out")
fi
if ! valid4 "${host_ip:-}" || [[ $route_if != "$HOST_IF" || $lan_if != "$HOST_IF" ]]; then
  say "host-net-not-ready if=$HOST_IF ip=${host_ip:-none} default_if=${route_if:-none} lan_if=${lan_if:-none} (waiting for host DHCP/route): not the gateway's fault, nothing done"
  reset_ladder
  put last "host-net-not-ready"
  exit 0
fi
host_ts=down
# The answer is taken whole, then searched. Piped into `grep -q`, grep quits at the first hit, a
# tailscale still writing a big tailnet dies of SIGPIPE, and pipefail turns Running into "down":
# T was never judged and a wedged tunnel never healed.
ts_json=$($TS status --json 2>/dev/null) || ts_json=
[[ $ts_json =~ \"BackendState\":\ *\"Running\" ]] && host_ts=up

# --- probes (run concurrently so worst-case tick stays <= GW_TIMEOUT instead of ~14s)
PTMP=$(mktemp -d "${TMPDIR:-/tmp}/mac-gw-canary-probes.XXXXXX")
trap 'rm -rf "$PTMP"' EXIT
t=na l=bad v=bad e=na
p_t= p_l= p_v= p_e=
if [[ $host_ts == up ]]; then
  ( http_ok "$GW_TS_IP" "$CANARY_URL" && echo ok || echo bad ) > "$PTMP/t" &
  p_t=$!
fi
( http_ok "$GW_LAN_IP" "$CANARY_URL" && echo ok || echo bad ) > "$PTMP/l" &
p_l=$!
( vm_ok && echo ok || echo bad ) > "$PTMP/v" &
p_v=$!
if (( GW_EXIT_CHECK )); then
  ( direct_ok "$EXIT_URL" && echo ok || echo bad ) > "$PTMP/e" &
  p_e=$!
fi
wait ${p_t:+"$p_t"} "$p_l" "$p_v" ${p_e:+"$p_e"} 2>/dev/null || true
[[ -n $p_t ]] && t=$(cat "$PTMP/t" 2>/dev/null || echo bad)
l=$(cat "$PTMP/l" 2>/dev/null || echo bad)
v=$(cat "$PTMP/v" 2>/dev/null || echo bad)
[[ -n $p_e ]] && e=$(cat "$PTMP/e" 2>/dev/null || echo bad)
# If DHCP shifted the VM's LAN IP (user skipped router DHCP reservation), try matching GW_VM_MAC in ARP.
if [[ $l == bad && $v == bad && -n $GW_VM_MAC ]] && command -v arp >/dev/null 2>&1; then
  mac_norm=$(printf '%s' "$GW_VM_MAC" | tr 'A-F' 'a-f' | sed -E 's/(^|:)0([0-9a-f])/\1\2/g')
  alt_ip=$(arp -an 2>/dev/null | awk -v m="$mac_norm" 'tolower($4)==m && !ip { gsub(/[()]/,"",$2); ip=$2 } END { print ip }')
  if [[ -n $alt_ip && $alt_ip != "$GW_LAN_IP" ]] && valid4 "$alt_ip"; then
    if http_ok "$alt_ip" "$CANARY_URL"; then
      say "lan-ip-shifted old=$GW_LAN_IP new=$alt_ip (matched mac=$GW_VM_MAC); probing new LAN IP"
      GW_LAN_IP=$alt_ip
      GW_SSH="gwadmin@$GW_LAN_IP"
      l=ok
      vm_ok && v=ok
    fi
  fi
fi
status="T=$t L=$l V=$v E=$e"

if [[ $v == ok && $l == ok && $t != bad && $e != bad ]]; then
  reset_ladder
  if [[ $(get last) != "$status" ]]; then
    say "$status healthy"
    put last "$status"
  fi
  exit 0
fi
say "$status tsstreak=$(get tsstreak) stage=$(get stage) vstreak=$(get vstreak) host_tailscaled=$host_ts"

if [[ $v == bad && $l == bad && $t != ok ]]; then
  if (( in_boot_grace )); then
    reset_ladder
    say "action=none reason=boot-grace (uptime=${uptime_s}s < ${BOOT_GRACE}s: waiting for boot/DHCP)"
    put last "$status"
    exit 0
  fi
  put vstreak $(( $(get vstreak) + 1 ))
  if (( $(get vstreak) >= STREAK )); then
    put vstreak 0
    if (( now - $(get last_vm) >= CD_VM )); then
      act vm-restart "$LAUNCHCTL" kickstart -k "$GW_LABEL"
      step last_vm "$now"
    else
      say "action=none reason=vm-restart-cooldown"
    fi
  fi
  put last "$status"
  exit 0
fi
put vstreak 0
if [[ $v == bad ]]; then
  # The proxy answers on the gateway's LAN address, so the VM is alive: only SSH to it is down
  # (sshd stopped, or too slow for a 2 s connect). Restarting would cut a working gateway
  # every 5 minutes.
  say "action=none reason=vm-alive-ssh-down (the proxy answers on the gateway's LAN address)"
  # Nothing else is wrong when the tailnet path answers: this tick is done. With the tailnet
  # path wedged, the ladder below runs and stops at its first SSH step.
  if [[ $t != bad && $e != bad ]]; then
    put tsstreak 0
    put stage 0
    put last "$status"
    exit 0
  fi
fi

if [[ $l == bad ]]; then
  # mihomo (or the canary target behind it) is down on the LAN path as well: not a tailscaled
  # problem. gw-watch inside the VM owns it, and the ladder starts over afterwards.
  put tsstreak 0
  put stage 0
  say "action=none reason=mihomo-plane-also-down (gw-watch inside the VM owns this), ladder reset"
  put last "$status"
  exit 0
fi

if [[ $t == na ]]; then
  # T cannot be judged while this host's own tailscaled is not Running: never the gateway's fault.
  put tsstreak 0
  put stage 0
  say "action=none reason=host-tailscaled-not-running"
  put last "$status"
  exit 0
fi

if [[ $t == ok ]]; then
  # Only E is bad (exit-node forwarding). It counts only when mihomo's own upstream works right
  # now: the same URL through the LAN proxy, with a wider timeout for a slow line.
  if http_ok "$GW_LAN_IP" "$EXIT_URL"; then
    say "exit-path-wedge: forwarded traffic fails while mihomo's own upstream answers"
  else
    put tsstreak 0
    put stage 0
    say "action=none reason=upstream-down (the exit path cannot be judged), ladder reset"
    put last "$status"
    exit 0
  fi
fi

put tsstreak $(( $(get tsstreak) + 1 ))
(( $(get tsstreak) >= STREAK )) || { put last "$status"; exit 0; }
put tsstreak 0
case $(get stage) in
  0)
    if [[ $v == bad ]]; then
      if (( in_boot_grace )); then
        say "action=none reason=boot-grace (uptime=${uptime_s}s < ${BOOT_GRACE}s: skipping sshd-down vm-restart)"
      else
        say "sshd-down-skip-ssh: tailnet wedged while sshd is unreachable, escalating directly to vm-restart"
        if (( now - $(get last_vm) >= CD_VM )); then
          act vm-restart "$LAUNCHCTL" kickstart -k "$GW_LABEL"
          step last_vm "$now"
        else
          say "action=none reason=vm-restart-cooldown"
        fi
      fi
      step stage 0
    else
      snapshot
      if act ts-rebind ssh_gw sudo -n tailscale debug rebind; then
        step stage 1
      else
        say "escalation aborted: ts-rebind failed (LAN ssh to the gateway as gwadmin?). Stage stays at 0."
      fi
    fi ;;
  1)
    if (( now - $(get last_ts_restart) >= CD_TS_RESTART )); then
      if act ts-restart ssh_gw sudo -n systemctl restart tailscaled; then
        step last_ts_restart "$now"
        step stage 2
      else
        say "escalation aborted: ts-restart failed. Stage stays at 1."
      fi
    else
      # on cooldown: stay here, so the next ticks retry this step and do not skip to the VM
      say "action=none reason=ts-restart-cooldown"
    fi ;;
  *)
    if (( in_boot_grace )); then
      say "action=none reason=boot-grace (uptime=${uptime_s}s < ${BOOT_GRACE}s: skipping stage-2 vm-restart)"
    # An expired key or a signed-out gateway: a restart cannot help, it would only cut the working
    # LAN proxy every 15 minutes. (Any user may read tailscaled's state, so no sudo and no sudoers line.)
    elif [[ $(ssh_gw tailscale status --json --peers=false || true) =~ \"BackendState\":\ *\"NeedsLogin\" ]]; then
      say "action=none reason=gateway-needs-login (run ./setup.sh on this Mac to sign exit-gateway in again)"
      step stage 0
    elif (( now - $(get last_vm) >= CD_VM )); then
      act vm-restart "$LAUNCHCTL" kickstart -k "$GW_LABEL"
      step last_vm "$now"
      step stage 0
    else
      say "action=none reason=vm-restart-cooldown"
      step stage 0
    fi ;;
esac
put last "$status"
