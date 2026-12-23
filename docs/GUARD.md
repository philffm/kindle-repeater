# Repeater guard

Lets you decide, per device, which internet names it may use while it is on the repeater's hotspot.
Made for setting up a new Kindle without letting it update its firmware.

**Tested in a Linux VM** with a fake `socket`, a fake `iptables` and (for the IP rules) real
iptables in network namespaces. **On a Kindle:** installed and started, LuaJIT compiles both Lua
files, `iptables` 1.4.15 accepts user chains, and in `watch` and `approve` it recorded the names a
second Kindle asked for and built the firewall chains. A live block of a name that is asked again
is not yet confirmed on a device.

## Modes (`GUARD` in repeater.conf, default `off`)

| mode | guarded devices | everything else |
|---|---|---|
| `off` | nothing changes | as before |
| `watch` | work as usual; every name they ask for is listed (name, count, first/last time, device) | as before |
| `approve` | only names you allowed get an answer; the rest get `0.0.0.0` (5 s) and wait in a list. IPs are also blocked: only the IPs of allowed answers are let through | as before |

"Guarded" = the device's MAC is in `extensions/repeater/guarded.txt`. Other devices (your phone) are never touched.
The ad/tracker filter (`ADBLOCK`) works as before and is applied first.

## New device, step by step

1. Start the repeater. Join with your phone, open the status page (192.168.49.1), open the **Guard** card.
2. Join the new Kindle to the hotspot. It shows up under DEVICES. Tap **Guard** on it.
3. Set the mode to **Approve** (or **Watch** first to just look at what it asks).
4. Under WAITING FOR YOUR OK, tap **Block** for names with firmware / update / ota in them,
   **Allow session** for what setup needs (gone when the hotspot stops), **Allow always** to keep it.
5. Repeat while the Kindle retries (the page refreshes every 3 s while the card is open).
6. Same from the Kindle: KUAL menu "Guard: approve new devices / watch only / off", or
   `repeater.sh guard approve|watch|off`, `repeater.sh guard add|del <mac>`.

Turn it off: tap **Off**, KUAL "Guard: off", or `repeater.sh guard off`. Stopping the repeater also removes all guard rules and session files.
Files: `guarded.txt`, `allow.txt`, `deny.txt` (persistent, one name/MAC per line, `#` comments); `$RUN/allow.session`, `$RUN/deny.session` (until stop).

## How it works

- `dns.lua` finds the device of each query by IP -> MAC (`/proc/net/arp`, fallback `dumpleases`). Unknown MAC: not guarded in watch, **guarded in approve**.
- Allow/deny match subdomains (allowing `example.com` allows `a.example.com`). Deny beats allow. Allowing a name removes the same exact name from deny and the other way round.
- IP layer (approve only): `FORWARD 1: -i <go> -o wlan0 -j REPGUARD`. `REPGUARD` returns for every known non-guarded device (added within about 2 s of a device appearing; a phone that joins while approve is on may wait that long), then jumps to `REPGUARDG`: drop tcp 53 and 853, accept the IPs `dns.lua` learned from allowed answers (kept until the TTL, at least 300 s, at most 1 h, max 512, swept once a minute), drop the rest. A name's IP is let through *before* the client gets the answer.
- Never learned: 0/8, 10/8, 127/8, 169.254/16, 172.16/12, 192.168/16, 224/4 and up (so an allowed name cannot point a device at your home LAN). IPv6 answers are ignored; IPv6 forwarding is not enabled on this repeater.
- The web page changes things only via POST, only with strictly checked values, and refuses every POST from a guarded device (or a device with unknown MAC while the guard is on). `server.lua` talks to `dns.lua` through `$RUN/guard.cmd` (append-only), `guard.pending`, `guard.info`.
- A mode change never restarts the hotspot, wpa_supplicant or dns.lua. A band change rebuilds the rules (and `dns.lua` restarts, so learned IPs are re-learned on the next lookup).
- Guard problems never stop the hotspot: failed iptables calls and broken files are logged and DNS protection keeps working; a bad `GUARD` value counts as `off`.
- `iptables` features used: user chains, `-s -d -i -o`, `-p tcp --dport`, `-j ACCEPT/DROP/RETURN`, `-C -I -A -D -F -X -S`. Nothing new beyond what the original script uses (no `-m mac/set/multiport`).

## What it does NOT protect

- A device that is on the upstream Wi-Fi by itself (e.g. your home network) or on another network.
- A device that is not in `guarded.txt` (or changes its MAC). The guard trusts MACs; it is not a defence against someone who spoofs them.
- An allowed name that is itself a firmware server. You judge the names.
- Everything an allowed IP serves: a learned IP is open for all guarded devices and all ports except tcp 53/853 (shared hosting, DoH on an allowed host, ...).
- IPv6, and guarded devices talking to the Kindle itself (ssh, other services; `INPUT` from the hotspot is accepted as before). The web page refuses their changes, nothing else.
- No built-in list of Amazon update servers. Anything not approved is blocked, that is the point.
- Not tested: the real busybox `dumpleases` output across firmware versions, and what Amazon's setup flow needs in order to work.
- `watch` does not block anything, not even names in `deny.txt`. Only `approve` blocks.

## Tests

`sh tests/guard/run.sh` (add `NETNS=1` for the kernel test; needs sudo). Needs lua5.1 or lua, python3, dash; busybox for the second shell.
