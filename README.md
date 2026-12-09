# kindle-repeater

Turn a jailbroken **Kindle (11th gen, 2024)** into a **crossband Wi-Fi repeater**: it joins your router on 5 GHz and shares it as a 2.4 GHz hotspot (or the other way round).

Tested on firmware 5.17.1.0.3 with KOReader and KUAL. Other models and firmware are untested.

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
| `extensions/repeater/bin/repeater.sh` | Backend: `start`, `stop`, `band`, `status` |
| `extensions/repeater/repeater.conf` | Hotspot SSID (must start with `DIRECT-`), password, band |
| `extensions/repeater/menu.json` | KUAL menu |
| `extensions/repeater/web/` | Status page for phones, served at `http://192.168.49.1` by KOReader's LuaJIT |
| `extensions/repeater/wpa/` | Alpine wpa_supplicant + libs (see `SOURCE.txt`) |
| `koreader/repeater.koplugin/` | KOReader screen: Settings → Network → Wi-Fi repeater |
| `extensions/repeater/bin/probe*.sh` | Read-only probes used to explore the device |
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

Verified end to end: upstream on 5 GHz (5220 MHz), hotspot on 2.4 GHz ch 6, a phone joined and routed traffic. **Untested:** 5 GHz hotspot, applying a name/password change while running, auto-stop timer (not built).

## Caveats

- Experimental. You run a replaced system binary as root; use at your own risk.
- Upstream signal quality limits throughput; a Kindle antenna is small.
- The device must stay awake; the plugin prevents sleep while running, which drains the battery.
