# Mac mini exit gateway

This folder turns an Apple Silicon Mac mini into a private VPN gateway for your phone, your
laptop and the devices at home. You answer three questions once; the scripts do the rest.

## What you get

- **Your own exit node.** With the Tailscale app on a phone or laptop, one tap sends all of
  that device's traffic through your Mac mini and out through your own proxy subscription,
  wherever the device is.
- **A proxy for the home network.** Devices at home can use the Mac mini as their proxy too.
- **No leaks.** A firewall inside the gateway lets only proxy traffic out. If the proxy is
  down or misconfigured, traffic stops. It never falls back to the open internet.
- **It heals itself.** A watchdog checks the proxy every second and restarts a frozen one
  (about 6 seconds from freeze to working). A second watchdog on the Mac restarts the gateway
  when Tailscale stops answering.
- **It comes back after a power cut.** With FileVault off, everything starts by itself.

## What you need

- An Apple Silicon Mac mini (M1, M2, M4 or newer) with macOS, and your admin password.
- Internet for the Mac mini: Wi-Fi at first, an Ethernet cable later.
- The subscription link of your proxy provider, the one made for Clash or Mihomo clients.
- A Tailscale account (free): sign up at <https://login.tailscale.com>.
- About 30 minutes for the first run. It downloads about 1 GB in total.

## Quick start: three steps

### 1. Run the setup on the Mac mini

Put this folder on the Mac mini, for example on the Desktop. Open Terminal (Applications,
Utilities) and run these two lines:

```sh
cd ~/Desktop/mac-exit-gateway
./setup.sh
```

To see the whole plan first, run `./setup.sh --dry-run`. It installs nothing and changes
nothing outside this folder. (It does write your answers to `.env` and the files to `rendered/`,
so that you can look at them.)

The setup asks three things:

1. Your subscription link. You paste it unseen (nothing is typed on screen) and press Return.
2. Your home network. It shows what it found, for example `192.168.1.0/24`. Press Return.
3. Where the Mac mini is now: `1` for Wi-Fi on the desk, `2` for the Ethernet cable.

Then it asks for your Mac password and works for a few minutes. Twice it shows a Tailscale
sign-in link and opens it in your browser: once for the Mac mini, once for the gateway. Sign in
and click **Connect** both times. The last lines tell you the two steps below.

If a step ever stops (a download, a sign-in), run `./setup.sh` again. It continues where it
stopped and never makes anything twice.

### 2. Approve the exit node

In the Tailscale admin console (<https://login.tailscale.com/admin/machines>) find the machine
called **exit-gateway**. Open its menu (`...`), choose **Edit route settings**, tick **Use as
exit node** and save. Until then, phones cannot select it.

### 3. Pick the exit node on your phone or laptop

Open the Tailscale app, tap **Exit node** and pick **exit-gateway**. That is all.

## From the desk to its final place

On the desk the Mac mini is online through Wi-Fi. When it sits in its final place with the
Ethernet cable, run this on the Mac mini:

```sh
./switch-to-ethernet.sh
```

The gateway is offline for about a minute. Afterwards it has its own address on the home
network, the Mac's watchdog starts, and the script offers to switch the Wi-Fi off (one network
path is enough and one that can go wrong fewer). At the end, reserve the gateway's address in
your router (a DHCP reservation for its address), so it keeps it.

Should the move fail (the VM does not come back, or it gets no address), the script puts the
old network back by itself and says so. Nothing is left half changed; you can simply run it
again.

## Day to day

| You want to | Run |
|---|---|
| See if everything is healthy (a green / red list) | `./verify.sh` |
| Use another country or node as your exit | `./nodes.sh`, then type a number |
| Change your subscription link or the home network | `./setup.sh --ask` |
| Run the setup again after a problem | `./setup.sh` |
| See the whole plan without installing anything | `./setup.sh --dry-run` |
| Remove the gateway completely | `./uninstall.sh` |

`verify.sh` is safe to run at any time. It only reads.

## If something is not right

| What you see | What to do |
|---|---|
| `setup.sh` stops with "no answer came in" | Run it in Terminal as shown above, with the window in front. |
| "Homebrew is missing" | Install Homebrew with the one line on <https://brew.sh>, then run `./setup.sh` again. |
| The Mac mini has the Tailscale app (the menu bar icon) | The gateway uses Tailscale's system daemon instead, and two variants on one Mac conflict. Quit the app (its menu: Quit Tailscale) and move it to the Trash, then run `./setup.sh` again. |
| A Tailscale sign-in did not finish | Run `./setup.sh` again. It only asks for the sign-in that is missing. |
| `verify.sh`: "the gateway is not an exit node option yet" | Step 2 above: approve the exit node in the Tailscale admin console. |
| `verify.sh`: "no internet through the gateway's exit node" | Your subscription's current node does not work. Pick another one with `./nodes.sh`. If none works, check the link with `./setup.sh --ask`. |
| The phone does not list exit-gateway | Wait a minute and reopen the Tailscale app. Then check step 2, and run `./verify.sh` on the Mac. |
| The phone is on the exit node but a site hangs | Video calls and some apps first try QUIC (UDP port 443). The gateway refuses that on purpose, so the app falls back to TCP within a moment. |
| `ping` fails on the phone | Normal. Ping is not proxied (it would show your home address), so the gateway refuses it. |
| `switch-to-ethernet.sh`: "no link" | Plug the Ethernet cable into the Mac mini and the router. |
| The gateway is gone after a power cut | FileVault is probably on: the Mac waits at its login screen. Log in once, or turn FileVault off (see below). Then run `./verify.sh`. |
| Anything else | Run `./verify.sh`. Its last lines name where the logs are. |

## Uninstall

```sh
./uninstall.sh
```

It asks you to type `remove`. It deletes the system services, the VM with everything inside
it (your subscription link too), the service account, the network helper and this folder's
`.env` and `rendered/`. The Homebrew packages, Tailscale on the Mac and the power settings
stay; the script lists how to remove those too.

## How it works, in plain words

The setup puts a small Linux system (Ubuntu 26.04, 4 cores, 2.0 GB of memory, 8 GB of disk)
into a virtual machine on the Mac mini, with Apple's own virtualization. Nothing of the Mac is
visible inside it. The Mac can do everything else at the same time.

Inside that VM:

- **A firewall** (nftables) with one rule above all: traffic from exit-node devices may only
  go into the proxy. It starts before the network does, so there is no window at boot where
  anything slips out. Measured: 0 of 13 leak tests escaped, also with the proxy stopped.
- **Mihomo**, the proxy. It loads your subscription itself, once a day, and keeps a copy, so
  the node list stays current. The firewall hands connections to it inside the kernel, which is
  fast: a lab test measured 130 Gbit/s through it. Your own line and your node are the limit,
  never the gateway.
- **Tailscale** (tailscaled), which gives the gateway its place in your tailnet.
- **gw-watch**, a small watchdog (0.5 MB of memory, no dependencies). Every second it sends a
  test packet through both paths a phone uses. After three failures it repairs the rules, and
  if the proxy is frozen it restarts it. Measured: a frozen proxy is back after 5.9 seconds.
- **A controller with a secret** that only root inside the VM knows, so no other program there
  can reconfigure the proxy.

On the Mac mini:

- A hidden service account, `vmhost`, owns the VM. The gateway needs nobody to be logged in.
- **A boot daemon** that starts the VM when the Mac starts. The VM is ready about 3 seconds
  after it starts; a real power cut adds the time macOS itself needs to boot.
- **The canary**, a second watchdog that probes the gateway through Tailscale and through the
  home network, every 10 seconds. If Tailscale stops answering it repairs, restarts, and only
  as a last resort restarts the VM.
- **link-watch**, which logs every change of the Ethernet link.
- Power settings: the Mac never sleeps and restarts after a power cut.

## Your subscription link

The link is stored in two places only, both readable by you alone: `.env` in this folder and
the proxy's config file inside the VM (root only). It is never printed, never logged and never
passed to a command. Files with mode 600 and a private `rendered/` folder hold everything that
is made from it. Do not commit `.env` or `rendered/` anywhere; `.gitignore` already keeps them
out of git. `./uninstall.sh` deletes both.

**FileVault:** with FileVault on, the Mac waits for a password after a power cut and the
gateway starts only after somebody logs in. For a gateway that must come back on its own, turn
FileVault off (System Settings, Privacy & Security) before you rely on it. The scripts do not
change it.

**Do not make the Mac mini use its own gateway as its exit node.** That would cut the Mac off
from the gateway it is running. `verify.sh` warns if it happens.

## What is tested, and what is not

- The gateway pieces (firewall, policy routes, proxy settings, the watchdog, the canary) are
  the ones verified in a stress lab on 8 Dec 2026: 145 of 145 checks passed, in a throwaway VM
  with stand-ins for Tailscale and for the proxy nodes.
- The watchdog's 46 unit tests and the host scripts' tests pass, and this folder's own test
  suite (`./test-setup.sh`) runs every script in a sandbox where every system command is a
  stand-in. The dry runs make no changing call at all.
- The real thing, a real Tailscale inside the VM and a real subscription on a real Mac mini,
  was not part of that lab. After your first run, `./verify.sh` is the proof: every line that
  is green was checked live on your Mac.

## The files in this folder

| Path | What it is |
|---|---|
| `setup.sh` | The install. Three questions, then everything. |
| `switch-to-ethernet.sh` | Moves the gateway from Wi-Fi to the cable. |
| `verify.sh` | The health checklist. |
| `nodes.sh` | Lists the nodes of your subscription and picks the exit. |
| `uninstall.sh` | Removes everything. |
| `test-setup.sh` | The kit's own tests. They change nothing on the Mac. |
| `lib/common.sh` | What the scripts share. |
| `templates/` | The files that hold your answers, before they are filled in. |
| `guest/` | What goes into the VM: the firewall, the units, the installer (`provision.sh`) and the VM's control helper (`gw-ctl`). |
| `host/` | The Mac's watchdogs and their tests. |
| `gw-watch/` | The watchdog, in Rust, with its unit tests. |
| `extras/login-lock.plist` | Optional: locks the screen after an automatic login. Only needed if you turn on automatic login; the gateway does not need it. |
| `.env`, `rendered/` | Made by `setup.sh`. Private. Never share them. |

## Advanced

- **Answers.** `.env` holds the answers (`SUBSCRIPTION_URL`, `HOME_LAN`, `STAGE`) and what the
  scripts fill in (the controller secret, the VM's fixed MAC, the Tailscale addresses). Edit it
  with `./setup.sh --ask`, not by hand.
- **Another exit node.** `EXIT` starts on the first node of the subscription. `./nodes.sh`
  picks another one and mihomo remembers it across restarts.
- **Node failover** (moving all traffic to another node when the current one is blocked) is
  off. It needs a primary node and backup nodes named by hand; see `templates/gw-watch.env`.
- **Your own routing rules** go into `templates/mihomo-config.yaml` above the line
  `MATCH,EXIT`. The lines above it are the ones that keep the watchdog and the home network
  safe: leave them as they are.
- **Versions.** The VM image, mihomo and Tailscale's signing key are pinned by checksum in
  `templates/lima-gw.yaml` and `guest/provision.sh`. To update, change the version, the link
  and the checksum together, then run `./setup.sh` and `./test-setup.sh`.
