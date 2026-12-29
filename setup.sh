#!/bin/bash
# setup.sh turns this Mac mini into a Tailscale exit node and a multi-country AI-ready VPN gateway.
#
#   ./setup.sh                      the real install: paste subscription link, follow the wizard
#   ./setup.sh --dry-run            the questions and the files only (written into this folder):
#                                   prints every command, changes nothing else on this Mac
#   ./setup.sh --stage desk-wifi | wired-ethernet   choose the stage here instead of being asked
#   ./setup.sh --ask                ask the setup questions again (answers are kept in .env)
#   ./setup.sh --build-watch        compile gw-watch from Rust source instead of using prebuilt binary
#   ./setup.sh --yes                no yes/no questions
#
# Safe to run again at any time: every step is idempotent and resumes where it left off.

source "$(cd "$(dirname "$0")" && pwd)/lib/common.sh"

ASK=0 STAGE_OPT= BUILD_WATCH=0
while (( $# )); do
  case $1 in
    --dry-run) DRY=1 ;;
    --yes) YES=1 ;;
    --ask) ASK=1 ;;
    --build-watch) BUILD_WATCH=1 ;;
    --stage) (( $# >= 2 )) || die "--stage needs desk-wifi or wired-ethernet"; STAGE_OPT=$2; shift ;;
    -h | --help) sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown option: $1 (try --help)" ;;
  esac
  shift
done
[[ -z $STAGE_OPT || $STAGE_OPT == desk-wifi || $STAGE_OPT == wired-ethernet ]] || die "--stage needs desk-wifi or wired-ethernet"
# The staged gateway files hold the subscription link. Should the install stop while they sit
# in $VMHOST's folder, they are deleted on the way out.
STAGED=0 GW_WATCH_PAUSED=0
cleanup() {
  if (( GW_WATCH_PAUSED )); then gw_q systemctl start gw-watch.service >/dev/null 2>&1 || true; GW_WATCH_PAUSED=0; fi
  if (( STAGED )); then sudo -n rm -rf "$VMHOST_HOME/meg-staging" 2>/dev/null || true; fi
  sudo_keepalive_stop
}

title "Mac mini exit gateway: setup"
if (( DRY )); then note "Dry run: nothing outside this folder is changed. Every command is printed instead."; fi
[[ $(uname -s) == Darwin && $(uname -m) == arm64 ]] || die "This kit needs an Apple Silicon Mac with macOS. This is $(uname -s) $(uname -m)."
if ! command -v brew >/dev/null 2>&1; then
  if [[ -x /opt/homebrew/bin/brew ]]; then
    export PATH="/opt/homebrew/bin:$PATH"
  else
    die "Homebrew is missing. Paste this one line into Terminal first, then run ./setup.sh again:
  /bin/bash -c \"\$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)\""
  fi
fi
for t in python3 openssl shasum git curl; do
  command -v "$t" >/dev/null 2>&1 || die "$t is missing. Install the Command Line Tools (xcode-select --install), then run setup.sh again."
done

# ---- 1. tools --------------------------------------------------------------------------------
title "1/7  Tools (Homebrew)"
ensure_brew lima test -x "$BREW_PREFIX/bin/limactl"
LIMACTL=$BREW_PREFIX/bin/limactl
ensure_brew tailscale test -x "$BREW_PREFIX/bin/tailscale"
TS_CLI=$BREW_PREFIX/bin/tailscale
CARGO=
if (( BUILD_WATCH )) || [[ ! -x $PREBUILT_WATCH_BIN ]]; then
  ensure_brew zig zig version
  ensure_brew rustup test -x "$BREW_PREFIX/opt/rustup/bin/cargo"
  CARGO=$(find_cargo || true)
  (( DRY )) || [[ -n $CARGO ]] || die "Rust is missing: run  brew install rustup  then setup.sh again."
  (( DRY )) || ok "lima, tailscale, zig and rustup are installed"
else
  (( DRY )) || ok "lima and tailscale are installed (using prebuilt watchdog — no Rust/Zig needed)"
fi

# ---- 2. setup questions ----------------------------------------------------------------------
title "2/7  Setup questions"
env_load
[[ -n $STAGE_OPT ]] && ENV_STAGE=$STAGE_OPT
if subscription_ok "${ENV_SUBSCRIPTION_URL:-}" && [[ -n ${ENV_HOME_LAN:-} ]] && [[ ${ENV_STAGE:-} == desk-wifi || ${ENV_STAGE:-} == wired-ethernet ]] && (( ! ASK )); then
  ok "Your answers are kept from .env (change them with: ./setup.sh --ask)"
else
  # 1. The subscription link. Typed unseen (never echoed, never in shell history).
  if (( ASK )) || ! subscription_ok "${ENV_SUBSCRIPTION_URL:-}"; then
    say "1. Paste your Clash / Mihomo subscription link (https://...)."
    say "   Nothing will appear as you paste (for privacy) — paste ONCE and press Return."
    say "   It stays only on this Mac in a private file and is never printed or logged."
    u= new=1
    while :; do
      if (( ASK )) && subscription_ok "${ENV_SUBSCRIPTION_URL:-}"; then
        ask_secret u "A new link, or just Return to keep the one you gave before:"
        if [[ -z $u ]]; then u=$ENV_SUBSCRIPTION_URL; new=0; break; fi
      else
        ask_secret u "Subscription link (https://...), then Return:"
      fi
      if [[ $u == *https://*https://* ]]; then
        warn "It looks like you pasted the link twice. Paste it just ONCE and press Return."
        continue
      fi
      if ! subscription_ok "$u"; then
        warn "That is not an https link made of ordinary URL characters. Paste it again, then press Return."
        continue
      fi
      if (( ! DRY )); then
        say "Checking subscription format..."
        pre=$(subscription_preflight "$u") && pre_rc=0 || pre_rc=$?
        if (( pre_rc != 0 )); then
          warn "${pre#ERR:}"
          if confirm "Paste a different Clash / Mihomo link?"; then continue; fi
        elif [[ $pre == OK:* ]]; then
          ok "${pre#OK:}"
        elif [[ $pre == WARN:* ]]; then
          warn "${pre#WARN:}"
        elif [[ -n $pre ]]; then
          say "$pre"
        fi
      fi
      break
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
  # 3. The stage: Wi-Fi on the desk now, or the Ethernet cable already.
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
# The ports of this Mac, and what setup.sh generates itself: the secret for mihomo's
# controller and the VM's fixed LAN MAC address.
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
  say "macOS will now ask for your Mac password once (needed to install background services)."
  sudo -n true 2>/dev/null || sudo -v || die "The install needs your Mac password."
  sudo_keepalive_start
  trap cleanup EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
fi

# ---- 3. Tailscale on this Mac ----------------------------------------------------------------
title "3/7  Tailscale on this Mac (Sign-in 1 of 2)"
if [[ -d $TS_APP ]]; then
  warn "The Tailscale app is installed on this Mac. Two Tailscale variants on one Mac conflict, and that app does not run before anybody logs in. Quit it now (its menu: Quit Tailscale); remove it when this is done."
  # --yes never answers this one: on a Mac that lives on the app, the second variant cuts it off.
  if (( ! DRY )) && (( YES )); then die "Nothing was changed. The Tailscale app is installed: remove it first, or run setup.sh without --yes and confirm."; fi
  if (( ! DRY )) && ! confirm "Continue anyway?"; then die "Nothing was changed. Quit the Tailscale app and run setup.sh again."; fi
fi
# Asked as root, which is true for every folder; a stand-in can answer it too.
if ! as_root_q test -f "$DAEMONS/com.tailscale.tailscaled.plist"; then
  say "Tailscale's system daemon is installed: it runs before anyone logs in, which a power cut needs."
  as_root "$BREW_PREFIX/bin/tailscaled" install-system-daemon
fi
if [[ $(as_root_q "$TS_CLI" status --json | json 'd.get("BackendState")' 2>/dev/null || true) != Running ]]; then
  if (( DRY )); then
    say "This Mac is not on your tailnet yet. It would join it first (Sign-in 1 of 2):"
    as_root "$TS_CLI" up
  else
    say "Sign-in 1 of 2 (Mac mini host): connects this Mac mini so it can monitor the gateway."
    ts_login as_root "$TS_CLI" up || die "Tailscale sign-in did not finish on this Mac. Run setup.sh again to retry."
  fi
fi
# Read on every run: after a new sign-in, or on a new Mac with the old .env, the kept address is
# wrong and the VM's firewall would refuse this Mac. Only a dry run falls back on the kept one.
for (( i = 0; i < 30; i++ )); do
  mini_ts_ip=$(as_root_q "$TS_CLI" ip -4 | head -1 || true)
  is_tailnet_ip "$mini_ts_ip" && break
  (( DRY )) && break
  sleep 2
done
if is_tailnet_ip "$mini_ts_ip"; then
  ENV_MINI_TS_IP=$mini_ts_ip
  ok "This Mac's Tailscale address: $ENV_MINI_TS_IP"
elif (( ! DRY )); then
  die "This Mac's Tailscale address could not be read (tailscale ip -4). Run setup.sh again."
elif ! is_tailnet_ip "${ENV_MINI_TS_IP:-}"; then
  ENV_MINI_TS_IP=100.64.0.99
  note "Dry run: this Mac's Tailscale address is not known yet, so the preview uses the placeholder 100.64.0.99. The real install captures it."
fi
(( DRY )) || env_save

# ---- 4. the watchdog ------------------------------------------------------------------------
title "4/7  The watchdog for inside the VM (gw-watch)"
if (( BUILD_WATCH )) || [[ ! -x $PREBUILT_WATCH_BIN ]]; then
  if (( DRY )); then
    say "Would build it from source:  (cd gw-watch && cargo build --release --target aarch64-unknown-linux-musl)"
  else
    ( cd "$REPO/gw-watch" && PATH="$(dirname "$CARGO"):$BREW_PREFIX/bin:$PATH" "$CARGO" build -q --release --target aarch64-unknown-linux-musl ) \
      || die "building gw-watch failed (Rust toolchain or zig missing?)"
    ok "built ($(awk -v b="$(stat -f %z "$WATCH_BIN")" 'BEGIN { printf "%.2f MB", b / 1000000 }'))"
  fi
else
  verify_prebuilt_watch || die "prebuilt watchdog checksum mismatch: $PREBUILT_WATCH_BIN (use --build-watch to rebuild from source)"
  ok "prebuilt static Linux ARM64 watchdog verified ($(awk -v b="$(stat -f %z "$PREBUILT_WATCH_BIN")" 'BEGIN { printf "%.2f MB", b / 1000000 }'))"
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

# 6b/6c. Bridged Ethernet needs socket_vmnet + Lima sudoers; desk-wifi uses Apple kernel vzNAT directly.
if [[ $ENV_STAGE == wired-ethernet ]]; then
  say "-- Lima's bridged network helper (socket_vmnet) and sudoers"
  ensure_socket_vmnet
  install_networks_sudoers
else
  (( DRY )) || ok "Using Apple kernel vzNAT for Wi-Fi (no socket_vmnet build needed)"
fi

# 6d. the VM itself.
say "-- the VM ($VM): 4 vCPU, 2.0 GB of memory, 8 GB disk"
vmhost_file "$RENDERED/lima-gw.yaml" "$VMHOST_HOME/exit-gateway.yaml"   # it holds no secret
lima validate "$VMHOST_HOME/exit-gateway.yaml" || die "Lima does not accept the VM's file (its message is above). Run setup.sh again."
if vm_exists; then
  (( DRY )) || ok "VM $VM exists"
  vm_ensure_networks "$(vm_network_block "$ENV_STAGE" "$ENV_VM_MAC")" \
    || die "The VM did not come back with the new network. Its old network file is restored, the gateway runs as before.  limactl start $VM  shows why."
  # Interrupted first boot (e.g. Wi-Fi dropped during image download) can leave the VM Stopped.
  # Start it explicitly so vm_wait_ready never hangs for 10 minutes waiting on a stopped VM.
  if (( ! DRY )) && ! vm_running; then
    say "Starting the stopped VM (resuming from an interrupted run)..."
    lima start "$VM" || die "The VM did not start (Lima's message is above). Run setup.sh again."
  fi
else
  if (( ! DRY )); then
    case $(vm_dir_state || true) in
      partial) warn "Found an incomplete VM folder from an interrupted earlier run (no lima.yaml). Cleaning it up and starting fresh..."; as_root rm -rf "$VMHOST_HOME/.lima/$VM" ;;
      has-disks) die "Found $VMHOST_HOME/.lima/$VM without lima.yaml, but intact VM disk images (basedisk/diffdisk) exist. Preserving it for safety; inspect or remove it manually before running setup.sh again." ;;
      complete) die "Found $VMHOST_HOME/.lima/$VM with lima.yaml, but Lima did not list the VM. Check Lima and run setup.sh again." ;;
      error) die "Could not inspect $VMHOST_HOME/.lima/$VM as $VMHOST. Run setup.sh again." ;;
    esac
  fi
  lima create --name "$VM" "$VMHOST_HOME/exit-gateway.yaml" || die "The VM could not be made (Lima's message is above). Run setup.sh again."
  say "Starting the VM. The first time it also downloads the system image (about 940 MB)."
  lima start "$VM" || die "The VM did not start (Lima's message is above). Run setup.sh again."
fi
if (( ! DRY )); then vm_wait_ready || die "The VM does not answer.  limactl start $VM  shows why; run setup.sh again afterwards."; fi

# Only retire the wired canary once the network change has succeeded: a rollback still needs it.
if [[ $ENV_STAGE == desk-wifi ]]; then
  remove_daemon "$CANARY_LABEL"
  if [[ -n $ENV_GW_LAN_IP ]]; then
    ENV_GW_LAN_IP=
    env_save
    note "If Wi-Fi is off, reconnect it before unplugging Ethernet."
  fi
fi

# 6e. the gateway software inside the VM. The staged folder goes through a private folder
# of $VMHOST (only root and $VMHOST can read it) and is deleted from the VM when done.
say "-- the gateway software inside the VM (firewall, mihomo, watchdog, Tailscale)"
(( DRY )) || STAGED=1
as_root mkdir -p "$VMHOST_HOME/meg-staging"
as_root rm -rf "$VMHOST_HOME/meg-staging/guest"
as_root cp -R "$RENDERED/guest" "$VMHOST_HOME/meg-staging/"
as_root chown -R "$VMHOST:$VMHOST" "$VMHOST_HOME/meg-staging"
gw install -d -m 700 -o "$VMHOST" /var/tmp/meg
gw rm -rf /var/tmp/meg/guest
if (( DRY )); then
  say "      + stream $VMHOST_HOME/meg-staging/guest -> $VM:/var/tmp/meg/guest via tar over limactl shell"
else
  as_vmhost COPYFILE_DISABLE=1 /usr/bin/tar --no-xattrs --no-mac-metadata -cf - -C "$VMHOST_HOME/meg-staging" guest \
    | gw tar --no-same-owner -xpf - -C /var/tmp/meg
fi
gw bash /var/tmp/meg/guest/provision.sh
as_root rm -rf "$VMHOST_HOME/meg-staging"
STAGED=0

# 6f. the gateway joins the tailnet as an exit node (Sign-in 2 of 2). Its tailnet name is given
# here: Lima names the VM lima-gw and takes no other name.
say "-- Tailscale inside the VM (Sign-in 2 of 2)"
gw_ts=$(gw_q tailscale status --json || true)
if [[ $(json 'd.get("BackendState")' <<< "$gw_ts" 2>/dev/null || true) != Running ]]; then
  if (( DRY )); then
    say "The gateway is not on your tailnet yet. It would join it as an exit node (Sign-in 2 of 2):"
    gw tailscale up --advertise-exit-node "--hostname=$GW_HOSTNAME"
  else
    say "Sign-in 2 of 2 ($GW_HOSTNAME VM): connects the virtual gateway your phone and laptop will use."
    # Pause gw-watch during interactive Tailscale login so it does not restart tailscaled while NeedsLogin.
    if gw systemctl stop gw-watch.service 2>/dev/null; then GW_WATCH_PAUSED=1; fi
    if ! ts_login gw tailscale up --advertise-exit-node "--hostname=$GW_HOSTNAME"; then
      if (( GW_WATCH_PAUSED )); then gw systemctl start gw-watch.service || warn "Could not restart gw-watch.service inside the VM."; GW_WATCH_PAUSED=0; fi
      die "The gateway's Tailscale sign-in did not finish. Run setup.sh again to retry."
    fi
    if (( GW_WATCH_PAUSED )); then gw systemctl start gw-watch.service || die "Failed to restart gw-watch.service inside the VM after Tailscale sign-in."; GW_WATCH_PAUSED=0; fi
  fi
elif [[ $(json '(d.get("Self") or {}).get("HostName")' <<< "$gw_ts" 2>/dev/null || true) != "$GW_HOSTNAME" ]]; then
  gw tailscale set "--hostname=$GW_HOSTNAME"   # a gateway that joined under Lima's name
  (( DRY )) || ok "The gateway is now named $GW_HOSTNAME in your tailnet"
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
    ip4_in_cidr "$ENV_GW_LAN_IP" "$ENV_HOME_LAN" && break
    sleep 2
  done
  ip4_in_cidr "$ENV_GW_LAN_IP" "$ENV_HOME_LAN" || die "The VM got no valid address on $ENV_HOME_LAN (got: ${ENV_GW_LAN_IP:-none}). Is the Ethernet cable plugged into the right router? Run setup.sh again."
  ok "The gateway's home-LAN address: $ENV_GW_LAN_IP"
fi
ENV_SWITCH_STATE=
env_save
render_all

# 6i. the VM under its own boot daemon, the canary, link-watch, log rotation, power settings.
say "-- boot daemon, canary, log rotation, power settings"
as_root launchctl bootout "system/$LIMA_LABEL" 2>/dev/null || true
wait_daemon_unloaded "$LIMA_LABEL"
if vm_running || (( DRY )); then lima stop "$VM" || lima stop -f "$VM" || true; fi
# Lima 2.3.2 forbids running limactl as root; rendered/lima-gw.plist is installed and bootstrapped directly below.
as_root install -o root -g wheel -m 644 "$RENDERED/lima-gw.plist" "$DAEMONS/io.lima-vm.daemon.gw.plist"
as_root launchctl bootstrap system "$DAEMONS/io.lima-vm.daemon.gw.plist"
as_root install -d -o root -g wheel -m 755 "$LIBEXEC"
as_root install -o root -g wheel -m 755 "$REPO/host/link-watch.sh" "$LIBEXEC/link-watch.sh"
install_daemon "$RENDERED/link-watch.plist" "$LINKWATCH_LABEL"
as_root install -o root -g wheel -m 644 "$REPO/host/gateway.newsyslog.conf" "$NEWLOG"
if is_ipv4 "${ENV_GW_LAN_IP:-}"; then
  # The boot daemon has only just started the VM, and the canary needs the VM's SSH key.
  (( DRY )) || vm_wait_ready || die "The VM does not come back under its boot daemon.  limactl start $VM  shows why; run setup.sh again afterwards."
  install_canary
else
  note "On Wi-Fi the VM has no home-LAN address, so the Mac's canary is not started yet. It starts with the move to Ethernet (./switch-to-ethernet.sh)."
fi
as_root pmset -a sleep 0 disksleep 0 displaysleep 10 autorestart 1 womp 1 powernap 0 tcpkeepalive 1
run brew pin lima tailscale 2>/dev/null || true

# ---- 7. check & Tailscale exit-node wizard --------------------------------------------------
title "7/7  Check & Tailscale Exit Node"
if (( DRY )); then
  say "That is the whole plan. Run  ./setup.sh  without --dry-run to do it for real."
  exit 0
fi
vm_wait_ready || die "The VM does not come back under its boot daemon.  limactl start $VM  shows why; run setup.sh again afterwards."
say "Waiting for your subscription to load inside the VM (up to 90 seconds)..."
if sub_n=$(gw gw-ctl wait 90); then ok "Your subscription is loaded ($sub_n nodes)"; else warn "mihomo has not loaded your subscription yet. It keeps retrying; ./verify.sh shows the state."; fi
"$REPO/verify.sh" || true

# Headless / under-sofa FileVault check
if ! grep -q "FileVault is Off" <<< "$(fdesetup status 2>/dev/null)"; then
  warn "ACTION NEEDED for unattended power-cut recovery: FileVault is currently ON."
  say "   Turn it off in: System Settings -> Privacy & Security -> FileVault -> Turn Off."
  say "   (With FileVault ON, the Mac waits at the password screen after a power cut.)"
fi

# Guided Tailscale Exit Node approval + Disable Key Expiry wizard
is_exit_approved() {
  local gwts=${ENV_GW_TS_IP:-}
  [[ -n $gwts ]] || return 1
  [[ $(as_root_q "$TS_CLI" status --json | json "any(p.get('ExitNodeOption') for p in (d.get('Peer') or {}).values() if '$gwts' in (p.get('TailscaleIPs') or []))" 2>/dev/null || true) == True ]]
}

title "Finish Tailscale Exit Node (2 clicks in your browser)"
say "Open: https://login.tailscale.com/admin/machines"
open https://login.tailscale.com/admin/machines 2>/dev/null || true
say "1. Find \"exit-gateway\", click (...) -> Edit route settings -> tick \"Use as exit node\" -> Save."
say "2. Click (...) -> Disable key expiry on \"exit-gateway\" (and on this Mac mini) so it never expires after 180 days."

if is_exit_approved; then
  ok "Tailscale exit node is already approved!"
elif [[ -t 0 && $YES -eq 0 ]]; then
  say "Waiting for you to click Save (checking every 2s; press Return to skip and finish later)..."
  approved=0
  for (( i = 0; i < 150; i++ )); do
    if is_exit_approved; then approved=1; break; fi
    if read -r -t 2 _; then break; fi
  done
  if (( approved )); then
    ok "Exit node approved in Tailscale! Remember to click Disable key expiry too."
  else
    note "Skipped waiting — approve \"Use as exit node\" and \"Disable key expiry\" in Tailscale Admin Console, then run ./verify.sh."
  fi
fi

title "Connect your iPhone / Mac"
say "1. Open the Tailscale app on your iPhone or Mac."
say "2. Tap Exit Node -> choose \"exit-gateway\" (keep \"Allow Local Network Access\" ON)."
say "3. Switch countries anytime on this Mac mini with:  ./nodes.sh country US   or   ./nodes.sh auto"
if [[ $ENV_STAGE == desk-wifi ]]; then
  say ""
  say "Before moving the Mac mini under your sofa (no monitor):"
  say "  - Plug in Ethernet and run:  ./switch-to-ethernet.sh"
  say "  - Or enable System Settings -> General -> Sharing -> Remote Login (SSH) / Screen Sharing."
fi
