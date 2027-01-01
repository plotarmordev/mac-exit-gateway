# Architecture & Advanced Operations

## How it works

`setup.sh` runs an isolated Linux micro-VM (Ubuntu 26.04 ARM64, 4 vCPU, 2.0 GB RAM, 8 GB disk) inside Apple Virtualization.framework (`vmType: vz`, `plain: true`, `mounts: []`, `networkOpts.hostLoopback: false`). Nothing on the host Mac is mounted into the VM.

Inside the VM:
- **Fail-closed `nftables` firewall (`guest/nft-gateway.nft`):** 3 `policy drop` chains (`input`, `forward`, `output`). Exit-node TCP is diverted via kernel `TPROXY` to Mihomo `:7893`; exit-node UDP and DNS hijack go via policy table `2022` (`unreachable default` underneath) into Mihomo's `gvisor` TUN (`Meta`). QUIC (UDP/443) and IPv6 are rejected immediately so clients fall back to IPv4 TCP with zero stall. IPv4 TCP takes an early accept fast-path in `quic_block`. Narrow WAN-side rules scoped strictly to trusted `@host_fakeip_src` callers and RFC-2544 `198.18.0.0/16` also allow optional host/LAN fake-IP DNS (`:1053`) and TPROXY/TUN forwarding with zero loop risk.
- **Kernel & NIC data-plane (`guest/sysctl-gateway.conf`, `guest/gw-policy.sh`):** BBR + `fq` (applied directly on the WAN NIC via `tc qdisc replace dev lima0 root fq`), `tcp_thin_linear_timeouts=1`, `tcp_retries2=8`, 60s TCP keepalives, Tailscale UDP GRO forwarding (`ethtool -K lima0 rx-udp-gro-forwarding on rx-gro-list off`), and 4-vCPU RPS/RFS. On desk Wi-Fi, Lima uses Apple's kernel `vzNAT: true` (zero `socket_vmnet` overhead); wired Ethernet bridges onto the home LAN with a fixed MAC.
- **Mihomo (`templates/mihomo-config.yaml`, `guest/rules/cn-ip.txt`):** `tcp-concurrent: true`, `unified-delay: false` (measures real cold-connect + TLS TTFB), `keep-alive-idle/interval: 15`, `dns.cache-algorithm: arc`, `dns.prefer-h3: false`, IP-literal DoH upstreams, 4-hour subscription refresh with local cache (`./providers/subscription.yaml`), provider-level banner-node filtering, and `https://www.gstatic.com/generate_204` (`expected-status: "204"`) health checks across all `url-test` pools (`interval: 45`, `tolerance: 200`, `timeout: 3000`, `max-failed-times: 2`; `lazy: false` on `Auto-Fastest`, `AI-Safe-Auto`, `AI-Safe-NoSG`, and `EU-Auto`) to avoid Cloudflare WAF `403` false-deadouts and evening jitter flapping. Every filtered group sets `empty-fallback: REJECT` so an empty filter never leaks to `COMPATIBLE`/`DIRECT`. Mainstream mainland China apps, Apple Maps China, `.cn` domains (guarded by `sub-rules.cn-direct-safe` to reject resolved private/loopback/LAN addresses), WeChat binary `MMTLS` (`sniffer.skip-domain`), and an offline geographically verified APNIC mainland China IPv4 CIDR ruleset (`guest/rules/cn-ip.txt`, `RULE-SET,cn_ip,DIRECT,no-resolve`) route `DIRECT` with 1-to-1 domestic CN IP-literal DoH (`223.5.5.5` / `120.53.53.53`) while keeping international services strictly proxied.
- **Rust `gw-watch` (`gw-watch/`, prebuilt at `bin/gw-watch-linux-arm64`):** Zero-dependency static Linux ARM64 binary (~0.54 MB, SHA-256 verified). Probes TCP TPROXY and UDP TUN with independent budgets every second, re-applies rules on failure, and checks Mihomo's loopback `/version` + `/proc/<pid>/stat` before `SIGKILL` so quiet AI-agent SSE thinking pauses are never falsely severed. Rebuild from source anytime with `./setup.sh --build-watch`.
- **Host watchdogs (`host/mac-gw-canary.sh`, `host/link-watch.sh`):** Parallel 4-second host canary probes over Tailscale and LAN, Stage-0 `sshd`-down direct VM-restart recovery, and optional `GW_VM_MAC` ARP tracking if DHCP ever shifts the VM's LAN IP.

## Files in this repository

| Path | Purpose |
|---|---|
| `setup.sh` | Idempotent guided setup wizard (`--dry-run`, `--ask`, `--stage`, `--build-watch`, `--yes`) |
| `nodes.sh` | Day-2 country switching, AI group inspection, 2-second `set-sub` hot swap, loopback `dashboard` |
| `verify.sh` | Read-only health, firewall, zero-leak, and AI geo-block verification |
| `switch-to-ethernet.sh` | Safe migration from `desk-wifi` (`vzNAT`) to `wired-ethernet` (`lima: bridged`) with automatic rollback |
| `uninstall.sh` | Complete removal (leaves `~/.config/mac-exit-gateway/` untouched; keeps the `vmhost` account, Lima's sudoers file and `socket_vmnet` when another Lima VM lives in that account) |
| `bin/gw-watch-linux-arm64` | Prebuilt stripped static Linux ARM64 watchdog + `.sha256` checksum |
| `lib/common.sh` | Shared helpers, template rendering, subscription preflight, external overlay merger |
| `templates/` | Mihomo, Lima, LaunchDaemon, and nftables templates |
| `guest/` | VM firewall, policy routing, sysctl, netplan, systemd units, `provision.sh`, `gw-ctl` |
| `host/` | Host canary, link-watch, newsyslog config, and host unit tests |
| `gw-watch/` | Rust watchdog source and unit tests |
| `test-setup.sh` | Full sandboxed end-to-end test suite (makes zero live changes to the Mac): syntax, optional `shellcheck`, checksums, privacy scan (paths, mail addresses, tokens, addresses outside `tests/known-addresses.txt`, anything of the Mac it runs on), and every script against stand-ins |

## Optional External Personal Overlay (Outside Git)

Power users who want custom proxies, dedicated listeners, custom proxy groups, extra routing rules, or custom `gw-watch` failover settings can place them outside the repository in `~/.config/mac-exit-gateway/` (directory mode `700`, files mode `600`). When this folder does not exist, `setup.sh` and `nodes.sh` ignore it silently.

Supported files:
- **`~/.config/mac-exit-gateway/custom-proxies.yaml`** (mode `600`): optional sections marked with `# [dns-policy]`, `# [listeners]`, `# [proxies]`, `# [provider-override]`, `# [proxy-groups]`, `# [rules]`, and `# [rules-after-ai]`. During rendering, each section is spliced at its corresponding `# OVERLAY:*` anchor in `rendered/guest/mihomo-config.yaml` (with automatic indentation normalization). `# [rules]` sits *after* canary isolation and private-CIDR `REJECT` guards and *before* default AI rules; `# [rules-after-ai]` sits *after* AI/dev rules and *before* mainland China `DIRECT` rules and `MATCH,EXIT`. Any custom proxy groups defined under `# [proxy-groups]` are automatically discovered by `gw-ctl groups` / `./nodes.sh status` (and non-lazy `url-test`/`fallback` overlay groups are warmed during `gw-ctl wait`).

  Example `~/.config/mac-exit-gateway/custom-proxies.yaml`:
  ```yaml
  # [provider-override]
  up: "50 Mbps"
  down: "200 Mbps"

  # [proxy-groups]
  - name: My-Custom-Group
    type: select
    proxies: [EU-Auto, Auto-Fastest]

  # [rules-after-ai]
  - DOMAIN-SUFFIX,example.com,My-Custom-Group
  ```
- **`~/.config/mac-exit-gateway/gw-watch.env`** (mode `600`): optional `GW_WATCH_*` overrides appended to `/etc/gw/gw-watch.env` (for example, `GW_WATCH_FAILOVER=on`, `GW_WATCH_FO_PRIMARY=...`, `GW_WATCH_FO_BACKUPS=...`).

`uninstall.sh` never deletes `~/.config/mac-exit-gateway/`.
