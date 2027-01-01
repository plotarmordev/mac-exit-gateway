#!/bin/bash
# test-setup.sh: the kit's own tests. They change nothing on this Mac.
#   ./test-setup.sh            everything (about a minute)
#   ./test-setup.sh --fast     without cargo test and Lima's own validation
#
# 1. Static. Every script parses under the Terminal's own bash; every plist is valid; the
#    gateway pieces that go into the VM are the verified ones, by checksum; no key, token or
#    personal path is in the kit; the watchdog's unit tests pass; the host scripts' tests pass.
# 2. The scripts, in a sandbox: a copy of the kit runs with a closed PATH in which every system
#    command is a stand-in that only answers and logs. The dry runs must log no changing call
#    at all; the real runs are checked command by command; no real tool may ever be handed a
#    system path (a guard blocks and logs that).
# 3. Before and after: the Mac's own state is the same.

set -u
KIT_SRC=$(cd "$(dirname "$0")" && pwd)
KIT_SRC_REAL=$KIT_SRC
FAST=0
[[ ${1:-} == --fast ]] && FAST=1
source "$KIT_SRC/tests/lib.sh"

REAL_LIMACTL=$(command -v limactl 2>/dev/null || echo /opt/homebrew/bin/limactl)
WORK=$(mktemp -d "${TMPDIR:-/tmp}/mac-exit-gateway-test.XXXXXX")
trap 'if [[ -n ${KEEP:-} ]]; then echo "the sandboxes are kept in $WORK"; else rm -rf "$WORK"; fi' EXIT
URL='https://subscription.example.invalid/list?token=TEST'
SEC=$(test_secret)
L=$(printf '\t')
count_in() { [[ $(grep -cF -- "$1" "$2") == "$3" ]]; }   # <text> <file> <n>
plist_ok() { plutil -lint "$1" >/dev/null 2>&1; }
# The scripts run with `set -u`: a constant that is read but never set stops an install in
# the middle. Every capitalised name the scripts read must be assigned somewhere (names made
# at run time, ENV_* and TPL_*, and the system's own excepted).
defined_constants() {
  local v
  for v in $(grep -ohE '[$][{]?[A-Z][A-Z0-9_]{3,}' "$KIT_SRC"/lib/common.sh "$KIT_SRC"/setup.sh "$KIT_SRC"/switch-to-ethernet.sh "$KIT_SRC"/verify.sh "$KIT_SRC"/uninstall.sh "$KIT_SRC"/nodes.sh | tr -d '${' | sort -u); do
    case $v in ENV_* | TPL_* | HOME | PATH | TMPDIR | BASH_SOURCE) continue ;; esac
    grep -qE "(^|[[:space:]])$v=" "$KIT_SRC"/lib/common.sh "$KIT_SRC"/setup.sh "$KIT_SRC"/switch-to-ethernet.sh "$KIT_SRC"/verify.sh "$KIT_SRC"/uninstall.sh "$KIT_SRC"/nodes.sh || { echo "    read but never set: $v"; return 1; }
  done
}
not_leaks() { ! leaks "$URL" "$SEC"; }
body_hash() { sed -E 's/#.*$//' "$1" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//; s/[[:space:]]+/ /g' | grep -v '^$' | shasum -a 256 | cut -d' ' -f1; }

section() { printf '\n== %s\n' "$*"; }
snapshot() {
  { "$REAL_LIMACTL" list -q 2>/dev/null | sort   # (its "no instance" warning carries the time of day)
    ls /Library/LaunchDaemons 2>&1 | sort
    /usr/bin/id vmhost 2>&1
    ls -d /opt/socket_vmnet 2>&1
    ls /etc/newsyslog.d 2>&1 | sort
    ls -d /Users/vmhost 2>&1
  } 2>&1 | shasum -a 256 | cut -d' ' -f1
}

# ---- what the VM would report, built with the real gw-ctl's own list of needed rules ---------
health_json() {  # <healthy | broken> <file>
  python3 - "$1" "$2" "$KIT_SRC/guest/gw-ctl" <<'EOF'
import importlib.machinery, importlib.util, json, sys
kind, out, path = sys.argv[1:4]
loader = importlib.machinery.SourceFileLoader("gwctl", path)
mod = importlib.util.module_from_spec(importlib.util.spec_from_loader("gwctl", loader))
loader.exec_module(mod)
good = {
    "services": {u: "active" for u in mod.UNITS},
    "firewall": {"loaded": True, "drop_policies": 3, "tproxy": True, "rules": {n: True for n in mod.NEEDED}},
    "policy_rules": {"tproxy_5219": True, "failclosed_5220_v4": True, "failclosed_5220_v6": True, "unreachable_in_2022": True},
    "forwarding": True, "default_route_devs": ["lima0"], "lan_ip": "192.168.1.50", "mini_ts_ip": "MINI",
    "controller": {
        "code": 200, "nodes": 12, "node": "Auto-Fastest", "open_without_secret": False,
        "groups": {
            "EXIT": {"now": "Auto-Fastest", "count": 10, "leak": False},
            "AI-Safe-Auto": {"now": "US-01", "count": 10, "leak": False},
            "US-Auto": {"now": "US-01", "count": 4, "leak": False},
            "JP-Auto": {"now": "JP-01", "count": 3, "leak": False},
        },
    },
    "tailscale": {"backend": "Running", "online": True, "advertises_exit_node": True},
    "gw_watch": {"heals_last_60s": 0},
}
if kind == "broken":
    good["services"]["tailscaled"] = "inactive"
    good["firewall"]["drop_policies"] = 2
    del good["firewall"]["rules"]["gw-wan"]
    good["controller"].update({"nodes": 0, "node": None, "open_without_secret": True})
    good["mini_ts_ip"] = "100.9.9.9"
json.dump(good, open(out, "w"))
EOF
}

# kit_files: every file of the kit a friend would get. Generated files (.env, rendered/) can
# hold the subscription link: they are never read.
kit_files() {
  cd "$KIT_SRC" && find . -type f ! -path './.git/*' ! -path './.git' ! -path './rendered/*' ! -name '.env*' \
    ! -name '*.secret' ! -path './gw-watch/target/*' ! -path './bin/gw-watch-linux-arm64' | sort
}
privacy_scan() {  # no personal path, mail address, key or token; only the kit's own checksums
  # and sample addresses. A hit is reported by its place only, never by its content.
  local files bad allow h re
  files=$(kit_files | grep -v -e '/known-hashes.txt$' -e '/verified-files.sha256$' -e '/known-addresses.txt$')
  for re in '/Users/[A-Za-z0-9_.-]+' 'BEGIN [A-Z ]*PRIVATE KEY|://[^/[:space:]]+:[^/[:space:]@]+@' \
           '[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}|[A-Za-z0-9-]+\.ts\.net' \
           '\b(sk|pk|ghp|gho|xox[bp]|tskey)[-_][A-Za-z0-9]{20,}|[?&](token|secret|key|auth|password|sig|access_token)=[A-Za-z0-9_-]{12,}'; do
    bad=$(cd "$KIT_SRC" && grep -nHE "$re" $files | grep -v '/Users/vmhost' | cut -d: -f1,2 | tr '\n' ' ')   # -H: the name, even with one file
    [[ -z $bad ]] || { echo "a personal path, key or token in (file:line): $bad"; return 1; }
  done
  allow=$(cd "$KIT_SRC" && grep -ohE '\b[0-9a-f]{40,}\b' tests/known-hashes.txt tests/verified-files.sha256 2>/dev/null | sort -u)
  bad=
  for h in $(cd "$KIT_SRC" && grep -ohE '\b[0-9a-f]{40,}\b' $files | sort -u); do
    grep -qx "$h" <<< "$allow" || bad+="$h "
  done
  [[ -z $bad ]] || { echo "hex strings that are not a known checksum: $bad"; return 1; }
  # Every IPv4 address is one of the kit's own (loopback, documentation and sample ranges, public
  # DNS): a home or tailnet address of somebody looks the same and is on no list.
  # guest/rules/cn-ip.txt is APNIC's public Mainland China CIDR table and is validated separately
  # for strict global-only IPv4 CIDRs with zero private/overseas overlap.
  allow=$(cd "$KIT_SRC" && grep -ohE '^[0-9][0-9./]*' tests/known-addresses.txt 2>/dev/null | sort -u)
  local ip_files
  ip_files=$(grep -v -e '/rules/cn-ip\.txt$' <<< "$files")
  bad=$(cd "$KIT_SRC" && grep -nHoE '\b([0-9]{1,3}\.){3}[0-9]{1,3}(/[0-9]{1,2})?\b' $ip_files | while IFS=: read -r f n a; do
    grep -qxF "$a" <<< "$allow" || printf '%s:%s ' "$f" "$n"; done)
  [[ -z $bad ]] || { echo "an address that is not in tests/known-addresses.txt (file:line): $bad"; return 1; }
}
# identity_scan: nothing of the Mac the tests run on is in the kit: its user, its name, its
# addresses, its tailnet, its git author. The words are read from this Mac at run time (the kit
# holds no list of them) and a hit is reported by its place only. Everyday words and the kit's
# own sample addresses are no identity.
identity_words() {
  local ts
  ts=$(command -v tailscale 2>/dev/null || ls /opt/homebrew/bin/tailscale "$HOME/.local/bin/tailscale" 2>/dev/null | head -1)
  {
    id -un; scutil --get LocalHostName; scutil --get ComputerName
    git config --global user.email; git -C "$KIT_SRC" config user.email
    ifconfig 2>/dev/null | awk '$1 == "inet" && $2 !~ /^127\./ { print $2 }'
    [[ -z $ts ]] || "$ts" status --json 2>/dev/null | python3 -c '
import json, sys
d = json.load(sys.stdin)
print(d.get("MagicDNSSuffix") or "")
for u in (d.get("User") or {}).values(): print(u.get("LoginName") or "")
for p in [d.get("Self") or {}] + list((d.get("Peer") or {}).values()):
    for ip in p.get("TailscaleIPs") or []: print(ip)'
  } 2>/dev/null | awk 'length($0) >= 4' | grep -vixE 'root|admin|user|vmhost|gwadmin|mac[ -]?mini|exit-gateway' \
    | grep -vxF -f <(grep -oE '^[0-9][0-9./]*' "$KIT_SRC_REAL/tests/known-addresses.txt") | sort -u
}
identity_scan() {
  local words bad
  words=$(identity_words)
  [[ -n $words ]] || return 0
  bad=$(cd "$KIT_SRC" && grep -nHiwF -f <(printf '%s\n' "$words") $(kit_files) | cut -d: -f1,2 | sort -u | tr '\n' ' ')
  [[ -z $bad ]] || { echo "something of this Mac (user, name, address, tailnet, git author) in (file:line): $bad"; return 1; }
}

# ==============================================================================================
section "1. Static"
BEFORE=$(snapshot)

for f in setup.sh switch-to-ethernet.sh verify.sh uninstall.sh nodes.sh test-setup.sh lib/common.sh \
         tests/lib.sh tests/stubs.sh tests/guard.sh guest/provision.sh host/mac-gw-canary.sh \
         host/link-watch.sh host/tests/test-gw-policy.sh host/tests/test-link-watch.sh host/tests/test-mac-gw-canary.sh; do
  chk "parses under the Terminal's bash: $f" /bin/bash -n "$KIT_SRC/$f"
done
for f in guest/gw-policy.sh gw-watch/.cargo/zig-ld.sh; do
  chk "parses as plain sh: $f" /bin/sh -n "$KIT_SRC/$f"
done
for p in "$KIT_SRC"/templates/*.plist "$KIT_SRC"/extras/*.plist; do
  chk "valid plist: ${p##*/}" plist_ok "$p"
done
chk "gw-ctl parses and its helpers behave" python3 - "$KIT_SRC/guest/gw-ctl" <<'EOF'
import importlib.machinery, importlib.util, sys
loader = importlib.machinery.SourceFileLoader("gwctl", sys.argv[1])
m = importlib.util.module_from_spec(importlib.util.spec_from_loader("gwctl", loader))
loader.exec_module(m)
assert m.secret_in('mode: rule\nsecret: "ab12"\n') == "ab12"
assert m.mini_ts_ip_in("define X = 1\ndefine MINI_TS_IP  = 100.64.0.99\n") == "100.64.0.99"
assert m.with_mini_ts_ip("# c\ndefine MINI_TS_IP = 100.64.0.99\nx\n", "100.101.1.2") == "# c\ndefine MINI_TS_IP = 100.101.1.2\nx\n"
table = """table inet gateway {
	chain divert {
		type filter hook prerouting priority mangle; policy accept;
		meta l4proto tcp tproxy ip to 127.0.0.1:7893 meta mark set meta mark | 0x20 counter accept
		ip daddr @private4 counter drop comment "lan-private-drop"
	}
	chain input {
		type filter hook input priority filter; policy drop;
	}
	chain forward {
		type filter hook forward priority filter; policy drop;
	}
	chain output {
		type filter hook output priority filter; policy drop;
		oifname "lima0" meta skgid "gw-wan" counter accept comment "gw-wan"
	}
}
"""
f = m.firewall_facts(table)
assert f == {"drop_policies": 3, "tproxy": True, "rules": {n: n in ("lan-private-drop", "gw-wan") for n in m.NEEDED}}, f
assert m.firewall_facts("") == {"drop_policies": 0, "tproxy": False, "rules": {n: False for n in m.NEEDED}}
assert m.lan_ip_in("2: lima0    inet 192.168.1.50/24 brd 192.168.1.255 scope global dynamic lima0\n") == "192.168.1.50"
assert m.lan_ip_in("") is None
assert m.pick(["a", "b c"], 2) == "b c"
for bad in (0, 3, "x"):
    try:
        m.pick(["a", "b"], bad)
        raise SystemExit("pick should refuse %r" % bad)
    except ValueError:
        pass
for good, bad in (("100.64.0.99", "100.63.0.1"), ("100.127.1.2", "100.128.0.1"), ("100.100.100.101", "192.168.1.2")):
    assert m.TAILNET_IP.match(good) and not m.TAILNET_IP.match(bad)
# Country aliases & exact-name selection
assert m.pick(["Auto-Fastest", "US-Auto"], "US-Auto") == "US-Auto"
assert m.country_group("us") == "US-Auto"
assert m.country_group("auto") == "Auto-Fastest"
assert m.country_group("uk") == "EU-Auto"
# Tailscale exit-node advertisement detection (legacy AdvertisesExitNode + Tailscale 1.106+ AdvertiseRoutes)
assert m.advertises_exit_node_in('{"AdvertisesExitNode": true}') is True
assert m.advertises_exit_node_in('{"AdvertisesExitNode": false, "AdvertiseRoutes": ["0.0.0.0/0", "::/0"]}') is True
assert m.advertises_exit_node_in('{"AdvertiseRoutes": ["0.0.0.0/0", "::/0", "192.168.1.0/24"]}') is True
assert m.advertises_exit_node_in('{"AdvertiseRoutes": ["0.0.0.0/0"]}') is False
assert m.advertises_exit_node_in('{"AdvertiseRoutes": null}') is False
assert m.advertises_exit_node_in("null") is False
assert m.advertises_exit_node_in("AdvertisesExitNode: true\n") is True
assert m.advertises_exit_node_in("AdvertisesExitNode: false\n") is False
# Group summary & COMPATIBLE/DIRECT leak detection
s = m.summarize_groups({
    "EXIT": {"now": "Auto-Fastest", "all": ["Auto-Fastest", "US-Auto"]},
    "US-Auto": {"now": "US-01", "all": ["US-01", "US-02"]},
    "TW-Auto": {"now": "REJECT", "all": ["REJECT"]},
    "HK-Auto": {"now": "COMPATIBLE", "all": ["COMPATIBLE"]},
})
assert s["US-Auto"] == {"now": "US-01", "count": 2, "leak": False}
assert s["TW-Auto"] == {"now": "REJECT", "count": 0, "leak": False}
assert s["HK-Auto"]["leak"] is True
# Empty country group must be rejected without switching EXIT
orig_pg = m.proxy_group
m.proxy_group = lambda g=m.GROUP: (["REJECT"], "REJECT") if g == "KR-Auto" else (["US-01"], "US-01")
orig_sel = m.cmd_select
called_sel = []
m.cmd_select = lambda s, g=m.GROUP: (called_sel.append((s, g)), 0)[1]
assert m.cmd_country("KR") == 1
assert called_sel == []
assert m.cmd_country("US") == 0
assert called_sel == [("US-Auto", "EXIT")]
m.proxy_group = orig_pg
m.cmd_select = orig_sel
# Regression test for Report 03 showstopper bug: main(["nodes"]) MUST invoke cmd_nodes (len==1)!
called = []
m.cmd_nodes = lambda g=m.GROUP: (called.append(("nodes", g)), 0)[1]
m.cmd_select = lambda s, g=m.GROUP: (called.append(("select", s, g)), 0)[1]
m.cmd_country = lambda c: (called.append(("country", c)), 0)[1]
m.cmd_groups = lambda: (called.append(("groups",)), 0)[1]
m.cmd_refresh = lambda: (called.append(("refresh",)), 0)[1]
assert m.main(["nodes"]) == 0
assert m.main(["nodes", "AI-Claude"]) == 0
assert m.main(["select", "2"]) == 0
assert m.main(["select", "JP-Auto", "AI-Google"]) == 0
assert m.main(["country", "US"]) == 0
assert m.main(["groups"]) == 0
assert m.main(["refresh"]) == 0
# summarize_groups automatically discovers custom overlay groups (excluding GLOBAL and individual nodes)
s_ext = m.summarize_groups({
    "EXIT": {"now": "Auto-Fastest", "all": ["Auto-Fastest", "US-Auto"]},
    "GLOBAL": {"now": "DIRECT", "all": ["DIRECT", "EXIT"]},
    "My-Custom-Group": {"now": "EU-Auto", "all": ["EU-Auto", "Auto-Fastest"]},
    "My-Direct-Choice": {"now": "DIRECT", "all": ["DIRECT", "EXIT"]},
    "My-Broken-Overlay": {"now": "COMPATIBLE", "all": ["COMPATIBLE"]},
    "Single-Node-01": {"type": "Hysteria2"},
})
assert "GLOBAL" not in s_ext and "Single-Node-01" not in s_ext
assert s_ext["My-Custom-Group"] == {"now": "EU-Auto", "count": 2, "leak": False}
assert s_ext["My-Direct-Choice"] == {"now": "DIRECT", "count": 1, "leak": False}
assert s_ext["My-Broken-Overlay"]["leak"] is True
# overlay_warm_groups picks up only non-lazy url-test/fallback groups under # OVERLAY:GROUPS
warm = m.overlay_warm_groups("""
proxy-groups:
  - name: Manual-Pick
    type: select
# OVERLAY:GROUPS
  - name: My-Custom-Group
    type: select
    proxies: [My-Custom-Priority]
  - name: My-Custom-Priority
    type: fallback
    lazy: false
  - name: My-Lazy-Auto
    type: url-test
    lazy: true
  - name: My-Fast-Auto
    type: url-test
rule-providers:
  cn_ip: {}
""")
assert warm == ["My-Custom-Priority", "My-Fast-Auto"], warm
# validate_cn_ip_file accepts the shipped geo-verified CN ruleset and rejects empty/private/malformed files
import os, tempfile
assert m.validate_cn_ip_file(os.path.join(os.path.dirname(sys.argv[1]), "rules", "cn-ip.txt")) >= 3000
for bad_content in ("", "# only comment\n", "192.168.1.0/24\n", "10.0.0.0/8\n", "198.18.0.0/15\n", "not-a-cidr\n"):
    with tempfile.NamedTemporaryFile("w", delete=False) as tf:
        tf.write(bad_content)
        tf_path = tf.name
    try:
        try:
            m.validate_cn_ip_file(tf_path)
            raise SystemExit("validate_cn_ip_file should reject %r" % bad_content)
        except ValueError:
            pass
    finally:
        os.unlink(tf_path)
assert called == [
    ("nodes", "EXIT"),
    ("nodes", "AI-Claude"),
    ("select", "2", "EXIT"),
    ("select", "JP-Auto", "AI-Google"),
    ("country", "US"),
    ("groups",),
    ("refresh",),
], called
EOF
chk "prebuilt static Linux ARM64 gw-watch binary matches its SHA-256 checksum" bash -c '(cd "$1" && shasum -a 256 -c bin/gw-watch-linux-arm64.sha256 --status) && file "$1/bin/gw-watch-linux-arm64" | grep -q "ARM aarch64.*statically linked"' _ "$KIT_SRC"
chk "the VM files that are copied byte for byte are the verified ones" bash -c '(cd "$1" && shasum -a 256 -c tests/verified-files.sha256 --status)' _ "$KIT_SRC"
chk "gw-policy.sh: the same commands as the verified one, only comments differ" test "$(body_hash "$KIT_SRC/guest/gw-policy.sh")" = 8617e701c59165d6d484c05fcd4339447c4862e2c1e20fcd084801d51d9d1983
chk "sysctl-gateway.conf: the same settings as the verified one" test "$(body_hash "$KIT_SRC/guest/sysctl-gateway.conf")" = b8b621c699e816ca19a888df7d0a983e5cdd06732a1d56996f444a4cc83278e6
chk "modules-load-gateway.conf: the same modules as the verified one" test "$(body_hash "$KIT_SRC/guest/modules-load-gateway.conf")" = df4d4f0b76b630fe9f454a30e91cc4e353c94b74cbb53892285d316b872207c3
chk "the firewall rules are the verified ruleset" test "$(body_hash "$KIT_SRC/guest/nft-gateway.nft")" = d7372c1ec0220b7fbd3dbe49847da08b4c2d46f7f16326a8d869bac91489fc43
chk "firewall has narrow host fake-IP TPROXY, DNS, QUIC reject, and fail-closed forward guards" bash -c '
  for c in "lan-fakeip-tproxy" "LAN host fake-IP DNS" "lan-fakeip-quic-reject" "lan-fakeip-unproxied-reject" "lan-fakeip-udp-to-tun" "tun-to-lan-fakeip"; do
    grep -qF "\"$c\"" "$1/guest/nft-gateway.nft" || { echo "missing nft comment: $c"; exit 1; }
  done' _ "$KIT_SRC"
chk "mihomo template bans stack: system/mixed (avoids source-port TIME_WAIT stall)" bash -c '! grep -Eq "^[[:space:]]*stack:[[:space:]]*(system|mixed)([[:space:]#]|$)" "$1/templates/mihomo-config.yaml"' _ "$KIT_SRC"
chk "provision.sh forces IPv4 on apt-get and retries Mihomo controller check" bash -c 'grep -q "Acquire::ForceIPv4=true" "$1/guest/provision.sh" && grep -q -- "--retry 5 --retry-connrefused" "$1/guest/provision.sh"' _ "$KIT_SRC"
chk "no Mihomo /configs hot-reload or systemctl reload gw-mihomo anywhere in the kit" bash -c '! grep -rnE "(/configs([^a-zA-Z0-9_-]|$)|systemctl[[:space:]]+reload[[:space:]]+gw-mihomo|ExecReload=)" "$1/guest" "$1/gw-watch/src" "$1/host" "$1/lib" "$1/setup.sh" "$1/switch-to-ethernet.sh" "$1/verify.sh" "$1/nodes.sh" "$1/uninstall.sh" | grep -qvE "^[^:]+:[0-9]+:[[:space:]]*(#|//)"' _ "$KIT_SRC"
chk "gw-mihomo.service re-attaches TUN routes on every restart" grep -qx 'ExecStartPost=/usr/local/lib/gw/gw-policy.sh tun-route' "$KIT_SRC/guest/gw-mihomo.service"
chk "no shipped script pipes a command into grep -q (under pipefail an early hit fails the check)" bash -c 'cd "$1" && ! grep -nE "\|[[:space:]]*grep -[A-Za-z]*q" setup.sh switch-to-ethernet.sh verify.sh nodes.sh uninstall.sh lib/common.sh guest/provision.sh host/*.sh | grep -vE "^[^:]+:[0-9]+:[[:space:]]*#" | grep .' _ "$KIT_SRC"
chk "every constant the scripts use is defined (they run with set -u: a missing one stops an install)" defined_constants
chk "no personal path, mail address, key or token in the kit; every long hex string is a known checksum, every address a sample" privacy_scan
chk "nothing of this Mac is in the kit (its user, name, addresses, tailnet, git author)" identity_scan
scratch=$(mktemp -d "$WORK/privacy.XXXXXX"); mkdir "$scratch/tests"; printf 'x\n' > "$scratch/README.md"
t=NOTAREAL   # a sample token, put together at run time: then this file itself holds none
printf 'SUBSCRIPTION_URL=https://x.example/list?token=%s%s\n' "$t" "$t" > "$scratch/.env.tmp"
out=$(KIT_SRC="$scratch" privacy_scan 2>&1)
chk "the privacy scan does not read .env.tmp (it can hold the link after an interrupted run)" test -z "$out"
printf '?token=%s%s\n' "$t" "$t" >> "$scratch/README.md"
out=$(KIT_SRC="$scratch" privacy_scan 2>&1)
chk "a token in the kit fails the privacy scan, named by place and never printed" bash -c '[[ -n $1 ]] && grep -q "README.md:2" <<< "$1" && ! grep -q NOTAREAL <<< "$1"' _ "$out"
printf 'x\nwho%swhere.example\n' @ > "$scratch/README.md"   # (put together here: this file holds no mail address)
out=$(KIT_SRC="$scratch" privacy_scan 2>&1)
chk "a mail address in the kit fails the privacy scan" grep -q "README.md:2" <<< "$out"
printf 'x\n192.168.%s.7\n' 77 > "$scratch/README.md"
out=$(KIT_SRC="$scratch" privacy_scan 2>&1)
chk "an address that is not one of the kit's samples fails the privacy scan" grep -q "known-addresses.txt (file:line): ./README.md:2" <<< "$out"
printf 'x\nthe Mac of Zebrafish\n' > "$scratch/README.md"
out=$(identity_words() { echo zebrafish; }; KIT_SRC="$scratch" identity_scan 2>&1)
chk "a word of this Mac's identity in the kit fails the identity scan, named by place and never printed" bash -c 'grep -q "README.md:2" <<< "$1" && ! grep -qi zebrafish <<< "$1"' _ "$out"
rm -rf "$scratch"
chk "every file provision.sh installs from the stage exists in the kit" bash -c '
  for p in $(grep -o "\$SRC/[A-Za-z0-9_./-]*" "$1/guest/provision.sh" | sort -u | sed "s#\$SRC/##"); do
    [[ -f $1/guest/$p || $p == authorized_keys || $p == gw-watch || $p == gw-watch.env || $p == mihomo-config.yaml || $p == nftables.conf ]] || { echo "missing: $p"; exit 1; }
  done' _ "$KIT_SRC"
# shellcheck, when this Mac has it (brew install shellcheck). Left out: SC1007 (`A= B=` is how
# the kit sets empty values), SC2034/SC2154 (names read and set through eval and printf -v),
# SC2024 (verify.sh keeps sudo's output in its own temp file on purpose).
SHELLCHECK=${SHELLCHECK:-$(command -v shellcheck 2>/dev/null || true)}
if [[ -n $SHELLCHECK ]]; then
  chk "shellcheck finds nothing in the install scripts" bash -c 'cd "$1" && shift && "$@"' _ "$KIT_SRC" \
    $SHELLCHECK -S warning -x -s bash -e SC1007,SC2034,SC2154,SC2024 setup.sh switch-to-ethernet.sh verify.sh uninstall.sh \
    nodes.sh lib/common.sh guest/provision.sh host/mac-gw-canary.sh host/link-watch.sh
else
  note "shellcheck skipped: not installed (brew install shellcheck)"
fi
for t in gw-policy link-watch mac-gw-canary; do
  out=$(/bin/bash "$KIT_SRC/host/tests/test-$t.sh" 2>&1 | tail -1)
  chk "host tests: $out" grep -q ", 0 failed" <<< "$out"
done

REAL_CARGO=$(command -v cargo 2>/dev/null || true)
[[ -n $REAL_CARGO ]] || REAL_CARGO=$(ls -d "$HOME"/.rustup/toolchains/*/bin/cargo 2>/dev/null | tail -1)
if [[ -n $REAL_CARGO && $FAST == 0 ]]; then
  out=$(cd "$KIT_SRC/gw-watch" && CARGO_TARGET_DIR="$WORK/target" PATH="$(dirname "$REAL_CARGO"):/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin" "$REAL_CARGO" test 2>&1 | grep -E '^test result')
  chk "gw-watch unit tests: $out" grep -q "0 failed" <<< "$out"
else
  note "cargo test skipped: no Rust toolchain found"
fi
[[ -x $REAL_LIMACTL ]] || note "Lima's own validation skipped: limactl not found"

# ==============================================================================================
section "2a. setup.sh --dry-run on a fresh Mac (desk, Wi-Fi): the files, and no change at all"
sandbox fresh
answers "$URL" "" ""
kit setup.sh --dry-run
chk "exit 0" rc_is 0
chk "says that it is a dry run" out_has "Dry run: nothing outside this folder is changed"
chk "would install the tools with Homebrew" out_has "brew install -q lima"
chk "made no changing call, touched no system path" clean
chk "the link and the secret are never printed or passed to a command" not_leaks
chk "made .env with mode 600" mode_is 600 "$T/repo/.env"
chk "kept the subscription link in .env" env_has "SUBSCRIPTION_URL=$URL"
chk "found the home network from this Mac's address" env_has "HOME_LAN=192.168.1.0/24"
chk "kept the stage" env_has "STAGE=desk-wifi"
chk "made the controller secret (64 hex digits)" env_has "CONTROLLER_SECRET=$SEC"
chk "made the VM's fixed MAC" env_has "VM_MAC=52:55:55:03:0a:11"
chk "found the wired port and its service" env_has "WIRED_IF=en0"
chk "found the wired port and its service" env_has "WIRED_SERVICE=Ethernet"
chk "rendered/ is private (mode 700)" mode_is 700 "$T/repo/rendered"
chk "the mihomo config has mode 600" mode_is 600 "$(r guest/mihomo-config.yaml)"
chk "gw-watch.env has mode 600" mode_is 600 "$(r guest/gw-watch.env)"
chk "no rendered file holds an unreplaced token" no_token
chk "the subscription link is in the mihomo config exactly once" count_in "$URL" "$(r guest/mihomo-config.yaml)" 1
chk "the mihomo config is valid YAML" yaml_ok "$(r guest/mihomo-config.yaml)"
chk "mihomo fetches the subscription itself" test "$(yaml_get 'd["proxy-providers"]["subscription"]["proxy"]' "$(r guest/mihomo-config.yaml)")" = DIRECT
chk "the subscription link reached mihomo's provider slot" test "$(yaml_get 'd["proxy-providers"]["subscription"]["url"]' "$(r guest/mihomo-config.yaml)")" = "$URL"
chk "the controller secret is in the mihomo config" test "$(yaml_get 'd["secret"]' "$(r guest/mihomo-config.yaml)")" = "$SEC"
chk "the controller listens on loopback only" test "$(yaml_get 'd["external-controller"]' "$(r guest/mihomo-config.yaml)")" = 127.0.0.1:9090
chk "exit-node TCP uses TPROXY :7893 and TUN uses stack: gvisor (never system/mixed)" test "$(yaml_get 'str(d["tproxy-port"]) + ":" + d["tun"]["stack"] + ":" + str(d["tun"]["auto-route"])' "$(r guest/mihomo-config.yaml)")" = "7893:gvisor:False"
chk "fake-IP DNS on 0.0.0.0:1053 (nftables restricts WAN access to host_fakeip_src)" test "$(yaml_get 'd["dns"]["listen"]' "$(r guest/mihomo-config.yaml)")" = 0.0.0.0:1053
chk "fake-IP DNS enforces IPv4-only 198.18.0.1/16 pool" test "$(yaml_get 'str(d["dns"]["ipv6"]) + ":" + d["dns"]["enhanced-mode"] + ":" + d["dns"]["fake-ip-range"]' "$(r guest/mihomo-config.yaml)")" = "False:fake-ip:198.18.0.1/16"
chk "the SNI sniffer is on" test "$(yaml_get 'd["sniffer"]["enable"]' "$(r guest/mihomo-config.yaml)")" = True
chk "loopback and 0.0.0.0/8 are rejected for clients" grep -qF -e 'IP-CIDR,0.0.0.0/8,REJECT,no-resolve' -e 'IP-CIDR,127.0.0.0/8,REJECT,no-resolve' "$(r guest/mihomo-config.yaml)"
chk "everything else leaves through EXIT" grep -qF 'MATCH,EXIT' "$(r guest/mihomo-config.yaml)"
chk "mihomo data-plane tuning enabled (tcp-concurrent, keep-alive-idle 15, arc DNS cache)" test "$(yaml_get 'str(d["tcp-concurrent"]) + ":" + str(d["keep-alive-idle"]) + ":" + str(d["dns"]["cache-algorithm"])' "$(r guest/mihomo-config.yaml)")" = "True:15:arc"
chk "IP-literal DoH nameservers (no plaintext bootstrap leak)" test "$(yaml_get 'all(n.startswith("https://1.1.1.1") or n.startswith("https://8.8.8.8") for n in d["dns"]["nameserver"])' "$(r guest/mihomo-config.yaml)")" = True
chk "CN-reachable DoH in direct-nameserver and proxy-server-nameserver (223.5.5.5, 120.53.53.53)" test "$(yaml_get 'd["dns"]["direct-nameserver"] == ["https://223.5.5.5/dns-query", "https://120.53.53.53/dns-query"] and d["dns"]["proxy-server-nameserver"] == ["https://223.5.5.5/dns-query", "https://120.53.53.53/dns-query"]' "$(r guest/mihomo-config.yaml)")" = True
chk "Tailscale domains in fake-ip-filter and CN DoH nameserver-policy" test "$(yaml_get '"+.tailscale.com" in d["dns"]["fake-ip-filter"] and "+.tailscale.io" in d["dns"]["fake-ip-filter"] and d["dns"]["nameserver-policy"].get("+.tailscale.com") == ["https://223.5.5.5/dns-query", "https://120.53.53.53/dns-query"] and d["dns"]["nameserver-policy"].get("+.tailscale.io") == ["https://223.5.5.5/dns-query", "https://120.53.53.53/dns-query"]' "$(r guest/mihomo-config.yaml)")" = True
chk "every filtered provider group sets empty-fallback: REJECT (zero COMPATIBLE/DIRECT leak)" test "$(yaml_get 'all(g.get("empty-fallback") == "REJECT" for g in d["proxy-groups"] if g.get("use"))' "$(r guest/mihomo-config.yaml)")" = True
chk "EXIT starts on Auto-Fastest (never banner node #1)" test "$(yaml_get '[g for g in d["proxy-groups"] if g["name"]=="EXIT"][0]["proxies"][0]' "$(r guest/mihomo-config.yaml)")" = Auto-Fastest
chk "AI-Claude, AI-OpenAI, and AI-Google (no-SG) routing groups exist" test "$(yaml_get 'all(n in {g["name"] for g in d["proxy-groups"]} for n in ("AI-Claude","AI-OpenAI","AI-Google","AI-Safe-NoSG","US-Auto","JP-Auto","EU-Auto","TW-Auto","SG-Auto","HK-Auto"))' "$(r guest/mihomo-config.yaml)")" = True
chk "AI-Google excludes SG nodes" test "$(yaml_get '"SG" in [g for g in d["proxy-groups"] if g["name"]=="AI-Safe-NoSG"][0]["exclude-filter"] and "SG-Auto" not in [g for g in d["proxy-groups"] if g["name"]=="AI-Google-Auto"][0]["proxies"]' "$(r guest/mihomo-config.yaml)")" = True
chk "Auto-Fastest excludes HK and CN nodes (including HK01/CN_02 style names)" python3 - "$(r guest/mihomo-config.yaml)" <<'PY'
import re, sys, yaml
with open(sys.argv[1]) as f:
    d = yaml.safe_load(f)
af = [g for g in d["proxy-groups"] if g["name"] == "Auto-Fastest"][0]["exclude-filter"]
nsg = [g for g in d["proxy-groups"] if g["name"] == "AI-Safe-NoSG"][0]["exclude-filter"]
for pat in (af, nsg):
    for bad in ("HK01", "HK_02", "Hong Kong 1", "🇭🇰香港01", "CN_02", "CN01"):
        assert re.search(pat, bad), f"{bad!r} bypassed {pat!r}"
    for ok in ("THINK-01", "SYNC-US", "🇯🇵日本高速01|BGP|CTCUCM"):
        assert not re.search(pat, ok), f"{ok!r} falsely excluded by {pat!r}"
for bad_sg in ("SG01", "SG_03", "SGP-1", "🇺🇸美国05|流媒体|0.1x", "🇺🇸美国高速03|CTCU|0.1x"):
    assert re.search(nsg, bad_sg), f"{bad_sg!r} bypassed AI-Safe-NoSG"
PY
chk "AI-Google-Auto routes solely via AI-Safe-NoSG and excludes streaming-unlock/CTCU CN-flagged pools" test "$(yaml_get '[g for g in d["proxy-groups"] if g["name"]=="AI-Google-Auto"][0]["proxies"]==["AI-Safe-NoSG"] and all(t in [g for g in d["proxy-groups"] if g["name"]=="AI-Safe-NoSG"][0]["exclude-filter"] for t in ("流媒体","CTCU","SG","HK","CN"))' "$(r guest/mihomo-config.yaml)")" = True
chk "all Google AI, OAuth, cloudcode-pa, aicode, googleapis.com, and google.com surfaces route to AI-Google while gstatic stays on EXIT" python3 - "$(r guest/mihomo-config.yaml)" <<'PY'
import sys, yaml
with open(sys.argv[1]) as f:
    d = yaml.safe_load(f)
rules = [r.split(",") for r in d["rules"]]
def match(host):
    h = host.lower()
    for r in rules:
        t = r[0]
        if t == "DOMAIN" and h == r[1].lower():
            return r[2]
        if t == "DOMAIN-SUFFIX" and (h == r[1].lower() or h.endswith("." + r[1].lower())):
            return r[2]
        if t == "DOMAIN-KEYWORD" and r[1].lower() in h:
            return r[2]
        if t == "MATCH":
            return r[1]
    return None
for h in ("cloudcode-pa.googleapis.com", "daily-cloudcode-pa.googleapis.com", "aicode.googleapis.com",
          "jetski-webchannel.googleapis.com", "generativelanguage.googleapis.com", "oauth2.googleapis.com",
          "www.googleapis.com", "accounts.google.com", "notebooklm.google.com", "ai.google.dev", "antigravity.google"):
    assert match(h) == "AI-Google", f"{h} matched {match(h)!r}"
assert match("www.gstatic.com") == "EXIT", f"www.gstatic.com matched {match('www.gstatic.com')!r}"
assert match("youtube.com") == "EXIT", f"youtube.com matched {match('youtube.com')!r}"
assert match("youtu.be") == "EXIT", f"youtu.be matched {match('youtu.be')!r}"
PY
chk "Apple Maps China / Find My / AutoNavi domains route via cn-direct-safe after private-CIDR guards while general/AI/iCloud stay proxied" python3 - "$(r guest/mihomo-config.yaml)" <<'PY'
import re, sys, yaml
with open(sys.argv[1]) as f:
    d = yaml.safe_load(f)
raw_rules = d["rules"]
priv_idx = raw_rules.index("IP-CIDR,169.254.0.0/16,REJECT,no-resolve")
match_idx = raw_rules.index("MATCH,EXIT")
for rule_line in (
    "SUB-RULE,(DOMAIN-SUFFIX,ls.apple.com),cn-direct-safe",
    "SUB-RULE,(DOMAIN,gs-loc.apple.com),cn-direct-safe",
    "SUB-RULE,(DOMAIN,gs-loc-cn.apple.com),cn-direct-safe",
    "SUB-RULE,(DOMAIN-SUFFIX,apple-mapkit.com),cn-direct-safe",
    "SUB-RULE,(DOMAIN,maps.apple.com),cn-direct-safe",
    "SUB-RULE,(DOMAIN-SUFFIX,autonavi.com),cn-direct-safe",
    "SUB-RULE,(DOMAIN-SUFFIX,amap.com),cn-direct-safe",
):
    idx = raw_rules.index(rule_line)
    assert priv_idx < idx < match_idx, f"{rule_line} at {idx} outside ({priv_idx}, {match_idx})"
def parse_rule(line):
    m = re.match(r"^SUB-RULE,\((DOMAIN(?:-SUFFIX)?),([^,]+)\),cn-direct-safe$", line)
    if m:
        return [m.group(1), m.group(2), "DIRECT"]
    return line.split(",")
rules = [parse_rule(r) for r in raw_rules]
def match(host):
    h = host.lower()
    for r in rules:
        t = r[0]
        if t == "DOMAIN" and h == r[1].lower():
            return r[2]
        if t == "DOMAIN-SUFFIX" and (h == r[1].lower() or h.endswith("." + r[1].lower())):
            return r[2]
        if t == "DOMAIN-KEYWORD" and r[1].lower() in h:
            return r[2]
        if t == "MATCH":
            return r[1]
    return None
for h in (
    "gspe1-ssl.ls.apple.com",
    "gspe35-ssl.ls.apple.com",
    "gspe19-cn-ssl.ls.apple.com",
    "gspe11-2-cn-ssl.ls.apple.com",
    "gspe79-cn-ssl.ls.apple.com",
    "gsp10-ssl-cn.ls.apple.com",
    "gs-loc.apple.com",
    "gs-loc-cn.apple.com",
    "cdn.apple-mapkit.com",
    "maps.apple.com",
    "dispatcher.is.autonavi.com",
    "shift.is.autonavi.com",
    "restapi.amap.com",
):
    assert match(h) == "DIRECT", f"{h} matched {match(h)!r}"
for h, want in (
    ("api.anthropic.com", "AI-Claude"),
    ("api.openai.com", "AI-OpenAI"),
    ("generativelanguage.googleapis.com", "AI-Google"),
    ("fmipmobile.icloud.com", "EXIT"),
    ("fmfmobile.icloud.com", "EXIT"),
    ("www.cloudflare.com", "EXIT"),
    ("1.1.1.1", "EXIT"),
):
    assert match(h) == want, f"{h} matched {match(h)!r}, want {want!r}"
PY
chk "Chinese apps & .cn route via DNS-rebinding-safe cn-direct-safe with 1-to-1 CN DoH while AI/TikTok/overseas cloud stay proxied" python3 - "$(r guest/mihomo-config.yaml)" <<'PY'
import re, sys, yaml
with open(sys.argv[1]) as f:
    d = yaml.safe_load(f)
raw_rules = d["rules"]
cn_doh = ["https://223.5.5.5/dns-query", "https://120.53.53.53/dns-query"]
ns_pol = d["dns"]["nameserver-policy"]
fake_filter = set(d["dns"]["fake-ip-filter"])

# 0. sub-rules.cn-direct-safe enforces resolved private/loopback/LAN/CGNAT/fake-IP REJECT before MATCH,DIRECT
sub = (d.get("sub-rules") or {}).get("cn-direct-safe")
assert isinstance(sub, list), f"missing sub-rules.cn-direct-safe: {d.get('sub-rules')!r}"
for req_rej in (
    "IP-CIDR,0.0.0.0/8,REJECT",
    "IP-CIDR,127.0.0.0/8,REJECT",
    "IP-CIDR,10.0.0.0/8,REJECT",
    "IP-CIDR,172.16.0.0/12,REJECT",
    "IP-CIDR,192.168.0.0/16,REJECT",
    "IP-CIDR,100.64.0.0/10,REJECT",
    "IP-CIDR,169.254.0.0/16,REJECT",
    "IP-CIDR,198.18.0.0/15,REJECT",
    "IP-CIDR,224.0.0.0/4,REJECT",
    "IP-CIDR,240.0.0.0/4,REJECT",
):
    assert req_rej in sub and "no-resolve" not in req_rej, f"missing resolved guard {req_rej} in cn-direct-safe"
assert sub[-1] == "MATCH,DIRECT", sub

# 1. Offline-deterministic: no GeoIP/GeoSite rules; no raw domain DIRECT rules bypassing cn-direct-safe; no duplicate rules
assert len(raw_rules) == len(set(raw_rules)), "duplicate rule in rules"
parsed_rules = []
for i, raw in enumerate(raw_rules):
    m = re.match(r"^SUB-RULE,\((DOMAIN(?:-SUFFIX)?),([^,]+)\),cn-direct-safe$", raw)
    if m:
        parsed_rules.append([m.group(1), m.group(2), "DIRECT", True])
    else:
        parts = raw.split(",")
        assert parts[0] not in ("GEOIP", "GEOSITE"), f"external GeoDB rule forbidden: {parts}"
        if parts[0] in ("DOMAIN", "DOMAIN-SUFFIX"):
            assert parts[2] != "DIRECT", f"raw domain DIRECT rule bypasses cn-direct-safe: {raw}"
        parsed_rules.append(parts + [False])

# 2. Ordering & 1-to-1 cn-direct-safe <-> domestic CN DoH nameserver-policy sync
priv_idx = raw_rules.index("IP-CIDR,169.254.0.0/16,REJECT,no-resolve")
ai_end_idx = raw_rules.index("DOMAIN-SUFFIX,githubassets.com,AI-Safe")
match_idx = raw_rules.index("MATCH,EXIT")
assert priv_idx < ai_end_idx < match_idx
for i, r in enumerate(parsed_rules):
    if r[-1] is True:
        assert ai_end_idx < i < match_idx, f"cn-direct-safe rule {r} out of order (idx={i})"
        pol_key = r[1] if r[0] == "DOMAIN" else "+." + r[1]
        assert ns_pol.get(pol_key) == cn_doh, f"missing/mismatched nameserver-policy for {pol_key!r}: {ns_pol.get(pol_key)!r}"
assert not any(k in fake_filter for k in ("+.goofish.com", "+.taobao.com", "+.cn")), "CN domains must stay on fake-ip"

def match_rule(host):
    h = host.lower()
    for r in parsed_rules:
        t = r[0]
        if t == "DOMAIN" and h == r[1].lower():
            return r[2]
        if t == "DOMAIN-SUFFIX" and (h == r[1].lower() or h.endswith("." + r[1].lower())):
            return r[2]
        if t == "DOMAIN-KEYWORD" and r[1].lower() in h:
            return r[2]
        if t == "MATCH":
            return r[1]
    return None

def match_ns(host):
    h = host.lower()
    for k, v in ns_pol.items():
        kl = k.lower()
        if kl.startswith("+."):
            suf = kl[2:]
            if h == suf or h.endswith("." + suf):
                return v
        elif h == kl:
            return v
    return None

# 3. Major Chinese apps + mainland COS + .cn MUST route DIRECT and resolve via domestic CN DoH
for h in (
    "www.goofish.com", "h5api.m.goofish.com", "acs.m.goofish.com", "idlefish.com", "xianyu.mobi",
    "g.alicdn.com", "slsrole.alicdn.com", "m.taobao.com", "amdc.m.taobao.com", "tmall.com",
    "zconfig.alibabausercontent.com", "amdc-sibling.alipay.com.cn", "qr.alipay.com",
    "bucket.oss-cn-hangzhou.aliyuncs.com", "proj.cn-shanghai.log.aliyuncs.com", "dashscope.aliyuncs.com",
    "tbcdn.cn", "cainiao.com", "ele.me", "quark.cn",
    "m.dianping.com", "dpfile.com", "i.meituan.com", "sankuai.com",
    "szextshort.weixin.qq.com", "res.wx.qq.com", "servicewechat.com", "tenpay.com",
    "wechat.com", "www.wechat.com", "long.wechat.com", "short.wechat.com",
    "szshort.wechat.com", "szlong.wechat.com", "weixin.com",
    "qpic.cn", "gtimg.cn", "gtimg.com", "bucket.cos.ap-guangzhou.myqcloud.com",
    "www.xiaohongshu.com", "sns-webpic-qc.xhscdn.com",
    "m.jd.com", "img10.360buyimg.com", "mobile.yangkeduo.com", "pinduoduo.com", "www.dewu.com",
    "www.douyin.com", "p3-pc-sign.douyinpic.com", "v26-web.douyinvod.com", "aweme.snssdk.com",
    "feishu.cn", "www.toutiao.com",
    "www.bilibili.com", "upos-sz-mirrorcos.bilivideo.com", "i0.hdslb.com",
    "music.163.com", "www.kuaishou.com", "m.weibo.cn", "www.zhihu.com", "www.baidu.com",
    "kyfw.12306.cn", "m.ctrip.com", "common.didichuxing.com", "www.icbc.com.cn",
):
    assert match_rule(h) == "DIRECT", f"{h} matched {match_rule(h)!r}, want DIRECT"
    assert match_ns(h) == cn_doh, f"{h} nameserver-policy={match_ns(h)!r}, want CN DoH"

# 4. International services & overseas counterparts MUST stay proxied with zero CN DNS leaks
for h, want in (
    ("www.tiktok.com", "EXIT"),
    ("api16-normal-c-useast1a.tiktokv.com", "EXIT"),
    ("p16-sign-sg.tiktokcdn.com", "EXIT"),
    ("www.capcut.com", "EXIT"),
    ("www.larksuite.com", "EXIT"),
    ("www.rednote.com", "EXIT"),
    ("www.poizon.com", "EXIT"),
    ("www.didiglobal.com", "EXIT"),
    ("dashscope-intl.aliyuncs.com", "EXIT"),
    ("oss-us-west-1.aliyuncs.com", "EXIT"),
    ("bucket.cos.ap-singapore.myqcloud.com", "EXIT"),
    ("bucket.cos.na-siliconvalley.myqcloud.com", "EXIT"),
    ("www.google.com", "AI-Google"),
    ("generativelanguage.googleapis.com", "AI-Google"),
    ("api.openai.com", "AI-OpenAI"),
    ("chatgpt.com", "AI-OpenAI"),
    ("api.anthropic.com", "AI-Claude"),
    ("claude.ai", "AI-Claude"),
    ("www.youtube.com", "EXIT"),
    ("x.com", "EXIT"),
    ("api.x.com", "EXIT"),
    ("api.github.com", "AI-Safe"),
    ("api.telegram.org", "EXIT"),
    ("discord.gg", "EXIT"),
    ("www.instagram.com", "EXIT"),
):
    assert match_rule(h) == want, f"{h} matched {match_rule(h)!r}, want {want!r}"
    assert match_ns(h) is None, f"{h} leaked into CN nameserver-policy: {match_ns(h)!r}"
PY
chk "offline Mainland China IPv4 CIDR rule-provider (cn_ip) is strictly CN-only, no-resolve before MATCH,EXIT, and WeChat MMTLS skips sniffer" python3 - "$(r guest/mihomo-config.yaml)" "$KIT_SRC/guest/rules/cn-ip.txt" <<'PY'
import ipaddress, sys, yaml

with open(sys.argv[1]) as f:
    d = yaml.safe_load(f)

# 1. Offline file rule-provider (zero network fetch at boot)
rp = (d.get("rule-providers") or {}).get("cn_ip")
assert isinstance(rp, dict), f"missing cn_ip rule-provider: {d.get('rule-providers')!r}"
assert rp.get("type") == "file", rp
assert rp.get("behavior") == "ipcidr", rp
assert rp.get("format") == "text", rp
assert rp.get("path") == "./rules/cn-ip.txt", rp
assert "url" not in rp, f"cn_ip must be 100% offline (no url): {rp}"

# 2. RULE-SET,cn_ip,DIRECT,no-resolve immediately before MATCH,EXIT (after private REJECT & AI/domain rules)
raw_rules = d["rules"]
priv_idx = raw_rules.index("IP-CIDR,169.254.0.0/16,REJECT,no-resolve")
match_idx = raw_rules.index("MATCH,EXIT")
cn_ip_idx = raw_rules.index("RULE-SET,cn_ip,DIRECT,no-resolve")
assert priv_idx < cn_ip_idx == match_idx - 1, f"cn_ip rule out of position: {cn_ip_idx} vs match {match_idx}"

# 3. Sniffer skips WeChat binary MMTLS domains while staying enabled for other fake-IP flows
sn = d["sniffer"]
assert sn.get("enable") is True and sn.get("override-destination") is True, sn
skip = set(sn.get("skip-domain") or [])
for pat in ("+.weixin.qq.com", "+.wechat.com", "+.weixin.com"):
    assert pat in skip, f"missing {pat!r} in sniffer.skip-domain: {skip!r}"

# 4. Strict audit of static APNIC Mainland China CIDR file
nets = []
seen = set()
with open(sys.argv[2]) as f:
    for lineno, raw in enumerate(f, 1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        net = ipaddress.IPv4Network(line, strict=True)
        assert line not in seen, f"duplicate CIDR {line} at line {lineno}"
        assert net.is_global, f"non-global CIDR {net} at line {lineno}"
        seen.add(line)
        nets.append(net)
assert 3000 <= len(nets) <= 12000, f"unexpected cn_ip CIDR count: {len(nets)}"

# Zero overlap with private/reserved/CGNAT/fake-ip or overseas DNS/CDN/messaging/cloud blocks
forbidden = [
    "0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16",
    "172.16.0.0/12", "192.0.0.0/24", "192.0.2.0/24", "192.168.0.0/16",
    "198.18.0.0/15", "198.51.100.0/24", "203.0.113.0/24", "224.0.0.0/4", "240.0.0.0/4",
    "1.1.1.1", "1.0.0.1", "8.8.8.8", "8.8.4.4", "9.9.9.9",
    "49.51.0.0/16",
    "104.16.0.0/12", "172.64.0.0/13", "198.41.192.0/18", "162.159.0.0/16",
    "149.154.160.0/20", "91.108.4.0/22", "91.108.56.0/22",
    "157.240.0.0/16", "31.13.64.0/18", "179.60.192.0/22",
    "142.250.0.0/15", "172.217.0.0/16", "17.0.0.0/8",
]
for fstr in forbidden:
    fn = ipaddress.IPv4Network(fstr, strict=False)
    for cn in nets:
        assert not cn.overlaps(fn), f"cn_ip {cn} overlaps forbidden {fn}"

# Key Mainland China WeChat HTTP-DNS, Telecom/Unicom MMTLS, and CN DoH IPs must match
for ip_str in ("182.254.116.116", "119.147.19.76", "157.148.62.239", "101.91.0.1", "183.3.226.35", "223.5.5.5", "120.53.53.53"):
    addr = ipaddress.IPv4Address(ip_str)
    assert any(addr in cn for cn in nets), f"expected CN IP {ip_str} missing from cn-ip.txt"
PY
chk "no proxy-group uses type fallback (glues to a slow node until hard death)" test "$(yaml_get 'all(g["type"] != "fallback" for g in d["proxy-groups"])' "$(r guest/mihomo-config.yaml)")" = True
chk "every auto group is url-test with tight bounds (interval<=180, tolerance<=250, timeout<=3000)" test "$(yaml_get 'all(g["type"]=="url-test" and g.get("interval",9999)<=180 and g.get("tolerance",9999)<=250 and g.get("timeout",9999)<=3000 for g in d["proxy-groups"] if g["name"]=="Auto-Fastest" or g["name"].endswith("-Auto") or g["name"].startswith("AI-") and g["name"].endswith("-Auto"))' "$(r guest/mihomo-config.yaml)")" = True
chk "Auto-Fastest keeps latency fresh before traffic bursts (lazy: false)" test "$(yaml_get '[g for g in d["proxy-groups"] if g["name"]=="Auto-Fastest"][0].get("lazy")' "$(r guest/mihomo-config.yaml)")" = False
chk "provider & group health-checks use gstatic (no Cloudflare WAF 403 false-deadouts), banner filter, and internal DoH avoids EXIT deadlock" python3 - "$(r guest/mihomo-config.yaml)" "$T/repo/guest/gw-ctl" <<'PY'
import re, sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
gw_ctl_src = open(sys.argv[2]).read()
prov = d["proxy-providers"]["subscription"]
hc = prov["health-check"]
assert hc["lazy"] is False and hc["url"] == "https://www.gstatic.com/generate_204", hc
assert hc.get("interval", 999) <= 60 and hc.get("timeout", 9999) <= 3000 and hc.get("expected-status") == "204", hc
assert "剩余" in (prov.get("exclude-filter") or ""), prov.get("exclude-filter")
ov = prov.get("override") or {}
assert ov.get("udp") is True and "up" not in ov and "down" not in ov, ov
assert d["profile"]["store-fake-ip"] is True, d["profile"]
assert d["unified-delay"] is False, d["unified-delay"]
assert d["sniffer"]["override-destination"] is True, d["sniffer"]
assert d["dns"]["prefer-h3"] is False, d["dns"]
groups_by_name = {g["name"]: g for g in d["proxy-groups"]}
for g in d["proxy-groups"]:
    if g.get("type") in ("url-test", "fallback"):
        assert g.get("url") == "https://www.gstatic.com/generate_204", (g["name"], g.get("url"))
assert "cp.cloudflare.com/generate_204" not in gw_ctl_src, "gw-ctl still warms with cp.cloudflare.com"
af = groups_by_name["Auto-Fastest"]
assert af.get("interval", 999) <= 60 and af.get("tolerance", 999) <= 250 and af.get("max-failed-times", 99) <= 2, af
assert "0\\.01x" in af["exclude-filter"], af["exclude-filter"]
eu_re = re.compile(groups_by_name["EU-Auto"]["filter"])
assert eu_re.search("🇮🇹意大利01") and eu_re.search("🇬🇧英国伦敦01"), "EU-Auto must match IT and UK"
for gn in ("AI-Safe-Auto", "AI-Safe-NoSG", "AI-Google-Auto", "US-Auto", "JP-Auto", "EU-Auto", "AI-Claude-Auto", "AI-OpenAI-Auto"):
    g = groups_by_name[gn]
    assert g.get("interval", 999) <= 60 and g.get("tolerance", 999) <= 250 and g.get("timeout", 9999) <= 3000, g
assert "global-client-fingerprint" not in d
assert "AND,((IN-TYPE,INNER),(IP-CIDR,223.5.5.5/32,no-resolve)),DIRECT" in d["rules"]
assert "AND,((IN-TYPE,INNER),(IP-CIDR,120.53.53.53/32,no-resolve)),DIRECT" in d["rules"]
PY
chk "the watchdog gets the same secret" grep -qxF "GW_WATCH_FO_SECRET=$SEC" "$(r guest/gw-watch.env)"
chk "the firewall settings are the verified ones (the stress lab's, with your addresses)" test "$(body_hash <(sed -E 's#^(define HOME_LAN[[:space:]]*=[[:space:]]*).*#\1192.168.1.0/24#; s#^(define MINI_TS_IP[[:space:]]*=[[:space:]]*).*#\1100.64.0.99#' "$(r guest/nftables.conf)"))" = e0d612b47d371fac0cc0b27ff848af03f5881cfeb9f7c59afa33f992fec3bf19
chk "the firewall holds the home network" grep -qF 'define HOME_LAN    = 192.168.1.0/24' "$(r guest/nftables.conf)"
chk "the firewall uses the placeholder for the Mac's tailnet address until it is known" grep -qF 'define MINI_TS_IP  = 100.64.0.99' "$(r guest/nftables.conf)"
chk "and the dry run says so" out_has "placeholder 100.64.0.99"
chk "the ruleset is in the stage too" file_has "chain output" "$(r guest/nft-gateway.nft)"
chk "the VM file is for the desk: Apple kernel vzNAT (no socket_vmnet)" file_has "- vzNAT: true" "$(r lima-gw.yaml)"
chk "hypervisor hostLoopback isolation is enabled" file_has "hostLoopback: false" "$(r lima-gw.yaml)"
chk "the system image is pinned by its checksum" file_has "digest: sha256:8eb876c2ccc4b6ff89e4a65d511815923b285e04503ba465809bf587f763da24" "$(r lima-gw.yaml)"
chk "the VM shares nothing of the Mac" grep -qF 'plain: true' "$(r lima-gw.yaml)"
chk "Lima's network list names the wired port" file_has "interface: en0" "$(r networks.yaml)"
chk "Lima's network list is for the service account" file_has "group: vmhost" "$(r networks.yaml)"
chk "the canary file has placeholders (no address known yet)" file_has "100.x.y.z" "$(r mac-gw-canary.plist)"
chk "link-watch is set for en0" file_has "<string>en0</string>" "$(r link-watch.plist)"
chk "every rendered plist is valid" bash -c 'plutil -lint "$1"/rendered/*.plist >/dev/null 2>&1' _ "$T/repo"
chk "no SSH key in a dry run" file_lacks "ssh-ed25519" "$(r guest/authorized_keys)"
if [[ -x $REAL_LIMACTL ]]; then chk "Lima itself validates the VM file (desk)" lima_validates "$(r lima-gw.yaml)" "$(r networks.yaml)"; fi
# The plan the dry run prints: zero zig/rustup/socket_vmnet on desk-wifi!
chk "default install does NOT install zig or rustup" out_lacks "brew install -q zig"
chk "default desk-wifi install does NOT clone socket_vmnet" out_lacks "git clone -q https://github.com/lima-vm/socket_vmnet"
for p in "tailscaled install-system-daemon" "tailscale up" \
         "dseditgroup -o create vmhost" \
         "limactl --tty=false create" "limactl --tty=false start gw" "stream /Users/vmhost/meg-staging/guest" "provision.sh" \
         "tailscale up --advertise-exit-node --hostname=exit-gateway" \
         "launchctl bootstrap system /Library/LaunchDaemons/io.lima-vm.daemon.gw.plist" \
         "launchctl bootstrap system /Library/LaunchDaemons/com.mac-exit-gateway.link-watch.plist" \
         "pmset -a sleep 0" ; do
  chk "the plan shows: $p" out_has "$p"
done
chk "the plan does NOT invoke root limactl autostart enable (forbidden in Lima 2.3.2)" out_lacks "limactl autostart enable"
chk "the plan does not start the canary on Wi-Fi" out_lacks "bootstrap system /Library/LaunchDaemons/com.mac-exit-gateway.canary.plist"
chk "and says why" out_has "canary is not started yet"
chk "no sign-in happens in a dry run" out_lacks "Sign-in link"

section "2b. setup.sh --dry-run for wired Ethernet (answers kept from .env)"
rm -f "$T/stdin"
kit setup.sh --dry-run --stage wired-ethernet
chk "exit 0" rc_is 0
chk "did not ask again" out_has "Your answers are kept from .env"
chk "changed the stage in .env" env_has "STAGE=wired-ethernet"
chk "the VM file is for the cable: bridged, with the fixed MAC" file_has "52:55:55:03:0a:11" "$(r lima-gw.yaml)"
chk "bridged network" file_has "- lima: bridged" "$(r lima-gw.yaml)"
chk "wired-ethernet plan installs socket_vmnet" out_has "git clone -q https://github.com/lima-vm/socket_vmnet"
chk "still no change at all" clean
if [[ -x $REAL_LIMACTL ]]; then chk "Lima itself validates the VM file (cable)" lima_validates "$(r lima-gw.yaml)" "$(r networks.yaml)"; fi

# Optional external overlay (~/.config/mac-exit-gateway) hook test
mkdir -p "$T/home/.config/mac-exit-gateway"
chmod 700 "$T/home/.config/mac-exit-gateway"
cat > "$T/home/.config/mac-exit-gateway/custom-proxies.yaml" <<'EOF'
# [dns-policy]
"+.custom-direct.example": *cn_doh
# [proxies]
- {name: custom-node, type: socks5, server: 203.0.113.55, port: 1080}
# [provider-override]
up: "50 Mbps"
down: "200 Mbps"
# [proxy-groups]
- name: My-Custom-Group
  type: select
  proxies:
    - My-Custom-Priority
    - EU-Auto
- name: My-Custom-Priority
  type: fallback
  proxies:
    - EU-Auto
    - Auto-Fastest
  url: https://www.gstatic.com/generate_204
  interval: 45
  timeout: 3000
  lazy: false
# [rules]
  - DOMAIN-SUFFIX,custom-target.example,custom-node
# [rules-after-ai]
- DOMAIN-SUFFIX,example.com,My-Custom-Group
EOF
chmod 600 "$T/home/.config/mac-exit-gateway/custom-proxies.yaml"
printf 'GW_WATCH_FAILOVER=dry-run\n' > "$T/home/.config/mac-exit-gateway/gw-watch.env"
chmod 600 "$T/home/.config/mac-exit-gateway/gw-watch.env"
kit setup.sh --dry-run
chk "external overlay renders cleanly" rc_is 0
chk "external overlay produces valid YAML" yaml_ok "$(r guest/mihomo-config.yaml)"
chk "external overlay spliced custom proxy, provider-override, dns-policy, proxy-groups, and rules" python3 - "$(r guest/mihomo-config.yaml)" <<'PY'
import sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
assert d["proxies"][0]["name"] == "custom-node"
ov = d["proxy-providers"]["subscription"]["override"]
assert ov["up"] == "50 Mbps" and ov["down"] == "200 Mbps", ov
assert d["dns"]["nameserver-policy"]["+.custom-direct.example"] == ["https://223.5.5.5/dns-query", "https://120.53.53.53/dns-query"]
groups = {g["name"]: g for g in d["proxy-groups"]}
assert "My-Custom-Group" in groups and groups["My-Custom-Priority"]["type"] == "fallback"
r = d["rules"]
priv_idx = r.index("IP-CIDR,169.254.0.0/16,REJECT,no-resolve")
top_idx = r.index("DOMAIN-SUFFIX,custom-target.example,custom-node")
ai_idx = r.index("DOMAIN-SUFFIX,githubassets.com,AI-Safe")
after_ai_idx = r.index("DOMAIN-SUFFIX,example.com,My-Custom-Group")
direct_idx = r.index("SUB-RULE,(DOMAIN-SUFFIX,ls.apple.com),cn-direct-safe")
match_idx = r.index("MATCH,EXIT")
assert priv_idx < top_idx < ai_idx < after_ai_idx < direct_idx < match_idx
PY
chk "external overlay appended gw-watch.env" file_has "GW_WATCH_FAILOVER=dry-run" "$(r guest/gw-watch.env)"
chmod 644 "$T/home/.config/mac-exit-gateway/custom-proxies.yaml"
kit setup.sh --dry-run
chk "world-readable overlay is refused" rc_is 1
rm -rf "$T/home/.config/mac-exit-gateway"

section "2c. Wrong answers are refused, good ones accepted"
sandbox wizard
answers "http://plain.example/x" "https://x.example/a b" "${URL}${URL}" "$URL" "192.168.5.0/24" "10.0.0.0/7" "192.168.1.37/24" "7" "2"
kit setup.sh --dry-run
chk "exit 0" rc_is 0
chk "refused a link that is not https" out_has "not an https link"
chk "refused a link with a space in it" out_has "not an https link"
chk "refused a double-pasted link" out_has "pasted the link twice"
chk "took the good link" env_has "SUBSCRIPTION_URL=$URL"
chk "refused the range Lima needs inside the Mac" out_has "range is one this kit needs"
chk "refused something that is not a network" out_has "not a network like"
chk "turned a typed address into its network" env_has "HOME_LAN=192.168.1.0/24"
chk "refused a stage that does not exist" out_has "Type 1 or 2"
chk "took stage 2" env_has "STAGE=wired-ethernet"
chk "nothing changed" clean
# --ask: the three questions again, with the old answers as what Return keeps.
answers "" "" ""
kit setup.sh --dry-run --ask
chk "--ask with Return three times keeps every answer" rc_is 0
chk "the link is kept" env_has "SUBSCRIPTION_URL=$URL"
chk "the network is kept" env_has "HOME_LAN=192.168.1.0/24"
chk "the stage is kept" env_has "STAGE=wired-ethernet"
answers "https://new.example/other" "10.9.0.0/16" "1"
kit setup.sh --dry-run --ask
chk "--ask takes a new link" env_has "SUBSCRIPTION_URL=https://new.example/other"
chk "--ask takes a new network" env_has "HOME_LAN=10.9.0.0/16"
chk "--ask takes a new stage" env_has "STAGE=desk-wifi"
chk "still nothing changed" clean
sandbox vpn
: > "$T/sim/vpn_default"
answers "https://vpn.example/sub"
kit setup.sh --dry-run
chk "a VPN default route: the network is asked for, not guessed" out_has "Home network:"
sandbox vpn
: > "$T/sim/vpn_default"
answers "https://vpn.example/sub" "10.1.0.0/16" ""
kit setup.sh --dry-run
chk "the typed network is taken" env_has "HOME_LAN=10.1.0.0/16"
sandbox closed
kit setup.sh --dry-run
chk "no input at all: stops with a way out, changes nothing" rc_is 1
chk "says why" out_has "no answer came in"
chk "wrote no .env" test ! -e "$T/repo/.env"
chk "nothing changed" clean
sandbox badsecret
printf 'SUBSCRIPTION_URL=%s\nHOME_LAN=192.168.1.0/24\nSTAGE=desk-wifi\nCONTROLLER_SECRET=not-a-secret\n' "$URL" > "$T/repo/.env"
kit setup.sh --dry-run
chk "a damaged secret in .env is replaced by a fresh one" env_has "CONTROLLER_SECRET=$SEC"

section "2d. setup.sh for real (desk, Wi-Fi): every command, in its order"
sandbox live
installed
health_json healthy "$T/sim/health.json"
answers "$URL" "" ""
kit setup.sh --yes
chk "exit 0" rc_is 0
chk "no real tool was handed a system path" guarded
chk "the link and the secret are never printed or passed to a command" not_leaks
chk "the VM is there, running, provisioned, on the tailnet" test -f "$T/sim/vm" -a -f "$T/sim/vm_running" -a -f "$T/sim/provisioned" -a -f "$T/sim/vm_ts_up"
chk "this Mac is on the tailnet" test -f "$T/sim/host_ts_up"
chk "subscription preflight printed live country summary" out_has "Found 3 nodes: 1 US, 1 JP, 1 EU"
chk "prebuilt watchdog binary was staged without invoking cargo" test -x "$T/sim/staged/gw-watch"
chk "cargo was NOT invoked during default install" log_lacks "cargo"
chk "the VM's boot daemon file was installed" file_has "/Users/vmhost/.lima" "$T/sim/plists/io.lima-vm.daemon.gw.plist"
chk "link-watch's daemon file was installed" file_has "<string>en0</string>" "$T/sim/plists/com.mac-exit-gateway.link-watch.plist"
chk "the private staging folder was removed again" test ! -e "$T/sim/meg-staging"
chk "root's key was made for the canary" test -f "$T/sim/root_key"
chk "only the public half went into the VM, usable from the home LAN only" file_has 'from="192.168.1.0/24",restrict ssh-ed25519 AAAASTUBPUBKEY' "$T/sim/staged/authorized_keys"
chk "the staged tree has no secret in a readable file: mihomo config is 600" mode_is 600 "$T/sim/staged/mihomo-config.yaml"
chk "tar stream produced zero AppleDouble files in staged guest tree" bash -c '[[ -z $(find "$1/sim/staged" -name "._*") ]]' _ "$T"
chk "as_vmhost resets cwd and TMPDIR to /tmp (prevents GNU rsync/getcwd errno 13)" log_has "/usr/bin/env${L}-C${L}/tmp${L}TMPDIR=/tmp"
chk "setup.sh never invokes limactl autostart enable as root" log_lacks "limactl${L}autostart${L}enable"
chk "setup.sh never uses limactl copy -r (rsync)" log_lacks "limactl${L}--tty=false${L}copy${L}-r"
chk "gw-watch.service is paused around interactive Tailscale login and restarted after" log_order \
  "vm${L}systemctl${L}stop${L}gw-watch.service" "vm${L}tailscale${L}up${L}--advertise-exit-node" "vm${L}systemctl${L}start${L}gw-watch.service"
chk "wait_daemon_unloaded polls launchctl print between bootout and bootstrap" log_order \
  "launchctl${L}bootout${L}system/io.lima-vm.daemon.gw" "launchctl${L}print${L}system/io.lima-vm.daemon.gw" "launchctl${L}bootstrap${L}system${L}/Library/LaunchDaemons/io.lima-vm.daemon.gw.plist"
chk ".env has this Mac's tailnet address" env_has "MINI_TS_IP=100.64.1.2"
chk ".env has the gateway's tailnet address" env_has "GW_TS_IP=100.101.102.103"
chk ".env remembers that it made the account" env_has "CREATED_VMHOST=1"
chk "on Wi-Fi there is no LAN address yet" env_lacks "GW_LAN_IP"
chk "the canary file now knows the gateway's tailnet address" file_has "<string>100.101.102.103</string>" "$(r mac-gw-canary.plist)"
chk "the canary was not started on Wi-Fi" log_lacks "bootstrap${L}system${L}/Library/LaunchDaemons/com.mac-exit-gateway.canary.plist"
chk "two sign-ins happened: this Mac, then the gateway" out_has "stubmac000000000000"
chk "the gateway's sign-in link was shown" out_has "stubgateway000000"
chk "the friend is told to approve the exit node and disable key expiry" out_has "Disable key expiry"
chk "the admin console was opened" log_has "open${L}https://login.tailscale.com/admin/machines"
chk "the check at the end was green" out_has "All green"
chk "no argument sent into the VM contains a space" bash -c '! grep "^vm" "$1" | grep -q "\\\\"' _ "$T/stub.log"
chk "the commands ran in this order" log_order \
  "sudo -v" "tailscaled${L}install-system-daemon" "tailscale${L}up" "sudo${L}dseditgroup${L}-o${L}create${L}vmhost" \
  "sudo${L}dscl${L}.${L}-create${L}/Users/vmhost" \
  "limactl${L}--tty=false${L}validate" "limactl${L}--tty=false${L}create${L}--name${L}gw" "limactl${L}--tty=false${L}start${L}gw" \
  "vm${L}tar${L}--no-same-owner" "vm${L}bash${L}/var/tmp/meg/guest/provision.sh" "vm${L}tailscale${L}up${L}--advertise-exit-node" \
  "limactl${L}--tty=false${L}stop${L}gw" \
  "launchctl${L}bootstrap${L}system${L}/Library/LaunchDaemons/io.lima-vm.daemon.gw.plist" \
  "launchctl${L}bootstrap${L}system${L}/Library/LaunchDaemons/com.mac-exit-gateway.link-watch.plist" "pmset${L}-a"
chk "the gateway was staged into the VM before its installer ran" log_order "vm${L}tar${L}--no-same-owner" "vm${L}bash${L}/var/tmp/meg/guest/provision.sh"
chk "the VM was logged into Tailscale after the installer" log_order "vm${L}bash${L}/var/tmp/meg/guest/provision.sh" "vm${L}tailscale${L}up"
chk "the group is made before its number is read (a missing group must not stop the install)" log_order "sudo${L}dseditgroup${L}-o${L}create${L}vmhost" "sudo${L}dscl${L}.${L}-create${L}/Users/vmhost${L}PrimaryGroupID${L}504"
chk "nothing from the private rendered/ folder is handed to vmhost (it could not read it)" bash -c '! grep " -u vmhost" "$1" | grep -q "/rendered/"' _ "$T/stub.log"
# A Mac that has the Tailscale app (the sandbox's stand-in for /Applications/Tailscale.app).
mkdir "$T/sim/Tailscale.app"
before=$(mut_size)
answers y n
kit setup.sh
chk "the installed Tailscale app is named" out_has "The Tailscale app is installed"
chk "answering no to it stops the install" rc_is 1
chk "and it says what to do" out_has "Quit the Tailscale app and run setup.sh again"
chk "nothing was changed by that" same_mut "$before"
kit setup.sh --yes
chk "--yes never installs a second Tailscale next to the app" rc_is 1
chk "and it says what to do" out_has "run setup.sh without --yes"
chk "nothing was changed by that" same_mut "$before"
rmdir "$T/sim/Tailscale.app"
sed -i '' '/^MINI_TS_IP=/d' "$T/repo/.env"
: > "$T/sim/host_no_ip"
before=$(mut_size)
kit setup.sh --yes
chk "a real install stops when this Mac's Tailscale address cannot be read" rc_is 1
chk "and says so" out_has "Tailscale address could not be read"
chk "before anything was changed" same_mut "$before"
rm -f "$T/sim/host_no_ip"
answers y y
kit setup.sh
chk "\"y\" at Install now? goes on (without --yes)" rc_is 0
answers "" ""
kit setup.sh
chk "Return takes the default there (yes)" rc_is 0

section "2e. setup.sh again: everything is there, nothing is made twice"
kit setup.sh --yes
chk "exit 0" rc_is 0
chk "the account is not made twice" log_count "sudo${L}dseditgroup${L}-o${L}create${L}vmhost" 1
chk "the VM is not made twice" log_count "limactl${L}--tty=false${L}create${L}--name${L}gw" 1
chk "this Mac signs in once" log_line_count "tailscale${L}up" 1
chk "the gateway signs in once, under its tailnet name" log_line_count "vm${L}tailscale${L}up${L}--advertise-exit-node${L}--hostname=exit-gateway" 1
chk "a gateway that has its name is not renamed" log_lacks "vm${L}tailscale${L}set"
chk "the key is made once" log_count "sudo${L}ssh-keygen${L}-q" 1
chk "it says the user exists" out_has "user vmhost exists"
chk "it says the VM exists" out_has "VM gw exists"
chk "it says the network is set" out_has "the VM's network is set (desk-wifi)"
# Stopped-VM resume regression test (Report 03: interrupted image download left VM Stopped)
rm -f "$T/sim/vm_running"
kit setup.sh --yes
chk "resuming a stopped VM starts it cleanly without a 10-minute hang" rc_is 0
chk "stopped VM resume message printed" out_has "Starting the stopped VM"
# A gateway that joined under Lima's own name (a kit before --hostname) gets its name.
echo lima-gw > "$T/sim/vm_ts_up"
kit verify.sh
chk "verify.sh notes a gateway under Lima's name" out_has "the gateway is named lima-gw in your tailnet"
kit setup.sh --yes
chk "setup.sh renames it without a new sign-in" log_line_count "vm${L}tailscale${L}set${L}--hostname=exit-gateway" 1
chk "no second sign-in for that" log_count "vm${L}tailscale${L}up" 1
# This Mac was signed in before and Tailscale is only stopped: `tailscale up` shows no link.
rm -f "$T/sim/host_ts_up"; : > "$T/sim/host_ts_signed_in"
kit setup.sh --yes
chk "Tailscale coming up without a sign-in link is a success" rc_is 0
rm -f "$T/sim/host_ts_signed_in"
# The installer inside the VM fails: the staged files (with the link) do not stay on the Mac.
: > "$T/sim/provision_fails"
kit setup.sh --yes
chk "a failed install inside the VM stops setup.sh" rc_is 1
chk "and the staged files with the link are deleted from the Mac on the way out" test ! -e "$T/sim/meg-staging"
rm -f "$T/sim/provision_fails"
kit setup.sh --stage
chk "--stage without a value is refused with a message" out_has "--stage needs desk-wifi or wired-ethernet"
# This Mac signed in to the tailnet anew, or a new Mac got the old .env: it has another address.
echo 100.101.5.6 > "$T/sim/host_ip"
kit setup.sh --yes
chk "this Mac's new Tailscale address replaces the one kept in .env" env_has "MINI_TS_IP=100.101.5.6"
chk "and the VM's firewall gets it" file_has "100.101.5.6" "$T/sim/mini_in_vm"
kit setup.sh --dry-run
chk "a dry run that cannot ask Tailscale keeps the address from .env" file_has "define MINI_TS_IP  = 100.101.5.6" "$(r guest/nftables.conf)"
rm -f "$T/sim/host_ip"

section "2f. setup.sh --stage wired-ethernet moves an existing gateway to the cable"
LOG_FROM=$(wc -l < "$T/stub.log" | tr -d ' ')
kit setup.sh --yes --stage wired-ethernet
chk "exit 0" rc_is 0
chk "Lima's sudoers file was installed for bridged mode" file_has "%vmhost" "$T/sim/sudoers"
chk "Lima's network list was installed for bridged mode" file_has "interface: en0" "$T/sim/networks.yaml"
chk ".env remembers that it made the socket_vmnet helper" env_has "INSTALLED_SOCKET_VMNET=1"
chk "the VM's file now has the bridged network with the fixed MAC" file_has "52:55:55:03:0a:11" "$T/sim/lima.yaml"
chk "the old file is kept" file_has "- vzNAT: true" "$T/sim/lima.yaml.before-switch"
chk ".env has the gateway's LAN address" env_has "GW_LAN_IP=192.168.1.50"
chk "the canary was started with both addresses" file_has "<string>192.168.1.50</string>" "$T/sim/plists/com.mac-exit-gateway.canary.plist"
chk "the canary was started with both addresses" file_has "<string>100.101.102.103</string>" "$T/sim/plists/com.mac-exit-gateway.canary.plist"
chk "the VM's host key went into root's list for SSH, under the gateway's name" count_in "exit-gateway ssh-ed25519 AAAASTUBHOSTKEY" "$T/sim/known_hosts" 1
chk "the canary daemon was loaded" log_has "launchctl${L}bootstrap${L}system${L}/Library/LaunchDaemons/com.mac-exit-gateway.canary.plist"
chk "and setup went on to the power settings (the Mac starts again after a power cut)" log_order "launchctl${L}bootstrap${L}system${L}/Library/LaunchDaemons/com.mac-exit-gateway.canary.plist" "pmset${L}-a"
LOG_FROM=0

section "2g. verify.sh"
before=$(mut_size)
kit verify.sh --dry-run
chk "dry run: exit 0" rc_is 0
chk "dry run: only the offline part" out_has "Offline result"
chk "dry run: changes nothing" same_mut "$before"
: > "$T/sim/ts_approved"
kit verify.sh
chk "healthy gateway: exit 0" rc_is 0
chk "all green" out_has "All green"
chk "the exit-node approval was seen" out_has "Tailscale approved the gateway as exit node"
chk "the subscription shows its nodes" out_has "your subscription is loaded (12 nodes"
chk "the firewall checks are there" out_has "3 chains with policy drop"
chk "a real request went through the gateway" out_has "the internet works through the gateway's exit node"
chk "zero IP leak confirmed" out_has "zero IP leak confirmed"
chk "Anthropic / Claude API geo-block check passed" out_has "Anthropic / Claude API reachable"
chk "OpenAI / Codex API geo-block check passed" out_has "OpenAI / Codex API reachable"
chk "Google / Gemini API geo-block check passed" out_has "Google / Gemini API reachable"
chk "verify only reads: no changing call" same_mut "$before"
echo 403 > "$T/sim/curl_ant"
kit verify.sh
chk "geo-blocked Anthropic (403) fails verify.sh" rc_is 1
chk "and names AI-Claude remediation" out_has "Anthropic / Claude appears geo-blocked"
rm -f "$T/sim/curl_ant"
: > "$T/sim/host_uses_exit"
kit verify.sh
chk "this Mac on its own exit node is a fault" rc_is 1
chk "and says why" out_has "does not use its own gateway as exit node"
rm -f "$T/sim/host_uses_exit"
health_json broken "$T/sim/health.json"
echo 000 > "$T/sim/curl_inet"
kit verify.sh
chk "a broken gateway: exit 1" rc_is 1
chk "the stopped service is named" out_has "[FAIL] tailscaled is active"
chk "the open firewall is named" out_has "[FAIL] the firewall is loaded and fail-closed"
chk "the missing nodes are named" out_has "[FAIL] no node loaded from your subscription"
chk "the missing internet is named" out_has "no internet through the gateway's exit node"
health_json healthy "$T/sim/health.json"
rm -f "$T/sim/curl_inet"
: > "$T/sim/filevault_on"
kit verify.sh
chk "FileVault on is a note, not a fault" rc_is 0
chk "and is explained" out_has "FileVault is on"
rm -f "$T/sim/filevault_on"
rm -f "$T/sim/vm_running"
kit verify.sh
chk "a stopped VM is a fault" rc_is 1
chk "and is named" out_has "[FAIL] the VM is running"
: > "$T/sim/vm_running"

section "2h. nodes.sh"
kit nodes.sh --dry-run
before=$(mut_size)
chk "dry run: exit 0" rc_is 0
kit nodes.sh --list
chk "lists the nodes" out_has "Tokyo 01"
chk "lists all of them" out_has "New York 03"
chk "and marks the one in use" out_has "1 * Tokyo 01"
chk "--list changes nothing" same_mut "$before"
answers "2"
kit nodes.sh
chk "picked node 2" log_has "vm${L}gw-ctl${L}select${L}2"
chk "and says so" out_has "The exit node is now: Osaka 02"
answers ""
kit nodes.sh
chk "Return keeps the node" out_has "Kept."
answers "x"
kit nodes.sh
chk "no number: refused" rc_is 1
kit nodes.sh country US
chk "nodes.sh country US switches to US-Auto" rc_is 0
chk "and prints US-Auto" out_has "The exit node is now: US-Auto"
kit nodes.sh auto
chk "nodes.sh auto switches to Auto-Fastest" rc_is 0
chk "and prints Auto-Fastest" out_has "The exit node is now: Auto-Fastest"
kit nodes.sh status
chk "in a new Terminal (sudo has no password yet) nodes.sh finds the running VM" rc_is 0
chk "nodes.sh status prints AI and country groups" out_has "AI-Claude"
kit nodes.sh dashboard --dry-run
chk "nodes.sh dashboard --dry-run exits 0" rc_is 0
answers "https://new-sub.example.invalid/clash"
kit nodes.sh set-sub
chk "nodes.sh set-sub swaps subscription without VM reboot" rc_is 0
chk "set-sub copies via scp backend (never GNU rsync)" log_has "limactl${L}--tty=false${L}copy${L}--backend=scp"
chk "set-sub updated .env" env_has "SUBSCRIPTION_URL=https://new-sub.example.invalid/clash"
chk "set-sub called gw-ctl apply-sub" log_has "vm${L}gw-ctl${L}apply-sub${L}/var/tmp/meg/mihomo-config.yaml"
kit nodes.sh reload --dry-run
chk "nodes.sh reload --dry-run exits 0" rc_is 0
kit nodes.sh reload
chk "nodes.sh reload hot-applies rendered mihomo-config.yaml without VM reboot" rc_is 0
chk "reload updated in-VM gw-ctl before apply-config" log_has "vm${L}install${L}-o${L}root${L}-g${L}root${L}-m${L}755${L}/var/tmp/meg/gw-ctl${L}/usr/local/bin/gw-ctl"
chk "reload copied offline cn-ip.txt via scp before apply-config" log_has "limactl${L}--tty=false${L}copy${L}--backend=scp${L}/Users/vmhost/meg-staging/cn-ip.txt${L}gw:/var/tmp/meg/cn-ip.txt"
chk "reload called gw-ctl apply-config" log_has "vm${L}gw-ctl${L}apply-config${L}/var/tmp/meg/mihomo-config.yaml"
rm -f "$T/sim/vm_running"
kit nodes.sh
chk "VM off: refused" rc_is 1
: > "$T/sim/vm_running"
rm -f "$T/stdin"

section "2h-bis. Regression tests: base64 preflight, partial VM recovery, lima_net_block"
# 1. subscription_preflight accepts base64 proxy lists natively and rejects HTML / empty / garbage
sandbox preflight
installed
: > "$T/sim/curl_sub_b64"
pre_out=$(env -i PATH="$T/bin" HOME="$T/home" TMPDIR="$T/tmp" T="$T" SIM="$T/sim" BIN="$T/bin" SUDOBIN="$T/sudobin" KIT="$T/repo" STUB_LOG="$T/stub.log" STUB_MUT="$T/stub-mut.log" GUARD_LOG="$T/guard.log" \
  /bin/bash -c 'source "$1/lib/common.sh"; subscription_preflight "$2"' _ "$T/repo" "$URL")
pre_rc=$?
chk "base64 subscription preflight succeeds (exit 0)" test "$pre_rc" = 0
chk "base64 subscription preflight reports native Mihomo count" grep -qF "OK:Subscription looks good (5 nodes, base64 format — Mihomo reads this natively)" <<< "$pre_out"
rm -f "$T/sim/curl_sub_b64"; : > "$T/sim/curl_sub_html"
pre_out=$(env -i PATH="$T/bin" HOME="$T/home" TMPDIR="$T/tmp" T="$T" SIM="$T/sim" BIN="$T/bin" SUDOBIN="$T/sudobin" KIT="$T/repo" STUB_LOG="$T/stub.log" STUB_MUT="$T/stub-mut.log" GUARD_LOG="$T/guard.log" \
  /bin/bash -c 'source "$1/lib/common.sh"; subscription_preflight "$2"' _ "$T/repo" "$URL")
pre_rc=$?
chk "HTML login page fails subscription preflight" test "$pre_rc" = 1
chk "HTML error message is clear" grep -qF "ERR:This link returned a web page (HTML)" <<< "$pre_out"
rm -f "$T/sim/curl_sub_html"; : > "$T/sim/curl_sub_empty"
pre_out=$(env -i PATH="$T/bin" HOME="$T/home" TMPDIR="$T/tmp" T="$T" SIM="$T/sim" BIN="$T/bin" SUDOBIN="$T/sudobin" KIT="$T/repo" STUB_LOG="$T/stub.log" STUB_MUT="$T/stub-mut.log" GUARD_LOG="$T/guard.log" \
  /bin/bash -c 'source "$1/lib/common.sh"; subscription_preflight "$2"' _ "$T/repo" "$URL")
pre_rc=$?
chk "empty response fails subscription preflight" test "$pre_rc" = 1
chk "empty response returns ERR" grep -qF "ERR:This link returned empty content" <<< "$pre_out"
rm -f "$T/sim/curl_sub_empty"; : > "$T/sim/curl_sub_garbage"
pre_out=$(env -i PATH="$T/bin" HOME="$T/home" TMPDIR="$T/tmp" T="$T" SIM="$T/sim" BIN="$T/bin" SUDOBIN="$T/sudobin" KIT="$T/repo" STUB_LOG="$T/stub.log" STUB_MUT="$T/stub-mut.log" GUARD_LOG="$T/guard.log" \
  /bin/bash -c 'source "$1/lib/common.sh"; subscription_preflight "$2"' _ "$T/repo" "$URL")
pre_rc=$?
chk "unrecognized response fails subscription preflight" test "$pre_rc" = 1
chk "unrecognized response returns ERR" grep -qF "ERR:This link did not return a recognized" <<< "$pre_out"
rm -f "$T/sim/curl_sub_garbage"

# 2. lima_net_block uses as_vmhost_q cat (never limactl cat) and handles indented YAML list items
printf 'vmType: vz\nnetworks:\n  - vzNAT: true\n    macAddress: "52:55:55:03:0a:11"\nmounts: []\n' > "$T/sim/lima.yaml"
rm -f "$T/sim/no_ticket"
net_out=$(env -i PATH="$T/bin" HOME="$T/home" TMPDIR="$T/tmp" T="$T" SIM="$T/sim" BIN="$T/bin" SUDOBIN="$T/sudobin" KIT="$T/repo" STUB_LOG="$T/stub.log" STUB_MUT="$T/stub-mut.log" GUARD_LOG="$T/guard.log" \
  /bin/bash -c 'source "$1/lib/common.sh"; lima_net_block' _ "$T/repo")
chk "lima_net_block parses indented list items via as_vmhost_q cat" bash -c 'grep -qF -- "- vzNAT: true" <<< "$1" && grep -qF "macAddress:" <<< "$1" && ! grep -qF "mounts:" <<< "$1"' _ "$net_out"
chk "lima_net_block passes /usr/bin/env -C /tmp TMPDIR=/tmp and never calls limactl cat" bash -c 'grep -qF "/usr/bin/env	-C	/tmp	TMPDIR=/tmp" "$1" && ! grep -qF "limactl	cat" "$1"' _ "$T/stub.log"

# 3. Partial/broken VM directory recovery (interrupted download left dir with no lima.yaml)
sandbox partial-vm
installed
health_json healthy "$T/sim/health.json"
: > "$T/sim/partial_vm"
answers "$URL" "" ""
kit setup.sh --yes
chk "partial broken VM dir (no lima.yaml) is auto-recovered by setup.sh" rc_is 0
chk "partial broken VM dir printed friendly cleanup notice" out_has "Found an incomplete VM folder from an interrupted earlier run"
chk "partial broken VM dir was removed before limactl create" log_order "sudo${L}rm${L}-rf${L}/Users/vmhost/.lima/gw" "limactl${L}--tty=false${L}create${L}--name${L}gw"
chk "recovered VM is running and provisioned" test -f "$T/sim/vm" -a -f "$T/sim/vm_running" -a -f "$T/sim/provisioned" -a ! -e "$T/sim/partial_vm"

# 4. Partial dir with intact VM disks (basedisk), failed probe, and failed gw-watch restart
sandbox partial-disks; installed; health_json healthy "$T/sim/health.json"; : > "$T/sim/partial_vm_disks"
answers "$URL" "" ""; kit setup.sh --yes
chk "partial VM dir with intact disk images refuses deletion" rc_is 1
chk "explains intact disk images are preserved" out_has "intact VM disk images"
chk "never ran rm -rf on VM dir with intact disks" log_lacks "sudo${L}rm${L}-rf${L}/Users/vmhost/.lima/gw"
rm -f "$T/sim/partial_vm_disks"; : > "$T/sim/vmhost_probe_fails"; rm -f "$T/sim/no_ticket"
probe_state=$(env -i PATH="$T/bin" HOME="$T/home" TMPDIR="$T/tmp" T="$T" SIM="$T/sim" BIN="$T/bin" SUDOBIN="$T/sudobin" KIT="$T/repo" STUB_LOG="$T/stub.log" STUB_MUT="$T/stub-mut.log" GUARD_LOG="$T/guard.log" \
  /bin/bash -c 'source "$1/lib/common.sh"; vm_dir_state' _ "$T/repo" || true)
chk "failed vmhost probe reports error, never partial" test "$probe_state" = error
rm -f "$T/sim/vmhost_probe_fails"; : > "$T/sim/gw_watch_start_fails"
kit setup.sh --yes
chk "failed gw-watch restart after ts_login stops setup cleanly" rc_is 1
chk "prints clear gw-watch restart failure message" out_has "Failed to restart gw-watch.service"

section "2i. switch-to-ethernet.sh, on a gateway that was set up on Wi-Fi"
sandbox switch
installed
health_json healthy "$T/sim/health.json"
answers "$URL" "" ""
kit setup.sh --yes
chk "the gateway was set up on Wi-Fi first" rc_is 0
before=$(wc -c < "$T/stub-mut.log" | tr -d ' ')
kit switch-to-ethernet.sh --yes --dry-run
chk "dry run: exit 0" rc_is 0
chk "in a new Terminal (sudo has no password yet) the VM is found" out_lacks "does not exist yet"
chk "dry run: prints the plan" out_has "Dry run: nothing outside this folder is changed"
chk "dry run: the plan shows the network change" out_has "limactl --tty=false stop gw"
chk "dry run: the plan shows the canary" out_has "launchctl bootstrap system /Library/LaunchDaemons/com.mac-exit-gateway.canary.plist"
chk "dry run: the plan shows the Wi-Fi question" out_has "networksetup -setairportpower"
chk "dry run: changes nothing" test "$(wc -c < "$T/stub-mut.log" | tr -d ' ')" = "$before"
chk "dry run: .env is not changed" env_has "STAGE=desk-wifi"
# A failed lima.yaml read during vm_ensure_networks preserves lima.yaml and restarts the boot daemon.
LOG_FROM=$(wc -l < "$T/stub.log" | tr -d ' ')
: > "$T/sim/cat_lima_fail_second"
kit switch-to-ethernet.sh --yes
chk "failed lima.yaml read aborts switch-to-ethernet cleanly" rc_is 1
chk "original lima.yaml was NOT overwritten with networks-only content" file_has "- vzNAT: true" "$T/sim/lima.yaml"
chk "boot daemon was restored after failed lima.yaml read" log_has "launchctl${L}bootstrap${L}system${L}/Library/LaunchDaemons/io.lima-vm.daemon.gw.plist"
rm -f "$T/sim/cat_lima_fail_second" "$T/sim/cat_lima_seen"
LOG_FROM=0
# The VM does not come back with the new network: the old file goes back, the VM under its daemon.
LOG_FROM=$(wc -l < "$T/stub.log" | tr -d ' ')
: > "$T/sim/start_fails"
kit switch-to-ethernet.sh --yes
chk "VM not back with the new network: exit 1" rc_is 1
chk "and it says so" out_has "The move to Ethernet failed"
chk "the VM's file has the old network again" file_has "- vzNAT: true" "$T/sim/lima.yaml"
chk "the stage stays Wi-Fi" env_has "STAGE=desk-wifi"
chk "old file back and daemon loaded, after the failed start" log_order "limactl${L}--tty=false${L}start${L}gw" "lima.yaml.before-switch" "launchctl${L}bootstrap${L}system${L}/Library/LaunchDaemons/io.lima-vm.daemon.gw.plist"
chk "none of the later steps ran" log_lacks "setairportpower"
# The VM is up but gets no address on the home LAN: the same way back.
LOG_FROM=$(wc -l < "$T/stub.log" | tr -d ' ')
: > "$T/sim/no_lan_ip"
kit switch-to-ethernet.sh --yes
chk "no address on the home LAN: exit 1" rc_is 1
chk "and it says so" out_has "no address on the home LAN"
chk "the VM's file has the old network again" file_has "- vzNAT: true" "$T/sim/lima.yaml"
chk "the stage stays Wi-Fi" env_has "STAGE=desk-wifi"
chk "old file back and daemon loaded, after the missing address" log_order "limactl${L}--tty=false${L}start${L}gw" "lima.yaml.before-switch" "launchctl${L}bootstrap${L}system${L}/Library/LaunchDaemons/io.lima-vm.daemon.gw.plist"
chk "none of the later steps ran" log_lacks "setairportpower"
rm -f "$T/sim/no_lan_ip"
LOG_FROM=$(wc -l < "$T/stub.log" | tr -d ' ')
kit switch-to-ethernet.sh --dry-run --keep-wifi
chk "--keep-wifi: the plan has no Wi-Fi question" out_lacks "setairportpower"
answers y n
kit switch-to-ethernet.sh
chk "exit 0" rc_is 0
chk "the stage is stored" env_has "STAGE=wired-ethernet"
chk "the gateway's LAN address was found" env_has "GW_LAN_IP=192.168.1.50"
chk "the VM's file now has the bridged network with the fixed MAC" file_has "52:55:55:03:0a:11" "$T/sim/lima.yaml"
chk "the old file is kept" file_has "- vzNAT: true" "$T/sim/lima.yaml.before-switch"
chk "the canary was started with both addresses" file_has "<string>192.168.1.50</string>" "$T/sim/plists/com.mac-exit-gateway.canary.plist"
chk "the canary's script came with it, before its daemon" log_order "/repo/host/mac-gw-canary.sh${L}/usr/local/libexec/mac-exit-gateway/mac-gw-canary.sh" "launchctl${L}bootstrap${L}system${L}/Library/LaunchDaemons/com.mac-exit-gateway.canary.plist"
chk "the VM's host key went into root's list for SSH, under the gateway's name" count_in "exit-gateway ssh-ed25519 AAAASTUBHOSTKEY" "$T/sim/known_hosts" 1
chk "answering n to the Wi-Fi question leaves the Wi-Fi on" log_lacks "setairportpower"
chk "daemon unloaded, old file kept, file changed, VM started, then under its daemon again, then the canary" log_order "launchctl${L}bootout${L}system/io.lima-vm.daemon.gw" "lima.yaml.before-switch" "lima.yaml.new" "limactl${L}--tty=false${L}start${L}gw" "limactl${L}--tty=false${L}stop${L}gw" "launchctl${L}bootstrap${L}system${L}/Library/LaunchDaemons/io.lima-vm.daemon.gw.plist" "launchctl${L}bootstrap${L}system${L}/Library/LaunchDaemons/com.mac-exit-gateway.canary.plist"
LOG_FROM=0
kit switch-to-ethernet.sh --yes
chk "a second run is fine" rc_is 0
chk "nothing to change then" out_has "the VM's network is set (wired-ethernet)"
chk "the host key is still there once" count_in "exit-gateway ssh-ed25519 AAAASTUBHOSTKEY" "$T/sim/known_hosts" 1
chk "the Wi-Fi is switched off when asked for" log_has "networksetup${L}-setairportpower${L}en1${L}off"
# Wired rerun where vm_ensure_networks made no change must NOT restore stale Wi-Fi .before-switch backup!
LOG_FROM=$(wc -l < "$T/stub.log" | tr -d ' ')
: > "$T/sim/no_lan_ip"
kit switch-to-ethernet.sh --yes
chk "wired rerun with missing LAN IP exits 1" rc_is 1
chk "wired rerun preserves bridged lima.yaml (does not revert to stale Wi-Fi backup)" file_has "- lima: bridged" "$T/sim/lima.yaml"
chk "wired rerun did not copy lima.yaml.before-switch back" bash -c '! tail -n +"$(( $1 + 1 ))" "$2/stub.log" | grep -qF "lima.yaml.before-switch"' _ "$LOG_FROM" "$T"
rm -f "$T/sim/no_lan_ip"
LOG_FROM=0
: > "$T/sim/en0_down"
kit switch-to-ethernet.sh --yes --dry-run
chk "no cable: refuses" rc_is 1
chk "and says why" out_has "no link"
rm -f "$T/sim/en0_down"

# Going back to the desk takes the VM off the home LAN, even if the cable is still in.
kit setup.sh --yes --stage desk-wifi
chk "back on Wi-Fi: no stale LAN address" env_lacks "GW_LAN_IP="
chk "back on Wi-Fi: the wired canary is unloaded" test ! -e "$T/sim/loaded/com.mac-exit-gateway.canary"
chk "back on Wi-Fi: the canary will not return on reboot" test ! -e "$T/sim/plists/com.mac-exit-gateway.canary.plist"
chk "back on Wi-Fi: verify uses the tailnet for the proxy" out_has "the gateway's proxy answers over the tailnet path"

sandbox nosetup
kit switch-to-ethernet.sh --yes --dry-run
chk "without setup.sh first: refuses" rc_is 1
chk "and says why" out_has "Run ./setup.sh first"

section "2i-bis. P1.1 & P1.2 regressions: canary streak/boot-grace, wired route/subnet, and direct-trace leak guard"
# 1. P1.2 in mac-gw-canary.sh: broken->good->broken streak reset + 90s boot grace + host route/address guard
CANARY_WORK=$(mktemp -d "$WORK/canary-reg.XXXXXX")
mkdir -p "$CANARY_WORK/bin" "$CANARY_WORK/state"
cat > "$CANARY_WORK/bin/curl" <<EOF
#!/bin/sh
[ "\$(cat "$CANARY_WORK/PROBE" 2>/dev/null)" = ok ] && printf 204 || printf 000
EOF
cat > "$CANARY_WORK/bin/nc" <<EOF
#!/bin/sh
[ "\$(cat "$CANARY_WORK/PROBE" 2>/dev/null)" = ok ]
EOF
cat > "$CANARY_WORK/bin/ts" <<'EOF'
#!/bin/sh
echo '{"BackendState": "Running", "Self": {}}'
EOF
cat > "$CANARY_WORK/bin/ifconfig" <<EOF
#!/bin/sh
echo "en0: flags=8863<UP,BROADCAST,SMART,RUNNING> mtu 1500"
printf "\tstatus: active\n"
hip=\$(cat "$CANARY_WORK/HOST_IP" 2>/dev/null)
[ -n "\$hip" ] && printf "\tinet %s netmask 0xffffff00\n" "\$hip"
EOF
cat > "$CANARY_WORK/bin/route" <<EOF
#!/bin/sh
rif=\$(cat "$CANARY_WORK/ROUTE_IF" 2>/dev/null)
[ -n "\$rif" ] && { printf "   interface: %s\n" "\$rif"; exit 0; }
exit 1
EOF
cat > "$CANARY_WORK/bin/sysctl" <<EOF
#!/bin/sh
printf "{ sec = %s, usec = 0 }\n" "\$(cat "$CANARY_WORK/BOOT_SEC" 2>/dev/null || echo 0)"
EOF
cat > "$CANARY_WORK/bin/launchctl" <<EOF
#!/bin/sh
echo "launchctl \$*" >> "$CANARY_WORK/calls"
EOF
cat > "$CANARY_WORK/bin/ssh" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod +x "$CANARY_WORK/bin/"*
canary_tick() {
  env PATH="$CANARY_WORK/bin:$PATH" GW_TS_IP=100.64.9.9 GW_LAN_IP=192.168.9.9 \
    STATE_DIR="$CANARY_WORK/state" NOW="$1" TS="$CANARY_WORK/bin/ts" \
    IFCONFIG="$CANARY_WORK/bin/ifconfig" ROUTE="$CANARY_WORK/bin/route" \
    SYSCTL="$CANARY_WORK/bin/sysctl" CURL="$CANARY_WORK/bin/curl" NC="$CANARY_WORK/bin/nc" \
    SSH="$CANARY_WORK/bin/ssh" LAUNCHCTL="$CANARY_WORK/bin/launchctl" \
    /bin/bash "$KIT_SRC/host/mac-gw-canary.sh"
}
echo 0 > "$CANARY_WORK/BOOT_SEC"; echo 192.168.9.5 > "$CANARY_WORK/HOST_IP"; echo en0 > "$CANARY_WORK/ROUTE_IF"
# 1a. broken -> good -> broken resets streak even when `last` already equals healthy status
echo ok > "$CANARY_WORK/PROBE"
canary_tick 1000 >/dev/null
echo 2 > "$CANARY_WORK/state/vstreak"; echo 2 > "$CANARY_WORK/state/tsstreak"; echo 2 > "$CANARY_WORK/state/stage"
canary_tick 1010 >/dev/null
chk "healthy interval resets vstreak/tsstreak/stage to 0 even when last status did not change" \
  bash -c '[[ $(cat "$1/vstreak") == 0 && $(cat "$1/tsstreak") == 0 && $(cat "$1/stage") == 0 ]]' _ "$CANARY_WORK/state"
echo bad > "$CANARY_WORK/PROBE"
canary_tick 1020 >/dev/null; canary_tick 1030 >/dev/null
echo ok > "$CANARY_WORK/PROBE"
canary_tick 1040 >/dev/null
echo bad > "$CANARY_WORK/PROBE"
c_out=$(canary_tick 1050; canary_tick 1060)
chk "broken->good->broken (2 bad, 1 good, 2 bad) never triggers premature VM restart" test ! -s "$CANARY_WORK/calls"
c_out=$(canary_tick 1070)
chk "3rd consecutive bad tick after recovery triggers VM restart" grep -qF "action=vm-restart ok=true" <<< "$c_out"
# 1b. 90s cold-boot grace window & host route/address gate
rm -rf "$CANARY_WORK/state" "$CANARY_WORK/calls"; mkdir -p "$CANARY_WORK/state"
echo 5000 > "$CANARY_WORK/BOOT_SEC"; echo bad > "$CANARY_WORK/PROBE"
c_out=$(canary_tick 5010; canary_tick 5030; canary_tick 5050; canary_tick 5089)
chk "first 90s of host uptime skips VM restart with reason=boot-grace" grep -qF "reason=boot-grace" <<< "$c_out"
chk "zero launchctl kickstarts during 90s boot grace window" test ! -s "$CANARY_WORK/calls"
chk "boot grace does not pre-accumulate vstreak" test "$(cat "$CANARY_WORK/state/vstreak")" = 0
: > "$CANARY_WORK/HOST_IP"
c_out=$(canary_tick 5200; canary_tick 5210; canary_tick 5220)
chk "missing host IPv4 address refuses to count VM failure (host-net-not-ready)" grep -qF "host-net-not-ready" <<< "$c_out"
echo 192.168.9.5 > "$CANARY_WORK/HOST_IP"; echo en1 > "$CANARY_WORK/ROUTE_IF"
c_out=$(canary_tick 5300; canary_tick 5310; canary_tick 5320)
chk "default route on en1 instead of wired en0 refuses to count VM failure" grep -qF "host-net-not-ready" <<< "$c_out"
chk "still zero VM restarts while host route/address not ready" test ! -s "$CANARY_WORK/calls"

# 2. P1.1 in switch-to-ethernet.sh & verify.sh: wired default-route/subnet validation, post-daemon failure propagation, and empty-direct-trace guard
sandbox p1-wired
installed
health_json healthy "$T/sim/health.json"
answers "$URL" "" ""
kit setup.sh --yes
chk "baseline Wi-Fi setup succeeded" rc_is 0
# 2a. Empty direct baseline trace in verify.sh MUST fail (never silently pass zero IP leak!)
: > "$T/sim/curl_trace_direct_empty"
kit verify.sh
chk "empty direct baseline trace fails verify.sh" rc_is 1
chk "empty direct baseline trace reports missing baseline" out_has "direct baseline trace was empty or incomplete"
chk "empty direct baseline trace does NOT declare zero IP leak confirmed" out_lacks "zero IP leak confirmed"
rm -f "$T/sim/curl_trace_direct_empty"
: > "$T/sim/curl_trace_direct_partial"
kit verify.sh
chk "incomplete direct baseline trace (empty ip=) fails verify.sh" rc_is 1
rm -f "$T/sim/curl_trace_direct_partial"
: > "$T/sim/curl_trace_leak"
kit verify.sh
chk "matching gateway and direct IP fails verify.sh as IP leak" rc_is 1
chk "IP leak failure message printed" out_has "IP leak detected"
rm -f "$T/sim/no_ticket"
env -i PATH="$T/bin" HOME="$T/home" TMPDIR="$T/tmp" T="$T" SIM="$T/sim" BIN="$T/bin" SUDOBIN="$T/sudobin" KIT="$T/repo" \
  STUB_LOG="$T/stub.log" STUB_MUT="$T/stub-mut.log" GUARD_LOG="$T/guard.log" MAC_EXIT_GATEWAY_TS_APP="$T/sim/Tailscale.app" \
  HTTPS_PROXY="http://127.0.0.1:7890" ALL_PROXY="http://127.0.0.1:7890" NO_PROXY="*" \
  /bin/bash "$T/repo/verify.sh" > "$T/out" 2> "$T/err"
RC=$?; cat "$T/out" "$T/err" > "$T/all"
chk "inherited HTTPS_PROXY/ALL_PROXY/NO_PROXY cannot mask an IP leak (--noproxy enforced)" rc_is 1
chk "IP leak still detected under inherited proxy env" out_has "IP leak detected"
chk "gateway trace forces --noproxy '' alongside -x" log_has "--noproxy${L}''${L}-x"
chk "direct baseline trace forces --noproxy '*'" log_has "--noproxy${L}\\*"
rm -f "$T/sim/curl_trace_leak"
: > "$T/sim/curl_direct_1111_blocked"; : > "$T/sim/curl_direct_default_v6"
kit verify.sh
chk "CN ISP with direct 1.1.1.1 blocked and dual-stack v6 succeeds via -4 www.cloudflare.com" rc_is 0
: > "$T/sim/curl_trace_leak"
kit verify.sh
chk "CN ISP IPv4 leak is still caught even when dual-stack host defaults to IPv6 (-4 enforced)" rc_is 1
rm -f "$T/sim/curl_trace_leak" "$T/sim/curl_direct_1111_blocked" "$T/sim/curl_direct_default_v6"
: > "$T/sim/curl_direct_www_fails"
kit verify.sh
chk "direct trace falls back cleanly to 1.1.1.1 when www.cloudflare.com DNS fails" rc_is 0
rm -f "$T/sim/curl_direct_www_fails"
# 2b. switch-to-ethernet.sh rejects non-wired default route and out-of-subnet host/guest IPs
echo en1 > "$T/sim/default_if"
before=$(mut_size)
kit switch-to-ethernet.sh --yes
chk "switch-to-ethernet refuses when active default route is on en1 instead of en0" rc_is 1
chk "names wrong active default route" out_has "active default route is on en1, not en0"
chk "wrong default route made zero mutating calls" same_mut "$before"
rm -f "$T/sim/default_if"
echo 169.254.78.2 > "$T/sim/en0_ip"
kit switch-to-ethernet.sh --yes
chk "switch-to-ethernet refuses link-local 169.254.x.x on en0" rc_is 1
chk "names expected home network on wrong host IP" out_has "not on your expected home network (192.168.1.0/24)"
echo 192.168.9.5 > "$T/sim/en0_ip"
kit switch-to-ethernet.sh --yes
chk "switch-to-ethernet refuses host en0 IP outside HOME_LAN" rc_is 1
rm -f "$T/sim/en0_ip"
echo 192.168.9.5 > "$T/sim/vm_lan_ip"
kit switch-to-ethernet.sh --yes
chk "switch-to-ethernet refuses bridged VM IP outside HOME_LAN and rolls back" rc_is 1
chk "names guest IP outside expected home network" out_has "outside expected home network 192.168.1.0/24"
chk "restored Wi-Fi vzNAT network after out-of-subnet guest lease" file_has "- vzNAT: true" "$T/sim/lima.yaml"
chk "kept STAGE=desk-wifi after out-of-subnet guest lease" env_has "STAGE=desk-wifi"
chk "did not turn off Wi-Fi after out-of-subnet guest lease" test ! -e "$T/sim/wifi_off"
rm -f "$T/sim/vm_lan_ip"
# 2c. Post-daemon-restart verify.sh failure propagates non-zero exit, keeps Wi-Fi ON, and records recoverable SWITCH_STATE
: > "$T/sim/curl_trace_direct_empty"
kit switch-to-ethernet.sh --yes
chk "post-daemon-restart verify failure exits non-zero from switch-to-ethernet.sh" rc_is 1
chk "records recoverable SWITCH_STATE=verify-failed in .env" env_has "SWITCH_STATE=verify-failed"
chk "keeps Wi-Fi ON even with --yes when post-switch verification fails" test ! -e "$T/sim/wifi_off"
chk "prints recovery guidance on post-switch verification failure" out_has "Wi-Fi was kept ON and SWITCH_STATE=verify-failed was recorded"
rm -f "$T/sim/curl_trace_direct_empty"
kit switch-to-ethernet.sh --yes
chk "re-running switch-to-ethernet after fixing verification succeeds cleanly" rc_is 0
chk "clears SWITCH_STATE from .env on clean verification" env_lacks "SWITCH_STATE="
chk "switches Wi-Fi off only after verification passes" test -f "$T/sim/wifi_off"
# 2d. verify.sh fails loudly when Google AI node is CN-flagged (notebooklm redirects to location=unsupported despite $discovery HTTP 200)
echo "302 https://notebooklm.google/?location=unsupported" > "$T/sim/curl_ggl_geo"
echo 000 > "$T/sim/curl_ggl"
kit verify.sh
chk "CN-flagged Google node fails verify.sh even when discovery times out (000)" rc_is 1
chk "verify.sh names CN-flagged AI-Google node failure" out_has "Google / Gemini AI geo-blocked or CN-flagged on AI-Google"
rm -f "$T/sim/curl_ggl_geo" "$T/sim/curl_ggl"
kit verify.sh
chk "clean Google node passes verify.sh" rc_is 0

section "2j. uninstall.sh"
sandbox hung-logout
installed
touch "$T/sim"/{vmhost_user,vm,vm_running,vm_ts_up,logout_hangs}
echo CREATED_VMHOST=1 > "$T/repo/.env"
kit uninstall.sh --yes
chk "a hung logout is cut short and both VM and account are removed" test "$RC" = 0 \
  -a -f "$T/sim/logout_started" -a ! -e "$T/sim/logout_returned" -a ! -e "$T/sim/vm" -a ! -e "$T/sim/vmhost_user"

T=$WORK/live
LOG_FROM=$(wc -l < "$T/stub.log" | tr -d ' ')
kit uninstall.sh --yes
chk "the running gateway signs out of Tailscale before Lima stops it" log_order \
  "vm${L}tailscale${L}logout" "launchctl${L}bootout${L}system/io.lima-vm.daemon.gw" "limactl${L}--tty=false${L}delete${L}-f${L}gw"
LOG_FROM=0

T=$WORK/switch
rm -f "$T/stdin"
before=$(wc -c < "$T/stub-mut.log" | tr -d ' ')
kit uninstall.sh --dry-run --yes
chk "dry run: exit 0" rc_is 0
chk "dry run: changes nothing" test "$(wc -c < "$T/stub-mut.log" | tr -d ' ')" = "$before"
chk "dry run: .env stays" test -f "$T/repo/.env"
answers "no"
kit uninstall.sh
chk "a wrong confirmation removes nothing" rc_is 1
chk "and says so" out_has "Nothing was removed"
chk "the answers are still there" test -f "$T/repo/.env"
# Another VM in the service account: the gateway goes, everything that VM needs stays.
: > "$T/sim/list_fails"
kit uninstall.sh --yes
chk "Lima cannot say whether the account is shared: exit 0, and it says so" bash -c '[[ $1 == 0 ]] && grep -qF "Lima could not say" "$2"' _ "$RC" "$T/all"
chk "then the account is not deleted" log_lacks "sudo${L}dscl${L}.${L}-delete${L}/Users/vmhost"
chk ".env keeps only the note that setup.sh made the account" bash -c 'grep -qx CREATED_VMHOST=1 "$1" && ! grep -q SUBSCRIPTION_URL "$1"' _ "$T/repo/.env"
rm -f "$T/sim/list_fails"; : > "$T/sim/other_vm"
kit uninstall.sh --yes
chk "another VM in the account: exit 0" rc_is 0
chk "it is named" out_has "other VMs live in the account vmhost (other)"
chk "the gateway VM is deleted" log_has "limactl${L}--tty=false${L}delete${L}-f${L}gw"
chk "the account, its folder and Lima's sudoers file stay" bash -c '! grep -qF -e "$2" -e "$3" "$1" && ! grep -qxF "$4" "$1"' _ "$T/stub.log" \
  "sudo${L}dscl${L}.${L}-delete${L}/Users/vmhost" "sudo${L}rm${L}-f${L}/private/etc/sudoers.d/lima" "sudo${L}rm${L}-rf${L}/Users/vmhost"
rm -f "$T/sim/other_vm"
answers "remove"
kit uninstall.sh
chk "exit 0" rc_is 0
chk "the canary daemon is unloaded" log_has "launchctl${L}bootout${L}system/com.mac-exit-gateway.canary"
chk "the VM's boot daemon is unloaded" log_has "launchctl${L}bootout${L}system/io.lima-vm.daemon.gw"
chk "the VM is deleted" log_has "limactl${L}--tty=false${L}delete${L}-f${L}gw"
chk "the VM is gone" test ! -e "$T/sim/vm"
chk "Lima's sudoers file is removed" log_has "sudo${L}rm${L}-f${L}/private/etc/sudoers.d/lima"
chk "the service account is removed" log_has "sudo${L}dscl${L}.${L}-delete${L}/Users/vmhost"
chk "its group too" log_has "sudo${L}dseditgroup${L}-o${L}delete${L}vmhost"
chk "the canary's key is removed" log_has "sudo${L}rm${L}-f${L}/var/root/.ssh/id_ed25519"
chk "the answers (.env) are deleted" test ! -e "$T/repo/.env"
chk "rendered/ is deleted" test ! -e "$T/repo/rendered"
chk "the power settings and Tailscale stay, and it says how to remove them" out_has "tailscaled uninstall-system-daemon"
chk "no real tool was handed a system path" guarded

# ==============================================================================================
section "3. This Mac"
chk "no real tool was ever handed a system path (all sandboxes)" bash -c '! cat "$WORK"/*/guard.log 2>/dev/null | grep -q .'
chk "ssh and scp were never called by the install scripts" bash -c '! grep -l "^ssh\|^scp" "$WORK"/*/stub.log 2>/dev/null | grep -q .'
chk "the Mac's own state is the same as before (Lima VMs, LaunchDaemons, service account, helper, newsyslog)" test "$(snapshot)" = "$BEFORE"

printf '\n== Result: %d passed, %d failed, %d notes\n' "$PASSED" "$FAILED" "$NOTES"
(( FAILED == 0 ))
