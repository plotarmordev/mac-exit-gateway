# Mac mini Exit Gateway

Turn any Apple Silicon Mac mini into a fast, zero-leak Tailscale exit node powered by your own proxy subscription (Clash / Mihomo YAML or standard base64 proxy link). Works for your phone, laptop, and AI coding agents (Claude, OpenAI/Codex, Google/Gemini, Cursor, GitHub) out of the box.

## What you need

- An Apple Silicon Mac mini (M1 / M2 / M4 or newer) and your Mac admin password
- Your proxy provider's subscription link (`https://...` — both Clash/Mihomo YAML links and standard base64 `ss://`/`vmess://`/`vless://`/`trojan://`/`hysteria2://` links work natively)
- A free Tailscale account (<https://login.tailscale.com>)
- Wi-Fi to start on your desk (and an Ethernet cable when you move it to its final spot)
- About 2 GB of memory and 9 GB of disk for the gateway VM (the first run downloads a 940 MB system image)

Nothing personal is built in: your subscription link and every generated secret stay in two private files in this folder (`.env`, `rendered/`), which git ignores. Want to look before you leap? `./setup.sh --dry-run` asks the same questions and prints every command without changing your Mac.

## Quick Start (brand-new Mac mini)

### Step 0: Two quick settings on your Mac mini (2 minutes)

1. **Turn FileVault Off** (`System Settings -> Privacy & Security -> FileVault -> Turn Off`) so the Mac mini can boot itself after a power cut without waiting at a password screen.
2. **Turn on Auto-Login** (optional, helpful if you also run desktop apps on this Mac mini): `System Settings -> Users & Groups -> Automatically log in as -> your user`. The gateway itself runs automatically in the background before anyone logs in either way.
3. **If you already installed the Tailscale Mac app, quit and Trash it first:** click the Tailscale icon in the top menu bar -> **Quit Tailscale**, then drag **Tailscale** from `Applications` to the Trash. Setup installs Tailscale's background system service instead, which starts before login and avoids two Tailscale copies fighting each other.

> **Note on power-cut recovery (macOS 27+):** Setup automatically enables **Restart after power failure** (`pmset autorestart 1`) and turns sleep off (`pmset sleep 0`). On macOS 27 and newer, `pmset -g` also displays `autorestartatconnect 0` alongside `autorestart 1` — that is normal; `autorestart 1` is what restarts your Mac mini after a power outage.

### Step 1: Run setup on Wi-Fi (about 10 minutes, no compiler tools needed)

Open **Terminal** (`Applications -> Utilities -> Terminal`) and run:

```sh
cd ~/Desktop/mac-exit-gateway
./setup.sh --stage desk-wifi
```

The wizard guides you through every step:
1. **Paste your subscription link** (typed invisibly for privacy — paste once and press Return). Setup previews it right away and confirms how many nodes it found (both Clash/Mihomo YAML and base64 subscription formats are accepted natively).
2. **Confirm your home network** (auto-detected — just press Return).
3. **Sign in to Tailscale twice** when Terminal prints a sign-in link:
   - **Sign-in 1 of 2:** your Mac mini host
   - **Sign-in 2 of 2:** the `exit-gateway` VM
   - **Phone tip:** If the Mac mini's browser cannot open `login.tailscale.com` yet (for example on a restricted network before the gateway is up), open the printed `https://login.tailscale.com/...` link on your phone or another device that already has internet, sign in, and click **Connect**. Terminal detects it automatically and moves on.
4. **Two clicks in Tailscale Admin Console** (<https://login.tailscale.com/admin/machines> — you can open this on your phone too):
   - On **exit-gateway**, click `...` -> **Edit route settings** -> tick **Use as exit node** -> **Save** (setup watches and confirms automatically).
   - Click `...` -> **Disable key expiry** on **both** `exit-gateway` and your Mac mini so they never disconnect after 180 days.

If a download or sign-in is interrupted, just run `./setup.sh --stage desk-wifi` again — it cleans up any half-finished download and resumes automatically.

### Step 2: Connect your iPhone or Mac

Open the **Tailscale** app -> **Exit Node** -> select **exit-gateway** (keep **Allow Local Network Access** enabled). AI tools automatically route through clean US/JP/EU/TW nodes (excluding geo-blocked regions and keeping Google/Gemini off SG nodes), while mainland China apps, Apple Maps China, `.cn` domains, and offline APNIC mainland China IPv4 ranges route `DIRECT` with domestic DoH so local services stay fast without leaking international traffic.

### Step 3: Move to Ethernet (final spot)

When you move the Mac mini next to your router, plug in the Ethernet cable and power, then run:

```sh
./switch-to-ethernet.sh
```

## Day-to-day commands

| What you want to do | Command |
|---|---|
| Pick a country (`US`, `JP`, `EU`, `TW`, `SG`, `KR`, `HK`) | `./nodes.sh country US` |
| Switch back to fastest automatic node | `./nodes.sh auto` |
| Interactive country / AI group picker | `./nodes.sh` |
| See active exit, AI groups, and node counts | `./nodes.sh status` |
| Swap to a new subscription link (2 seconds, no reboot) | `./nodes.sh set-sub` |
| Full green/red health, leak, and AI geo-block check | `./verify.sh` |
| Remove everything cleanly (preview first with `--dry-run`) | `./uninstall.sh` |
| Run the kit's own tests (they change nothing on your Mac) | `./test-setup.sh --fast` |

## If something goes wrong

- **A device has no internet through the gateway:** in its Tailscale app, set **Exit Node** to **None** (or your previous exit node). That device is back on its old path at once; nothing on the Mac mini needs to change.
- **The move to Ethernet failed:** `./switch-to-ethernet.sh` puts the old network back by itself and says so. Fix the cable and run it again.
- **You want the Mac back as it was:** `./uninstall.sh --dry-run` shows what would be removed, `./uninstall.sh` removes it. If you keep another Lima VM in the same `vmhost` account, the account and that VM are left alone.

## Passing the kit on

Share a clean copy, never your own folder: `git archive --format=zip -o mac-exit-gateway.zip HEAD` (or a fresh download). Your `.env` and `rendered/` hold your subscription link and must not travel. Your friend runs `./setup.sh --stage desk-wifi` with their own link.

## Optional local personal overlay

To keep personal proxy groups, domain rules, or line-specific provider overrides (such as Hysteria2 bandwidth limits) outside git, place them in `~/.config/mac-exit-gateway/custom-proxies.yaml` (`chmod 700 ~/.config/mac-exit-gateway && chmod 600 ~/.config/mac-exit-gateway/custom-proxies.yaml`). `setup.sh` and `./nodes.sh reload` merge it automatically before `mihomo -t` validation, and ignore the folder silently when absent:

```yaml
# [proxy-groups]
- name: My-Custom-Group
  type: select
  proxies: [EU-Auto, Auto-Fastest]

# [rules-after-ai]
- DOMAIN-SUFFIX,example.com,My-Custom-Group
```

## Common questions

- **Why does `ping` fail on my phone?** Normal — ICMP ping cannot be proxied without leaking your home IP, so the firewall blocks it on purpose.
- **Why does a site or AI tool say my IP is blocked?** Run `./nodes.sh country JP` (or `./nodes.sh --group AI-Claude` / `AI-OpenAI` / `AI-Google`) to switch immediately.
- **Technical details & full overlay reference:** See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).
