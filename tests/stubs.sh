#!/bin/bash
# The stand-ins for every command the kit's scripts may call besides plain text tools.
# Each one answers like the real thing would, keeps its state in $SIM, writes one line per
# call to $STUB_LOG and a copy of that line to $STUB_MUT when it would have changed something.
# Nothing here reaches the real command. Sourced by test-setup.sh: make_stubs <bin> <sudobin>.
make_stubs() {
  local bin=$1 sudobin=$2
  mkdir -p "$bin" "$sudobin"

  cat > "$T/stub-lib.sh" <<'EOF'
# Shared by every stub. Sourced at run time: $T, $SIM, $STUB_LOG, $STUB_MUT and $KIT are set.
_q() {  # <name> <args...>: a call that only reads. One line, one word per tab, written at once
  local a
  REPLY=$1
  shift
  for a in "$@"; do printf -v a '\t%q' "$a"; REPLY+=$a; done
  printf '%s\n' "$REPLY" >> "$STUB_LOG"   # at once: a wait in the background writes here too
}
_m() {  # a call that would change something: the same line, again in $STUB_MUT
  _q "$@"
  printf '%s\n' "$REPLY" >> "$STUB_MUT"
}
_s() { [[ -e $SIM/$1 ]]; }   # a state flag
_vmhost_readable() {  # <path>: vmhost is another user. A file of this test user under the
  # sandbox root $T must be readable by everyone, in folders everyone may enter.
  local p=${1:-} d
  [[ $p == "$T"/* && -f $p ]] || return 0
  [[ $(stat -f %Lp "$p") == ??[4567] ]] || { echo "sudo stub: vmhost cannot read $p (mode $(stat -f %Lp "$p"))" >&2; return 1; }
  d=$(dirname "$p")
  while [[ $d == "$T"* ]]; do
    [[ $(stat -f %Lp "$d") == ??[1357] ]] || { echo "sudo stub: vmhost cannot enter $d (mode $(stat -f %Lp "$d"))" >&2; return 1; }
    [[ $d == "$T" ]] && break
    d=$(dirname "$d")
  done
  return 0
}
EOF

  # ---- sudo: every privileged call lands here. It is logged and never run; a few commands
  # have a canned answer in $SUDOBIN or a full stub in $BIN.
  cat > "$bin/sudo" <<'EOF'
#!/bin/bash
source "$T/stub-lib.sh"
name=sudo user=
while (( $# )); do
  case $1 in
    -n) name="sudo -n"; shift ;;
    -v) _q "sudo -v"; [[ $name == "sudo -n" ]] || rm -f "$SIM/no_ticket"; ! _s no_ticket; exit ;;
    -H | -A | -E | -e | -i | -k | -K | -q | -s | -S) shift ;;
    -u | -g | -p | -C | -D | -r | -R | -T | -U) [[ $1 == -u ]] && user=$2; shift 2 ;;
    --) shift; break ;;
    *) break ;;
  esac
done
if _s no_ticket; then   # no password given in this Terminal yet: -n fails, everything else asks for it
  if [[ $name == "sudo -n" ]]; then _q "$name" "$@"; echo "sudo: a password is required" >&2; exit 1; fi
  rm -f "$SIM/no_ticket"
fi
cmdline=("$@") skip=0
base=${1##*/}
if [[ $base == env ]]; then
  skip=1
  while (( skip < ${#cmdline[@]} )); do
    case ${cmdline[skip]} in
      -C | -u) skip=$(( skip + 2 )) ;;
      -i | -0 | -) skip=$(( skip + 1 )) ;;
      *=*) skip=$(( skip + 1 )) ;;
      *) break ;;
    esac
  done
  base=${cmdline[skip]##*/}
fi
reads=
case $base in cat | test | grep | true | '' ) reads=1 ;; esac
line="sudo${name#sudo}${user:+ -u $user}"
if [[ $user == vmhost ]]; then
  if _s vmhost_probe_fails; then _q "$line" "${cmdline[@]}"; exit 1; fi
  for a in "$@"; do _vmhost_readable "$a" || exit 1; done
fi
if [[ -x $SUDOBIN/$base ]]; then
  if [[ -n $reads ]]; then _q "$line" "${cmdline[@]}"; else _m "$line" "${cmdline[@]}"; fi
  exec "$SUDOBIN/$base" "${cmdline[@]:$(( skip + 1 ))}"
fi
if [[ -f $BIN/$base && ! -L $BIN/$base ]]; then   # a stand-in file, never a guarded real tool
  _q "$line" "${cmdline[@]}"     # the stub behind it keeps its own bookkeeping
  exec "$BIN/$base" "${cmdline[@]:$(( skip + 1 ))}"
fi
if [[ -n $reads ]]; then _q "$line" "${cmdline[@]}"; else _m "$line" "${cmdline[@]}"; fi
exit 0
EOF

  # ---- limactl: the VM, its files and what runs inside it.
  cat > "$bin/limactl" <<'EOF'
#!/bin/bash
source "$T/stub-lib.sh"
[[ ${1:-} == --tty=false ]] && shift
case ${1:-} in
  list)
    _q limactl "$@"
    if _s list_fails; then echo "limactl: cannot list (as told)" >&2; exit 1; fi
    if [[ ${2:-} == -q ]]; then { ( _s vm || _s partial_vm ) && echo gw; _s other_vm && echo other; true; }   # none: exit 0, as the real one
    elif _s vm_running; then printf '[{"status":"Running"}]'
    elif _s vm; then printf '[{"status":"Stopped"}]'
    else printf '[]'; fi ;;
  validate) _q limactl "$@" ;;
  sudoers)
    _q limactl "$@"
    echo '%vmhost ALL=(root:wheel) NOPASSWD: /bin/mkdir -m 755 -p -g vmhost /private/var/run/lima'
    echo '%vmhost ALL=(vmhost:vmhost) NOPASSWD: /opt/socket_vmnet/bin/socket_vmnet --socket-group vmhost --vmnet-mode shared' ;;
  create)
    _m limactl "$@"
    if _s partial_vm; then echo "limactl: instance gw already exists (broken partial dir)" >&2; exit 1; fi
    : > "$SIM/vm"
    # The instance's lima.yaml, as Lima writes it: the same networks block as the template.
    awk '/^networks:/{on=1;print;next} on && /^[A-Za-z_]/{exit} on && /^[[:space:]]*-/{print;next} on && /^[[:space:]]+[A-Za-z_]/{print;next}' \
      "$([[ ${@: -1} == /Users/vmhost/exit-gateway.yaml ]] && echo "$SIM/exit-gateway.yaml" || echo "${@: -1}")" > "$SIM/lima.yaml" ;;
  start)
    if [[ ${2:-} == gw ]]; then
      _m limactl "$@"
      _s vm || { echo "limactl: instance gw does not exist" >&2; exit 1; }
      if _s start_fails; then rm -f "$SIM/start_fails"; echo "limactl: instance gw did not start (as told)" >&2; exit 1; fi   # once
      : > "$SIM/vm_running"
    else _q limactl "$@"; fi ;;
  stop) _m limactl "$@"; rm -f "$SIM/vm_running" ;;
  delete) _m limactl "$@"; rm -rf "$SIM/vm" "$SIM/partial_vm" "$SIM/vm_running" "$SIM/lima.yaml" "$SIM/vm_ts_up" "$SIM/provisioned" ;;
  autostart)
    _m limactl "$@"
    if [[ ${2:-} == enable ]]; then : > "$SIM/autostart"; else rm -f "$SIM/autostart"; fi ;;
  copy)
    _m limactl "$@"
    src=${@: -2:1}
    dst=${@: -1}
    if [[ $dst == gw:/var/tmp/meg/mihomo-config.yaml ]]; then
      [[ $src == /Users/vmhost/meg-staging/mihomo-config.yaml && -f $SIM/meg-staging-sub ]] || { echo "limactl stub: missing staged sub config: $src" >&2; exit 96; }
      cp "$SIM/meg-staging-sub" "$SIM/staged-sub.yaml"
    elif [[ $dst == gw:/var/tmp/meg/gw-ctl ]]; then
      [[ $src == /Users/vmhost/meg-staging/gw-ctl && -f $SIM/meg-staging-gwctl ]] || { echo "limactl stub: missing staged gw-ctl: $src" >&2; exit 96; }
      cp "$SIM/meg-staging-gwctl" "$SIM/staged-gwctl"
    elif [[ $dst == gw:/var/tmp/meg/cn-ip.txt ]]; then
      [[ $src == /Users/vmhost/meg-staging/cn-ip.txt && -f $SIM/meg-staging-cnip ]] || { echo "limactl stub: missing staged cn-ip.txt: $src" >&2; exit 96; }
      cp "$SIM/meg-staging-cnip" "$SIM/staged-cnip"
    else
      [[ $dst == gw:/var/tmp/meg/ ]] || { echo "limactl stub: unexpected copy target: $dst" >&2; exit 97; }
      # The staged tree comes from vmhost's private staging folder, which the copy behind sudo kept.
      [[ $src == /Users/vmhost/meg-staging/guest && -d $SIM/meg-staging ]] || { echo "limactl stub: nothing in vmhost's staging folder to copy: $src" >&2; exit 96; }
      rm -rf "$SIM/staged" && cp -R "$SIM/meg-staging" "$SIM/staged"
    fi ;;
  shell)
    shift
    [[ ${1:-} == --workdir ]] && shift 2
    [[ ${1:-} == gw ]] && shift
    [[ ${1:-} == sudo ]] && shift
    if ! _s vm_running; then echo "limactl: instance gw is not running" >&2; exit 1; fi
    n=$(cat "$SIM/vm_booting" 2>/dev/null || echo 0)   # just started by launchd: the first calls fail, as the real ones
    if (( n )); then echo $(( n - 1 )) > "$SIM/vm_booting"; echo "limactl: instance gw is stopped" >&2; exit 1; fi
    cmd=${1:-} a2=${2:-} a3=${3:-}
    case "$cmd $a2" in
      "true ") ;;
      "install -d" | "install -o" | "rm -rf" | "systemctl stop") _m vm "$@" ;;
      "systemctl start")
        _m vm "$@"
        if _s gw_watch_start_fails && [[ $a3 == gw-watch.service ]]; then exit 1; fi ;;
      "tar --no-same-owner")
        _m vm "$@"
        rm -rf "$SIM/staged" "$SIM/tar-in"
        mkdir -p "$SIM/tar-in"
        /usr/bin/tar -xpf - -C "$SIM/tar-in"
        [[ -d $SIM/tar-in/guest ]] || { echo "limactl stub: tar stream missing guest/" >&2; exit 96; }
        mv "$SIM/tar-in/guest" "$SIM/staged"
        rmdir "$SIM/tar-in" ;;
      "bash /var/tmp/meg/guest/provision.sh")
        _m vm "$@"
        if _s provision_fails; then echo "provision: failed (as told)" >&2; exit 1; fi
        # What provision.sh refuses: a staged tree with something missing or empty.
        [[ -d $SIM/staged ]] || { echo "limactl stub: nothing was staged into the VM before provision.sh" >&2; exit 95; }
        for f in provision.sh gw-ctl gw-watch authorized_keys nftables.conf mihomo-config.yaml gw-watch.env nft-gateway.nft gw-policy.sh rules/cn-ip.txt; do
          [[ -s $SIM/staged/$f ]] || { echo "limactl stub: staged file missing or empty: $f" >&2; exit 94; }
        done
        grep -q '{{' "$SIM/staged/nftables.conf" "$SIM/staged/mihomo-config.yaml" "$SIM/staged/gw-watch.env" \
          && { echo "limactl stub: an unreplaced token reached the VM" >&2; exit 93; }
        sed -n 's/^define MINI_TS_IP[[:space:]]*=[[:space:]]*//p' "$SIM/staged/nftables.conf" > "$SIM/mini_in_vm"
        : > "$SIM/provisioned" ;;
      "tailscale status")   # pretty-printed over many lines, as the real one
        if _s vm_ts_up; then printf '{\n  "BackendState": "Running",\n  "Self": {\n    "HostName": "%s"\n  }\n}\n' "$(cat "$SIM/vm_ts_up")"
        else printf '{\n  "BackendState": "NeedsLogin"\n}\n'; fi ;;
      "tailscale up" | "tailscale set")
        _m vm "$@"
        [[ $a2 == up ]] && printf 'To authenticate, visit:\n\n\thttps://login.tailscale.com/a/stubgateway000000\n\n' >&2
        name=lima-gw   # the name Lima gives the VM: the tailnet name, unless --hostname sets one
        [[ $a2 == set ]] && name=$(cat "$SIM/vm_ts_up")
        for a in "$@"; do [[ $a == --hostname=* ]] && name=${a#--hostname=}; done
        echo "$name" > "$SIM/vm_ts_up" ;;
      "tailscale ip") [[ $a3 == -4 ]] && _s vm_ts_up && echo 100.101.102.103 ;;
      "tailscale logout")
        _m vm "$@"
        if _s logout_hangs; then
          : > "$SIM/logout_started"
          /bin/sleep 30   # longer than the host deadline, bounded even on a broken uninstall
          : > "$SIM/logout_returned"
        fi
        rm -f "$SIM/vm_ts_up" ;;
      "cat /etc/nftables.conf") printf 'define MINI_TS_IP = %s\n' "$(cat "$SIM/mini_in_vm" 2>/dev/null)" ;;
      "cat /etc/ssh/ssh_host_ed25519_key.pub")
        echo "ssh-ed25519 AAAASTUBHOSTKEYYYYYYYYYYYYYYYYYYYYYYYYYYYYYYYYYYYYYY root@exit-gateway" ;;
      "gw-ctl wait") [[ $a3 =~ ^[0-9]+$ ]] || { echo "limactl stub: gw-ctl wait needs a number" >&2; exit 97; }; echo 12 ;;
      "gw-ctl nodes") printf '1 * Tokyo 01\n2   Osaka 02\n3   New York 03\n' ;;
      "gw-ctl select") _m vm "$@"; [[ $a3 == 2 ]] && echo "Osaka 02" || echo "$a3" ;;
      "gw-ctl country")
        _m vm "$@"
        case "$(printf '%s' "$a3" | tr 'a-z' 'A-Z')" in
          US) echo "US-Auto" ;;
          JP) echo "JP-Auto" ;;
          AUTO) echo "Auto-Fastest" ;;
          *) echo "unknown country" >&2; exit 2 ;;
        esac ;;
      "gw-ctl groups")
        printf '{"AI-Claude":{"count":6,"leak":false,"now":"AI-Claude-Auto"},"AI-Google":{"count":5,"leak":false,"now":"AI-Google-Auto"},"AI-OpenAI":{"count":6,"leak":false,"now":"AI-OpenAI-Auto"},"AI-Safe-Auto":{"count":10,"leak":false,"now":"US-01"},"Auto-Fastest":{"count":12,"leak":false,"now":"US-01"},"EXIT":{"count":10,"leak":false,"now":"Auto-Fastest"},"JP-Auto":{"count":3,"leak":false,"now":"JP-01"},"US-Auto":{"count":4,"leak":false,"now":"US-01"}}\n' ;;
      "gw-ctl refresh") _m vm "$@"; echo 12 ;;
      "gw-ctl apply-sub" | "gw-ctl apply-config")
        _m vm "$@"
        [[ -s $SIM/staged-sub.yaml && -s $SIM/staged-cnip ]] || { echo "limactl stub: staged sub or cn-ip.txt missing" >&2; exit 94; }
        echo applied ;;
      "gw-ctl status") sed "s/MINI/$(cat "$SIM/mini_in_vm" 2>/dev/null)/" "$SIM/health.json" ;;   # MINI: the address the VM's firewall holds
      "gw-ctl set-mini-ts-ip") _m vm "$@"; echo "$a3" > "$SIM/mini_in_vm"; echo set ;;
      "ip -4")
        if grep -q bridged "$SIM/lima.yaml" 2>/dev/null && ! _s no_lan_ip; then
          vm_ip=192.168.1.50
          [[ -f $SIM/vm_lan_ip ]] && vm_ip=$(cat "$SIM/vm_lan_ip")
          [[ -n $vm_ip ]] && printf '2: lima0    inet %s/24 brd 192.168.1.255 scope global dynamic noprefixroute lima0\n' "$vm_ip"
        fi ;;
      *) echo "limactl stub: unexpected command inside the VM: $*" >&2; exit 97 ;;
    esac ;;
  *) echo "limactl stub: unexpected command: $*" >&2; exit 97 ;;
esac
EOF

  # ---- Tailscale on the Mac.
  cat > "$bin/tailscale" <<'EOF'
#!/bin/bash
source "$T/stub-lib.sh"
case "${1:-} ${2:-}" in
  "status --json")
    _q tailscale "$@"
    if _s host_ts_up; then state=Running; else state=Stopped; fi
    peer=
    if _s vm_ts_up; then
      opt=false; sel=false
      _s ts_approved && opt=true
      _s host_uses_exit && sel=true
      peer=',"Peer":{"mStubGateway":{"ID":"mStubGateway","HostName":"'"$(cat "$SIM/vm_ts_up")"'","Online":true,"TailscaleIPs":["100.101.102.103"],"ExitNode":'"$sel"',"ExitNodeOption":'"$opt"'}}'
    fi
    # pretty-printed over many lines, as the real one
    printf '{"Version":"1.100.0","BackendState":"%s","Self":{"HostName":"stub-mac"},"ExitNodeStatus":null%s}\n' "$state" "$peer" | python3 -m json.tool ;;
  "ip -4") _q tailscale "$@"; _s host_ts_up && ! _s host_no_ip && { cat "$SIM/host_ip" 2>/dev/null || echo 100.64.1.2; } ;;
  "up ")
    _m tailscale "$@"
    # host_ts_signed_in: this Mac was signed in before (only stopped): no link is shown.
    _s host_ts_signed_in || printf 'To authenticate, visit:\n\n\thttps://login.tailscale.com/a/stubmac000000000000\n\n' >&2
    : > "$SIM/host_ts_up" ;;
  "set ") _m tailscale "$@" ;;
  *) echo "tailscale stub: unexpected command: $*" >&2; exit 97 ;;
esac
EOF
  cat > "$bin/tailscaled" <<'EOF'
#!/bin/bash
source "$T/stub-lib.sh"
case ${1:-} in
  install-system-daemon) _m tailscaled "$@"; mkdir -p "$SIM/loaded"; : > "$SIM/loaded/com.tailscale.tailscaled" ;;
  uninstall-system-daemon) _m tailscaled "$@"; rm -f "$SIM/loaded/com.tailscale.tailscaled" ;;
  *) echo "tailscaled stub: unexpected command: $*" >&2; exit 97 ;;
esac
EOF

  # ---- Homebrew, the build tools, and the small system commands.
  cat > "$bin/brew" <<'EOF'
#!/bin/bash
source "$T/stub-lib.sh"
link() { mkdir -p "$(dirname "$T/brew/$1")"; ln -sf "$T/bin/$2" "$T/brew/$1"; }
case ${1:-} in
  --prefix) _q brew "$@"; echo "$T/brew" ;;
  install)
    _m brew "$@"
    for f in "${@:2}"; do
      case $f in
        lima) link bin/limactl limactl ;;
        zig) link bin/zig zig ;;
        rustup) link opt/rustup/bin/cargo cargo; link opt/rustup/bin/rustc rustc ;;
        tailscale) link bin/tailscale tailscale; link bin/tailscaled tailscaled ;;
      esac
    done ;;
  pin) _q brew "$@" ;;
  *) echo "brew stub: unexpected command: $*" >&2; exit 97 ;;
esac
EOF
  cat > "$bin/cargo" <<'EOF'
#!/bin/bash
source "$T/stub-lib.sh"
case ${1:-} in
  --version) _q cargo "$@"; echo "cargo 1.98.0 (stub)" ;;
  build)
    _m cargo "$@"
    dir=$KIT/gw-watch/target/aarch64-unknown-linux-musl/release
    mkdir -p "$dir"
    printf '#!/bin/sh\n# a stand-in for the real watchdog binary (tests only)\n' > "$dir/gw-watch"
    chmod 755 "$dir/gw-watch" ;;
  *) echo "cargo stub: unexpected command: $*" >&2; exit 97 ;;
esac
EOF
  cat > "$bin/rustc" <<'EOF'
#!/bin/bash
source "$T/stub-lib.sh"
echo "rustc 1.98.0 (stub)"
EOF
  cat > "$bin/rustup" <<'EOF'
#!/bin/bash
source "$T/stub-lib.sh"
_q rustup "$@"
echo "1.98.0-aarch64-apple-darwin (overridden by '$KIT/gw-watch/rust-toolchain.toml')"
EOF
  cat > "$bin/zig" <<'EOF'
#!/bin/bash
source "$T/stub-lib.sh"
_q zig "$@"
echo "0.17.0"
EOF
  for t in git make; do
    cat > "$bin/$t" <<'EOF'
#!/bin/bash
source "$T/stub-lib.sh"
_m TOOL "$@"
EOF
    sed -i '' "s/TOOL/$t/" "$bin/$t"
  done
  cat > "$bin/openssl" <<'EOF'
#!/bin/bash
source "$T/stub-lib.sh"
_q openssl "$@"
# A fixed answer, so the tests can compare: the first N bytes of an arithmetic row, as hex.
if [[ ${1:-} == rand && ${2:-} == -hex && ${3:-} =~ ^[0-9]+$ ]]; then
  for (( i = 0; i < $3; i++ )); do printf '%02x' $(( (i * 7 + 3) % 256 )); done
  echo
fi
EOF
  cat > "$bin/curl" <<'EOF'
#!/bin/bash
source "$T/stub-lib.sh"
_q curl "$@"   # a plain request: it reads
url=; proxy=; noproxy=${NO_PROXY:-${no_proxy:-}}; ipv4_only=0; stdin_cfg=0; out_file=
while (( $# )); do
  case $1 in
    -4) ipv4_only=1 ;;
    -x | --proxy) proxy=$2; shift ;;
    --noproxy) noproxy=$2; shift ;;
    -K) [[ ${2:-} == - ]] && stdin_cfg=1; shift ;;
    -o) out_file=$2; shift ;;
    http*) url=$1 ;;
  esac
  shift
done
[[ -n $proxy ]] || proxy=${HTTPS_PROXY:-${https_proxy:-${ALL_PROXY:-${all_proxy:-${HTTP_PROXY:-${http_proxy:-}}}}}}
[[ $noproxy == '*' ]] && proxy=
if (( stdin_cfg )); then
  cat >/dev/null
  write_sub() { if [[ -n $out_file && $out_file != /dev/null ]]; then cat > "$out_file"; else cat; fi; }
  if _s curl_sub_v2ray; then
    printf 'dm1lc3M6Ly9leGFtcGxlCg==' | write_sub
    exit 0
  elif _s curl_sub_b64; then
    printf 'ss://YWVzLTI1Ni1nY206dGVzdA@198.51.100.5:443#US-01\nvmess://eyJ2IjoiMiJ9\nvless://uuid@198.51.100.5:443#JP-01\ntrojan://pass@198.51.100.5:443#EU-01\nhysteria2://pass@198.51.100.5:443#TW-01\n' | /usr/bin/base64 | write_sub
    exit 0
  elif _s curl_sub_html; then
    printf '<!doctype html><html><body>Login</body></html>' | write_sub
    exit 0
  elif _s curl_sub_empty; then
    : | write_sub
    exit 0
  elif _s curl_sub_garbage; then
    printf '{"error":"invalid token"}\n' | write_sub
    exit 0
  fi
  printf 'proxies:\n  - {name: "剩余流量: 500GB", type: ss, server: 1.1.1.1, port: 443}\n  - {name: "🇺🇸 US Los Angeles 01", type: vmess, server: 1.1.1.2, port: 443}\n  - {name: "🇯🇵 JP Tokyo 01", type: vmess, server: 1.1.1.3, port: 443}\n  - {name: "🇩🇪 DE Frankfurt 01", type: vmess, server: 1.1.1.4, port: 443}\n' | write_sub
  exit 0
fi
case $url in
  *cdn-cgi/trace*)
    if [[ -n $proxy ]]; then
      if _s curl_trace_gw_empty; then exit 7; fi
      if [[ $proxy != *127.0.0.1* ]] && _s curl_trace_leak; then printf 'ip=198.51.100.5\nloc=CN\n'; exit 0; fi
      printf 'ip=203.0.113.10\nloc=US\n'
    else
      if _s curl_trace_direct_empty; then exit 7; fi
      if _s curl_trace_direct_partial; then printf 'ip=\n'; exit 0; fi
      if _s curl_direct_1111_blocked && [[ $url == *1.1.1.1* ]]; then exit 28; fi
      if _s curl_direct_www_fails && [[ $url == *www.cloudflare.com* ]]; then exit 6; fi
      if (( ! ipv4_only )) && _s curl_direct_default_v6; then printf 'ip=2001:db8::5\nloc=CN\n'; exit 0; fi
      printf 'ip=198.51.100.5\nloc=CN\n'
    fi
    exit 0 ;;
  *api.anthropic.com*) code=$(cat "$SIM/curl_ant" 2>/dev/null || echo 401) ;;
  *api.openai.com*) code=$(cat "$SIM/curl_oai" 2>/dev/null || echo 401) ;;
  *generativelanguage.googleapis.com*) code=$(cat "$SIM/curl_ggl" 2>/dev/null || echo 200) ;;
  *notebooklm.google.com*) cat "$SIM/curl_ggl_geo" 2>/dev/null || echo "301 https://notebook.google.com/"; exit 0 ;;
  *api.github.com*) code=$(cat "$SIM/curl_gh" 2>/dev/null || echo 200) ;;
  *gstatic*) code=$(cat "$SIM/curl_inet" 2>/dev/null || echo 204) ;;
  *) code=$(cat "$SIM/curl_lan" 2>/dev/null || echo 204) ;;
esac
echo "$code"
[[ $code != 000 ]] || exit 7   # nothing answered: as the real curl does, after printing 000
exit 0
EOF
  cat > "$bin/sleep" <<'EOF'
#!/bin/bash
source "$T/stub-lib.sh"
_q sleep "$@"   # the kit's short waits do not slow the test down; a long one is kept
if [[ ${1:-0} =~ ^[0-9]+$ ]] && (( $1 > 10 )); then /bin/sleep "$1"; fi   # the real one: this folder's sleep is this file
EOF
  for t in nc open; do
    cat > "$bin/$t" <<'EOF'
#!/bin/bash
source "$T/stub-lib.sh"
_m TOOL "$@"
EOF
    sed -i '' "s/TOOL/$t/" "$bin/$t"
  done
  cat > "$bin/launchctl" <<'EOF'
#!/bin/bash
source "$T/stub-lib.sh"
mkdir -p "$SIM/loaded"
case ${1:-} in
  print)
    _q launchctl "$@"
    if _s "loaded/${2##*/}"; then printf '\tstate = running\n'; else echo "Could not find service" >&2; exit 113; fi ;;
  bootstrap)
    _m launchctl "$@"
    last=${@: -1}
    name=${last##*/}; name=${name%.plist}   # the label is the file name without .plist
    : > "$SIM/loaded/$name"
    if [[ $last == */io.lima-vm.daemon.gw.plist ]]; then : > "$SIM/vm_running"; echo 3 > "$SIM/vm_booting"; fi ;;   # launchd starts the VM
  bootout)
    _m launchctl "$@"
    if _s "loaded/${2##*/}"; then
      rm -f "$SIM/loaded/${2##*/}"
      if [[ ${2##*/} == io.lima-vm.daemon.gw ]]; then rm -f "$SIM/vm_running"; fi    # and stops it
    fi ;;
  kickstart) _m launchctl "$@" ;;
  *) echo "launchctl stub: unexpected command: $*" >&2; exit 97 ;;
esac
EOF
  cat > "$bin/networksetup" <<'EOF'
#!/bin/bash
source "$T/stub-lib.sh"
case ${1:-} in
  -listallhardwareports)
    _q networksetup "$@"
    printf '\nHardware Port: Wi-Fi\nDevice: en1\nEthernet Address: aa:00:00:00:00:01\n\n'
    printf 'Hardware Port: Ethernet\nDevice: en0\nEthernet Address: aa:00:00:00:00:02\n\n' ;;
  -getmedia) _q networksetup "$@"; printf 'Current: 2500Base-T\nActive: none\n' ;;
  -setairportpower)
    _m networksetup "$@"
    if [[ ${3:-} == off ]]; then : > "$SIM/wifi_off"; else rm -f "$SIM/wifi_off"; fi ;;
  *) echo "networksetup stub: unexpected command: $*" >&2; exit 97 ;;
esac
EOF
  cat > "$bin/ifconfig" <<'EOF'
#!/bin/bash
source "$T/stub-lib.sh"
_q ifconfig "$@"
case ${1:-} in
  en0)
    if _s en0_down; then printf 'en0: flags=8863<UP,BROADCAST,SMART,RUNNING> mtu 1500\n\tstatus: inactive\n'
    elif [[ -f $SIM/en0_ip ]]; then
      hip=$(cat "$SIM/en0_ip")
      printf 'en0: flags=8863<UP,BROADCAST,SMART,RUNNING> mtu 1500\n\tstatus: active\n'
      [[ -n $hip ]] && printf '\tinet %s netmask 0xffffff00 broadcast 192.168.1.255\n' "$hip"
    else printf 'en0: flags=8863<UP,BROADCAST,SMART,RUNNING> mtu 1500\n\tstatus: active\n\tinet 192.168.1.37 netmask 0xffffff00 broadcast 192.168.1.255\n'; fi ;;
  en1)
    if _s wifi_off; then echo 'en1: flags=8963<UP,BROADCAST,SMART,RUNNING,PROMISC,SIMPLEX> mtu 1500'
    else printf 'en1: flags=8863<UP,BROADCAST,SMART,RUNNING> mtu 1500\n\tstatus: active\n'; fi ;;
  *) echo "ifconfig stub: unexpected interface: $*" >&2; exit 97 ;;
esac
EOF
  cat > "$bin/route" <<'EOF'
#!/bin/bash
source "$T/stub-lib.sh"
_q route "$@"
if [[ -f $SIM/default_if ]]; then
  dif=$(cat "$SIM/default_if")
  [[ -n $dif ]] && echo "   interface: $dif" || exit 1
elif _s vpn_default; then echo '   interface: utun4'
else echo '   interface: en0'; fi
EOF
  cat > "$bin/netstat" <<'EOF'
#!/bin/bash
source "$T/stub-lib.sh"
_q netstat "$@"
if [[ -f $SIM/default_if ]]; then
  dif=$(cat "$SIM/default_if")
  [[ -n $dif ]] && echo "default            192.168.1.1          UGScg               $dif"
elif _s vpn_default; then echo 'default            10.8.0.1            UGScg             utun4'
else echo 'default            192.168.1.1          UGScg               en0'; fi
EOF
  cat > "$bin/pmset" <<'EOF'
#!/bin/bash
source "$T/stub-lib.sh"
case ${1:-} in
  -g) _q pmset "$@"
    if _s pmset_set; then echo ' sleep             0 (sleep prevented by shim)'; echo ' autorestart      1'
    else echo ' sleep             1 (sleep prevented by shim)'; echo ' autorestart      0'; fi ;;
  -a) _m pmset "$@"; : > "$SIM/pmset_set" ;;
  *) echo "pmset stub: unexpected command: $*" >&2; exit 97 ;;
esac
EOF
  cat > "$bin/fdesetup" <<'EOF'
#!/bin/bash
source "$T/stub-lib.sh"
_q fdesetup "$@"
if _s filevault_on; then echo 'FileVault is On.'; else echo 'FileVault is Off.'; fi
EOF
  cat > "$bin/id" <<'EOF'
#!/bin/bash
source "$T/stub-lib.sh"
_q id "$@"
if _s vmhost_user && [[ "${@: -1}" == vmhost ]]; then echo 'uid=504(vmhost) gid=504(vmhost) groups=504(vmhost),12(everyone),61(localaccounts)'; exit 0; fi
echo "id: vmhost: no such user" >&2
exit 1
EOF
  cat > "$bin/dscl" <<'EOF'
#!/bin/bash
source "$T/stub-lib.sh"
_q dscl "$@"
if [[ ${3:-} == /Groups/vmhost && ${4:-} == PrimaryGroupID ]]; then
  if _s group_vmhost; then echo 'PrimaryGroupID: 504'; else echo "<dscl_cmd> DS Error: -14136 (eDSRecordNotFound) - DSRecordNotFound" >&2; exit 149; fi   # as the real one
fi
if [[ ${3:-} == /Users && ${4:-} == UniqueID ]]; then printf 'admin            501\nsomeone         502\n'; fi
EOF
  for t in ssh scp rsync; do
    cat > "$bin/$t" <<'EOF'
#!/bin/bash
source "$T/stub-lib.sh"
_m TOOL "$@"
echo "TOOL stub: the kit's install scripts never use TOOL themselves" >&2
exit 97
EOF
    sed -i '' "s/TOOL/$t/g" "$bin/$t"
  done

  # ---- the canned answers behind sudo.
  cat > "$sudobin/python3" <<'EOF'
#!/bin/bash
# Run the real logout timer without privileges, only against the stand-in for Lima.
[[ $1 == -I && $2 == - && $3 == "$BIN/limactl" ]] || exit 97
exec python3 "$@"
EOF
  cat > "$sudobin/cat" <<'EOF'
#!/bin/bash
# /var/root/.ssh/id_ed25519.pub, the installed sudoers file, Lima's network list and lima.yaml.
case ${1:-} in
  /var/root/.ssh/id_ed25519.pub) [[ -e $SIM/root_key ]] && echo 'ssh-ed25519 AAAASTUBPUBKEYYYYYYYYYYYYYYYYYYYYYYYYYYYYYYYYY mac-exit-gateway-canary' ;;
  /private/etc/sudoers.d/lima) [[ -e $SIM/sudoers ]] && cat "$SIM/sudoers" ;;
  /Users/vmhost/.lima/_config/networks.yaml) [[ -e $SIM/networks.yaml ]] && cat "$SIM/networks.yaml" ;;
  /Users/vmhost/.lima/gw/lima.yaml)
    if [[ -e $SIM/cat_lima_fail_second ]]; then
      if [[ -e $SIM/cat_lima_seen ]]; then exit 1; fi
      : > "$SIM/cat_lima_seen"
    fi
    [[ -e $SIM/lima.yaml ]] && cat "$SIM/lima.yaml" ;;
esac
exit 0
EOF
  cat > "$sudobin/tar" <<'EOF'
#!/bin/bash
# tar --no-xattrs --no-mac-metadata -cf - -C /Users/vmhost/meg-staging guest
[[ -d $SIM/meg-staging ]] || { echo "tar stub: missing $SIM/meg-staging" >&2; exit 96; }
tmp=$(mktemp -d "$T/tmp/tar-stage.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
/bin/cp -Rp "$SIM/meg-staging" "$tmp/guest"
COPYFILE_DISABLE=1 /usr/bin/tar --no-xattrs --no-mac-metadata -cf - -C "$tmp" guest
EOF
  cat > "$sudobin/grep" <<'EOF'
#!/bin/bash
# grep -q <pattern> <file>: answered from the copy the sandbox keeps of that file.
[[ ${1:-} == -q ]] || exit 2
case ${3:-} in
  /private/etc/sudoers.d/lima) [[ -e $SIM/sudoers ]] && grep -q -- "$2" "$SIM/sudoers" ;;
  /var/root/.ssh/id_ed25519.pub) [[ -e $SIM/root_key ]] ;;
  *) exit 2 ;;
esac
EOF
  cat > "$sudobin/ssh-keygen" <<'EOF'
#!/bin/bash
# A new key for root: ssh-keygen ... -f /var/root/.ssh/id_ed25519
# ssh-keygen -R <name> -f /var/root/.ssh/known_hosts: that name leaves the sandbox's copy of the file.
if [[ ${1:-} == -R && -f $SIM/known_hosts ]]; then sed -i '' "/^$2 /d" "$SIM/known_hosts"; fi
for a in "$@"; do [[ $a == /var/root/.ssh/id_ed25519 && ${prev:-} == -f ]] && : > "$SIM/root_key"; prev=$a; done
exit 0
EOF
  cat > "$sudobin/tee" <<'EOF'
#!/bin/bash
# tee -a /var/root/.ssh/known_hosts: its input goes to the sandbox's copy of that file.
cat >> "$SIM/known_hosts"
EOF
  cat > "$sudobin/install" <<'EOF'
#!/bin/bash
# The kit installs with explicit owners and modes; the sandbox keeps a copy of what went to
# the places the tests look at.
src=${@: -2:1}; dst=${@: -1}
case $dst in
  /private/etc/sudoers.d/lima) cp "$src" "$SIM/sudoers" ;;
  /Users/vmhost/.lima/_config/networks.yaml) cp "$src" "$SIM/networks.yaml" ;;
  /Users/vmhost/.lima/gw/lima.yaml) if [[ $src == */lima.yaml.before-switch ]]; then cp "$SIM/lima.yaml.before-switch" "$SIM/lima.yaml"; else cp "$src" "$SIM/lima.yaml"; fi ;;   # new, or the old one back
  /Users/vmhost/exit-gateway.yaml) cp "$src" "$SIM/exit-gateway.yaml" ;;
  /Users/vmhost/meg-staging/mihomo-config.yaml) cp "$src" "$SIM/meg-staging-sub" ;;
  /Users/vmhost/meg-staging/gw-ctl) cp "$src" "$SIM/meg-staging-gwctl" ;;
  /Users/vmhost/meg-staging/cn-ip.txt) cp "$src" "$SIM/meg-staging-cnip" ;;
  /Library/LaunchDaemons/*) mkdir -p "$SIM/plists"; cp "$src" "$SIM/plists/${dst##*/}" ;;
esac
exit 0
EOF
  cat > "$sudobin/cp" <<'EOF'
#!/bin/bash
# cp -R <rendered>/guest <vmhost home>/meg-staging/ : the private staging folder of vmhost.
# cp <lima.yaml> <lima.yaml.before-switch> : the copy the switch keeps of the old file.
if [[ ${1:-} == -R && ${3:-} == /Users/vmhost/meg-staging/ ]]; then rm -rf "$SIM/meg-staging"; cp -R "$2" "$SIM/meg-staging"; fi
if [[ ${2:-} == /Users/vmhost/.lima/gw/lima.yaml.before-switch ]]; then cp "$SIM/lima.yaml" "$SIM/lima.yaml.before-switch"; fi
exit 0
EOF
  cat > "$sudobin/test" <<'EOF'
#!/bin/bash
# test -f/-d <path>: is the file/folder there? tailscaled plist, root's SSH key, VM dir & lima.yaml.
case " ${1:-} ${2:-} " in
  " -f /Library/LaunchDaemons/com.tailscale.tailscaled.plist ") [[ -e $SIM/loaded/com.tailscale.tailscaled ]] ;;
  " -f /var/root/.ssh/id_ed25519 ") [[ -e $SIM/root_key ]] ;;
  " -f /Users/vmhost/.lima/gw/lima.yaml ") [[ -f $SIM/lima.yaml || ( -e $SIM/vm && ! -e $SIM/partial_vm && ! -e $SIM/partial_vm_disks ) ]] ;;
  " -f /Users/vmhost/.lima/gw/basedisk ") [[ -e $SIM/partial_vm_disks ]] ;;
  " -f /Users/vmhost/.lima/gw/diffdisk ") false ;;
  " -d /Users/vmhost/.lima/gw ") [[ -e $SIM/vm || -e $SIM/partial_vm || -e $SIM/partial_vm_disks ]] ;;
  *) echo "test stub: unexpected question: $*" >&2; exit 97 ;;
esac
EOF
  cat > "$sudobin/rm" <<'EOF'
#!/bin/bash
for a in "$@"; do
  case $a in
    /Users/vmhost/meg-staging | /Users/vmhost/meg-staging/guest) rm -rf "$SIM/meg-staging" ;;
    /Users/vmhost/.lima/gw) rm -rf "$SIM/partial_vm" "$SIM/vm" "$SIM/lima.yaml" ;;
    /Library/LaunchDaemons/*.plist) rm -f "$SIM/plists/${a##*/}" ;;
  esac
done
exit 0
EOF
  cat > "$sudobin/dscl" <<'EOF'
#!/bin/bash
for a in "$@"; do
  if [[ $a == /Users/vmhost ]]; then if [[ $1 == . && ${2:-} == -create ]]; then : > "$SIM/vmhost_user"; else rm -f "$SIM/vmhost_user"; fi; fi
done
exit 0
EOF
  cat > "$sudobin/dseditgroup" <<'EOF'
#!/bin/bash
if [[ ${1:-} == -o && ${2:-} == create ]]; then : > "$SIM/group_vmhost"; fi
if [[ ${1:-} == -o && ${2:-} == delete ]]; then rm -f "$SIM/group_vmhost"; fi
exit 0
EOF
  chmod 755 "$bin"/* "$sudobin"/*
}
