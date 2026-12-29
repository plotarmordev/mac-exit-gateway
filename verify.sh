#!/bin/bash
# verify.sh answers one question: is the gateway healthy? It prints a checklist with [ OK ],
# [NOTE] and [FAIL] lines and changes nothing. Exit code 0 when nothing failed.
#   ./verify.sh            the real checks (read-only; sudo asks once for the Mac password)
#   ./verify.sh --dry-run  only the offline checks, and what else would be checked
# Run it after setup.sh, after a power cut, or whenever something seems wrong.

source "$(cd "$(dirname "$0")" && pwd)/lib/common.sh"

while (( $# )); do
  case $1 in
    --dry-run) DRY=1 ;;
    -h | --help) sed -n '2,7p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown option: $1 (try --help)" ;;
  esac
  shift
done

PASSED=0 FAILED=0 WARNED=0
pass() { ok "$1"; PASSED=$(( PASSED + 1 )); }
fail() { bad "$1"; FAILED=$(( FAILED + 1 )); }
soft() { note "$1"; WARNED=$(( WARNED + 1 )); }
# check <what> <bash condition>: pass or fail
check() { if eval "$2" >/dev/null 2>&1; then pass "$1"; else fail "$1"; fi; }
mode() { stat -f %Lp "$1" 2>/dev/null || echo none; }
TS_CLI=$BREW_PREFIX/bin/tailscale
env_load

title "Offline: this folder"
if [[ -r $ENV_FILE ]]; then pass "the answers are kept in .env"; else fail ".env is missing: run ./setup.sh first"; fi
check ".env is readable by you only (mode 600)" '[[ $(mode "$ENV_FILE") == 600 ]]'
if [[ -d $RENDERED ]]; then
  check "rendered/ is a private folder (mode 700)" '[[ $(mode "$RENDERED") == 700 ]]'
  check "no rendered file holds an unreplaced {{...}} token" '! grep -rq "{{" "$RENDERED"'
  check "the mihomo config carries the subscription link" 'grep -q "^ *url: \"https://" "$RENDERED/guest/mihomo-config.yaml"'
  check "the files with secrets have mode 600" '[[ $(mode "$RENDERED/guest/mihomo-config.yaml") == 600 && $(mode "$RENDERED/guest/gw-watch.env") == 600 ]]'
  check "the rendered LaunchDaemon files are valid" 'plutil -lint "$RENDERED"/*.plist'
  check "the firewall rules are the verified ones (nothing edited)" "[[ \$(nft_hash \"$RENDERED/guest/nft-gateway.nft\") == $GOLDEN_RULESET ]]"
  check "the firewall settings are the verified ones (only your two addresses differ)" "[[ \$(defines_hash \"$RENDERED/guest/nftables.conf\") == $GOLDEN_DEFINES ]]"
else
  soft "no rendered/ folder yet (./setup.sh --dry-run makes one without changing anything)"
fi

if (( DRY )); then
  say "Would also check (all read-only): this Mac's Tailscale, the exit-node approval, the"
  say "boot daemons, the power settings, the VM with its firewall, watchdog, country/AI groups,"
  say "zero IP leak, and non-geo-blocked reachability for Claude, OpenAI, Gemini, and GitHub."
  title "Offline result: $PASSED ok, $WARNED notes, $FAILED failed"
  exit $(( FAILED > 0 ))
fi

title "This Mac"
sudo -n true 2>/dev/null || sudo -v || die "verify.sh only reads, but some of it needs the Mac password once."
TMP=$(mktemp -d "${TMPDIR:-/tmp}/mac-exit-gateway.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
sudo -n "$TS_CLI" status --json > "$TMP/ts.json" 2>/dev/null || true
ts() { json "$1" < "$TMP/ts.json" 2>/dev/null || true; }
backend=$(ts 'd.get("BackendState")')
check "Tailscale on this Mac is running" '[[ $backend == Running ]]'
mini=$(sudo -n "$TS_CLI" ip -4 2>/dev/null | head -1 || true)
check "this Mac has a tailnet address ($mini)" 'is_tailnet_ip "$mini"'
gwts=${ENV_GW_TS_IP:-}
if [[ -n $gwts ]]; then
  selected=$(ts "\"yes\" if any(p.get(\"ExitNode\") and \"$gwts\" in (p.get(\"TailscaleIPs\") or []) for p in (d.get(\"Peer\") or {}).values()) else \"\"")
  check "this Mac does not use its own gateway as exit node (that would cut it off)" '[[ -z $selected ]]'
  offered=$(ts "any(p.get(\"ExitNodeOption\") for p in (d.get(\"Peer\") or {}).values() if \"$gwts\" in (p.get(\"TailscaleIPs\") or []))")
  if [[ $offered == True ]]; then pass "Tailscale approved the gateway as exit node"
  else soft "the gateway is not an exit node option yet: Tailscale admin console -> exit-gateway -> Edit route settings -> Use as exit node (and Disable key expiry)"; fi
  gwname=$(ts "next((p.get(\"HostName\") for p in (d.get(\"Peer\") or {}).values() if \"$gwts\" in (p.get(\"TailscaleIPs\") or [])), None)")
  if [[ -n $gwname && $gwname != "$GW_HOSTNAME" ]]; then soft "the gateway is named $gwname in your tailnet, not $GW_HOSTNAME: run ./setup.sh again to rename it"; fi
else
  soft "the gateway has no tailnet address yet (setup.sh did not finish)"
fi
# A command's output is taken whole before it is searched, never piped into `grep -q`: grep
# stops at the first hit, the command dies writing the rest, and with pipefail the check fails.
loaded() { grep -q 'state =' <<< "$(as_root_q launchctl print "system/$1")"; }
check "the gateway's boot daemon is loaded (the VM comes back after a power cut)" 'loaded "$LIMA_LABEL"'
check "link-watch is loaded" 'loaded "$LINKWATCH_LABEL"'
if [[ -n ${ENV_GW_LAN_IP:-} ]]; then check "the canary is loaded" 'loaded "$CANARY_LABEL"'; fi
check "the Mac restarts by itself after a power cut (pmset autorestart 1)" 'grep -q "autorestart *1" <<< "$(pmset -g)"'
check "the Mac never sleeps (pmset sleep 0)" 'grep -Eq "^[[:space:]]+sleep +0( |$)" <<< "$(pmset -g)"'
if grep -q "FileVault is Off" <<< "$(fdesetup status 2>/dev/null)"; then pass "FileVault is off: the Mac boots alone after a power cut"
else soft "FileVault is on: after a power cut the Mac waits at its login screen for a password, and the gateway starts only after that"; fi
if [[ ${ENV_STAGE:-} == wired-ethernet ]]; then check "the wired port $ENV_WIRED_IF has a link" 'link_active "$ENV_WIRED_IF"'; fi

title "The gateway VM"
check "the VM is running" 'vm_running'
gw_q gw-ctl status > "$TMP/gw.json" || true
gj() { json "$1" < "$TMP/gw.json" 2>/dev/null || true; }
if [[ -z $(gj 'len(d)') ]]; then
  fail "the VM does not answer (gw-ctl status gave nothing): wait a minute and run again"
else
  for u in nftables gw-policy gw-mihomo gw-watch tailscaled; do
    state=$(gj "d[\"services\"].get(\"$u\")")
    check "$u is active" '[[ $state == active ]]'
  done
  drops=$(gj 'd["firewall"]["drop_policies"]')
  check "the firewall is loaded and fail-closed (3 chains with policy drop)" '[[ $drops == 3 ]]'
  tproxy=$(gj 'd["firewall"]["tproxy"]')
  check "every client connection is diverted into mihomo (the TPROXY rule)" '[[ $tproxy == True ]]'
  missing=$(gj '",".join(k for k, v in d["firewall"]["rules"].items() if not v)')
  check "every rule of the verified firewall is present" '[[ -z $missing ]]'
  rules=$(gj 'all(d["policy_rules"].values())')
  check "the fail-closed policy routes exist" '[[ $rules == True ]]'
  fwd=$(gj 'd["forwarding"]')
  check "IP forwarding is on" '[[ $fwd == True ]]'
  devs=$(gj '",".join(d["default_route_devs"])')
  check "only the uplink has a default route" '[[ $devs == lima0 ]]'
  ctrl=$(gj '[d["controller"]["code"], d["controller"]["open_without_secret"]]')
  check "mihomo's controller answers only with the secret" '[[ $ctrl == "[200, False]" ]]'
  nodes=$(gj 'd["controller"]["nodes"]')
  node=$(gj 'd["controller"]["node"]')
  if [[ ${nodes:-0} -ge 1 ]]; then pass "your subscription is loaded ($nodes nodes; exit node: $node)"
  else fail "no node loaded from your subscription: check the link (./nodes.sh set-sub) or the internet line"; fi
  # Check country & AI group health (zero COMPATIBLE/DIRECT leak) when reported by gw-ctl
  has_groups=$(gj 'bool(d["controller"].get("groups"))')
  if [[ $has_groups == True ]]; then
    leaked=$(gj '",".join(k for k, v in d["controller"]["groups"].items() if v.get("leak"))')
    check "no proxy group leaked to COMPATIBLE/DIRECT" '[[ -z $leaked ]]'
    ai_safe_n=$(gj 'd["controller"]["groups"].get("AI-Safe-Auto", {}).get("count", -1)')
    if [[ $ai_safe_n != -1 ]]; then
      check "AI-Safe-Auto has non-geo-blocked nodes ($ai_safe_n)" '[[ $ai_safe_n -ge 1 ]]'
    fi
    summary=$(gj '", ".join(f"{k[:-5]}:{v[\"count\"]}" for k, v in d["controller"]["groups"].items() if k.endswith("-Auto") and k not in ("AI-Safe-Auto","AI-Claude-Auto","AI-OpenAI-Auto","AI-Google-Auto") and v.get("count", 0) > 0)')
    [[ -n $summary ]] && pass "country groups ready ($summary)"
  fi
  inmini=$(gj 'd["mini_ts_ip"]')
  check "the firewall knows this Mac's tailnet address ($mini)" '[[ -n $mini && $inmini == "$mini" ]]'
  tsback=$(gj 'd["tailscale"]["backend"]')
  tson=$(gj 'd["tailscale"]["online"]')
  tsadv=$(gj 'd["tailscale"]["advertises_exit_node"]')
  check "tailscaled inside the VM runs" '[[ $tsback == Running ]]'
  check "the gateway is online in your tailnet" '[[ $tson == True ]]'
  check "the gateway advertises itself as exit node" '[[ $tsadv == True ]]'
  heals=$(gj 'd["gw_watch"]["heals_last_60s"]')
  if [[ ${heals:-0} == 0 ]]; then pass "the watchdog had nothing to heal in the last minute"
  else soft "the watchdog healed $heals time(s) in the last minute (journalctl -u gw-watch inside the VM shows why)"; fi
fi

title "Through the gateway (zero leak & AI readiness)"
proxy=${ENV_GW_LAN_IP:-${ENV_GW_TS_IP:-}}
path="home LAN"
[[ $proxy == "${ENV_GW_TS_IP:-}" ]] && path=tailnet
if [[ -z $proxy ]]; then
  fail "no gateway address is known yet, so nothing was sent through it"
else
  code=$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 3 --max-time 8 --proxy "http://$proxy:7890" http://198.19.254.254:7/canary || true)   # 000 when nothing answers
  check "the gateway's proxy answers over the $path path" '[[ $code == 204 ]]'
  if [[ -n ${ENV_GW_LAN_IP:-} && -n ${ENV_GW_TS_IP:-} && $proxy != "$ENV_GW_TS_IP" ]]; then
    tcode=$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 3 --max-time 8 --proxy "http://$ENV_GW_TS_IP:7890" http://198.19.254.254:7/canary || true)
    check "the gateway's proxy also answers over the tailnet path" '[[ $tcode == 204 ]]'
  fi
  code=$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 5 --max-time 15 --proxy "http://$proxy:7890" http://www.gstatic.com/generate_204 || true)
  if [[ $code == 204 ]]; then pass "the internet works through the gateway's exit node"
  else fail "no internet through the gateway's exit node (HTTP ${code}): pick another country with ./nodes.sh"; fi

  # Zero IP leak check via Cloudflare IPv4 trace (requires complete gateway and direct baseline traces;
  # direct probe tries www.cloudflare.com first because direct 1.1.1.1:443 is blackholed on CN ISPs,
  # and forces -4 on both probes so an IPv6 direct answer can never mask an IPv4 leak)
  gw_trace=$(curl -4 -s --connect-timeout 5 --max-time 10 --noproxy '' -x "http://$proxy:7890" https://1.1.1.1/cdn-cgi/trace 2>/dev/null || true)
  gw_ip=$(awk -F= '$1=="ip" && !s {s=$2} END{print s}' <<< "$gw_trace")
  gw_loc=$(awk -F= '$1=="loc" && !s {s=$2} END{print s}' <<< "$gw_trace")
  dir_ip= dir_loc=
  for trace_url in https://www.cloudflare.com/cdn-cgi/trace https://1.1.1.1/cdn-cgi/trace; do
    dir_trace=$(curl -4 -s --connect-timeout 4 --max-time 8 --noproxy '*' "$trace_url" 2>/dev/null || true)
    dir_ip=$(awk -F= '$1=="ip" && !s {s=$2} END{print s}' <<< "$dir_trace")
    dir_loc=$(awk -F= '$1=="loc" && !s {s=$2} END{print s}' <<< "$dir_trace")
    is_ipv4 "${dir_ip:-}" && [[ -n $dir_loc ]] && break
  done
  if ! is_ipv4 "${gw_ip:-}" || [[ -z $gw_loc ]]; then
    fail "cannot confirm zero IP leak: gateway trace was empty or incomplete"
  elif ! is_ipv4 "${dir_ip:-}" || [[ -z $dir_loc ]]; then
    fail "cannot confirm zero IP leak: direct baseline trace was empty or incomplete"
  elif [[ $gw_ip == "$dir_ip" ]]; then
    fail "IP leak detected: gateway exit IP matches direct Mac IP ($gw_ip)"
  elif [[ $gw_loc == CN ]]; then
    fail "gateway exit node egresses from CN ($gw_loc): pick another country with ./nodes.sh"
  else
    pass "zero IP leak confirmed (egress country: $gw_loc)"
  fi

  # Non-destructive AI agent geo-block probes (zero auth, zero token spend)
  ai_code() { curl -s -o /dev/null -w '%{http_code}' --connect-timeout 5 --max-time 12 --proxy "http://$proxy:7890" "$1" 2>/dev/null || true; }
  c_ant=$(ai_code https://api.anthropic.com/v1/models)
  case $c_ant in
    401 | 200) pass "Anthropic / Claude API reachable and not geo-blocked (HTTP $c_ant)" ;;
    403 | 451) fail "Anthropic / Claude appears geo-blocked (HTTP $c_ant): switch AI-Claude with ./nodes.sh --group AI-Claude" ;;
    *) soft "Anthropic / Claude check returned HTTP ${c_ant:-000} (try ./nodes.sh --group AI-Claude if Claude fails)" ;;
  esac
  c_oai=$(ai_code https://api.openai.com/v1/models)
  case $c_oai in
    401 | 200) pass "OpenAI / Codex API reachable and not geo-blocked (HTTP $c_oai)" ;;
    403 | 451) fail "OpenAI / Codex appears geo-blocked (HTTP $c_oai): switch AI-OpenAI with ./nodes.sh --group AI-OpenAI" ;;
    *) soft "OpenAI / Codex check returned HTTP ${c_oai:-000} (try ./nodes.sh --group AI-OpenAI if Codex fails)" ;;
  esac
  c_ggl=$(ai_code 'https://generativelanguage.googleapis.com/$discovery/rest?version=v1beta')
  ggl_geo=$(curl -s -o /dev/null -w '%{http_code} %{redirect_url}' --connect-timeout 5 --max-time 12 --proxy "http://$proxy:7890" https://notebooklm.google.com/ 2>/dev/null || true)
  case $c_ggl in
    200 | 301 | 302)
      if [[ $ggl_geo == *location=unsupported* || $ggl_geo == *sorry/index* || $ggl_geo == 403\ * || $ggl_geo == 451\ * ]]; then
        fail "Google / Gemini AI geo-blocked or CN-flagged on AI-Google (${ggl_geo%% *}): run ./nodes.sh reload or ./nodes.sh --group AI-Google"
      else
        pass "Google / Gemini API reachable and not geo-blocked (HTTP $c_ggl)"
      fi ;;
    403 | 451) fail "Google / Gemini appears geo-blocked (HTTP $c_ggl): switch AI-Google with ./nodes.sh --group AI-Google" ;;
    *) soft "Google / Gemini check returned HTTP ${c_ggl:-000} (try ./nodes.sh --group AI-Google if Gemini fails)" ;;
  esac
  c_gh=$(ai_code https://api.github.com/zen)
  case $c_gh in
    200 | 403) pass "GitHub reachable through AI-Safe (HTTP $c_gh)" ;;
    *) soft "GitHub check returned HTTP ${c_gh:-000}" ;;
  esac
fi

title "Result: $PASSED ok, $WARNED notes, $FAILED failed"
if (( FAILED > 0 )); then
  say "Logs: this Mac   /var/log/mac-gw-canary.log  and  /var/log/link-watch.log"
  say "      the VM     sudo -H -u $VMHOST limactl shell $VM sudo journalctl -u gw-policy -u gw-mihomo -u tailscaled -u nftables"
  exit 1
fi
say "All green. [NOTE] lines are things to know, not faults."
