#!/bin/sh
# Kindle Wi-Fi repeater backend.
#   upstream   = wlan0 (managed, still driven by Amazon's wifid)
#   downstream = p2p0 as Wi-Fi Direct group owner (P2P-GO) + udhcpd + NAT
#
#   repeater.sh start [freq|auto]   freq e.g. 2437 (2.4 GHz ch6) / 5180 (5 GHz ch36)
#   repeater.sh stop
#   repeater.sh band <freq|auto>    move the hotspot without touching upstream
#   repeater.sh status              key=value lines (used by KOReader plugin + web)
#   repeater.sh test [freq] [secs]  start, log every 30 s, stop
#   repeater.sh guard off|watch|approve   guard mode, also while running (see README-guard.md)
#   repeater.sh guard add|del <mac>       mark / unmark a device as guarded
#   repeater.sh guard                     show mode and guarded devices
#
# Env: REPEATER_QUIET=1 -> never draw on the screen with eips (KOReader is showing).
# Everything is temporary: the wpa_supplicant swap is a bind mount, gone on reboot.

EXT=/mnt/us/extensions/repeater
KO=/mnt/us/koreader
RUN=/tmp/repeater
LOG=/mnt/us/repeater.log
NET=192.168.49
UP=wlan0
P2PIF=p2p0
CTRL=/var/run/wpa_supplicant
SSID= PASS= FREQ=auto
AUTOSTOP=0   # minutes until the repeater switches itself off (0 = never)
MINBATT=15   # stop below this battery % unless charging (0 = never)
ADBLOCK=0    # 1 = block ads and trackers for devices on the hotspot (DNS filter)
GUARD=off    # off | watch | approve: names/connections of guarded devices (guarded.txt) must be approved
# What differs between Kindle models lives in devices/<model>.conf (shell "KEY=value" lines, see devices/README.md): the
# interface names, how the driver is told to make the P2P interface, where the system's wpa_supplicant is. A model is picked
# by its fingerprint (battery chip + screen size); an unknown one gets devices/generic.conf. These are the values of the
# first tested model, so a copy without a devices folder behaves as before.
DEVICE_NAME=unknown STATUS=untested
WIFI_NODE=/dev/wmtWifi WIFI_P2P_MODE=P P2P_SETTLE=3
WPA_BIN=/usr/bin/wpa_supplicant WPA_CONF=/etc/wpa_supplicant.conf WIFI_SVC=wifis
WPA_LD=ld-musl-armhf.so.1 WAKE_LOCK=1
fingerprint() {   # "battery-chip panel" of this Kindle, e.g. "bd71827_bat 1072x1448"
	b=$(ls /sys/class/power_supply 2>/dev/null | grep -i bat | head -n 1)
	p=$(sed -n 's/^U:\([0-9x]*\)p.*/\1/p' /sys/class/graphics/fb0/modes 2>/dev/null | head -n 1)
	echo "${b:-?} ${p:-?}"
}
pick_device() {   # the profile whose match_battery and match_panel both fit; generic.conf otherwise
	[ -d $EXT/devices ] || return 0
	fp=$(fingerprint); fb=${fp% *}; fpn=${fp#* }
	for f in $EXT/devices/*.conf; do
		[ -f "$f" ] || continue
		case "$f" in */generic.conf) continue;; esac
		mb=$(sed -n 's/^#match_battery=//p' "$f" | head -n 1); mp=$(sed -n 's/^#match_panel=//p' "$f" | head -n 1)
		[ -n "$mb" ] && [ -n "$mp" ] && [ "$mb" = "$fb" ] && [ "$mp" = "$fpn" ] && { echo "$f"; return 0; }
	done
	[ -f $EXT/devices/generic.conf ] && echo $EXT/devices/generic.conf
}
PROFILE=$(pick_device); [ -n "$PROFILE" ] && . "$PROFILE"
[ -f $EXT/repeater.conf ] && . $EXT/repeater.conf
mkdir -p $RUN

log() { echo "$(date '+%H:%M:%S') $*" >> $LOG; }
say() { [ "$REPEATER_QUIET" = 1 ] || eips 0 "$1" "$(printf '%-48s' "$2")" >/dev/null 2>&1; }
wpa() { $RUN/wpa/lib/$WPA_LD --library-path $RUN/wpa/lib $RUN/wpa/wpa_cli -p $CTRL "$@"; }
setstate() { echo "$1" > $RUN/state; [ -n "$2" ] && echo "$2" > $RUN/error || rm -f $RUN/error; log "state=$1 $2"; }
getstate() { cat $RUN/state 2>/dev/null || echo off; }

lock() {
	i=0
	until mkdir $RUN/lock 2>/dev/null; do
		# stale lock (owner gone)?
		p=$(cat $RUN/lock/pid 2>/dev/null)
		[ -n "$p" ] && [ ! -d /proc/$p ] && { rm -rf $RUN/lock; continue; }
		i=$((i + 1)); [ $i -gt 120 ] && { log "lock timeout"; exit 1; }
		sleep 1
	done
	echo $$ > $RUN/lock/pid
	trap 'rm -rf $RUN/lock' EXIT
}

restart_wifis() { initctl restart $WIFI_SVC >> $LOG 2>&1 || { stop $WIFI_SVC; start $WIFI_SVC; } >> $LOG 2>&1; }

wait_upstream() {
	i=0
	while [ $i -lt 60 ]; do
		wpa -i $UP status 2>/dev/null | grep -q '^wpa_state=COMPLETED' && return 0
		sleep 1; i=$((i + 1))
	done
	return 1
}

upfreq() { iw dev $UP link 2>/dev/null | awk '/freq:/{print $2; exit}'; }

# auto = crossband: hotspot on the band the upstream is NOT using
pick_freq() {
	f=$1
	if [ -z "$f" ] || [ "$f" = auto ]; then
		u=$(upfreq)
		if [ -n "$u" ] && [ "$u" -lt 3000 ]; then f=5180; else f=2437; fi
	fi
	echo $f
}

go_if() { iw dev | awk '/Interface/{i=$2} /type P2P-GO/{print i; exit}'; }

write_configs() {
	GID=$(stat -c %g $CTRL 2>/dev/null || echo 150)
	sed '/^ctrl_interface=/d' $WPA_CONF > $RUN/wpa.conf
	cat >> $RUN/wpa.conf <<-EOF
	ctrl_interface=DIR=$CTRL GROUP=$GID
	p2p_disabled=1
	EOF
	cat > $RUN/p2p.conf <<-EOF
	ctrl_interface=DIR=$CTRL GROUP=$GID
	device_name=Kindle-Repeater
	device_type=1-0050F204-1
	p2p_no_group_iface=1
	p2p_go_ht40=1
	p2p_go_vht=1
	p2p_ssid_postfix=-Kindle
	persistent_reconnect=1
	EOF
	# fixed SSID/password = persistent group 0 (phones auto-rejoin)
	PERSIST=
	if [ -n "$SSID" ] && [ -n "$PASS" ]; then
		printf 'network={\n\tssid="%s"\n\tpsk="%s"\n\tproto=RSN\n\tkey_mgmt=WPA-PSK\n\tpairwise=CCMP\n\tauth_alg=OPEN\n\tmode=3\n\tdisabled=2\n}\n' "$SSID" "$PASS" >> $RUN/p2p.conf
		PERSIST="persistent=0"
	fi
	cat > $RUN/wpa_supplicant <<-EOF
	#!/bin/sh
	exec $RUN/wpa/lib/$WPA_LD --library-path $RUN/wpa/lib $RUN/wpa/wpa_supplicant \\
	  -t -c $RUN/wpa.conf -i $UP -D nl80211 \\
	  -N -c $RUN/p2p.conf -i $P2PIF -D nl80211 >> $RUN/wpa_supplicant.log 2>&1
	EOF
	chmod 755 $RUN/wpa_supplicant
}

# create the group on $1 MHz and bring up DHCP/NAT/web on it
# DNS forwarder (+ blocklist). Always runs while the hotspot is up; blocks only while $RUN/dns.block exists.
dns_up() {
	[ -x $KO/luajit ] && [ -f $EXT/web/dns.lua ] || return 0
	[ -f $RUN/dns.pid ] && [ -d /proc/$(cat $RUN/dns.pid) ] && return 0
	if [ "$ADBLOCK" = 1 ]; then touch $RUN/dns.block; else rm -f $RUN/dns.block; fi
	gi=$(cat $RUN/go_if 2>/dev/null)
	(cd $KO && setsid nohup ./luajit $EXT/web/dns.lua $NET.1 $EXT/blocklist.txt $RUN/dns.block $RUN/dns.stats $EXT $RUN "$gi" iptables >> $RUN/dns.log 2>&1 & echo $! > $RUN/dns.pid)
	GO=$(cat $RUN/go_if 2>/dev/null)
	# devices with their own DNS server (8.8.8.8 ...) go through the filter too
	iptables -t nat -C PREROUTING -i $GO -p udp --dport 53 -j REDIRECT --to-ports 53 2>/dev/null ||
		iptables -t nat -I PREROUTING -i $GO -p udp --dport 53 -j REDIRECT --to-ports 53
}
dns_down() {
	GO=$(cat $RUN/go_if 2>/dev/null); [ -z "$GO" ] && GO=$(go_if)
	[ -f $RUN/dns.pid ] && kill $(cat $RUN/dns.pid) 2>/dev/null; rm -f $RUN/dns.pid $RUN/dns.block $RUN/dns.stats
	[ -n "$GO" ] && iptables -t nat -D PREROUTING -i $GO -p udp --dport 53 -j REDIRECT --to-ports 53 2>/dev/null
}

# ---- guard -------------------------------------------------------------------------------------
# Chains (only while GUARD=approve and the hotspot runs), all of them made and removed here:
#   FORWARD 1: -i $GO -o $UP -j REPGUARD
#   REPGUARD   RETURN for every device that is not guarded (dns.lua adds them), then -j REPGUARDG
#   REPGUARDG  drop tcp 53 / 853, ACCEPT -d <IPs of approved names> (dns.lua), DROP
# dns.lua reads $RUN/guard.mode ("<mode> <generation>") once a second. A mode change never
# restarts the hotspot, wpa_supplicant or dns.lua. Nothing in here may make a start fail.
guard_mode_file() { echo "$GUARD $(date +%s).$$" > $RUN/guard.mode; }

guard_chain_down() {
	[ -f $RUN/guard.chain ] || return 0
	gg=$(cat $RUN/go_if 2>/dev/null); [ -z "$gg" ] && gg=$(go_if)
	[ -n "$gg" ] && while iptables -D FORWARD -i $gg -o $UP -j REPGUARD 2>/dev/null; do :; done
	for n in 1 2 3; do
		iptables -F REPGUARD 2>/dev/null; iptables -F REPGUARDG 2>/dev/null
		iptables -X REPGUARD 2>/dev/null; iptables -X REPGUARDG 2>/dev/null
		if ! iptables -S REPGUARD >/dev/null 2>&1 && ! iptables -S REPGUARDG >/dev/null 2>&1; then rm -f $RUN/guard.chain; return 0; fi
		sleep 1   # dns.lua may have added a rule just now
	done
	log "guard: could not remove chain REPGUARD"
	return 1
}

guard_chain_up() {
	gg=$(cat $RUN/go_if 2>/dev/null)
	[ -n "$gg" ] || { log "guard: no hotspot interface"; return 1; }
	guard_chain_down
	touch $RUN/guard.chain
	if iptables -N REPGUARDG && iptables -A REPGUARDG -p tcp --dport 53 -j DROP &&
		iptables -A REPGUARDG -p tcp --dport 853 -j DROP && iptables -A REPGUARDG -j DROP &&
		iptables -N REPGUARD && iptables -A REPGUARD -j REPGUARDG &&
		iptables -I FORWARD 1 -i $gg -o $UP -j REPGUARD; then
		return 0
	fi
	log "guard: iptables failed, IP rules removed (DNS guard still works)"
	guard_chain_down
	return 1
}

# put the running hotspot in line with $GUARD (no restart of anything)
guard_apply_now() {
	case "$GUARD" in off|watch|approve) ;; *) log "guard: bad GUARD value, using off"; GUARD=off ;; esac
	if [ "$GUARD" = approve ]; then
		guard_chain_up
		guard_mode_file
	else
		guard_mode_file
		guard_chain_down
	fi
}

guard_apply() { [ "$(getstate)" = running ] && guard_apply_now; return 0; }

# called at the end of group_up (also after a band change); the state is still "starting" then. Never fails.
guard_up() {
	# GUARD=off and no guard state yet: do nothing at all
	[ "$GUARD" = off ] && [ ! -f $RUN/guard.mode ] && [ ! -f $RUN/guard.chain ] && return 0
	guard_apply_now || :
	return 0
}

guard_files_rm() {
	rm -f $RUN/guard.mode $RUN/guard.cmd $RUN/guard.cmd.work $RUN/guard.pending $RUN/guard.info \
		$RUN/guard.pending.tmp $RUN/guard.info.tmp $RUN/allow.session $RUN/deny.session \
		$RUN/allow.session.tmp $RUN/deny.session.tmp
}

guard_mac() {
	m=$(echo "$1" | tr 'A-F' 'a-f')
	case "$m" in
	[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]) echo "$m" ;;
	*) return 1 ;;
	esac
}

# lines of guarded.txt without comments, one MAC each
guard_list() { awk '{sub(/#.*/,""); gsub(/[ \t\r]/,""); if ($0 != "") print tolower($0)}' $EXT/guarded.txt 2>/dev/null; }

do_guard() {
	case "$1" in
	off|watch|approve)
		lock
		set_conf GUARD "$1"; GUARD=$1
		guard_apply
		say 37 "Guard: $1"
		echo "guard=$GUARD" ;;
	add|del)
		mac=$(guard_mac "$2") || { echo "bad mac"; return 1; }
		if [ "$1" = add ]; then
			guard_list | grep -qx "$mac" && return 0
			[ "$(guard_list | wc -l)" -ge 64 ] && { echo "too many devices"; return 1; }
			echo "$mac" >> $EXT/guarded.txt
		else
			guard_list | grep -qx "$mac" || return 0
			awk -v m="$mac" '{x=$0; sub(/#.*/,"",x); gsub(/[ \t\r]/,"",x); if (tolower(x) != m) print}' $EXT/guarded.txt > $EXT/guarded.txt.tmp &&
				mv $EXT/guarded.txt.tmp $EXT/guarded.txt
		fi ;;
	status|"")
		echo "guard=$GUARD"
		guard_list | sed 's/^/guarded=/' ;;
	*) echo "usage: guard off|watch|approve | add <mac> | del <mac>"; return 1 ;;
	esac
}

guard_status() {
	[ "$GUARD" = off ] && return 0
	echo "guard=$GUARD"
	echo "guard_devices=$(guard_list | wc -l)"
	[ -f $RUN/guard.pending ] && echo "guard_pending=$(wc -l < $RUN/guard.pending)"
	return 0
}

group_up() {
	F=$1
	OPTS="ht40"; [ "$F" -gt 4000 ] && OPTS="ht40 vht"
	log "\$ p2p_group_add $PERSIST freq=$F $OPTS"
	wpa -i $P2PIF p2p_group_add $PERSIST freq=$F $OPTS >> $LOG 2>&1
	i=0; GO=
	while [ $i -lt 20 ] && [ -z "$GO" ]; do sleep 1; GO=$(go_if); i=$((i + 1)); done
	[ -z "$GO" ] && { tail -30 $RUN/wpa_supplicant.log >> $LOG 2>/dev/null; return 1; }
	echo $GO > $RUN/go_if

	ip addr flush dev $GO 2>/dev/null
	ip addr add $NET.1/24 dev $GO
	ip link set $GO up

	# every client asks the Kindle's own DNS forwarder (blocks only while ADBLOCK=1); without LuaJIT fall back to the router
	if [ -x $KO/luajit ] && [ -f $EXT/web/dns.lua ]; then DNS=$NET.1; else DNS=$(ip route | awk '/^default/{print $3; exit}'); fi
	cat > $RUN/udhcpd.conf <<-EOF
	start $NET.10
	end $NET.60
	interface $GO
	lease_file $RUN/udhcpd.leases
	pidfile $RUN/udhcpd.pid
	auto_time 5
	opt subnet 255.255.255.0
	opt router $NET.1
	opt dns $DNS
	opt lease 3600
	EOF
	touch $RUN/udhcpd.leases
	udhcpd $RUN/udhcpd.conf >> $LOG 2>&1

	iptables -I INPUT -i $GO -j ACCEPT
	iptables -I INPUT -i lo -d $NET.1 -j ACCEPT   # let the Kindle itself reach the status page
	iptables -I FORWARD -i $GO -o $UP -j ACCEPT
	iptables -I FORWARD -i $UP -o $GO -m state --state RELATED,ESTABLISHED -j ACCEPT
	iptables -t nat -C POSTROUTING -s $NET.0/24 -o $UP -j MASQUERADE 2>/dev/null ||
		iptables -t nat -A POSTROUTING -s $NET.0/24 -o $UP -j MASQUERADE
	echo 1 > /proc/sys/net/ipv4/ip_forward

	dns_up
	# phone status page, bound to the hotspot address only
	if [ -x $KO/luajit ] && [ -f $EXT/web/server.lua ]; then
		(cd $KO && setsid nohup ./luajit $EXT/web/server.lua $NET.1 80 >> $RUN/web.log 2>&1 & echo $! > $RUN/web.pid)
	fi
	guard_up   # last: its jump must sit above the ACCEPT rules inserted above
	return 0
}

group_down() {
	GO=$(cat $RUN/go_if 2>/dev/null); [ -z "$GO" ] && GO=$(go_if)
	[ -f $RUN/web.pid ] && kill $(cat $RUN/web.pid) 2>/dev/null; rm -f $RUN/web.pid
	dns_down
	guard_chain_down
	[ -f $RUN/udhcpd.pid ] && kill $(cat $RUN/udhcpd.pid) 2>/dev/null; rm -f $RUN/udhcpd.pid
	if [ -n "$GO" ]; then
		iptables -D INPUT -i $GO -j ACCEPT 2>/dev/null
		iptables -D INPUT -i lo -d $NET.1 -j ACCEPT 2>/dev/null
		iptables -D FORWARD -i $GO -o $UP -j ACCEPT 2>/dev/null
		iptables -D FORWARD -i $UP -o $GO -m state --state RELATED,ESTABLISHED -j ACCEPT 2>/dev/null
		[ -x $RUN/wpa/wpa_cli ] && wpa -i $P2PIF p2p_group_remove $GO >> $LOG 2>&1
		ip addr flush dev $GO 2>/dev/null
	fi
	rm -f $RUN/go_if
}

do_start() {
	setstate starting
	date +%s > $RUN/since
	log "===== start freq=${1:-$FREQ} ====="
	# run from tmpfs so USB mass storage can't pull the binaries away
	rm -rf $RUN/wpa && cp -r $EXT/wpa $RUN/wpa && chmod -R 755 $RUN/wpa

	log "device: $DEVICE_NAME ($STATUS) profile=${PROFILE:-none} fingerprint=$(fingerprint)"
	# MTK gen4m: 'P' = STA+P2P concurrent mode -> driver creates p2p0 next to wlan0
	[ -d /sys/class/net/$P2PIF ] || { echo $WIFI_P2P_MODE > $WIFI_NODE; sleep $P2P_SETTLE; }
	[ -d /sys/class/net/$P2PIF ] || { setstate failed "driver did not create $P2PIF"; return 1; }

	write_configs
	say 30 "Repeater: swapping wpa_supplicant..."
	grep -q " $WPA_BIN " /proc/mounts || mount --bind $RUN/wpa_supplicant $WPA_BIN
	restart_wifis

	say 31 "Repeater: waiting for upstream Wi-Fi..."
	wait_upstream || { setstate failed "upstream Wi-Fi did not reconnect"; return 1; }
	lipc-set-prop com.lab126.powerd preventScreenSaver 1
	[ "$WAKE_LOCK" = 1 ] && echo repeater > /sys/power/wake_lock 2>/dev/null   # no deep sleep while the repeater runs
	iw dev $UP set power_save off >> $LOG 2>&1

	F=$(pick_freq "${1:-$FREQ}")
	say 32 "Repeater: hotspot on $F MHz..."
	group_up $F || { setstate failed "driver refused hotspot on $F MHz"; return 1; }

	setstate running
	rm -f $RUN/last_stop
	setsid nohup sh $EXT/bin/repeater.sh watchdog >/dev/null 2>&1 &
	S=$(wpa -i $P2PIF status | sed -n 's/^ssid=//p')
	P=$(wpa -i $P2PIF p2p_get_passphrase)
	log "UP: ssid=$S pass=$P go_freq=$F upstream_freq=$(upfreq)"
	say 33 "SSID: $S"
	say 34 "PASS: $P"
	say 35 "Hotspot $F MHz <- upstream $(upfreq) MHz"
	[ "$GUARD" = off ] || say 37 "Guard: $GUARD"
	return 0
}

do_stop() {
	failed=; [ -f $RUN/error ] && failed=$(cat $RUN/error)
	echo stopping > $RUN/state
	[ -f $RUN/watchdog.pid ] && [ "$(cat $RUN/watchdog.pid)" != "$$" ] && kill $(cat $RUN/watchdog.pid) 2>/dev/null; rm -f $RUN/watchdog.pid
	if [ -n "$STOP_REASON" ]; then echo "$STOP_REASON" > $RUN/last_stop; else rm -f $RUN/last_stop; fi
	log "===== stop ====="
	group_down
	guard_files_rm
	iptables -t nat -D POSTROUTING -s $NET.0/24 -o $UP -j MASQUERADE 2>/dev/null
	echo 0 > /proc/sys/net/ipv4/ip_forward
	cp $RUN/wpa_supplicant.log /mnt/us/repeater-wpa.log 2>/dev/null
	if grep -q " $WPA_BIN " /proc/mounts; then
		umount $WPA_BIN
		restart_wifis
	fi
	lipc-set-prop com.lab126.powerd preventScreenSaver 0
	echo repeater > /sys/power/wake_unlock 2>/dev/null
	rm -f $RUN/since
	if [ -n "$failed" ]; then setstate failed "$failed"; else setstate off; fi
	say 36 "Repeater: stopped, stock Wi-Fi restored."
	[ "$GUARD" = off ] || say 37 ""
}

do_band() {
	[ "$(getstate)" = running ] || { echo "not running"; return 1; }
	F=$(pick_freq "$1")
	setstate starting
	log "===== band -> $F ====="
	write_configs   # refresh SSID/password from repeater.conf
	group_down
	wpa -i $P2PIF reconfigure >> $LOG 2>&1
	group_up $F || { setstate failed "driver refused hotspot on $F MHz"; return 1; }
	setstate running
}

do_status() {
	st=$(getstate)
	echo "state=$st"
	echo "error=$(cat $RUN/error 2>/dev/null)"
	echo "since=$(cat $RUN/since 2>/dev/null)"
	echo "now=$(date +%s)"
	echo "conf_ssid=$SSID"
	echo "conf_pass=$PASS"
	echo "conf_freq=$FREQ"
	echo "autostop=$AUTOSTOP"
	echo "minbatt=$MINBATT"
	echo "adblock=$ADBLOCK"
	[ "$st" = running ] && [ -f $RUN/dns.stats ] && { read dt db < $RUN/dns.stats; echo "dns_total=${dt:-0}"; echo "dns_blocked=${db:-0}"; }
	echo "last_stop=$(cat $RUN/last_stop 2>/dev/null)"
	if [ "$st" = running ] && [ "${AUTOSTOP:-0}" -gt 0 ] 2>/dev/null; then
		echo "autostop_left=$(( $(cat $RUN/since) + AUTOSTOP * 60 - $(date +%s) ))"
	fi
	iw dev $UP link 2>/dev/null | awk '
		/^Connected/ {print "up_bssid=" $3}
		/SSID:/ {sub(/^[ \t]*SSID: /,""); print "up_ssid=" $0}
		/freq:/ {print "up_freq=" $2}
		/signal:/ {print "up_signal=" $2}
		/tx bitrate:/ {print "up_bitrate=" $3}'
	echo "battery=$(lipc-get-prop com.lab126.powerd battLevel 2>/dev/null)"
	echo "charging=$(lipc-get-prop com.lab126.powerd isCharging 2>/dev/null)"
	GO=$(cat $RUN/go_if 2>/dev/null)
	[ "$st" = running ] && [ -n "$GO" ] || { guard_status; return 0; }
	echo "go_if=$GO"
	echo "go_ssid=$(iw dev $GO info | sed -n 's/^[ \t]*ssid //p')"
	echo "go_freq=$(wpa -i $P2PIF status 2>/dev/null | sed -n 's/^freq=//p')"
	echo "go_pass=$(wpa -i $P2PIF p2p_get_passphrase 2>/dev/null)"
	echo "rx_bytes=$(cat /sys/class/net/$GO/statistics/rx_bytes)"
	echo "tx_bytes=$(cat /sys/class/net/$GO/statistics/tx_bytes)"
	# clients: mac|ip|hostname|signal|connected_secs
	[ -f $RUN/udhcpd.pid ] && kill -USR1 $(cat $RUN/udhcpd.pid) 2>/dev/null
	dumpleases -f $RUN/udhcpd.leases 2>/dev/null | awk 'NR>1{print tolower($1), $2, $3}' > $RUN/leases.txt
	# stations from the driver (with signal); the MediaTek driver may not report them on the GO,
	# so also take every reachable ARP neighbour on the GO interface
	iw dev $GO station dump 2>/dev/null | awk '
		/^Station/ {if (m) print m, (s==""?"-":s), (t==""?"-":t); m=$2; s=""; t=""}
		/signal:/ && !/avg/ {s=$2}
		/connected time:/ {t=$3}
		END {if (m) print m, (s==""?"-":s), (t==""?"-":t)}' > $RUN/sta.txt
	awk -v d="$GO" '$6==d && $3=="0x2" && $4!="00:00:00:00:00:00" {print tolower($4)}' /proc/net/arp | while read am; do
		grep -q "^$am " $RUN/sta.txt || echo "$am - -" >> $RUN/sta.txt
	done
	while read mac sig secs; do
		[ "$sig" = - ] && sig=""; [ "$secs" = - ] && secs=""
		ip=$(awk -v m="$mac" -v d="$GO" 'tolower($4)==m && $6==d {print $1; exit}' /proc/net/arp)
		host=$(awk -v m="$mac" '$1==m {print $3; exit}' $RUN/leases.txt)
		[ -z "$ip" ] && ip=$(awk -v m="$mac" '$1==m {print $2; exit}' $RUN/leases.txt)
		echo "client=$mac|$ip|$host|$sig|$secs"
	done < $RUN/sta.txt
	guard_status
}

# one line per check in /mnt/us/repeater-health.log (survives a freeze + watchdog reboot)
health() {
	H=/mnt/us/repeater-health.log
	[ "$(wc -c < $H 2>/dev/null || echo 0)" -gt 200000 ] && tail -n 400 $H > $H.tmp && mv $H.tmp $H
	top3=$(ps -o rss,comm 2>/dev/null | sort -n -r | head -3 | awk '{printf "%s:%s ", $2, $1}')
	echo "$(date '+%m-%d %H:%M:%S') up=$(cut -d. -f1 /proc/uptime) avail=$(awk '/MemAvailable/{print $2}' /proc/meminfo)k free=$(awk '/MemFree/{print $2}' /proc/meminfo)k swapfree=$(awk '/SwapFree/{print $2}' /proc/meminfo)k load=$(cut -d' ' -f1-3 /proc/loadavg) bat=$(lipc-get-prop com.lab126.powerd battLevel 2>/dev/null) temp=$(cat /sys/class/thermal/thermal_zone0/temp 2>/dev/null) clients=$(grep -c "0x2.*$(cat $RUN/go_if 2>/dev/null)" /proc/net/arp 2>/dev/null) top=$top3" >> $H
	sync
}

# every 30 s while running: stay awake, keep the upstream link, keep the DNS forwarder alive
keepalive() {
	lipc-set-prop com.lab126.powerd preventScreenSaver 1 2>/dev/null
	iw dev $UP set power_save off 2>/dev/null
	if iw dev $UP link 2>/dev/null | grep -q "^Not connected"; then
		miss=$((miss + 1))
		if [ $miss -ge 2 ]; then log "watchdog: upstream lost, reconnecting"; wpa -i $UP reconnect >> $LOG 2>&1; miss=0; fi
	else
		miss=0
	fi
	if [ -f $RUN/dns.pid ] && [ ! -d /proc/$(cat $RUN/dns.pid) ]; then log "watchdog: dns forwarder died, restarting"; rm -f $RUN/dns.pid; dns_up; [ "$GUARD" = off ] || guard_apply; fi
}

# set_conf KEY VALUE: change or add one line of repeater.conf (password and name stay untouched)
set_conf() {
	if grep -q "^$1=" $EXT/repeater.conf 2>/dev/null; then sed -i "s/^$1=.*/$1=$2/" $EXT/repeater.conf; else echo "$1=$2" >> $EXT/repeater.conf; fi
}

do_watchdog() {
	miss=0
	echo $$ > $RUN/watchdog.pid
	while [ "$(getstate)" = running ]; do
		sleep 30
		[ "$(getstate)" = running ] || break
		[ -f $EXT/repeater.conf ] && . $EXT/repeater.conf   # pick up changes made while running
		health
		keepalive
		reason=
		bat=$(lipc-get-prop com.lab126.powerd battLevel 2>/dev/null)
		chg=$(lipc-get-prop com.lab126.powerd isCharging 2>/dev/null)
		if [ "${MINBATT:-0}" -gt 0 ] && [ -n "$bat" ] && [ "$bat" -lt "$MINBATT" ] && [ "$chg" != 1 ]; then
			reason="Battery below $MINBATT%"
		fi
		if [ -z "$reason" ] && [ "${AUTOSTOP:-0}" -gt 0 ]; then
			since=$(cat $RUN/since 2>/dev/null)
			[ -n "$since" ] && [ $(( $(date +%s) - since )) -ge $((AUTOSTOP * 60)) ] && reason="Auto-stop timer ($AUTOSTOP min)"
		fi
		if [ -n "$reason" ]; then
			log "watchdog: $reason"
			STOP_REASON="$reason" REPEATER_QUIET=1 setsid nohup sh $EXT/bin/repeater.sh stop >/dev/null 2>&1 &
			break
		fi
	done
	rm -f $RUN/watchdog.pid
}

# read-only look at this Kindle: which profile fits and whether what the repeater needs is there. Prints no network names,
# addresses or serial numbers, so the output can be pasted into an issue.
do_check() {
	echo "profile:      ${PROFILE:-none} ($DEVICE_NAME, $STATUS)"
	echo "fingerprint:  $(fingerprint)"
	echo "firmware:     $(sed -n 's/^Kindle //p' /etc/version.txt 2>/dev/null | head -n 1)"
	echo "kernel:       $(uname -r) $(uname -m)"
	echo "interfaces:   $(ls /sys/class/net | tr '\n' ' ')"
	[ -e $WIFI_NODE ] && echo "driver node:  $WIFI_NODE present" || echo "driver node:  $WIFI_NODE MISSING (the profile's WIFI_NODE is wrong for this model)"
	[ -d /sys/class/net/$UP ] && echo "upstream:     $UP present" || echo "upstream:     $UP MISSING"
	[ -d /sys/class/net/$P2PIF ] && echo "p2p:          $P2PIF already present" || echo "p2p:          $P2PIF absent (it appears after: echo $WIFI_P2P_MODE > $WIFI_NODE)"
	[ -f $WPA_BIN ] && echo "system wpa:   $WPA_BIN present" || echo "system wpa:   $WPA_BIN MISSING"
	[ -f $WPA_CONF ] && echo "wpa conf:     $WPA_CONF present" || echo "wpa conf:     $WPA_CONF MISSING"
	[ -f $EXT/wpa/lib/$WPA_LD ] && echo "bundled wpa:  $WPA_LD present" || echo "bundled wpa:  $WPA_LD MISSING"
	echo "armv7 libc:   $(ls /lib/ld-linux-armhf.so.3 >/dev/null 2>&1 && echo hard-float || echo not-hard-float)"
	for t in iw iptables udhcpd initctl lipc-set-prop; do command -v $t >/dev/null 2>&1 && echo "tool $t: ok" || echo "tool $t: MISSING"; done
	iw phy 2>/dev/null | grep -q 'P2P-GO' && echo "P2P-GO:       supported by the driver" || echo "P2P-GO:       not listed by iw (the driver may not allow a hotspot)"
	echo "free in /tmp: $(df -k /tmp 2>/dev/null | awk 'NR==2{print $4}') kB"
}

cmd=$1; [ $# -gt 0 ] && shift
case "$cmd" in
start)  lock; [ "$(getstate)" = running ] && { echo "already running"; exit 0; }
        do_start "$1" || do_stop ;;
stop)   lock; do_stop ;;
band)   lock; do_band "$1" ;;
status) do_status ;;
check)  do_check ;;
watchdog) do_watchdog ;;
filter) # filter on|off : switch the ad/tracker filter, also while running
        case "$1" in on) v=1;; off) v=0;; *) echo "usage: filter on|off"; exit 1;; esac
        set_conf ADBLOCK $v
        if [ $v = 1 ]; then touch $RUN/dns.block; else rm -f $RUN/dns.block; fi ;;
set)    # set AUTOSTOP|MINBATT <number>, set GUARD off|watch|approve
        [ "$1" = GUARD ] && { do_guard "$2"; exit $?; }
        case "$1" in AUTOSTOP|MINBATT) ;; *) echo "bad key"; exit 1;; esac
        case "$2" in ''|*[!0-9]*) echo "bad value"; exit 1;; esac
        set_conf "$1" "$2" ;;
guard)  do_guard "$1" "$2" ;;
test)   lock
        SECS=${2:-300}
        if do_start "$1"; then
            t=0
            while [ $t -lt $SECS ]; do sleep 30; t=$((t + 30)); do_status | grep -E '^(up_|client)' | tr '\n' ' ' >> $LOG; echo >> $LOG; done
        fi
        do_stop ;;
*) echo "usage: $0 start [freq|auto] | stop | check | band <freq|auto> | status | test [freq] [secs] | guard off|watch|approve|add <mac>|del <mac>" ;;
esac
