#!/bin/bash
# setup.sh turns this Mac mini into a Tailscale exit node and a VPN gateway.
#
#   ./setup.sh                      the real install: three questions, then everything
#   ./setup.sh --dry-run            the questions and the files only (written into this folder):
#                                   prints every command, changes nothing else on this Mac
#   ./setup.sh --stage desk-wifi | wired-ethernet   choose the stage here instead of being asked
#   ./setup.sh --ask                ask the three questions again (answers are kept in .env)
#   ./setup.sh --yes                no yes/no questions
#
# Safe to run again at any time: every step checks what is already there. The order: tools,
# your answers (.env), Tailscale on this Mac, the watchdog binary, the files (rendered/), then
# the install: a service account, Lima's network helper, the VM, Tailscale inside the VM, the
# boot daemon, the canary and the power settings. See README.md for what each piece does.

source "$(cd "$(dirname "$0")" && pwd)/lib/common.sh"

ASK=0 STAGE_OPT=
while (( $# )); do
  case $1 in
    --dry-run) DRY=1 ;;
    --yes) YES=1 ;;
    --ask) ASK=1 ;;
    --stage) STAGE_OPT=${2:-}; shift ;;
    -h | --help) sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown option: $1 (try --help)" ;;
  esac
  shift
done
[[ -z $STAGE_OPT || $STAGE_OPT == desk-wifi || $STAGE_OPT == wired-ethernet ]] || die "--stage needs desk-wifi or wired-ethernet"

title "Mac mini exit gateway: setup"
if (( DRY )); then note "Dry run: nothing outside this folder is changed. Every command is printed instead."; fi
[[ $(uname -s) == Darwin && $(uname -m) == arm64 ]] || die "This kit needs an Apple Silicon Mac with macOS. This is $(uname -s) $(uname -m)."
command -v brew >/dev/null 2>&1 || die "Homebrew is missing. Install it first (one command from https://brew.sh), then run setup.sh again."
for t in python3 openssl shasum git curl; do
  command -v "$t" >/dev/null 2>&1 || die "$t is missing. Install the Command Line Tools (xcode-select --install), then run setup.sh again."
done

# ---- 1. tools --------------------------------------------------------------------------------
title "1/7  Tools (Homebrew)"
ensure_brew lima test -x "$BREW_PREFIX/bin/limactl"
LIMACTL=$BREW_PREFIX/bin/limactl
ensure_brew zig zig version
ensure_brew rustup test -x "$BREW_PREFIX/opt/rustup/bin/cargo"
CARGO=$(find_cargo || true)
ensure_brew tailscale test -x "$BREW_PREFIX/bin/tailscale"
TS_CLI=$BREW_PREFIX/bin/tailscale
(( DRY )) || ok "lima, zig, rustup and tailscale are installed"
(( DRY )) || [[ -n $CARGO ]] || die "Rust is missing: run  brew install rustup  then setup.sh again."

# ---- 2. the three questions -----------------------------------------------------------------
title "2/7  Three questions"
env_load
[[ -n $STAGE_OPT ]] && ENV_STAGE=$STAGE_OPT
if subscription_ok "${ENV_SUBSCRIPTION_URL:-}" && [[ -n ${ENV_HOME_LAN:-} ]] && [[ ${ENV_STAGE:-} == desk-wifi || ${ENV_STAGE:-} == wired-ethernet ]] && (( ! ASK )); then
  ok "Your answers are kept from .env (change them with: ./setup.sh --ask)"
else
  # 1. The subscription link. It is typed unseen (nothing is echoed) and never shown.
  if (( ASK )) || ! subscription_ok "${ENV_SUBSCRIPTION_URL:-}"; then
    say "1. Your proxy provider's subscription link: the one made for Clash / Mihomo clients"
    say "   (ask the provider if you are not sure). It stays on this Mac, in a file only you can"
    say "   read. It is never shown, logged or passed to a command."
    u= new=1
    until subscription_ok "$u"; do
      if (( ASK )) && subscription_ok "${ENV_SUBSCRIPTION_URL:-}"; then
        ask_secret u "A new link, or just Return to keep the one you gave before:"
        if [[ -z $u ]]; then u=$ENV_SUBSCRIPTION_URL; new=0; fi
      else
        ask_secret u "Subscription link (https://...), then Return:"
      fi
      subscription_ok "$u" || warn "That is not an https link made of ordinary URL characters. Paste it again, then press Return."
    done
    ENV_SUBSCRIPTION_URL=$u
    if (( new )); then ok "Got it ($(url_shape "$u"))"; else ok "Subscription link: kept ($(url_shape "$u"))"; fi
  else
    ok "Subscription link: kept ($(url_shape "$ENV_SUBSCRIPTION_URL"))"
  fi
  # 2. The home network: found from this Mac's own address, confirmed by Return.
  if (( ASK )) || [[ -z ${ENV_HOME_LAN:-} ]]; then
    guess=${ENV_HOME_LAN:-}
    if [[ -n $guess ]]; then
      say "2. Your home network. Last time you said $guess."
    else
      det=$(lan_detect || true)
      if [[ -n $det ]]; then
        read -r d_if d_ip d_n <<< "$det"
        guess=$(cidr4_network "$d_ip/$d_n" || true)
        [[ -n $guess ]] && say "2. Your home network: this Mac has $d_ip on $d_if, so it is probably $guess."
      fi
      [[ -n $guess ]] || say "2. Your home network, as address and size (for example 192.168.1.0/24 or 10.0.0.0/24):"
    fi
    while :; do
      if [[ -n $guess ]]; then ask r "Press Return to use it, or type the right network:" "$guess"; else ask r "Home network:"; fi
      net=$(cidr4_network "$r" || true)
      if [[ -z $net ]]; then warn "That is not a network like 192.168.1.0/24 (address, slash, size). Try again."
      elif ! cidr4_free "$net"; then warn "That range is one this kit needs inside the Mac (such as 192.168.5.x, 192.168.105.x or 100.64.x.x). Type the network your other devices are really on."
      else ENV_HOME_LAN=$net; break; fi
    done
    ok "Home network: $ENV_HOME_LAN"
  else
    ok "Home network: kept ($ENV_HOME_LAN)"
  fi
  # 3. The stage: Wi-Fi on the desk now, or the cable already.
  if (( ASK )) || [[ ${ENV_STAGE:-} != desk-wifi && ${ENV_STAGE:-} != wired-ethernet ]]; then
    say "3. Where is the Mac mini now?"
    say "   1) On the desk, online through Wi-Fi (you can move it to Ethernet later)"
    say "   2) In its final place, with the Ethernet cable plugged in"
    first=1
    while (( first )) || [[ ${ENV_STAGE:-} != desk-wifi && ${ENV_STAGE:-} != wired-ethernet ]]; do
      def=1
      [[ ${ENV_STAGE:-} == wired-ethernet ]] && def=2
      ask r "1 or 2" "$def"
      first=0
      case $r in
        1) ENV_STAGE=desk-wifi ;;
        2) ENV_STAGE=wired-ethernet ;;
        *) warn "Type 1 or 2." ;;
      esac
    done
    ok "Stage: $ENV_STAGE"
  else
    ok "Stage: kept ($ENV_STAGE)"
  fi
fi
# The ports of this Mac, and what setup.sh makes up itself: the secret for mihomo's
# controller and the VM's fixed LAN address (its MAC).
ENV_WIRED_IF=${ENV_WIRED_IF:-$(hw_port Ethernet || true)}
ENV_WIRED_IF=${ENV_WIRED_IF:-en0}                       # the built-in Ethernet port of a Mac mini
ENV_WIFI_IF=${ENV_WIFI_IF:-$(hw_port Wi-Fi || true)}
ENV_WIRED_SERVICE=${ENV_WIRED_SERVICE:-$(hw_service "$ENV_WIRED_IF" || true)}
ENV_WIRED_SERVICE=${ENV_WIRED_SERVICE:-Ethernet}
[[ ${ENV_CONTROLLER_SECRET:-} =~ ^[0-9a-f]{64}$ ]] || ENV_CONTROLLER_SECRET=$(openssl rand -hex 32)
[[ ${ENV_VM_MAC:-} =~ ^52:55:55:([0-9a-f]{2}:){2}[0-9a-f]{2}$ ]] || ENV_VM_MAC=52:55:55:$(openssl rand -hex 3 | sed 's/../&:/g; s/:$//')
env_save
if (( DRY )); then note "The answers are in .env in this folder (mode 600), like the files in rendered/"; else ok "Answers saved to .env (readable by you only)"; fi
if [[ $ENV_STAGE == wired-ethernet ]] && ! link_active "$ENV_WIRED_IF"; then
  die "Stage wired-ethernet needs a link on $ENV_WIRED_IF, and there is none. Plug the cable in and run setup.sh again (your answers are kept), or use --stage desk-wifi."
fi
if (( ! DRY )); then
  confirm "Install now? This creates a service account, a VM and system services on this Mac." || die "Nothing was changed."
  sudo -v || die "The install needs your Mac password."
  sudo_keepalive_start
  trap sudo_keepalive_stop EXIT
fi

# ---- 3. Tailscale on this Mac ----------------------------------------------------------------
title "3/7  Tailscale on this Mac"
if [[ -d /Applications/Tailscale.app ]]; then
  warn "The Tailscale app is installed on this Mac. Two Tailscale variants on one Mac conflict, and that app does not run before anybody logs in. Quit it now (its menu: Quit Tailscale); remove it when this is done."
  if (( ! DRY )) && ! confirm "Continue anyway?"; then die "Nothing was changed. Quit the Tailscale app and run setup.sh again."; fi
fi
# Asked as root, which is true for every folder; a stand-in can answer it too.
if ! as_root_q test -f "$DAEMONS/com.tailscale.tailscaled.plist"; then
  say "Tailscale's system daemon is installed: it runs before anyone logs in, which a power cut needs."
  as_root "$BREW_PREFIX/bin/tailscaled" install-system-daemon
fi
if [[ $(as_root_q "$TS_CLI" status --json | json 'd.get("BackendState")' 2>/dev/null || true) != Running ]]; then
  if (( DRY )); then
    say "This Mac is not on your tailnet yet. It would join it first (one sign-in in the browser):"
    as_root "$TS_CLI" up
  else
    say "This Mac joins your tailnet first: the gateway's own health checks reach it over Tailscale."
    ts_login as_root "$TS_CLI" up || die "Tailscale sign-in did not finish on this Mac. Run setup.sh again to retry."
  fi
fi
if ! is_tailnet_ip "${ENV_MINI_TS_IP:-}"; then
  for (( i = 0; i < 30; i++ )); do
    ENV_MINI_TS_IP=$(as_root_q "$TS_CLI" ip -4 | head -1 || true)
    is_tailnet_ip "$ENV_MINI_TS_IP" && break
    (( DRY )) && break
    sleep 2
  done
  if is_tailnet_ip "$ENV_MINI_TS_IP"; then ok "This Mac's Tailscale address: $ENV_MINI_TS_IP"
  else
    (( DRY )) || die "This Mac's Tailscale address could not be read (tailscale ip -4). Run setup.sh again."
    ENV_MINI_TS_IP=100.64.0.99
    note "Dry run: this Mac's Tailscale address is not known yet, so the preview uses the placeholder 100.64.0.99. The real install captures it."
  fi
fi
(( DRY )) || env_save

# ---- 4. the watchdog ------------------------------------------------------------------------
title "4/7  The watchdog for inside the VM (gw-watch)"
if (( DRY )); then
  say "Would build it:  (cd gw-watch && cargo build --release --target aarch64-unknown-linux-musl)"
else
  ( cd "$REPO/gw-watch" && PATH="$(dirname "$CARGO"):$BREW_PREFIX/bin:$PATH" "$CARGO" build -q --release --target aarch64-unknown-linux-musl ) \
    || die "building gw-watch failed (Rust toolchain or zig missing?)"
  ok "built ($(awk -v b="$(stat -f %z "$WATCH_BIN")" 'BEGIN { printf "%.2f MB", b / 1000000 }'))"
fi

# ---- 5. the files ---------------------------------------------------------------------------
title "5/7  The files"
rm -rf "$RENDERED"
render_all
stage_guest
# Root's SSH key lets the Mac's canary sign in to the VM as gwadmin. It is made once and
# never replaced; only its public half goes into the VM, usable from the home LAN only.
if (( DRY )); then
  ( umask 077; printf '# dry run: no key was made. The real setup puts the public half of root'"'"'s SSH key here.\n' > "$RENDERED/guest/authorized_keys" )
else
  if ! sudo -n test -f /var/root/.ssh/id_ed25519 2>/dev/null; then
    as_root mkdir -p -m 700 /var/root/.ssh
    as_root ssh-keygen -q -t ed25519 -N '' -C mac-exit-gateway-canary -f /var/root/.ssh/id_ed25519
  fi
  pub=$(as_root_q cat /var/root/.ssh/id_ed25519.pub | head -1 || true)
  [[ $pub == ssh-ed25519\ * ]] || die "could not read root's SSH public key"
  ( umask 077; printf 'from="%s",restrict %s\n' "$ENV_HOME_LAN" "$pub" > "$RENDERED/guest/authorized_keys" )
fi
plutil -lint "$RENDERED"/*.plist >/dev/null || die "a rendered file is not a valid plist"
if (( DRY )); then
  say "Rendered into rendered/ (a private folder; the two files with secrets have mode 600):"
  ( cd "$RENDERED" && find . -type f | sort ) | sed 's/^/      /'
fi

# ---- 6. the install -------------------------------------------------------------------------
title "6/7  Install"
if (( DRY )); then
  note "Dry run: these commands would run now, in this order."
fi

# 6a. the service account that owns the VM: no password, hidden, its own group.
say "-- the service account $VMHOST"
if id "$VMHOST" >/dev/null 2>&1; then
  (( DRY )) || ok "user $VMHOST exists"
else
  # The lookup of a group that does not exist yet fails, as the real dscl does: that is no error here.
  gid=$(dscl . -read "/Groups/$VMHOST" PrimaryGroupID 2>/dev/null | awk '{print $2}' || true)
  if [[ -z $gid ]]; then
    as_root dseditgroup -o create "$VMHOST"
    gid=$(dscl . -read "/Groups/$VMHOST" PrimaryGroupID 2>/dev/null | awk '{print $2}' || true)
  fi
  (( DRY )) || [[ -n $gid ]] || die "the group $VMHOST could not be made, so the user $VMHOST would have no primary group"
  uid=$(( $(dscl . -list /Users UniqueID | awk '{print $NF}' | sort -n | tail -1) + 1 ))
  as_root dscl . -create "/Users/$VMHOST" UniqueID "$uid"
  as_root dscl . -create "/Users/$VMHOST" PrimaryGroupID "${gid:-GID-of-$VMHOST}"
  as_root dscl . -create "/Users/$VMHOST" NFSHomeDirectory "$VMHOST_HOME"
  as_root dscl . -create "/Users/$VMHOST" UserShell /bin/zsh
  as_root dscl . -create "/Users/$VMHOST" RealName "Gateway VM host"
  as_root dscl . -create "/Users/$VMHOST" IsHidden 1
  as_root dscl . -create "/Users/$VMHOST" Password '*'   # no password: nobody can log in as $VMHOST
  as_root dseditgroup -o edit -a "$VMHOST" -t user "$VMHOST"
  as_root mkdir -m 700 "$VMHOST_HOME"
  as_root chown "$VMHOST:$VMHOST" "$VMHOST_HOME"
  if (( ! DRY )); then ENV_CREATED_VMHOST=1; env_save; fi
fi
as_vmhost mkdir -p "$VMHOST_HOME/.lima/_config"

# 6b. socket_vmnet: Lima's helper for VM networking. It runs as root, so Lima only accepts
# it from a place only root can write to (Homebrew's folder is not).
say "-- Lima's network helper (socket_vmnet)"
if [[ -x $SOCKET_VMNET ]]; then
  [[ $(stat -f %Su "$SOCKET_VMNET") == root ]] || die "$SOCKET_VMNET is not owned by root, so Lima refuses it. Remove it (for example  sudo rm -rf /opt/socket_vmnet ) and run setup.sh again."
  (( DRY )) || ok "$SOCKET_VMNET is installed"
else
  build=$(mktemp -d "${TMPDIR:-/tmp}/mac-exit-gateway.XXXXXX")
  run git clone -q https://github.com/lima-vm/socket_vmnet "$build/socket_vmnet"
  run git -C "$build/socket_vmnet" checkout -q "$SOCKET_VMNET_COMMIT"
  run make -C "$build/socket_vmnet"
  as_root make -C "$build/socket_vmnet" PREFIX=/opt/socket_vmnet install.bin
  as_root touch /opt/socket_vmnet/installed-by-mac-exit-gateway
  rm -rf "$build"
  if (( ! DRY )); then ENV_INSTALLED_SOCKET_VMNET=1; env_save; fi
fi

# 6c. Lima's network list (both stages) and the sudoers file that lets $VMHOST use the helper.
say "-- Lima's network list and its sudoers file"
install_networks_sudoers

# 6d. the VM itself.
say "-- the VM ($VM): 4 vCPU, 2.0 GB of memory, 8 GB disk"
vmhost_file "$RENDERED/lima-gw.yaml" "$VMHOST_HOME/exit-gateway.yaml"   # it holds no secret
lima validate "$VMHOST_HOME/exit-gateway.yaml" || die "Lima does not accept the VM's file (its message is above). Run setup.sh again."
if vm_exists; then
  (( DRY )) || ok "VM $VM exists"
  vm_ensure_networks "$(vm_network_block "$ENV_STAGE" "$ENV_VM_MAC")" \
    || die "The VM did not come back with the new network. Its old network file is restored, the gateway runs as before.  limactl start $VM  shows why."
else
  lima create --name "$VM" "$VMHOST_HOME/exit-gateway.yaml" || die "The VM could not be made (Lima's message is above). Run setup.sh again."
  say "Starting the VM. The first time it also downloads the system image (a few hundred MB)."
  lima start "$VM" || die "The VM did not start (Lima's message is above). Run setup.sh again."
fi
if (( ! DRY )); then vm_wait_ready || die "The VM does not answer.  limactl start $VM  shows why; run setup.sh again afterwards."; fi

# 6e. the gateway software inside the VM. The staged folder goes through a private folder
# of $VMHOST (only root and $VMHOST can read it) and is deleted from the VM when done.
say "-- the gateway software inside the VM (firewall, mihomo, watchdog, Tailscale)"
as_root mkdir -p "$VMHOST_HOME/meg-staging"
as_root rm -rf "$VMHOST_HOME/meg-staging/guest"
as_root cp -R "$RENDERED/guest" "$VMHOST_HOME/meg-staging/"
as_root chown -R "$VMHOST:$VMHOST" "$VMHOST_HOME/meg-staging"
gw install -d -m 700 -o "$VMHOST" /var/tmp/meg
gw rm -rf /var/tmp/meg/guest
lima copy -r "$VMHOST_HOME/meg-staging/guest" "$VM:/var/tmp/meg/"
# limactl copy puts the folder into the target folder, as scp -r does: /var/tmp/meg/guest.
gw bash /var/tmp/meg/guest/provision.sh
as_root rm -rf "$VMHOST_HOME/meg-staging"

# 6f. the gateway joins the tailnet as an exit node (one sign-in in the browser).
say "-- Tailscale inside the VM"
if [[ $(gw_q tailscale status --json | json 'd.get("BackendState")' 2>/dev/null || true) != Running ]]; then
  if (( DRY )); then
    say "The gateway is not on your tailnet yet. It would join it as an exit node (one sign-in in the browser):"
    gw tailscale up --advertise-exit-node
  else
    say "Now the gateway itself joins your tailnet, as an exit node."
    ts_login gw tailscale up --advertise-exit-node || die "The gateway's Tailscale sign-in did not finish. Run setup.sh again to retry."
  fi
fi
for (( i = 0; i < 30; i++ )); do
  ENV_GW_TS_IP=$(gw_q tailscale ip -4 | head -1 || true)
  is_tailnet_ip "$ENV_GW_TS_IP" && break
  (( DRY )) && break
  sleep 2
done
if is_tailnet_ip "$ENV_GW_TS_IP"; then ok "The gateway's Tailscale address: $ENV_GW_TS_IP"
else ENV_GW_TS_IP=; note "Dry run: the gateway's Tailscale address is not known yet."; fi

# 6g. the Mac's own tailnet address in the VM's firewall (it was rendered in; this keeps it
# right when this Mac's address ever changes: gw-ctl set-mini-ts-ip, then a firewall reload).
if is_tailnet_ip "$ENV_GW_TS_IP" && [[ $(gw_q cat /etc/nftables.conf | sed -n 's/^define MINI_TS_IP[[:space:]]*=[[:space:]]*//p' | head -1) != "$ENV_MINI_TS_IP" ]]; then
  gw gw-ctl set-mini-ts-ip "$ENV_MINI_TS_IP" || die "the firewall did not take this Mac's Tailscale address"
  ok "Firewall reloaded with this Mac's Tailscale address"
fi

# 6h. on wired Ethernet the VM has its own LAN address: the canary needs it.
if [[ $ENV_STAGE == wired-ethernet ]] && is_tailnet_ip "$ENV_GW_TS_IP"; then
  for (( i = 0; i < 30; i++ )); do
    ENV_GW_LAN_IP=$(vm_lan_ip)
    is_ipv4 "$ENV_GW_LAN_IP" && break
    sleep 2
  done
  is_ipv4 "$ENV_GW_LAN_IP" || die "The VM got no address on the home LAN. Is the Ethernet cable plugged in? Run setup.sh again."
  ok "The gateway's home-LAN address: $ENV_GW_LAN_IP"
fi
env_save
render_all

# 6i. the VM under its own boot daemon, the canary, link-watch, log rotation, power settings.
say "-- boot daemon, canary, log rotation, power settings"
if vm_running || (( DRY )); then lima stop "$VM"; fi
as_root env LIMA_HOME="$VMHOST_HOME/.lima" "$LIMACTL" autostart enable "$VM" --condition=boot --user="$VMHOST"
as_root install -o root -g wheel -m 644 "$RENDERED/lima-gw.plist" "$DAEMONS/io.lima-vm.daemon.gw.plist"
as_root launchctl bootout "system/$LIMA_LABEL" 2>/dev/null || true
as_root launchctl bootstrap system "$DAEMONS/io.lima-vm.daemon.gw.plist"
as_root install -d -o root -g wheel -m 755 "$LIBEXEC"
as_root install -o root -g wheel -m 755 "$REPO/host/mac-gw-canary.sh" "$LIBEXEC/mac-gw-canary.sh"
as_root install -o root -g wheel -m 755 "$REPO/host/link-watch.sh" "$LIBEXEC/link-watch.sh"
install_daemon "$RENDERED/link-watch.plist" "$LINKWATCH_LABEL"
as_root install -o root -g wheel -m 644 "$REPO/host/gateway.newsyslog.conf" "$NEWLOG"
if is_ipv4 "${ENV_GW_LAN_IP:-}"; then
  install_canary
else
  note "On Wi-Fi the VM has no home-LAN address, so the Mac's canary is not started yet. It starts with the move to Ethernet (./switch-to-ethernet.sh)."
fi
as_root pmset -a sleep 0 disksleep 0 displaysleep 10 autorestart 1 womp 1 powernap 0 tcpkeepalive 1
run brew pin lima tailscale 2>/dev/null || true

# ---- 7. check -------------------------------------------------------------------------------
title "7/7  Check"
if (( DRY )); then
  say "That is the whole plan. Run  ./setup.sh  without --dry-run to do it for real."
  exit 0
fi
vm_wait_ready || die "The VM does not come back under its boot daemon.  limactl start $VM  shows why; run setup.sh again afterwards."
say "Waiting for your subscription to load inside the VM (up to 90 seconds)..."
if gw gw-ctl wait 90; then ok "Your subscription is loaded"; else warn "mihomo has not loaded your subscription yet. It keeps retrying; ./verify.sh shows the state."; fi
"$REPO/verify.sh" || true

title "Two last steps by hand (about 2 minutes)"
say "1. Approve the exit node. The Tailscale admin console opens in your browser now."
say "   Find the machine called \"exit-gateway\", open its menu (...), choose"
say "   \"Edit route settings\", tick \"Use as exit node\" and save."
say "2. On your phone or laptop: Tailscale app, then Exit node, then \"exit-gateway\"."
say "That is all. When the Mac mini moves to its final place with a cable, run:"
say "  ./switch-to-ethernet.sh"
open https://login.tailscale.com/admin/machines 2>/dev/null || true
