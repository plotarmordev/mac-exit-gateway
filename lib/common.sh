#!/bin/bash
# Shared helpers for setup.sh, switch-to-ethernet.sh, verify.sh, uninstall.sh and nodes.sh.
# Sourced, never run on its own.
#
# Rules every script in this kit follows:
#   - a command that changes the Mac goes through `run`: a dry run (--dry-run) only prints it
#   - nothing privileged happens outside `sudo`, so a stubbed sudo stops all of it
#   - the subscription URL and the controller secret are never printed and never appear as a
#     command argument: they travel only inside files with mode 600
#   - sizes are decimal (GB / MB)
#   - everything sent into the VM through `limactl shell` has space-free arguments, so the
#     words cannot be re-split on the way in

set -euo pipefail

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
ENV_FILE=$REPO/.env
RENDERED=$REPO/rendered
DRY=0
YES=0

# The names this kit uses. The firewall, the units and the scripts all quote them.
VM=gw
GW_HOSTNAME=exit-gateway    # the gateway's name in your tailnet (Lima itself names the VM lima-gw)
VMHOST=vmhost
VMHOST_HOME=/Users/$VMHOST
LIMA_LABEL=io.lima-vm.daemon.gw
CANARY_LABEL=com.mac-exit-gateway.canary
LINKWATCH_LABEL=com.mac-exit-gateway.link-watch
LIMA_SUDOERS=/private/etc/sudoers.d/lima
LIBEXEC=/usr/local/libexec/mac-exit-gateway
DAEMONS=/Library/LaunchDaemons
NEWLOG=/etc/newsyslog.d/mac-exit-gateway.conf
SOCKET_VMNET=/opt/socket_vmnet/bin/socket_vmnet
SOCKET_VMNET_COMMIT=7160c755b3c298f02d8d5d1f1290c4d69a6f26fd   # lima-vm/socket_vmnet v1.2.2
WATCH_BIN=$REPO/gw-watch/target/aarch64-unknown-linux-musl/release/gw-watch
PREBUILT_WATCH_BIN=$REPO/bin/gw-watch-linux-arm64
PREBUILT_WATCH_SHA=$REPO/bin/gw-watch-linux-arm64.sha256
MAC_EXIT_GATEWAY_OVERLAY_DIR=${MAC_EXIT_GATEWAY_OVERLAY_DIR:-}
OVERLAY_DIR=${MAC_EXIT_GATEWAY_OVERLAY_DIR:-$HOME/.config/mac-exit-gateway}
# The Tailscale app (GUI variant): it conflicts with the system daemon this kit installs.
MAC_EXIT_GATEWAY_TS_APP=${MAC_EXIT_GATEWAY_TS_APP:-}
TS_APP=${MAC_EXIT_GATEWAY_TS_APP:-/Applications/Tailscale.app}
PLACEHOLDER_TS_IP=100.x.y.z        # and 192.0.2.1 for the LAN: what host/mac-gw-canary.sh refuses
PLACEHOLDER_LAN_IP=192.0.2.1

# The keys .env can hold. SUBSCRIPTION_URL, HOME_LAN and STAGE are the answers to the three
# questions; the scripts fill in the rest.
ENV_KEYS=(SUBSCRIPTION_URL HOME_LAN STAGE SWITCH_STATE CONTROLLER_SECRET VM_MAC WIRED_IF WIFI_IF WIRED_SERVICE
  MINI_TS_IP GW_TS_IP GW_LAN_IP CREATED_VMHOST INSTALLED_SOCKET_VMNET)

# ---- output ---------------------------------------------------------------------------------
if [ -t 1 ]; then
  C_OK=$'\033[32m' C_BAD=$'\033[31m' C_NOTE=$'\033[33m' C_HEAD=$'\033[1m' C_OFF=$'\033[0m'
else
  C_OK= C_BAD= C_NOTE= C_HEAD= C_OFF=
fi
title() { printf '\n%s== %s ==%s\n' "$C_HEAD" "$*" "$C_OFF"; }
ok()    { printf '  %s[ OK ]%s %s\n' "$C_OK" "$C_OFF" "$*"; }
bad()   { printf '  %s[FAIL]%s %s\n' "$C_BAD" "$C_OFF" "$*"; }
note()  { printf '  %s[NOTE]%s %s\n' "$C_NOTE" "$C_OFF" "$*"; }
warn()  { printf '  %s[WARN]%s %s\n' "$C_NOTE" "$C_OFF" "$*"; }
say()   { printf '  %s\n' "$*"; }
die()   { printf '\n%sStopped:%s %s\n' "$C_BAD" "$C_OFF" "$*" >&2; exit 1; }

# run <command...>: executes the command. A dry run only prints it.
run() {
  if (( DRY )); then
    printf '      + %s\n' "$*"
  else
    "$@"
  fi
}
# as_root <command...>: the same through sudo.
as_root() { run sudo "$@"; }
# as_root_q <command...>: a read-only question through sudo -n (never a password prompt; a
# dry run asks it too). Its exit status is the command's own.
as_root_q() { sudo -n "$@" 2>/dev/null; }

# A long install asks for the Mac password at most once: sudo's ticket is kept alive.
sudo_keepalive_start() {
  (( DRY )) && return 0
  ( while true; do sudo -n -v 2>/dev/null || exit; sleep 50; done ) &
  SUDO_KEEPALIVE=$!
}
sudo_keepalive_stop() { [[ -n ${SUDO_KEEPALIVE:-} ]] && kill "$SUDO_KEEPALIVE" 2>/dev/null || true; }

# ---- .env -----------------------------------------------------------------------------------
env_load() {
  local key val
  for key in "${ENV_KEYS[@]}"; do printf -v "ENV_$key" '%s' ''; done
  [[ -r $ENV_FILE ]] || return 0
  while IFS='=' read -r key val || [[ -n $key ]]; do
    [[ $key =~ ^[A-Z_]+$ && " ${ENV_KEYS[*]} " == *" $key "* ]] || continue
    printf -v "ENV_$key" '%s' "$val"
  done < "$ENV_FILE"
}

# env_save: writes the known keys to .env with mode 600.
env_save() {
  ( umask 077
    local key name out=''
    for key in "${ENV_KEYS[@]}"; do
      name=ENV_$key
      if [[ -n ${!name} ]]; then out+="$key=${!name}"$'\n'; fi
    done
    printf '%s' "$out" > "$ENV_FILE.tmp"
    mv -f "$ENV_FILE.tmp" "$ENV_FILE"
  ) || die "cannot write $ENV_FILE"
  chmod 600 "$ENV_FILE"
}

# ---- questions ------------------------------------------------------------------------------
# ask <variable> <prompt> [default]: one line of input. ask_secret does not echo what is typed.
ask() {
  local __v=$1 __p=$2 __d=${3:-} __reply
  if [[ -n $__d ]]; then printf '  %s [%s]: ' "$__p" "$__d"; else printf '  %s: ' "$__p"; fi
  IFS= read -r __reply || die "no answer came in (input is closed). Run this in Terminal, or put the value into .env and run again."
  printf -v "$__v" '%s' "${__reply:-$__d}"
}
ask_secret() {
  local __v=$1 __p=$2 __reply
  printf '  %s ' "$__p"
  IFS= read -r -s __reply || die "no answer came in (input is closed). Run this in Terminal, or put the value into .env and run again."
  printf '\n'
  printf -v "$__v" '%s' "$__reply"
}
confirm() {  # <question>: yes with --yes, or when the answer is y / yes / empty
  local __r
  (( YES )) && return 0
  ask __r "$1" "y"
  case $__r in [Yy] | [Yy][Ee][Ss]) return 0 ;; esac
  return 1
}

# ---- templates ------------------------------------------------------------------------------
# The template values, key and value in two lists (bash 3.2, the Terminal's shell, has no
# keyed lists).
TPL_KEYS=() TPL_VALS=()
# tpl_set <key> <value>
tpl_set() {
  local i
  for (( i = 0; i < ${#TPL_KEYS[@]}; i++ )); do
    if [[ ${TPL_KEYS[i]} == "$1" ]]; then TPL_VALS[i]=$2; return 0; fi
  done
  TPL_KEYS+=("$1")
  TPL_VALS+=("$2")
}
# render <template> <destination> <mode>: copies the template with every {{KEY}} replaced by
# its value. Refuses a result that still holds a {{...}} token or that would be created empty.
render() {
  local tpl=$1 dest=$2 mode=$3 line i
  [[ -r $tpl ]] || die "template missing: $tpl"
  mkdir -p "$(dirname "$dest")"
  ( umask 077; : > "$dest" )
  while IFS= read -r line || [[ -n $line ]]; do
    for (( i = 0; i < ${#TPL_KEYS[@]}; i++ )); do
      [[ ${TPL_VALS[i]} == *'{{'* ]] && die "value of ${TPL_KEYS[i]} may not contain '{{'"
      line=${line//"{{${TPL_KEYS[i]}}}"/${TPL_VALS[i]}}
    done
    [[ $line == *'{{'* || $line == *'}}'* ]] && die "unreplaced {{...}} token in $tpl: a value is missing"
    printf '%s\n' "$line"
  done < "$tpl" > "$dest"
  [[ -s $dest ]] || die "$dest was rendered empty"
  chmod "$mode" "$dest"
}
# stage <source> <destination> <mode>: copies a file into rendered/ with that mode.
stage() { mkdir -p "$(dirname "$2")"; ( umask 077; cp "$1" "$2" ); chmod "$3" "$2"; }

# ---- addresses ------------------------------------------------------------------------------
ip_to_int() { local a b c d; IFS=. read -r a b c d <<< "$1"; echo $(( (a << 24) | (b << 16) | (c << 8) | d )); }
is_ipv4() {
  local o
  [[ $1 =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  for o in ${1//./ }; do (( o <= 255 )) || return 1; done
  return 0
}
# cidr4_network <a.b.c.d/n>: the network address of that prefix (a /8 to a /30), or nothing.
cidr4_network() {
  local ip=${1%/*} n=${1#*/} i m=0 first
  is_ipv4 "$ip" && [[ $n =~ ^[0-9]{1,2}$ ]] && (( n >= 8 && n <= 30 )) || return 1
  for (( i = 0; i < n; i++ )); do m=$(( m | 1 << (31 - i) )); done
  first=$(( $(ip_to_int "$ip") & m ))
  echo "$(( (first >> 24) & 255 )).$(( (first >> 16) & 255 )).$(( (first >> 8) & 255 )).$(( first & 255 ))/$n"
}
# cidr4_range <cidr>: "first last" as integers.
cidr4_range() {
  local ip=${1%/*} n=${1#*/} i m=0 first
  for (( i = 0; i < n; i++ )); do m=$(( m | 1 << (31 - i) )); done
  first=$(( $(ip_to_int "$ip") & m ))
  echo "$first $(( first | (m ^ 0xFFFFFFFF) ))"
}
# ip4_in_cidr <ip> <a.b.c.d/n>: true when <ip> is a usable unicast host address inside <cidr>.
ip4_in_cidr() {
  local ip=${1:-} cidr=${2:-} a z v
  is_ipv4 "$ip" && [[ $ip != 127.* && $ip != 0.* && $ip != 169.254.* ]] || return 1
  cidr4_network "$cidr" >/dev/null 2>&1 || return 1
  read -r a z <<< "$(cidr4_range "$cidr")"
  v=$(ip_to_int "$ip")
  (( v > a && v < z ))
}
# Ranges this kit itself uses (Lima's two networks, mihomo's fake-IP range, the canary links,
# the tailnet): a home LAN must not overlap any of them.
CIDR4_RESERVED=(0.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 192.168.5.0/24 192.168.105.0/24 198.18.0.0/15 224.0.0.0/4)
cidr4_free() {
  local c a z x y
  read -r a z <<< "$(cidr4_range "$1")"
  for c in "${CIDR4_RESERVED[@]}"; do
    read -r x y <<< "$(cidr4_range "$c")"
    (( a > y || x > z )) || return 1
  done
  return 0
}
is_tailnet_ip() { [[ $1 =~ ^100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.[0-9]{1,3}\.[0-9]{1,3}$ ]]; }

# A subscription URL: https, URL characters only (no quotes or spaces: it is placed into a
# quoted YAML value as it is), no accidental double-paste, at most 2048 characters.
SUBSCRIPTION_RE='^https://[A-Za-z0-9._~:/?#@!$&'"'"'()*+,;=%-]+$'
subscription_ok() { [[ $1 =~ $SUBSCRIPTION_RE && ${#1} -le 2048 && $1 != *'{{'* && $1 != *https://*https://* ]]; }
# url_shape <url>: how a URL may be shown: what kind of link it is, not the link.
url_shape() { printf 'https link, %d characters' "${#1}"; }

# subscription_preflight <url>: fetches the subscription in-memory via curl `-K -` (URL never
# appears on argv or in logs), detects HTML mistakes or unreadable content, accepts both
# Clash/Mihomo YAML and Mihomo-native base64/URI proxy lists, and prints a friendly summary.
# Returns 0 when verified (or unreachable before proxy exists), 1 on wrong/empty format.
subscription_preflight() {
  local url=$1 tmp rc
  tmp=$(mktemp "${TMPDIR:-/tmp}/mac-exit-gateway-sub.XXXXXX") || return 0
  chmod 600 "$tmp"
  if ! printf 'url = "%s"\n' "$url" | curl -fsSL --connect-timeout 6 --max-time 12 -A "mihomo/1.19.34" -K - -o "$tmp" 2>/dev/null; then
    rm -f "$tmp"
    note "Could not preview the subscription from this Mac yet (normal if the link needs a proxy or is temporarily offline). The VM will still load it."
    return 0
  fi
  if [[ ! -s $tmp ]]; then
    rm -f "$tmp"
    echo "ERR:This link returned empty content. Check that you copied the full subscription link and that your subscription is active."
    return 1
  fi
  python3 -c '
import base64, re, sys

text = sys.stdin.read().lstrip()
if not text:
    print("ERR:This link returned empty content. Check that you copied the full subscription link and that your subscription is active.")
    sys.exit(1)

low = text[:400].lower()
if low.startswith("<!doctype") or low.startswith("<html") or "<html" in low:
    print("ERR:This link returned a web page (HTML), not a subscription. Check that you copied the subscription link, not the login page.")
    sys.exit(1)

has_proxies = bool(re.search(r"(?m)^proxies\s*:", text))
if not has_proxies:
    uri_re = re.compile(r"^(?:ss|ssr|vmess|vless|trojan|hysteria2?|hy2|tuic|anytls)://\S+", re.I)
    raw_uris = [l.strip() for l in text.splitlines() if uri_re.match(l.strip())]
    if raw_uris:
        n = len(raw_uris)
        noun = "node" if n == 1 else "nodes"
        print(f"OK:Subscription looks good ({n} {noun} — Mihomo reads this natively)")
        sys.exit(0)
    try:
        compact = re.sub(r"\s+", "", text).replace("-", "+").replace("_", "/")
        if compact and re.fullmatch(r"[A-Za-z0-9+/=]+", compact):
            padded = compact + "=" * ((4 - len(compact) % 4) % 4)
            decoded = base64.b64decode(padded, validate=True).decode("utf-8", errors="ignore")
            b64_uris = [l.strip() for l in decoded.splitlines() if uri_re.match(l.strip())]
            if b64_uris:
                n = len(b64_uris)
                noun = "node" if n == 1 else "nodes"
                print(f"OK:Subscription looks good ({n} {noun}, base64 format — Mihomo reads this natively)")
                sys.exit(0)
    except Exception:
        pass
    print("ERR:This link did not return a recognized Clash/Mihomo or proxy subscription. Check that you copied the full subscription link from your provider.")
    sys.exit(1)

in_proxies = False
names = []
for line in text.splitlines():
    if re.match(r"^proxies\s*:", line):
        in_proxies = True
        continue
    if in_proxies and re.match(r"^[A-Za-z0-9_-]+\s*:", line):
        break
    if not in_proxies:
        continue
    m = re.search(r"(?:^|\{|,\s*)name\s*:\s*['\''\"]?([^,'\''\"}\n]+?)['\''\"]?(?:,|\}|$)", line)
    if m:
        names.append(m.group(1).strip())

banner = re.compile(r"(?i)(剩余|流量|过期|到期|官网|重置|套餐|网址|域名|客服|通知|维护|Expire|Traffic|Reset|Notice|Subscribe)")
real = [n for n in names if not banner.search(n)]
if not real:
    print("WARN:Subscription parsed, but no usable nodes were detected in the preview.")
    sys.exit(0)

regions = [
    ("US", re.compile(r"(?i)(🇺🇸|美国|United.?States|\bUSA?\b|Los.?Angeles|San.?Jose|Seattle|Silicon|Dallas|Chicago|New.?York|Miami|Ashburn|Phoenix|Oregon|Virginia)")),
    ("JP", re.compile(r"(?i)(🇯🇵|日本|Japan|\bJP\b|Tokyo|Osaka|东京|大阪)")),
    ("EU", re.compile(r"(?i)(🇬🇧|英国|\bUK\b|United.?Kingdom|London|伦敦|🇩🇪|德国|Germany|\bDE\b|Frankfurt|法兰克福|🇫🇷|法国|France|\bFR\b|Paris|巴黎|🇳🇱|荷兰|Netherlands|\bNL\b|Amsterdam|阿姆斯特丹|🇪🇺|欧洲|Europe|🇨🇭|瑞士|Switzerland|\bCH\b|🇸🇪|瑞典|Sweden|🇫🇮|芬兰|Finland|🇪🇸|西班牙|Spain|🇵🇱|波兰|Poland|🇮🇪|爱尔兰|Ireland)")),
    ("TW", re.compile(r"(?i)(🇹🇼|台湾|Taiwan|\bTW\b|Taipei|台北|新北|台中|高雄)")),
    ("SG", re.compile(r"(?i)(🇸🇬|新加坡|狮城|Singapore|\bSG\b)")),
    ("KR", re.compile(r"(?i)(🇰🇷|韩国|Korea|\bKR\b|Seoul|首尔)")),
    ("HK", re.compile(r"(?i)(🇭🇰|香港|Hong.?Kong|\bHK\b)")),
]
counts = []
matched = 0
for label, rx in regions:
    c = sum(1 for n in real if rx.search(n))
    if c:
        counts.append(f"{c} {label}")
        matched += c
other = len(real) - matched
if other > 0:
    counts.append(f"{other} other")
summary = ", ".join(counts) if counts else "mixed regions"
print(f"OK:Found {len(real)} nodes: {summary}")
' < "$tmp"
  rc=$?
  rm -f "$tmp"
  return "$rc"
}

# verify_prebuilt_watch: verifies the shipped static Linux ARM64 binary's SHA-256 checksum.
verify_prebuilt_watch() {
  [[ -x $PREBUILT_WATCH_BIN && -r $PREBUILT_WATCH_SHA ]] || return 1
  ( cd "$REPO" && shasum -a 256 -c "$PREBUILT_WATCH_SHA" --status )
}

# ---- tools ----------------------------------------------------------------------------------
BREW_PREFIX=$(brew --prefix 2>/dev/null || echo /opt/homebrew)
LIMACTL=$(command -v limactl 2>/dev/null || echo "$BREW_PREFIX/bin/limactl")
# find_cargo: a rustup-managed cargo, so the toolchain pinned in gw-watch/rust-toolchain.toml is used.
find_cargo() {
  local c
  for c in "$(command -v cargo 2>/dev/null || true)" "$BREW_PREFIX/bin/cargo" "$BREW_PREFIX/opt/rustup/bin/cargo" "$HOME/.cargo/bin/cargo"; do
    if [[ -n $c && -x $c ]]; then echo "$c"; return 0; fi
  done
  return 1
}
# ensure_brew <formula> <test command...>: installs the formula with Homebrew when the test fails.
ensure_brew() {
  local formula=$1
  shift
  if "$@" >/dev/null 2>&1; then return 0; fi
  say "Homebrew installs $formula (the first time takes a few minutes)"
  run brew install -q "$formula"
  (( DRY )) && return 0
  "$@" >/dev/null 2>&1 || die "$formula did not install (run: brew install $formula)"
}

# ---- the Mac's own network ------------------------------------------------------------------
# lan_detect: "<interface> <address> <prefix length>" of the Mac's wired or Wi-Fi network, or nothing.
lan_detect() {
  local iface ip mask m n
  iface=$(route -n get default 2>/dev/null | awk '$1=="interface:" {print $2; exit}' || true)
  [[ $iface == en* ]] || iface=$(netstat -rn -f inet 2>/dev/null | awk '$1=="default" && $NF ~ /^en[0-9]+$/ {print $NF; exit}' || true)
  [[ $iface == en* ]] || return 1
  read -r ip mask <<< "$(ifconfig "$iface" 2>/dev/null | awk '$1=="inet" {print $2, $4; exit}')"
  is_ipv4 "${ip:-}" && [[ ${mask:-} =~ ^0x[0-9a-fA-F]{8}$ ]] || return 1
  m=$(( 16#${mask#0x} ))
  n=0
  while (( n < 32 && (m & (1 << (31 - n))) )); do n=$(( n + 1 )); done
  echo "$iface $ip $n"
}
# hw_port <"Ethernet"|"Wi-Fi">: the device (en0, en1, ...) of that hardware port, or nothing.
hw_port() {
  networksetup -listallhardwareports 2>/dev/null | awk -v want="$1" '
    $1=="Hardware" && $2=="Port:" { port=$0; sub(/^Hardware Port: /, "", port) }
    $1=="Device:" { if (port==want) { print $2; exit } }'
}
# hw_service <device>: the name networksetup uses for the service on that device, or nothing.
hw_service() {
  networksetup -listallhardwareports 2>/dev/null | awk -v dev="$1" '
    $1=="Hardware" && $2=="Port:" { port=$0; sub(/^Hardware Port: /, "", port) }
    $1=="Device:" && $2==dev { print port; exit }'
}
link_active() { [[ $(ifconfig "$1" 2>/dev/null | awk '$1=="status:" {print $2; exit}') == active ]]; }
iface_ipv4() { ifconfig "$1" 2>/dev/null | awk '$1=="inet" && $2 !~ /^(127\.|169\.254\.|0\.)/ {print $2; exit}'; }
default_route_if() {
  local iface route_out net_out
  route_out=$(route -n get default 2>/dev/null || true)
  iface=$(awk '$1=="interface:" && !s {s=$2} END{print s}' <<< "$route_out")
  if [[ -z $iface ]]; then
    net_out=$(netstat -rn -f inet 2>/dev/null || true)
    iface=$(awk '$1=="default" && $3 !~ /I/ && !s {s=$NF} END{print s}' <<< "$net_out")
  fi
  printf '%s' "$iface"
}

# ---- JSON -----------------------------------------------------------------------------------
# json <expression>: evaluates a Python expression on the JSON read from stdin (`d` is the
# document). Accepts one document, on one line or pretty-printed over many (as the real
# `tailscale status --json` is), or one object per line (`limactl list --json`: the first).
json() {
  python3 -c 'import json, sys
raw = sys.stdin.read().strip()
if not raw:
    d = None
else:
    try:
        d = json.loads(raw)
    except ValueError:
        d = json.loads(raw.split("\n", 1)[0])
v = eval(sys.argv[1])
print("" if v is None else v)' "$1"
}

# ---- the VM ---------------------------------------------------------------------------------
# Everything that touches the VM runs as its owner. *_q variants are read-only questions.
# Reset cwd and TMPDIR to /tmp so tools run as $VMHOST never fail getcwd() under mode-0750 homes.
as_vmhost() { run sudo -H -u "$VMHOST" /usr/bin/env -C /tmp TMPDIR=/tmp LIMA_HOME="$VMHOST_HOME/.lima" PATH="$BREW_PREFIX/bin:/usr/bin:/bin:/usr/sbin:/sbin" "$@"; }
lima() { as_vmhost "$LIMACTL" --tty=false "$@"; }
# as_vmhost_q: the same as $VMHOST. Its exit status is the command's own.
as_vmhost_q() { sudo -n -H -u "$VMHOST" /usr/bin/env -C /tmp TMPDIR=/tmp LIMA_HOME="$VMHOST_HOME/.lima" PATH="$BREW_PREFIX/bin:/usr/bin:/bin:/usr/sbin:/sbin" "$@" 2>/dev/null; }
lima_q() { as_vmhost_q "$LIMACTL" --tty=false "$@"; }
# gw <command...>: one command as root inside the VM (space-free arguments only).
gw() { lima shell --workdir / "$VM" sudo "$@"; }
gw_q() { lima_q shell --workdir / "$VM" sudo "$@"; }
# vmhost_file <rendered file> <path in $VMHOST's home>: rendered/ is private to the admin user
# who runs this kit, so $VMHOST cannot read from there. Root copies the file out and makes it
# $VMHOST's. For files without secrets only.
vmhost_file() { as_root install -o "$VMHOST" -g "$VMHOST" -m 644 "$1" "$2"; }

vm_has_config() { as_vmhost_q test -f "$VMHOST_HOME/.lima/$VM/lima.yaml"; }
vm_dir_state() {
  as_vmhost_q true || { echo error; return 1; }
  as_vmhost_q test -d "$VMHOST_HOME/.lima/$VM" || { as_vmhost_q true || { echo error; return 1; }; echo absent; return 0; }
  as_vmhost_q test -f "$VMHOST_HOME/.lima/$VM/lima.yaml" && { echo complete; return 0; }
  if as_vmhost_q test -f "$VMHOST_HOME/.lima/$VM/basedisk" || as_vmhost_q test -f "$VMHOST_HOME/.lima/$VM/diffdisk"; then echo has-disks; return 0; fi
  as_vmhost_q true || { echo error; return 1; }
  echo partial
}
vm_exists() {
  local n
  while read -r n; do
    if [[ $n == "$VM" ]]; then
      vm_has_config && return 0
      return 1
    fi
  done < <(lima_q list -q)
  return 1
}
vm_running() { [[ $(lima_q list --json "$VM" | json '(d[0] if isinstance(d, list) else d)["status"]' 2>/dev/null || true) == Running ]]; }
# vmhost_other_vms: the other Lima VMs in $VMHOST's account, one name per line. Fails when Lima
# cannot be asked: then nobody may conclude that the account holds the gateway only.
vmhost_other_vms() {
  local all
  all=$(lima_q list -q) || return 1
  grep -vx "$VM" <<< "$all" || true
}
# vm_wait_ready: until a command runs inside the VM (the first boot also sets the VM up).
vm_wait_ready() {
  local i
  for (( i = 0; i < 150; i++ )); do
    if lima_q shell --workdir / "$VM" true >/dev/null 2>&1; then return 0; fi
    (( i == 0 )) && say "Waiting for the VM to boot..."
    sleep 4
  done
  return 1
}
# The `networks:` block of the VM's Lima file for a stage (see templates/lima-gw.yaml).
# desk-wifi uses Apple's kernel vzNAT (90+ Gbit/s, zero socket_vmnet build needed);
# wired-ethernet bridges onto the home LAN via socket_vmnet with a fixed MAC.
vm_network_block() {  # <stage> <mac>
  if [[ $1 == wired-ethernet ]]; then
    printf -- '- lima: bridged\n  macAddress: "%s"\n' "$2"
  else
    printf -- '- vzNAT: true\n  macAddress: "%s"\n' "$2"
  fi
}
# lima_net_block: the `networks:` block as it stands in the VM's own lima.yaml (header line
# first), or nothing. A top-level key starts at the left edge with a letter.
lima_net_block() {
  as_vmhost_q cat "$VMHOST_HOME/.lima/$VM/lima.yaml" | awk '
    /^networks:/ { on = 1; print; next }
    on && /^[A-Za-z_]/ { exit }
    on && /^[[:space:]]*-/ { print; next }
    on && /^[[:space:]]+[A-Za-z_]/ { print; next }'
}
# yaml_with_block <yaml> <block file>: the YAML with its `networks:` block replaced by the
# block (appended at the end when the file has none).
yaml_with_block() {
  awk -v blk="$2" '
    /^networks:/ { print "networks:"; while ((getline line < blk) > 0) print line; skip = 1; seen = 1; next }
    skip && /^[A-Za-z_]/ { skip = 0 }
    skip { next }
    { print }
    END { if (!seen) { print "networks:"; while ((getline line < blk) > 0) print line } }' "$1"
}
# vm_ensure_networks <block>: the VM's Lima file gets exactly this `networks:` block. The VM
# stops while the file changes and starts again. Should it not come back, the old file is
# restored, the VM runs under its boot daemon as before, and 1 is returned.
VM_NET_SWITCHED=0
vm_ensure_networks() {
  local want=$1 cur
  VM_NET_SWITCHED=0
  cur=$(lima_net_block | sed 1d || true)   # without the header line, like `want`
  [[ -n $cur ]] || die "cannot read the VM's lima.yaml"
  if [[ $cur == "$want" ]]; then ok "the VM's network is set ($ENV_STAGE)"; return 0; fi
  say "The VM's network changes: it stops for a moment and starts again."
  as_root launchctl bootout "system/$LIMA_LABEL" 2>/dev/null || true   # no respawn meanwhile
  wait_daemon_unloaded "$LIMA_LABEL"
  if vm_running; then lima stop "$VM" || lima stop -f "$VM" || true; fi
  as_vmhost cp "$VMHOST_HOME/.lima/$VM/lima.yaml" "$VMHOST_HOME/.lima/$VM/lima.yaml.before-switch" \
    || { warn "Could not back up the VM's lima.yaml; restarting the VM unchanged."; vm_under_daemon || true; return 1; }
  printf '%s\n' "$want" > "$RENDERED/networks.block" || { vm_under_daemon || true; return 1; }
  if ! as_vmhost_q cat "$VMHOST_HOME/.lima/$VM/lima.yaml" > "$RENDERED/lima.yaml.orig" || [[ ! -s $RENDERED/lima.yaml.orig ]] \
     || ! yaml_with_block "$RENDERED/lima.yaml.orig" "$RENDERED/networks.block" > "$RENDERED/lima.yaml.new" \
     || ! grep -q '^networks:' "$RENDERED/lima.yaml.new"; then
    warn "Could not read or update the VM's lima.yaml; restarting the VM unchanged."
    vm_under_daemon || true; return 1
  fi
  vmhost_file "$RENDERED/lima.yaml.new" "$VMHOST_HOME/.lima/$VM/lima.yaml" \
    || { warn "Could not install the updated lima.yaml; restoring the previous network file."; vm_restore_network || true; return 1; }
  (( DRY )) && return 0
  VM_NET_SWITCHED=1
  if lima start "$VM" && vm_wait_ready; then return 0; fi
  warn "The VM did not come back with the new network. Its old network file is restored."
  vm_restore_network || true
  VM_NET_SWITCHED=0
  return 1
}
# vm_restore_network: the VM's Lima file from before the last change goes back, and the VM
# runs under its boot daemon again.
vm_restore_network() {
  vmhost_file "$VMHOST_HOME/.lima/$VM/lima.yaml.before-switch" "$VMHOST_HOME/.lima/$VM/lima.yaml"
  vm_under_daemon
}
# wait_daemon_unloaded <label>: polls launchd until a booted-out daemon finishes unloading so
# an immediate bootstrap does not race with teardown.
wait_daemon_unloaded() {
  (( DRY )) && return 0
  local i
  for (( i = 0; i < 25; i++ )); do
    as_root_q launchctl print "system/$1" >/dev/null 2>&1 || return 0
    sleep 0.2
  done
}
# vm_under_daemon: the VM is stopped and started by its boot daemon, as after a boot of the Mac.
vm_under_daemon() {
  if vm_running; then lima stop "$VM" || lima stop -f "$VM" || true; fi
  as_root launchctl bootout "system/$LIMA_LABEL" 2>/dev/null || true
  wait_daemon_unloaded "$LIMA_LABEL"
  as_root launchctl bootstrap system "$DAEMONS/$LIMA_LABEL.plist"
  (( DRY )) && return 0
  vm_wait_ready
}
# vm_lan_ip: the VM's IPv4 address on its uplink NIC (lima0), or nothing while it has none.
vm_lan_ip() { sed -n 's/.*inet \([0-9.]*\)\/.*/\1/p' <<< "$(gw_q ip -4 -o addr show dev lima0)" | head -1; }

# apply_overlay: optional external personal overlay outside git (~/.config/mac-exit-gateway/).
# Completely silent when absent. When present, enforces mode 600/400 and splices optional
# `# [dns-policy]`, `# [listeners]`, `# [proxies]`, `# [provider-override]`, `# [proxy-groups]`,
# `# [rules]`, `# [rules-after-ai]` blocks at `# OVERLAY:*` anchors in rendered/guest/mihomo-config.yaml
# (pure stdlib Python) and appends gw-watch.env.
apply_overlay() {
  [[ -d $OVERLAY_DIR ]] || return 0
  local custom=$OVERLAY_DIR/custom-proxies.yaml wenv=$OVERLAY_DIR/gw-watch.env
  if [[ -f $custom ]]; then
    python3 - "$custom" "$RENDERED/guest/mihomo-config.yaml" <<'PY' || die "failed to apply overlay $custom"
import os, re, stat, sys

overlay_path, target_path = sys.argv[1], sys.argv[2]
st = os.stat(overlay_path)
if st.st_mode & 0o077:
    sys.stderr.write(f"overlay {overlay_path} must be readable by owner only (run: chmod 600 {overlay_path})\n")
    sys.exit(1)

anchors = {
    "dns-policy": "# OVERLAY:DNS_POLICY",
    "listeners": "# OVERLAY:LISTENERS",
    "proxies": "# OVERLAY:PROXIES",
    "provider-override": "# OVERLAY:PROVIDER_OVERRIDE",
    "proxy-groups": "# OVERLAY:GROUPS",
    "rules": "# OVERLAY:RULES_TOP",
    "rules-after-ai": "# OVERLAY:RULES_AFTER_AI",
}
min_indents = {
    "dns-policy": 4,
    "provider-override": 6,
    "proxy-groups": 2,
    "rules": 2,
    "rules-after-ai": 2,
}
sections = {k: [] for k in anchors}
cur = None
with open(overlay_path) as f:
    for line in f:
        m = re.match(r"^\s*#\s*\[([a-z-]+)\]\s*$", line)
        if m:
            key = m.group(1)
            cur = key if key in sections else None
            continue
        if cur is not None:
            sections[cur].append(line)

with open(target_path) as f:
    text = f.read()

for key, anchor in anchors.items():
    lines = sections[key]
    active = [l for l in lines if l.strip() and not l.lstrip().startswith("#")]
    if not active:
        continue
    block = "".join(lines).rstrip("\n")
    if key in ("listeners", "proxies"):
        # Insert full top-level YAML key when the overlay provides list items without a header.
        if active[0].lstrip().startswith("-"):
            block = f"{key}:\n" + "\n".join(("  " + l if l.strip() and not l.startswith(" ") else l) for l in block.splitlines())
    elif key in min_indents:
        target_indent = min_indents[key]
        cur_indent = min(len(l) - len(l.lstrip(" ")) for l in active)
        if cur_indent < target_indent:
            pad = " " * (target_indent - cur_indent)
            block = "\n".join((pad + l if l.strip() else l) for l in block.splitlines())
    if anchor not in text:
        sys.stderr.write(f"overlay anchor missing in target: {anchor}\n")
        sys.exit(1)
    text = text.replace(anchor, anchor + "\n" + block, 1)

tmp = target_path + ".overlay.tmp"
with open(tmp, "w") as f:
    f.write(text)
os.chmod(tmp, 0o600)
os.replace(tmp, target_path)
PY
    chmod 600 "$RENDERED/guest/mihomo-config.yaml"
    note "Applied external overlay: $custom"
  fi
  if [[ -f $wenv ]]; then
    local mode
    mode=$(stat -f %Lp "$wenv" 2>/dev/null || echo 644)
    [[ $mode == ?00 ]] || die "overlay $wenv must be readable by owner only (run: chmod 600 $wenv)"
    ( umask 077; printf '\n# External overlay\n' >> "$RENDERED/guest/gw-watch.env"; cat "$wenv" >> "$RENDERED/guest/gw-watch.env" )
    chmod 600 "$RENDERED/guest/gw-watch.env"
    note "Applied external overlay: $wenv"
  fi
}

# ---- files this kit renders ----------------------------------------------------------------
# render_all: fills rendered/ from the answers in .env (TS_CLI must be set by the caller).
render_all() {
  tpl_set BREW_PREFIX "$BREW_PREFIX"
  tpl_set HOME_LAN "$ENV_HOME_LAN"
  tpl_set MINI_TS_IP "$ENV_MINI_TS_IP"
  tpl_set CONTROLLER_SECRET "$ENV_CONTROLLER_SECRET"
  tpl_set SUBSCRIPTION_URL "$ENV_SUBSCRIPTION_URL"
  tpl_set VM_MAC "$ENV_VM_MAC"
  tpl_set VM_NETWORK "$(vm_network_block "$ENV_STAGE" "$ENV_VM_MAC")"
  tpl_set TS_CLI "$TS_CLI"
  tpl_set WIRED_IF "$ENV_WIRED_IF"
  tpl_set WIRED_SERVICE "$ENV_WIRED_SERVICE"
  tpl_set GW_TS_IP "${ENV_GW_TS_IP:-$PLACEHOLDER_TS_IP}"
  tpl_set GW_LAN_IP "${ENV_GW_LAN_IP:-$PLACEHOLDER_LAN_IP}"
  mkdir -p "$RENDERED"
  chmod 700 "$RENDERED"
  render "$REPO/templates/lima-gw.yaml" "$RENDERED/lima-gw.yaml" 644
  render "$REPO/templates/networks.yaml" "$RENDERED/networks.yaml" 644
  render "$REPO/templates/lima-gw.plist" "$RENDERED/lima-gw.plist" 644
  render "$REPO/templates/link-watch.plist" "$RENDERED/link-watch.plist" 644
  render "$REPO/templates/mac-gw-canary.plist" "$RENDERED/mac-gw-canary.plist" 644
  render "$REPO/templates/nftables.conf" "$RENDERED/guest/nftables.conf" 644
  render "$REPO/templates/mihomo-config.yaml" "$RENDERED/guest/mihomo-config.yaml" 600
  render "$REPO/templates/gw-watch.env" "$RENDERED/guest/gw-watch.env" 600
  apply_overlay
}
# stage_guest: the folder that goes into the VM: guest/ plus the watchdog binary (render_all
# has just put the rendered files there). Prefers freshly built WATCH_BIN if --build-watch was
# used; otherwise uses the SHA-256-verified prebuilt static Linux ARM64 binary.
stage_guest() {
  ( umask 077; cp -R "$REPO/guest/." "$RENDERED/guest/" )
  if [[ -x $WATCH_BIN ]]; then
    stage "$WATCH_BIN" "$RENDERED/guest/gw-watch" 755
  elif [[ -x $PREBUILT_WATCH_BIN ]]; then
    if (( ! DRY )); then
      verify_prebuilt_watch || die "prebuilt gw-watch checksum mismatch: $PREBUILT_WATCH_BIN"
    fi
    stage "$PREBUILT_WATCH_BIN" "$RENDERED/guest/gw-watch" 755
  elif (( ! DRY )); then
    die "the watchdog binary is missing: $PREBUILT_WATCH_BIN"
  fi
}
# ensure_socket_vmnet: installs Lima's bridged-networking helper (needed only for wired-ethernet).
ensure_socket_vmnet() {
  if [[ -x $SOCKET_VMNET ]]; then
    [[ $(stat -f %Su "$SOCKET_VMNET") == root ]] || die "$SOCKET_VMNET is not owned by root, so Lima refuses it. Remove it (for example  sudo rm -rf /opt/socket_vmnet ) and run again."
    (( DRY )) || ok "$SOCKET_VMNET is installed"
  else
    local build
    build=$(mktemp -d "${TMPDIR:-/tmp}/mac-exit-gateway.XXXXXX")
    run git clone -q https://github.com/lima-vm/socket_vmnet "$build/socket_vmnet"
    run git -C "$build/socket_vmnet" checkout -q "$SOCKET_VMNET_COMMIT"
    run make -C "$build/socket_vmnet"
    as_root make -C "$build/socket_vmnet" PREFIX=/opt/socket_vmnet install.bin
    as_root touch /opt/socket_vmnet/installed-by-mac-exit-gateway
    rm -rf "$build"
    if (( ! DRY )); then ENV_INSTALLED_SOCKET_VMNET=1; env_save; fi
  fi
}
# install_daemon <rendered plist> <label>: installs a LaunchDaemon and (re)loads it.
install_daemon() {
  as_root install -o root -g wheel -m 644 "$1" "$DAEMONS/$2.plist"
  as_root launchctl bootout "system/$2" 2>/dev/null || true
  wait_daemon_unloaded "$2"
  as_root launchctl bootstrap system "$DAEMONS/$2.plist"
}
# Bootout alone leaves the daemon set to come back on the next boot.
remove_daemon() {
  as_root launchctl bootout "system/$1" 2>/dev/null || true
  as_root rm -f "$DAEMONS/$1.plist"
}
# install_networks_sudoers: Lima's network list (both stages) in $VMHOST's Lima folder, and
# the sudoers file that lets $VMHOST start Lima's network helper. Lima checks they match.
install_networks_sudoers() {
  if [[ $(as_vmhost_q cat "$VMHOST_HOME/.lima/_config/networks.yaml") != "$(cat "$RENDERED/networks.yaml")" ]]; then
    vmhost_file "$RENDERED/networks.yaml" "$VMHOST_HOME/.lima/_config/networks.yaml"
  fi
  if (( DRY )); then lima sudoers; return 0; fi
  lima sudoers > "$RENDERED/lima-sudoers"
  chmod 644 "$RENDERED/lima-sudoers"
  if [[ $(as_root_q cat "$LIMA_SUDOERS") != "$(cat "$RENDERED/lima-sudoers")" ]]; then
    as_root install -o root -m 440 "$RENDERED/lima-sudoers" "$LIMA_SUDOERS"
    ok "Lima's sudoers file installed"
  else
    ok "Lima's sudoers file is up to date"
  fi
}
# install_canary: the Mac's canary for the VM. It signs in to the VM over SSH as root, so the
# VM's current host key goes into root's known_hosts first, under the gateway's name: the canary
# looks it up there (HostKeyAlias), so the sign-in still works when the VM's LAN address changes.
# Needs ENV_GW_LAN_IP (in the plist) and a VM that answers.
install_canary() {
  local hostkey
  hostkey=$(gw_q cat /etc/ssh/ssh_host_ed25519_key.pub | head -1 || true)
  (( DRY )) || [[ $hostkey == ssh-ed25519\ * ]] || die "could not read the VM's SSH host key"
  as_root mkdir -p -m 700 /var/root/.ssh
  as_root touch /var/root/.ssh/known_hosts
  as_root ssh-keygen -R "$GW_HOSTNAME" -f /var/root/.ssh/known_hosts
  printf '%s %s\n' "$GW_HOSTNAME" "$hostkey" > "$RENDERED/known_hosts.add"
  as_root tee -a /var/root/.ssh/known_hosts < "$RENDERED/known_hosts.add" >/dev/null   # (only its echo is dropped)
  as_root install -d -o root -g wheel -m 755 "$LIBEXEC"
  as_root install -o root -g wheel -m 755 "$REPO/host/mac-gw-canary.sh" "$LIBEXEC/mac-gw-canary.sh"
  install_daemon "$RENDERED/mac-gw-canary.plist" "$CANARY_LABEL"
}

# ---- Tailscale login ------------------------------------------------------------------------
# ts_login <command...>: runs `tailscale up ...`, shows the login link, opens it in the browser
# and waits (up to 15 minutes) until it is done.
ts_login() {
  local out pid url waited=0
  out=$(mktemp "${TMPDIR:-/tmp}/mac-exit-gateway.XXXXXX") || return 1
  "$@" > "$out" 2>&1 &
  pid=$!
  url=
  while (( waited < 60 )); do
    url=$(sed -n 's#.*\(https://login.tailscale.com/[A-Za-z0-9/?=&._-]*\).*#\1#p' "$out" | head -1)
    [[ -n $url ]] && break
    kill -0 "$pid" 2>/dev/null || break
    sleep 1; waited=$(( waited + 1 ))
  done
  if [[ -z $url ]]; then
    # No link: either it finished without one (already signed in: that is a success), or it
    # failed, or it still hangs after a minute (then it is stopped and counts as failed).
    kill "$pid" 2>/dev/null || true
    if wait "$pid" 2>/dev/null; then rm -f "$out"; return 0; fi
    cat "$out" >&2; rm -f "$out"
    return 1
  fi
  say "Sign-in link: $url"
  say "It opens in your browser now: sign in with your Tailscale account and click Connect."
  open "$url" 2>/dev/null || true
  while kill -0 "$pid" 2>/dev/null && (( waited < 900 )); do sleep 2; waited=$(( waited + 2 )); done
  if kill -0 "$pid" 2>/dev/null; then kill "$pid" 2>/dev/null; rm -f "$out"; return 1; fi
  wait "$pid" 2>/dev/null || { tail -5 "$out" >&2; rm -f "$out"; return 1; }
  rm -f "$out"
}

# ---- the verified firewall -----------------------------------------------------------------
# nft_body <file>: the rules of an nftables file without comments and blank lines, with
# single spaces. Two files with the same rules give the same text.
nft_body() { if [[ -n ${1:-} && $1 != - ]]; then sed -E 's/#.*$//' "$1"; else sed -E 's/#.*$//'; fi | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//; s/[[:space:]]+/ /g' | grep -v '^$'; }
sha() { shasum -a 256 | cut -d' ' -f1; }
nft_hash() { nft_body "$1" | sha; }
# defines_hash <file>: the same for the defines file, with its two values (the home LAN and the
# Mac's tailnet address) replaced by sample ones, so every install hashes the same.
defines_hash() {
  sed -E 's#^(define HOME_LAN[[:space:]]*=[[:space:]]*).*#\1192.168.1.0/24#; s#^(define MINI_TS_IP[[:space:]]*=[[:space:]]*).*#\1100.64.0.99#' "$1" \
    | nft_body - | sha
}
# What the two files must hash to: the ruleset and the settings that were verified in the
# stress lab (8 Dec 2026). test-setup.sh checks them too.
GOLDEN_RULESET=d7372c1ec0220b7fbd3dbe49847da08b4c2d46f7f16326a8d869bac91489fc43
GOLDEN_DEFINES=e0d612b47d371fac0cc0b27ff848af03f5881cfeb9f7c59afa33f992fec3bf19
