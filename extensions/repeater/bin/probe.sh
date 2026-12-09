#!/bin/sh
# Kindle Wi-Fi repeater feasibility probe.
# Run on the Kindle (SSH via KOReader/USBNetwork, or KUAL "run script"):
#   sh /mnt/us/probe.sh > /mnt/us/probe.txt 2>&1
# Read-only: changes nothing on the device.

s() { echo; echo "===== $* ====="; }

s "kernel / firmware"
uname -a
cat /etc/prettyversion.txt 2>/dev/null
cat /proc/cpuinfo | grep -iE 'hardware|model name|processor' | head

s "network interfaces"
ls -l /sys/class/net/
ip addr 2>/dev/null || ifconfig -a

s "wireless phys (nl80211 / cfg80211)"
ls -l /sys/class/ieee80211/ 2>/dev/null || echo "no /sys/class/ieee80211 -> driver may not be cfg80211"
for p in /sys/class/ieee80211/*; do
  [ -d "$p" ] && echo "$p -> $(readlink -f $p/device/driver 2>/dev/null)"
done

s "wifi driver / chip"
for n in /sys/class/net/*; do
  [ -e "$n/wireless" ] || [ -e "$n/phy80211" ] || continue
  echo "$n driver: $(readlink -f $n/device/driver 2>/dev/null)"
  cat $n/device/uevent 2>/dev/null
done
lsmod 2>/dev/null
dmesg 2>/dev/null | grep -iE 'wlan|wifi|mt76|mt66|mt79|wmt|gen4|cfg80211|ath|brcm|bcmdhd|rtl|nl80211' | tail -60

s "iw (interface combos = key question)"
if command -v iw >/dev/null; then
  iw list | sed -n '/Supported interface modes/,/Supported commands/p'
  iw list | grep -iE 'Band|MHz' | head -60
  iw dev
else
  echo "iw not present -> need static armhf iw binary"
fi

s "userland tools present?"
for b in hostapd wpa_supplicant wpa_cli udhcpd dnsmasq iptables brctl ebtables lipc-get-prop; do
  printf '%-16s %s\n' "$b" "$(command -v $b || echo MISSING)"
done
ls /usr/sbin/ /usr/bin 2>/dev/null | grep -iE 'hostap|wpa|wifi|mtk|wmt'

s "kernel features"
if [ -r /proc/config.gz ]; then
  zcat /proc/config.gz | grep -E 'CONFIG_(NETFILTER|NF_NAT|NF_CONNTRACK|IP_NF_IPTABLES|IP_NF_NAT|IP_NF_TARGET_MASQUERADE|NFT_|BRIDGE|IP_FORWARD|MODULES|CFG80211|MAC80211|MT)[A-Z0-9_]*='
else
  echo "/proc/config.gz not available"
fi
cat /proc/net/ip_tables_names 2>/dev/null || echo "no ip_tables_names (iptables not loaded/compiled)"
cat /proc/sys/net/ipv4/ip_forward
ls /lib/modules/$(uname -r)/ 2>/dev/null | head

s "current wifi state (lab126)"
lipc-get-prop com.lab126.wifid cmState 2>/dev/null
lipc-get-prop com.lab126.wifid currentEssid 2>/dev/null
cat /proc/net/wireless 2>/dev/null
ps | grep -iE 'wpa|wifid|hostapd' | grep -v grep

s "firmware files"
ls -R /lib/firmware 2>/dev/null | grep -iE 'mt|wifi|wlan|bin' | head -40

echo; echo "done."
