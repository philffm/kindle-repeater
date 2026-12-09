#!/bin/sh
# Read-only (p2p_find only scans briefly): is P2P usable, and what does the firewall look like?
s() { echo; echo "===== $* ====="; }
s "wpa_supplicant.conf (psk redacted)"
sed -E 's/(psk|password)=.*/\1=<redacted>/' /etc/wpa_supplicant.conf
s "binary p2p/ap support"
for k in p2p_group_add p2p_find CONFIG_P2P p2p_disabled p2p_no_group_iface "AP mode" wpa_supplicant_create_ap P2P-GROUP-STARTED; do
  printf '%-28s %s\n' "$k" "$(strings /usr/bin/wpa_supplicant | grep -c "$k")"
done
s "running instance"
wpa_cli -i wlan0 status 2>&1 | grep -vE 'psk|passphrase'
wpa_cli -i wlan0 get p2p_disabled 2>&1
echo "--- p2p_find:"; wpa_cli -i wlan0 p2p_find 5 2>&1
sleep 3
echo "--- p2p_stop_find:"; wpa_cli -i wlan0 p2p_stop_find 2>&1
wpa_cli -i wlan0 interface 2>&1
ls -l /var/run/wpa_supplicant/
iw dev
s "firewall"
iptables -L -n -v 2>&1
iptables -t nat -S 2>&1
iptables -t mangle -S 2>&1 | head -20
s "routing / dns"
ip route; cat /etc/resolv.conf 2>&1
s "screen + power tools"
for b in eips fbink lipc-set-prop nohup setsid udhcpd; do printf '%-14s %s\n' $b "$(command -v $b || echo MISSING)"; done
lipc-get-prop com.lab126.powerd preventScreenSaver 2>&1
iw dev wlan0 get power_save 2>&1
s "wifid hints"
ls /etc/upstart 2>/dev/null | grep -iE 'wifi|wpa|net'
grep -rlE 'wpa_supplicant' /etc/upstart 2>/dev/null | head
for f in $(grep -rlE 'wpa_supplicant' /etc/upstart 2>/dev/null | head -2); do echo "--- $f"; cat $f; done
echo done.
