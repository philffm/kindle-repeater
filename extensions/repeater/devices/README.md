# Device profiles

One file per Kindle model, shell `KEY=value` lines. `repeater.sh` picks the file whose two lines
`#match_battery=` and `#match_panel=` equal this Kindle's battery chip (name in `/sys/class/power_supply`) and
screen size (`/sys/class/graphics/fb0/modes`); no match means `generic.conf`. `repeater.sh check` prints both values and
says what is missing on this Kindle (no network names or serial numbers, safe to paste into an issue).

| Key | Meaning | KT5 |
|---|---|---|
| `DEVICE_NAME`, `STATUS` | shown in the log; `tested` or `untested` | |
| `UP`, `P2PIF` | the Wi-Fi interface of the router connection and the one the driver adds for the hotspot | wlan0, p2p0 |
| `WIFI_NODE`, `WIFI_P2P_MODE`, `P2P_SETTLE` | the driver node, what to write to it so it adds `P2PIF`, seconds to wait | /dev/wmtWifi, P, 3 |
| `WPA_BIN`, `WPA_CONF` | the system's wpa_supplicant (replaced by a bind mount until reboot) and its config | /usr/bin/wpa_supplicant, /etc/wpa_supplicant.conf |
| `WIFI_SVC` | the Upstart job that runs it | wifis |
| `WPA_LD` | the loader of the bundled wpa_supplicant (`wpa/lib/`) | ld-musl-armhf.so.1 |
| `WAKE_LOCK` | 1 = hold a wake lock while running | 1 |

Add a model: run `sh repeater.sh check` over SSH or from KUAL, copy `generic.conf`, add the two `#match_` lines,
change what `check` marks MISSING, test with `repeater.sh start` and report what happened.
