# Mac mini Exit Gateway

Turn any Apple Silicon Mac mini into a fast, zero-leak Tailscale exit node powered by your own Clash / Mihomo proxy subscription. Works for your phone, laptop, and AI coding agents (Claude, OpenAI/Codex, Google/Gemini, Cursor, GitHub) out of the box.

## What you need

- An Apple Silicon Mac mini (M1 / M2 / M4 or newer) and your Mac admin password
- Your proxy provider's **Clash / Mihomo subscription link** (`https://...`)
- A free Tailscale account (<https://login.tailscale.com>)
- Wi-Fi to start on your desk (and an Ethernet cable when you move it to its final spot)
- About 2 GB of memory and 9 GB of disk for the gateway VM (the first run downloads a 940 MB system image)

Nothing personal is built in: your subscription link and every generated secret stay in two private files in this folder (`.env`, `rendered/`), which git ignores. Want to look before you leap? `./setup.sh --dry-run` asks the same questions and prints every command without changing your Mac.

## 1. Run setup (about 10 minutes, zero compiler tools needed)

Open **Terminal** (`Applications -> Utilities -> Terminal`) and run:

```sh
cd ~/Desktop/mac-exit-gateway
./setup.sh
```

The wizard guides you through every step:
1. **Paste your Clash/Mihomo link** (typed invisibly for privacy — paste once and press Return; setup validates it and shows how many nodes were found per country).
2. **Confirm your home network** (auto-detected — just press Return).
3. **Sign in to Tailscale twice** when the browser opens:
   - **Sign-in 1 of 2:** your Mac mini host
   - **Sign-in 2 of 2:** the `exit-gateway` VM
4. **Two clicks in Tailscale Admin Console** (<https://login.tailscale.com/admin/machines>):
   - On **exit-gateway**, click `...` -> **Edit route settings** -> tick **Use as exit node** -> **Save** (setup watches and confirms automatically).
   - Click `...` -> **Disable key expiry** on **exit-gateway** and your Mac mini so it never disconnects after 180 days.
5. **Turn FileVault Off** (`System Settings -> Privacy & Security -> FileVault`) if you want it to boot alone after a power cut.

If a download or sign-in is interrupted, just run `./setup.sh` again — it resumes cleanly.

## 2. Connect your iPhone or Mac

Open the **Tailscale** app -> **Exit Node** -> select **exit-gateway** (keep **Allow Local Network Access** enabled). AI agents automatically route through clean US/JP/EU/TW nodes (excluding geo-blocked regions and keeping Google/Gemini off SG nodes).

## 3. Move to Ethernet (under your sofa)

Plug in the Ethernet cable and power, then run:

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

Share a clean copy, never your own folder: `git archive --format=zip -o mac-exit-gateway.zip HEAD` (or a fresh download). Your `.env` and `rendered/` hold your subscription link and must not travel. Your friend runs `./setup.sh` with their own link.

## Common questions

- **Why does `ping` fail on my phone?** Normal — ICMP ping cannot be proxied without leaking your home IP, so the firewall blocks it on purpose.
- **Why does a site or AI tool say my IP is blocked?** Run `./nodes.sh country JP` (or `./nodes.sh --group AI-Claude` / `AI-OpenAI` / `AI-Google`) to switch immediately.
- **Technical details & optional personal overlays:** See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).
