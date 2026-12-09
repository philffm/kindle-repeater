#!/bin/sh
# Read-only: concurrency + AP capability details.
s() { echo; echo "===== $* ====="; }
s "iw full phy info (combinations)"
iw phy phy0 info 2>&1 | sed -n '/[Ss]oftware interface modes/,$p'
iw phy phy0 info 2>&1 | grep -iA12 'combination'
s "iw version / dev"
iw --version; iw dev
s "wmt / wifi control nodes"
ls -l /dev/wmt* /dev/stpwmt /dev/wifi* 2>&1
ls /proc/net/wlan /proc/wlan 2>&1
ls /sys/module/wlan_drv_gen4m/parameters 2>&1
for f in /sys/module/wlan_drv_gen4m/parameters/*; do [ -f "$f" ] && echo "$f=$(cat $f)"; done
s "wifi.cfg"
cat /lib/firmware/wifi.cfg 2>&1 || find / -name wifi.cfg -xdev 2>/dev/null
s "wpa_supplicant build (AP mode?)"
wpa_supplicant -v 2>&1 | head -3
wpa_supplicant -h 2>&1 | head -30
strings /usr/bin/wpa_supplicant 2>/dev/null | grep -iE 'CONFIG_AP|ap_isolate|wpa_supplicant_create_ap|mode=2|ap_max_inactivity' | head
s "lab126 wifi config"
ls -l /etc/wpa_supplicant* /var/run/wpa_supplicant /var/local/wifi* 2>&1
ps -ef 2>/dev/null | grep -iE 'wpa_supplicant|wifid' | grep -v grep || ps w | grep -iE 'wpa_supp|wifid' | grep -v grep
s "current link"
iw dev wlan0 link
s "iptables nat ok?"
iptables -t nat -L -n 2>&1 | head
echo done.
