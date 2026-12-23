# kindle-repeater

Turn a jailbroken **Kindle (11th gen, 2022)** into a **crossband Wi-Fi repeater**: it joins your router on 5 GHz and shares it as a 2.4 GHz hotspot (or the other way round).

Tested on the 2022 Kindle (firmware 5.17.1.0.3) with KOReader and KUAL. Other models have a **device profile** (`extensions/repeater/devices/`, see below) but are untested; the Paperwhite 2024 has one with the same values.

## What it can do

- **Crossband repeater:** join the router on one band, share a hotspot on the other (or pick the band yourself).
- **Control from the Kindle or a phone:** KOReader screen, KUAL menu, and a status page at `http://192.168.49.1` (live throughput, devices, band, stop).
- **Ad and tracker filter** for hotspot devices (`ADBLOCK=1`, DNS level).
- **Auto-stop** after N minutes and **battery guard** below N % (`AUTOSTOP`, `MINBATT`).
- **Guard:** decide per device which internet names it may reach, for example to set up a new Kindle without letting it download a firmware update. Modes `off`, `watch`, `approve`; see [docs/GUARD.md](docs/GUARD.md).

## Screenshots

| KOReader, running | KOReader, off | Phone page |
|---|---|---|
| <img src="docs/kindle-running.png" width="260"> | <img src="docs/kindle-off.png" width="260"> | <img src="docs/phone.png" width="200"> |

The images use made-up network names and passwords. `tools/screenshots/make.sh /path/to/KOReader.app` renders the KOReader ones with the real plugin in KOReader's desktop build and a fake backend; the phone page is `extensions/repeater/web/index.html` with mock data.

## How it works

The Kindle's MediaTek Wi-Fi driver doesn't allow a plain access point next to the client interface, but it does allow a **P2P group owner** (`p2p0`) beside `wlan0`. The repeater uses that:

1. Writes `P` to `/dev/wmtWifi` to create `p2p0`.
2. Swaps in an Alpine **wpa_supplicant 2.12.1** (built with P2P; Amazon's has none) and restarts `wifis`. Amazon's wifid reconnects upstream through it, so no upstream password is needed.
3. Starts a persistent P2P group with a fixed SSID and password (`DIRECT-…`), on a different band from the upstream (multi-channel concurrency).
4. Runs `udhcpd` on `192.168.49.0/24`, enables NAT with iptables and serves a status page.

Nothing is permanent: a reboot undoes the supplicant swap.

## Layout

| Path | What |
|---|---|
| `extensions/repeater/bin/repeater.sh` | Backend: `start`, `stop`, `band`, `status`, `guard` |
| `extensions/repeater/web/dns.lua` | DNS forwarder: ad filter and the guard's name decisions |
| `extensions/repeater/devices/` | One profile per Kindle model (interface names, driver node, wpa_supplicant path); [devices/README.md](extensions/repeater/devices/README.md) |
| `extensions/repeater/repeater.conf` | Hotspot SSID (must start with `DIRECT-`), password, band |
| `extensions/repeater/menu.json` | KUAL menu |
| `extensions/repeater/web/` | Status page for phones, served at `http://192.168.49.1` by KOReader's LuaJIT |
| `extensions/repeater/wpa/` | Alpine wpa_supplicant + libs (see `SOURCE.txt`) |
| `koreader/repeater.koplugin/` | KOReader screen: Settings → Network → Wi-Fi repeater |
| `extensions/repeater/bin/probe*.sh` | Read-only probes used to explore the device |
| `tests/guard/` | Guard tests (`sh tests/guard/run.sh`; `NETNS=1` adds the real-kernel firewall test) |
| `tools/screenshots/` | Script and fake backend that render the README screenshots |

## Install

1. Copy `extensions/repeater` to `/mnt/us/extensions/` and `koreader/repeater.koplugin` to `/mnt/us/koreader/plugins/` on the Kindle.
2. **Edit `repeater.conf`**: set your own hotspot password (8–63 characters).
3. Restart KOReader.

## Use

- **KOReader:** Settings → Network → *Wi-Fi repeater*. Toggle, pick band (Crossband / 5 GHz / 2.4 GHz), change upstream network, edit hotspot name and password, scan the QR code to join.
- **KUAL:** *Repeater* → Start / Stop.
- **Phone:** join the hotspot, open `http://192.168.49.1` for live throughput, devices, band switch and Stop.

## Status

Verified end to end: upstream on 5 GHz (5220 MHz), hotspot on 2.4 GHz ch 6, a phone joined and routed traffic. **Untested:** 5 GHz hotspot, applying a name/password change while running.

**Guard:** tests pass in a Linux VM (fake sockets and iptables, plus real iptables in network namespaces). On a Kindle it has been installed, started in `watch` and `approve`, it recorded the names a second Kindle asked for and set up the firewall chains (all forwarded traffic from the guarded device dropped until a name is allowed). Not yet confirmed on a device: a live block of a name while a device keeps asking.

## Other Kindle models

What differs between models is in `extensions/repeater/devices/<model>.conf`; the script picks the profile by the battery chip and screen size and falls back to `generic.conf`. On a model that is not listed, run **KUAL ▸ Repeater ▸ Check this Kindle** (or `sh repeater.sh check` over SSH): it only reads, writes `repeater-check.txt` with no network names or serial numbers, and says which of the things the repeater needs (Wi-Fi driver node, P2P support, system wpa_supplicant, tools) are missing. Add a profile as described in [devices/README.md](extensions/repeater/devices/README.md) and report how it went. A Kindle whose Wi-Fi chip is not a MediaTek one (other driver, other way to create the P2P interface) needs more than a profile.

## Caveats

- Experimental. You run a replaced system binary as root; use at your own risk.
- Upstream signal quality limits throughput; a Kindle antenna is small.
- The device must stay awake; the plugin prevents sleep while running, which drains the battery.
