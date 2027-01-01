#!/bin/bash
# nodes.sh switches countries, picks nodes, checks AI routing groups, or swaps your subscription.
#   ./nodes.sh                          interactive menu for EXIT (countries, Auto, or Manual)
#   ./nodes.sh country <US|JP|EU|TW|SG|KR|HK>   switch EXIT directly to a country group
#   ./nodes.sh auto                     switch EXIT back to Auto-Fastest
#   ./nodes.sh status                   show active EXIT + AI groups and node counts per country
#   ./nodes.sh reload                   re-render mihomo-config.yaml (+ overlay) and apply (no VM reboot)
#   ./nodes.sh set-sub                  replace subscription URL (2-second hot swap, no VM reboot)
#   ./nodes.sh dashboard                open a loopback-only tunnel to Mihomo's controller (:9090)
#   ./nodes.sh --list                   list choices in EXIT (or --group <GROUP>)
#   ./nodes.sh --group <GROUP>          inspect or pick inside a specific group (e.g. AI-Claude)
#   ./nodes.sh --refresh                force an immediate subscription refresh
#   ./nodes.sh --dry-run                print the commands, change nothing

source "$(cd "$(dirname "$0")" && pwd)/lib/common.sh"

LIST=0 REFRESH=0 GROUP=EXIT SUBCMD= ARG=
while (( $# )); do
  case $1 in
    --dry-run) DRY=1 ;;
    --list) LIST=1 ;;
    --refresh) REFRESH=1 ;;
    --group) GROUP=${2:-}; [[ -n $GROUP ]] || die "--group needs a group name"; shift ;;
    country) SUBCMD=country; ARG=${2:-}; [[ -n $ARG ]] || die "usage: ./nodes.sh country <US|JP|EU|TW|SG|KR|HK>"; shift ;;
    auto | status | reload | set-sub | dashboard) SUBCMD=$1 ;;
    -h | --help) sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown option: $1 (try --help)" ;;
  esac
  shift
done

title "Exit gateway nodes"
if (( DRY )); then
  case ${SUBCMD:-} in
    country) say "Would switch country with:  limactl shell $VM sudo gw-ctl country $ARG" ;;
    auto)    say "Would switch to fastest:    limactl shell $VM sudo gw-ctl country auto" ;;
    status)  say "Would read group status:    limactl shell $VM sudo gw-ctl groups" ;;
    reload)  say "Would re-render mihomo-config.yaml from .env + template/overlay, validate with mihomo -t, and restart gw-mihomo" ;;
    set-sub) say "Would prompt for new link, render mihomo-config.yaml, validate with mihomo -t, and restart gw-mihomo" ;;
    dashboard) say "Would open a local tunnel to 127.0.0.1:9090 inside the VM (never exposed on LAN)" ;;
    *)
      (( REFRESH )) && say "Would refresh subscription: limactl shell $VM sudo gw-ctl refresh"
      say "Would list the nodes with:  limactl shell $VM sudo gw-ctl nodes${GROUP:+ $GROUP}"
      say "Would pick one with:        limactl shell $VM sudo gw-ctl select <number>${GROUP:+ $GROUP}"
      ;;
  esac
  exit 0
fi

# Without the password sudo cannot ask Lima as $VMHOST: in a new Terminal the VM would look stopped.
sudo -n true 2>/dev/null || sudo -v || die "This needs your Mac password."
if ! vm_running; then die "The gateway VM ($VM) is not running. Run ./setup.sh first."; fi

if (( REFRESH )); then
  n=$(gw gw-ctl refresh | tail -1) || die "subscription refresh failed"
  ok "Subscription refreshed ($n nodes loaded)"
  [[ -z $SUBCMD ]] && (( ! LIST )) && exit 0
fi

case ${SUBCMD:-} in
  country)
    name=$(gw gw-ctl country "$ARG" | tail -1) || die "could not switch country to $ARG (try: US, JP, EU, TW, SG, KR, HK, auto)"
    ok "The exit node is now: $name"
    say "Phones and laptops on the exit node use it from their next connection."
    exit 0 ;;
  auto)
    name=$(gw gw-ctl country auto | tail -1) || die "could not switch EXIT to Auto-Fastest"
    ok "The exit node is now: $name"
    exit 0 ;;
  status)
    raw=$(gw gw-ctl groups) || die "mihomo controller did not answer"
    python3 - "$raw" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
order = ["EXIT", "AI-Claude", "AI-OpenAI", "AI-Google", "AI-Safe",
         "Auto-Fastest", "AI-Safe-Auto", "AI-Safe-NoSG",
         "US-Auto", "JP-Auto", "EU-Auto", "TW-Auto", "SG-Auto", "KR-Auto", "HK-Auto", "Manual-Pick"]
keys = [k for k in order if k in d] + sorted(k for k in d if k not in order)
width = max((len(k) for k in keys), default=14)
for k in keys:
    info = d[k]
    leak = "  [LEAK!]" if info.get("leak") else ""
    print(f"  {k:<{width}} now={info.get('now') or '-':<18} nodes={info.get('count', 0)}{leak}")
PY
    exit 0 ;;
  reload)
    env_load
    [[ -n ${ENV_HOME_LAN:-} && -n ${ENV_CONTROLLER_SECRET:-} && -n ${ENV_SUBSCRIPTION_URL:-} ]] || die ".env is incomplete: run ./setup.sh first."
    TS_CLI=$BREW_PREFIX/bin/tailscale
    render_all
    say "Applying rendered Mihomo config (updates gw-ctl, validates with mihomo -t, keeps cached provider, restarts only gw-mihomo)..."
    as_root mkdir -p "$VMHOST_HOME/meg-staging"
    as_root install -o "$VMHOST" -g "$VMHOST" -m 755 "$REPO/guest/gw-ctl" "$VMHOST_HOME/meg-staging/gw-ctl"
    as_root install -o "$VMHOST" -g "$VMHOST" -m 644 "$REPO/guest/rules/cn-ip.txt" "$VMHOST_HOME/meg-staging/cn-ip.txt"
    as_root install -o "$VMHOST" -g "$VMHOST" -m 600 "$RENDERED/guest/mihomo-config.yaml" "$VMHOST_HOME/meg-staging/mihomo-config.yaml"
    applied=1
    { gw install -d -m 700 -o "$VMHOST" /var/tmp/meg \
      && lima copy --backend=scp "$VMHOST_HOME/meg-staging/gw-ctl" "$VM:/var/tmp/meg/gw-ctl" \
      && lima copy --backend=scp "$VMHOST_HOME/meg-staging/cn-ip.txt" "$VM:/var/tmp/meg/cn-ip.txt" \
      && lima copy --backend=scp "$VMHOST_HOME/meg-staging/mihomo-config.yaml" "$VM:/var/tmp/meg/mihomo-config.yaml" \
      && gw install -o root -g root -m 755 /var/tmp/meg/gw-ctl /usr/local/bin/gw-ctl \
      && gw rm -rf /var/tmp/meg/gw-ctl; } || applied=0
    as_root rm -rf "$VMHOST_HOME/meg-staging"
    if (( applied )) && ! gw gw-ctl apply-config /var/tmp/meg/mihomo-config.yaml >/dev/null; then applied=0; fi
    (( applied )) || { gw rm -rf /var/tmp/meg/cn-ip.txt /var/tmp/meg/mihomo-config.yaml || true; die "the rendered Mihomo config was not applied (previous config kept)"; }
    n=$(gw gw-ctl wait 45 | tail -1) || warn "mihomo restarted, still loading nodes (check ./verify.sh in a moment)"
    [[ -n ${n:-} ]] && ok "Mihomo config reloaded and active ($n nodes loaded; zero VM reboot!)"
    exit 0 ;;
  set-sub)
    env_load
    [[ -n ${ENV_HOME_LAN:-} && -n ${ENV_CONTROLLER_SECRET:-} ]] || die ".env is incomplete: run ./setup.sh first."
    say "Paste your new Clash / Mihomo subscription link (https://...)."
    say "Nothing will appear as you paste — paste ONCE and press Return."
    u=
    while :; do
      ask_secret u "New subscription link (https://...), then Return:"
      if [[ $u == *https://*https://* ]]; then
        warn "It looks like you pasted the link twice. Paste it just ONCE and press Return."
        continue
      fi
      if ! subscription_ok "$u"; then
        warn "That is not an https link made of ordinary URL characters. Try again."
        continue
      fi
      pre=$(subscription_preflight "$u") && pre_rc=0 || pre_rc=$?
      if (( pre_rc != 0 )); then
        warn "${pre#ERR:}"
        if confirm "Paste a different Clash / Mihomo link?"; then continue; fi
      elif [[ $pre == OK:* ]]; then
        ok "${pre#OK:}"
      elif [[ $pre == WARN:* ]]; then
        warn "${pre#WARN:}"
      fi
      break
    done
    old_sub=${ENV_SUBSCRIPTION_URL:-}
    ENV_SUBSCRIPTION_URL=$u
    TS_CLI=$BREW_PREFIX/bin/tailscale
    render_all
    say "Applying new subscription to Mihomo (validates config, restarts only gw-mihomo)..."
    as_root mkdir -p "$VMHOST_HOME/meg-staging"
    as_root install -o "$VMHOST" -g "$VMHOST" -m 755 "$REPO/guest/gw-ctl" "$VMHOST_HOME/meg-staging/gw-ctl"
    as_root install -o "$VMHOST" -g "$VMHOST" -m 644 "$REPO/guest/rules/cn-ip.txt" "$VMHOST_HOME/meg-staging/cn-ip.txt"
    as_root install -o "$VMHOST" -g "$VMHOST" -m 600 "$RENDERED/guest/mihomo-config.yaml" "$VMHOST_HOME/meg-staging/mihomo-config.yaml"
    # The staged copy holds the link: it is deleted whether or not it reached the VM.
    applied=1
    { gw install -d -m 700 -o "$VMHOST" /var/tmp/meg \
      && lima copy --backend=scp "$VMHOST_HOME/meg-staging/gw-ctl" "$VM:/var/tmp/meg/gw-ctl" \
      && lima copy --backend=scp "$VMHOST_HOME/meg-staging/cn-ip.txt" "$VM:/var/tmp/meg/cn-ip.txt" \
      && lima copy --backend=scp "$VMHOST_HOME/meg-staging/mihomo-config.yaml" "$VM:/var/tmp/meg/mihomo-config.yaml" \
      && gw install -o root -g root -m 755 /var/tmp/meg/gw-ctl /usr/local/bin/gw-ctl \
      && gw rm -rf /var/tmp/meg/gw-ctl; } || applied=0
    as_root rm -rf "$VMHOST_HOME/meg-staging"
    if (( applied )) && ! gw gw-ctl apply-sub /var/tmp/meg/mihomo-config.yaml >/dev/null; then applied=0; fi
    if (( ! applied )); then
      gw rm -rf /var/tmp/meg/cn-ip.txt /var/tmp/meg/mihomo-config.yaml || true
      ENV_SUBSCRIPTION_URL=$old_sub
      render_all
      die "the new subscription was not applied: the VM did not take the file, or mihomo rejected it (previous config kept)"
    fi
    env_save
    n=$(gw gw-ctl wait 45 | tail -1) || warn "mihomo restarted, still loading nodes (check ./verify.sh in a moment)"
    [[ -n ${n:-} ]] && ok "Subscription updated and active ($n nodes loaded; zero VM reboot!)"
    exit 0 ;;
  dashboard)
    say "Mihomo's controller stays loopback-only (127.0.0.1:9090) for security."
    say "Forwarding localhost:9090 on this Mac to the VM's controller (Ctrl+C to close)..."
    say "Open https://metacubex.github.io/metacubexd/ or http://127.0.0.1:9090/ui (host: 127.0.0.1, port: 9090)."
    exec sudo -H -u "$VMHOST" ssh -F "$VMHOST_HOME/.lima/$VM/ssh.config" -N -L 127.0.0.1:9090:127.0.0.1:9090 "lima-$VM"
    ;;
esac

if [[ $GROUP == EXIT ]]; then
  if ! out=$(gw gw-ctl nodes); then
    die "mihomo has no node loaded. Your subscription has not arrived yet (wait a minute), or update the link with ./nodes.sh set-sub."
  fi
else
  if ! out=$(gw gw-ctl nodes "$GROUP"); then
    die "mihomo group $GROUP has no node loaded."
  fi
fi
say "Choices in $GROUP (* is currently active):"
while read -r n mark name; do printf '  %2s %s %s\n' "$n" "$mark" "$name"; done <<< "$out"
(( LIST )) && exit 0
ask r "Number of the node or country to use (Return keeps the current one):"
[[ -z $r ]] && { say "Kept."; exit 0; }
[[ $r =~ ^[0-9]+$ ]] || die "Type a number from the list."
if [[ $GROUP == EXIT ]]; then
  name=$(gw gw-ctl select "$r" | tail -1) || die "mihomo did not switch. Try another number."
else
  name=$(gw gw-ctl select "$r" "$GROUP" | tail -1) || die "mihomo did not switch. Try another number."
fi
ok "The exit node is now: $name"
say "Phones and laptops on the exit node use it from their next connection."
