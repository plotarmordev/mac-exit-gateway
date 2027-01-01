#!/bin/bash
# The gateway VM's installer. Runs as ROOT inside the VM, started by setup.sh:
#   limactl shell gw sudo bash /var/tmp/meg/guest/provision.sh
# It installs the pieces in this folder exactly as they were verified (stress lab, 8 Dec 2026)
# and then starts the gateway. Safe to run again: every step checks what is already there.
#
# The order matters:
#   1. packages and downloads, while the VM still reaches the internet directly
#   2. the network files: only lima0 leads out; the Mac's management network gets no route
#   3. the firewall, then the policy routes, then mihomo, gw-watch and tailscaled
#   4. a self-check. The staged folder holds secrets and is deleted at the end.
set -euo pipefail

SRC=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)   # the staged tree: this folder
GW=/etc/gw
MIHOMO_VER=v1.19.34
MIHOMO_URL=https://github.com/MetaCubeX/mihomo/releases/download/v1.19.34/mihomo-linux-arm64-v1.19.34.gz
MIHOMO_SHA256=daaf78a6240a282cdfd75bcbf98fe321f6bd52765cc29e79f344191198f0b50f
TS_CODENAME=resolute   # Ubuntu 26.04: the image the VM is made from
TS_KEY_URL=https://pkgs.tailscale.com/stable/ubuntu/resolute.noarmor.gpg
TS_KEY_SHA256=3e03dacf222698c60b8e2f990b809ca1b3e104de127767864284e6c228f1fb39   # a public checksum, no secret (gitleaks:allow)
UNITS=(nftables.service gw-policy.service tailscaled.service gw-mihomo.service gw-watch.service)

die() { echo "provision: $*" >&2; exit 1; }
fetch() {  # <url> <file> <sha256>: one download, checked
  curl -fsSL --retry 8 --retry-all-errors --retry-delay 2 --connect-timeout 10 --max-time 180 -o "$2" "$1" \
    || die "download failed: ${1%%/download*} (no internet from the VM yet?)"
  echo "$3  $2" | sha256sum -c --quiet - || die "checksum mismatch: $2"
}

# ---- guards --------------------------------------------------------------------------------
[[ $EUID -eq 0 ]] || die "run as root"
virt=$(systemd-detect-virt --vm 2>/dev/null || true)
[[ -n $virt && $virt != none ]] || die "refusing to run outside a VM"
. /etc/os-release
[[ ${VERSION_CODENAME:-} == "$TS_CODENAME" && $(uname -m) == aarch64 ]] \
  || die "this kit is verified on Ubuntu $TS_CODENAME arm64 only; this VM is ${VERSION_CODENAME:-?} $(uname -m)"
for f in provision.sh gw-ctl gw-watch authorized_keys nftables.conf mihomo-config.yaml gw-watch.env \
         nft-gateway.nft gw-policy.sh gw.env netplan/99-gateway.yaml sudoers.d/gwadmin rules/cn-ip.txt; do
  [[ -s $SRC/$f ]] || die "staged file missing or empty: $f"
done
chmod 700 "$SRC"   # private until the end: it holds the rendered secrets
export DEBIAN_FRONTEND=noninteractive

# ---- 1. packages and downloads (the VM is not firewalled yet) ------------------------------
missing=()
for t in nft conntrack ip curl python3 ethtool; do command -v "$t" >/dev/null || missing+=("$t"); done
command -v tailscale >/dev/null || missing+=(tailscale)
if (( ${#missing[@]} )); then
  echo "[1/4] packages: ${missing[*]}"
  if ! command -v tailscale >/dev/null; then
    # Tailscale's own package source, added before the single apt-get update pass.
    fetch "$TS_KEY_URL" /tmp/tailscale-archive-keyring.gpg "$TS_KEY_SHA256"
    install -d -m 755 /usr/share/keyrings
    install -m 644 /tmp/tailscale-archive-keyring.gpg /usr/share/keyrings/tailscale-archive-keyring.gpg
    rm -f /tmp/tailscale-archive-keyring.gpg
    echo "deb [signed-by=/usr/share/keyrings/tailscale-archive-keyring.gpg] https://pkgs.tailscale.com/stable/ubuntu $TS_CODENAME main" \
      > /etc/apt/sources.list.d/tailscale.list
  fi
  apt-get -o Acquire::ForceIPv4=true -o Acquire::Retries=5 update -q
  apt-get -o Acquire::ForceIPv4=true -o Acquire::Retries=5 install -y -q --no-install-recommends nftables conntrack iproute2 ethtool curl ca-certificates python3 tailscale
  for t in nft conntrack ip ethtool curl python3 tailscale; do command -v "$t" >/dev/null || die "$t did not install"; done
  # Nothing in the VM may compete with the gateway for CPU and memory, and nothing may
  # fetch packages behind the firewall's back later.
  systemctl disable --now snapd.service snapd.socket snapd.seeded.service apt-daily.timer \
    apt-daily-upgrade.timer unattended-upgrades.service ModemManager.service udisks2.service \
    multipathd.service multipathd.socket >/dev/null 2>&1 || true
fi
if ! grep -q "$MIHOMO_VER" <<< "$(/usr/local/bin/mihomo -v 2>/dev/null)"; then
  echo "[1/4] mihomo $MIHOMO_VER"
  gz=$(mktemp /tmp/mihomo.XXXXXX.gz)
  fetch "$MIHOMO_URL" "$gz" "$MIHOMO_SHA256"
  gunzip -c "$gz" > /usr/local/bin/mihomo.new
  chmod 755 /usr/local/bin/mihomo.new
  mv -f /usr/local/bin/mihomo.new /usr/local/bin/mihomo
  rm -f "$gz"
fi

# ---- accounts ------------------------------------------------------------------------------
# gw-wan: the primary group of mihomo and tailscaled, the only programs allowed to reach
# the WAN. gwadmin: the Mac's canary signs in as this user (SSH key only, no password).
getent group gw-wan >/dev/null || groupadd --system gw-wan
id gwadmin >/dev/null 2>&1 || useradd -m -s /bin/bash gwadmin
install -d -m 700 -o gwadmin -g gwadmin /home/gwadmin/.ssh
install -m 600 -o gwadmin -g gwadmin "$SRC/authorized_keys" /home/gwadmin/.ssh/authorized_keys
visudo -c -q -f "$SRC/sudoers.d/gwadmin" || die "sudoers.d/gwadmin does not parse"
install -m 440 -o root -g root "$SRC/sudoers.d/gwadmin" /etc/sudoers.d/gwadmin

# ---- 2. the network ------------------------------------------------------------------------
echo "[2/4] network: only lima0 leads out"
install -m 600 "$SRC/netplan/99-gateway.yaml" /etc/netplan/99-gateway.yaml
install -D -m 644 "$SRC/networkd.conf.d/10-gateway.conf" /etc/systemd/networkd.conf.d/10-gateway.conf
netplan generate
netplan apply
# cloud-init gave eth0 a default route too on the first boot: it has to go now.
networkctl reconfigure eth0 >/dev/null 2>&1 || true
i=0
while :; do
  def_routes=$(ip -4 route show default)
  if grep -q 'dev lima0' <<< "$def_routes" && ! grep -vq 'dev lima0' <<< "$def_routes"; then
    break
  fi
  i=$(( i + 1 ))
  if [ "$i" -gt 30 ]; then
    if ! grep -q 'dev lima0' <<< "$def_routes"; then
      die "lima0 got no default route: is the cable or Wi-Fi connected?"
    fi
    die "a second default route is left: $(tr '\n' ' ' <<< "$def_routes")"
  fi
  sleep 2
done

# ---- 3. the gateway ------------------------------------------------------------------------
echo "[3/4] firewall, policy routes, mihomo, gw-watch, tailscaled"
install -d "$GW" /usr/local/lib/gw
install -d -m 700 "$GW/mihomo"                   # holds the subscription: only root may read it
install -m 644 "$SRC/nftables.conf" /etc/nftables.conf
install -m 644 "$SRC/nft-gateway.nft" "$GW/nft-gateway.nft"
# The whole ruleset is checked before anything uses it.
nft -c -f /etc/nftables.conf || die "the firewall file does not load"
install -m 644 "$SRC/sysctl-gateway.conf" /etc/sysctl.d/90-gateway.conf
install -m 644 "$SRC/modules-load-gateway.conf" /etc/modules-load.d/gateway.conf
modprobe -a nf_conntrack tcp_bbr sch_fq
sysctl -q -p /etc/sysctl.d/90-gateway.conf
install -m 755 "$SRC/gw-policy.sh" /usr/local/lib/gw/gw-policy.sh
install -m 644 "$SRC/gw.env" "$GW/gw.env"
install -d -m 755 "$GW/mihomo/rules"
install -m 644 "$SRC/rules/cn-ip.txt" "$GW/mihomo/rules/cn-ip.txt"
install -m 600 "$SRC/mihomo-config.yaml" "$GW/mihomo/config.yaml"
/usr/local/bin/mihomo -t -d "$GW/mihomo" -f "$GW/mihomo/config.yaml" >/dev/null 2>&1 || die "mihomo does not accept the config"
install -m 755 "$SRC/gw-watch" /usr/local/bin/gw-watch
install -m 600 "$SRC/gw-watch.env" "$GW/gw-watch.env"
install -m 755 "$SRC/gw-ctl" /usr/local/bin/gw-ctl
install -m 644 "$SRC/gw-policy.service" "$SRC/gw-mihomo.service" "$SRC/gw-watch.service" /etc/systemd/system/
install -D -m 644 "$SRC/nftables.service.d/10-gateway.conf" /etc/systemd/system/nftables.service.d/10-gateway.conf
install -D -m 644 "$SRC/tailscaled.service.d/10-gateway.conf" /etc/systemd/system/tailscaled.service.d/10-gateway.conf
# tailscaled's listen port is fixed here, never given to `tailscale up`: the firewall lets
# exactly this UDP port in.
if grep -q '^PORT=' /etc/default/tailscaled 2>/dev/null; then
  sed -i 's/^PORT=.*/PORT=41641/' /etc/default/tailscaled
else
  printf '# tailscaled listen port (the firewall lets exactly this UDP port in)\nPORT=41641\n' >> /etc/default/tailscaled
fi
# The guest's own name resolution goes through mihomo on loopback and nowhere else. It comes
# after the downloads: mihomo serves it, and mihomo is started below.
install -D -m 644 "$SRC/resolved.conf.d/10-gateway.conf" /etc/systemd/resolved.conf.d/10-gateway.conf
systemctl restart systemd-resolved

systemctl daemon-reload
systemctl enable "${UNITS[@]}" >/dev/null 2>&1
systemctl restart nftables.service   # the firewall first: everything else waits for it
systemctl restart gw-policy.service tailscaled.service gw-mihomo.service gw-watch.service

# ---- 4. self-check -------------------------------------------------------------------------
echo "[4/4] self-check"
failed=0
# Output is taken whole, then searched (never `cmd | grep -q`: an early hit kills cmd, and pipefail fails the check).
check() { if eval "$2" >/dev/null 2>&1; then echo "  ok    $1"; else echo "  FAIL  $1"; failed=1; fi; }
check "the firewall is loaded" "grep -q 'chain output' <<< \"\$(nft list table inet gateway)\""
check "IP forwarding is on" "[[ \$(cat /proc/sys/net/ipv4/ip_forward) == 1 ]]"
check "the fail-closed policy rules exist" "grep -q '^5219:' <<< \"\$(ip -4 rule show)\" && grep -q '^5220:' <<< \"\$(ip -4 rule show)\" && grep -q '^5220:' <<< \"\$(ip -6 rule show)\""
for u in nftables gw-policy gw-mihomo gw-watch tailscaled; do check "$u is active" "systemctl is-active --quiet $u"; done
check "mihomo's controller refuses a call without the secret" "[[ \$(curl -s -m 3 --retry 5 --retry-connrefused --retry-delay 1 -o /dev/null -w '%{http_code}' http://127.0.0.1:9090/version) == 401 ]]"
check "only lima0 has a default route" "grep -q 'dev lima0' <<< \"\$(ip -4 route show default)\" && ! grep -vq 'dev lima0' <<< \"\$(ip -4 route show default)\""
rm -rf "$SRC"
rmdir /var/tmp/meg 2>/dev/null || true
(( failed == 0 )) || die "the gateway is up but not healthy: look with  journalctl -u gw-policy -u gw-mihomo -u tailscaled -u nftables"
echo "provision: done"
