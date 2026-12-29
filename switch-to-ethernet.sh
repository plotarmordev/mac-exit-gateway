#!/bin/bash
# switch-to-ethernet.sh moves the gateway from Wi-Fi (the desk) to the wired Ethernet port.
# Run it once the Mac mini is in its final place and the cable is plugged in.
#   ./switch-to-ethernet.sh              does it (asks before the Wi-Fi is switched off)
#   ./switch-to-ethernet.sh --dry-run    prints every command, changes nothing (needs the Mac password to read the VM)
#   ./switch-to-ethernet.sh --yes        no questions (the Wi-Fi is switched off)
#   ./switch-to-ethernet.sh --keep-wifi  leaves the Wi-Fi on
# The gateway is offline for about a minute. Safe to run again at any time.

source "$(cd "$(dirname "$0")" && pwd)/lib/common.sh"

KEEP_WIFI=0
while (( $# )); do
  case $1 in
    --dry-run) DRY=1 ;;
    --yes) YES=1 ;;
    --keep-wifi) KEEP_WIFI=1 ;;
    -h | --help) sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown option: $1 (try --help)" ;;
  esac
  shift
done

title "Move the gateway to wired Ethernet"
env_load
[[ -n ${ENV_SUBSCRIPTION_URL} ]] || die "setup.sh has not run on this Mac yet (no .env). Run ./setup.sh first."
# The password comes first, for a dry run too: without it sudo cannot ask Lima as $VMHOST, and in a
# new Terminal the gateway VM would look as if it did not exist.
sudo -n true 2>/dev/null || sudo -v || die "This step needs your Mac password."
sudo_keepalive_start
trap sudo_keepalive_stop EXIT
vm_exists || die "The gateway VM ($VM) does not exist yet. Run ./setup.sh first."

# The wired port of this Mac: require link, expected home subnet, and active wired default route.
ENV_WIRED_IF=${ENV_WIRED_IF:-$(hw_port Ethernet || true)}
ENV_WIRED_IF=${ENV_WIRED_IF:-en0}
ENV_WIRED_SERVICE=${ENV_WIRED_SERVICE:-$(hw_service "$ENV_WIRED_IF" || true)}
ENV_WIRED_SERVICE=${ENV_WIRED_SERVICE:-Ethernet}
wifi=$(hw_port Wi-Fi || true)
link_active "$ENV_WIRED_IF" || die "There is no link on $ENV_WIRED_IF. Plug the Ethernet cable in first: the Mac mini and your other devices belong to the same router."
[[ -n ${ENV_HOME_LAN:-} ]] && cidr4_network "$ENV_HOME_LAN" >/dev/null 2>&1 \
  || die "HOME_LAN is missing or invalid in .env (${ENV_HOME_LAN:-empty}). Run ./setup.sh --ask first."
wired_ip=$(iface_ipv4 "$ENV_WIRED_IF" || true)
ip4_in_cidr "$wired_ip" "$ENV_HOME_LAN" \
  || die "$ENV_WIRED_IF has ${wired_ip:-no DHCP IPv4 address}, which is not on your expected home network ($ENV_HOME_LAN). Check DHCP/router on $ENV_WIRED_IF before switching."
def_if=$(default_route_if || true)
[[ $def_if == "$ENV_WIRED_IF" ]] \
  || die "The Mac's active default route is on ${def_if:-none}, not $ENV_WIRED_IF. Put $ENV_WIRED_SERVICE above Wi-Fi in Network service order and verify DHCP gateway on $ENV_WIRED_IF first."
say "Ethernet port: $ENV_WIRED_IF ($ENV_WIRED_SERVICE), link up, IP $wired_ip on $ENV_HOME_LAN, active default route. Wi-Fi port: ${wifi:-none found}."
if (( DRY )); then
  note "Dry run: nothing outside this folder is changed. Every command is printed instead."
else
  confirm "Move the gateway to Ethernet now? It is offline for about a minute." || die "Nothing was changed."
fi

# 1. Lima's bridged-networking helper (socket_vmnet) while .env still holds the old stage.
say "-- Lima's bridged network helper (socket_vmnet)"
ensure_socket_vmnet

old_stage=${ENV_STAGE:-desk-wifi}
old_gw_lan_ip=${ENV_GW_LAN_IP:-}
ENV_STAGE=wired-ethernet   # committed cleanly only once post-daemon verification passes
TS_CLI=$BREW_PREFIX/bin/tailscale
render_all
install_networks_sudoers

# 2. The VM's own network: bridged to the wired port, with its fixed LAN address (MAC).
# Should the VM not come back, vm_ensure_networks puts the old network file in its place.
vm_ensure_networks "$(vm_network_block wired-ethernet "$ENV_VM_MAC")" \
  || die "The move to Ethernet failed: the VM did not come back with the new network. The gateway runs as before (on Wi-Fi).  limactl start $VM  shows why."

# 3. The VM's address on the expected home LAN subnet: the canary reaches it there.
say "Waiting for the VM's address on $ENV_HOME_LAN (up to a minute)..."
for (( i = 0; i < 30; i++ )); do
  ENV_GW_LAN_IP=$(vm_lan_ip)
  ip4_in_cidr "$ENV_GW_LAN_IP" "$ENV_HOME_LAN" && break
  (( DRY )) && break
  sleep 2
done
if ip4_in_cidr "$ENV_GW_LAN_IP" "$ENV_HOME_LAN"; then
  ok "The gateway's home-LAN address: $ENV_GW_LAN_IP (on $ENV_HOME_LAN)"
elif (( DRY )); then
  ENV_GW_LAN_IP=
  note "Dry run: the gateway's home-LAN address is not known yet."
else
  bad_reason="no address on the home LAN"
  [[ -n $ENV_GW_LAN_IP ]] && bad_reason="address $ENV_GW_LAN_IP outside expected home network $ENV_HOME_LAN"
  ENV_STAGE=$old_stage
  ENV_GW_LAN_IP=$old_gw_lan_ip
  if (( VM_NET_SWITCHED )); then
    warn "The VM got $bad_reason after the change. Its old network is restored."
    vm_restore_network || true
    die "The move to Ethernet failed: the VM got $bad_reason. Is the cable plugged into the right router? The gateway runs as before (on Wi-Fi). Run this script again when ready."
  fi
  die "The VM got $bad_reason. Its wired network config was not changed; check the cable, VLAN, or DHCP server and run this script again."
fi

# 4. The VM under its boot daemon again: it was started by hand for the change.
say "-- the VM under its boot daemon again"
if ! vm_under_daemon; then
  if (( VM_NET_SWITCHED )) && vm_restore_network; then
    ENV_STAGE=$old_stage
    ENV_GW_LAN_IP=$old_gw_lan_ip
  fi
  ENV_SWITCH_STATE=failed-daemon-restart
  (( DRY )) || env_save
  die "The VM does not come back under its boot daemon (SWITCH_STATE=failed-daemon-restart recorded; Wi-Fi kept on).  limactl start $VM  shows why; run ./setup.sh --stage desk-wifi to roll back or retry."
fi

if (( ! DRY )); then
  post_ip=
  for (( i = 0; i < 30; i++ )); do
    post_ip=$(vm_lan_ip)
    ip4_in_cidr "$post_ip" "$ENV_HOME_LAN" && break
    sleep 2
  done
  wired_ip=$(iface_ipv4 "$ENV_WIRED_IF" || true)
  def_if=$(default_route_if || true)
  if ! ip4_in_cidr "$post_ip" "$ENV_HOME_LAN" || ! ip4_in_cidr "$wired_ip" "$ENV_HOME_LAN" || [[ $def_if != "$ENV_WIRED_IF" ]]; then
    if (( VM_NET_SWITCHED )); then
      warn "Post-daemon-restart wired network check failed (guest=${post_ip:-none}, host=${wired_ip:-none}, default_if=${def_if:-none}). Restoring previous network."
      if vm_restore_network; then
        ENV_STAGE=$old_stage
        ENV_GW_LAN_IP=$old_gw_lan_ip
      fi
      ENV_SWITCH_STATE=failed-post-daemon-network
      env_save
      die "The move to Ethernet failed after boot-daemon restart (SWITCH_STATE=failed-post-daemon-network; Wi-Fi kept on)."
    fi
    ENV_GW_LAN_IP=$old_gw_lan_ip
    ENV_SWITCH_STATE=failed-post-daemon-network
    env_save
    die "Post-daemon-restart wired network check failed (guest=${post_ip:-none}, host=${wired_ip:-none}, default_if=${def_if:-none}; SWITCH_STATE=failed-post-daemon-network recorded; Wi-Fi kept on)."
  fi
  ENV_GW_LAN_IP=$post_ip
  ENV_SWITCH_STATE=verifying
  env_save
fi
render_all

# 5. The Mac's canary for the VM, and link-watch with the wired port.
install_canary
install_daemon "$RENDERED/link-watch.plist" "$LINKWATCH_LABEL"

# 6. Post-daemon-restart verification MUST succeed before declaring wired switch complete or turning off Wi-Fi.
if (( ! DRY )); then
  if ! "$REPO/verify.sh" < /dev/null; then
    ENV_SWITCH_STATE=verify-failed
    env_save
    warn "Post-switch verification failed: Wi-Fi was kept ON and SWITCH_STATE=verify-failed was recorded in .env."
    say "Fix the failing check above and re-run ./switch-to-ethernet.sh, or roll back to Wi-Fi with: ./setup.sh --stage desk-wifi"
    exit 1
  fi
  ENV_SWITCH_STATE=
  env_save
fi

# 7. Wi-Fi off (only after wired verification succeeded), so the Mac mini has one network path only.
if (( KEEP_WIFI )); then
  note "The Wi-Fi stays on (--keep-wifi)."
elif [[ -z $wifi ]]; then
  note "No Wi-Fi port found: nothing to switch off."
elif confirm "Switch the Wi-Fi off now? With the cable in, Wi-Fi is only a second path that can go wrong (you can turn it on again in System Settings)."; then
  as_root networksetup -setairportpower "$wifi" off
else
  note "The Wi-Fi stays on."
fi

title "Done"
if [[ -n ${ENV_GW_LAN_IP:-} ]]; then
  say "Optional (recommended): in your router, reserve $ENV_GW_LAN_IP for MAC ${ENV_VM_MAC}."
  say "Even if you skip that and the IP ever shifts, the canary auto-tracks the VM by MAC."
fi
if (( DRY )); then
  say "That is the whole plan. Run  ./switch-to-ethernet.sh  without --dry-run to do it."
  exit 0
fi
