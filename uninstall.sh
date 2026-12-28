#!/bin/bash
# uninstall.sh removes the gateway from this Mac completely.
#   ./uninstall.sh --dry-run   prints what would be removed
#   ./uninstall.sh             asks for a confirmation, then removes everything
#   ./uninstall.sh --yes       no confirmation
# It removes: the system services and their scripts, the VM with everything inside it (the
# subscription link too), Lima's sudoers file, the network helper and the service account
# (when setup.sh made them), log rotation, and this folder's .env and rendered/.
# Homebrew packages, the power settings and Tailscale on this Mac stay; the end of the run says
# how to remove those too. When another Lima VM lives in the same service account, the account,
# its folder, Lima's sudoers file and the network helper stay as well: that VM needs them.

source "$(cd "$(dirname "$0")" && pwd)/lib/common.sh"

while (( $# )); do
  case $1 in
    --dry-run) DRY=1 ;;
    --yes) YES=1 ;;
    -h | --help) sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown option: $1 (try --help)" ;;
  esac
  shift
done

title "Remove the gateway from this Mac"
env_load
if (( ! DRY )) && (( ! YES )); then
  say "This removes the gateway for good: the VM and everything inside it, the system"
  say "services, the service account $VMHOST and the answers in this folder (.env)."
  ask r "Type  remove  to continue:"
  [[ $r == remove ]] || die "Nothing was removed."
fi
if (( DRY )); then
  note "Dry run: nothing on this Mac is changed. Every command is printed instead."
else
  sudo -n true 2>/dev/null || sudo -v || die "Removing the gateway needs your Mac password."
fi

# Another VM in $VMHOST's account (not this kit's) lives in the folder this script would delete.
# It is looked for before anything is removed; when Lima cannot say, nothing shared is deleted.
SHARED=
if id "$VMHOST" >/dev/null 2>&1; then
  if others=$(vmhost_other_vms); then
    others=$(tr '\n' ' ' <<< "$others" | sed 's/ *$//')
    [[ -z $others ]] || SHARED="other VMs live in the account $VMHOST ($others)"
  elif (( DRY )); then
    note "Lima could not be asked for other VMs of $VMHOST (no Mac password in a dry run). The real run checks it and keeps the account when there is one."
  else
    SHARED="Lima could not say whether other VMs live in the account $VMHOST"
  fi
fi
if [[ -n $SHARED ]]; then
  warn "$SHARED: the account, its folder, Lima's sudoers file and the network helper stay. Only the gateway is removed."
fi

say "-- the system services"
remove_daemon "$CANARY_LABEL"
remove_daemon "$LINKWATCH_LABEL"
# Sign out before unloading Lima. Run the timer on the Mac as vmhost so it can stop
# both limactl and its SSH child even when the guest no longer answers.
if vm_running; then
  as_vmhost /usr/bin/python3 -I - "$LIMACTL" --tty=false shell --workdir / "$VM" sudo tailscale logout \
    >/dev/null 2>&1 <<'PY' || warn "Could not sign the gateway out of Tailscale. Continuing removal."
import os, signal, subprocess, sys
p = subprocess.Popen(sys.argv[1:], stdin=subprocess.DEVNULL, start_new_session=True)
try:
    sys.exit(p.wait(timeout=20))
except subprocess.TimeoutExpired:
    os.killpg(p.pid, signal.SIGKILL)
    p.wait(timeout=1)
    sys.exit(124)
PY
fi
remove_daemon "$LIMA_LABEL"
as_root rm -rf "$LIBEXEC" "$NEWLOG"
as_root rm -rf /var/log/mac-gw-canary.log /var/log/link-watch.log /var/log/link-watch.err \
  /var/db/mac-gw-canary /var/db/link-watch

say "-- the VM (with the subscription link and all settings inside it)"
if vm_exists; then
  lima stop "$VM" >/dev/null 2>&1 || true
  lima delete -f "$VM"
elif (( ! DRY )) && id "$VMHOST" >/dev/null 2>&1; then
  case $(vm_dir_state || true) in
    partial) as_root rm -rf "$VMHOST_HOME/.lima/$VM" ;;
    has-disks) warn "Found $VMHOST_HOME/.lima/$VM without lima.yaml, but VM disk images remain; leaving it untouched." ;;
    complete) warn "VM folder $VMHOST_HOME/.lima/$VM still has lima.yaml (Lima could not list it); leaving it untouched." ;;
    error) warn "Could not inspect $VMHOST_HOME/.lima/$VM; leaving it untouched." ;;
  esac
fi
as_root env LIMA_HOME="$VMHOST_HOME/.lima" "$BREW_PREFIX/bin/limactl" autostart disable "$VM" 2>/dev/null || true
as_root rm -f "$DAEMONS/$LIMA_LABEL.plist"

say "-- Lima's sudoers file and the network helper"
if [[ -n $SHARED ]]; then
  note "kept: $SHARED"
else
  if as_root_q grep -q "^%$VMHOST " "$LIMA_SUDOERS"; then as_root rm -f "$LIMA_SUDOERS"; fi
  if [[ -f /opt/socket_vmnet/installed-by-mac-exit-gateway ]]; then as_root rm -rf /opt/socket_vmnet; fi
fi

say "-- the service account $VMHOST and its folder"
if id "$VMHOST" >/dev/null 2>&1; then
  if [[ -n $SHARED ]]; then
    note "kept: $SHARED. Remove those VMs first (as $VMHOST: limactl delete <name>), then run ./uninstall.sh again."
  elif [[ ${ENV_CREATED_VMHOST:-} == 1 ]]; then
    as_root dscl . -delete "/Users/$VMHOST"
    as_root rm -rf "$VMHOST_HOME"
    as_root dseditgroup -o delete "$VMHOST"
  else
    note "$VMHOST was not made by setup.sh (no note in .env), so it stays. Remove it by hand in System Settings if you want."
  fi
fi
say "-- the canary's SSH key on root's account"
if as_root_q grep -q 'mac-exit-gateway-canary$' /var/root/.ssh/id_ed25519.pub; then
  as_root rm -f /var/root/.ssh/id_ed25519 /var/root/.ssh/id_ed25519.pub
fi

say "-- the answers in this folder (.env and rendered/)"
if (( DRY )); then
  say "Would delete $ENV_FILE and $RENDERED"
elif [[ -n $SHARED && ${ENV_CREATED_VMHOST:-} == 1 ]]; then
  # Only the notes on what setup.sh made stay: the later run that removes the account needs them.
  rm -rf "$RENDERED"
  for key in "${ENV_KEYS[@]}"; do
    [[ $key == CREATED_VMHOST || $key == INSTALLED_SOCKET_VMNET ]] || printf -v "ENV_$key" '%s' ''
  done
  env_save
else
  rm -rf "$RENDERED" "$ENV_FILE"
fi

title "Done"
if (( DRY )); then say "That is the whole plan. Run  ./uninstall.sh  without --dry-run to do it."; exit 0; fi
say "The gateway is gone. These things stay on purpose; remove them by hand if you want:"
say "  - Homebrew packages:     brew unpin lima tailscale; brew uninstall lima tailscale"
say "  - Tailscale on this Mac: sudo $BREW_PREFIX/bin/tailscaled uninstall-system-daemon"
say "                          and remove this Mac in the Tailscale admin console"
say "                          (the gateway \"exit-gateway\" is listed there until you delete it)"
say "  - Power settings:        System Settings, Energy (the Mac never sleeps and restarts after a power cut)"
