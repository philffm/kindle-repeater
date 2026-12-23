#!/bin/bash
# Real-kernel test of the IP layer: three network namespaces, real iptables, real TCP.
#   cli (guarded 192.168.49.10) , pho (not guarded 192.168.49.11)  --br0--  rep (192.168.49.1, forwards, NAT)  --u0--  net (the "internet")
# "Internet" addresses are documentation ranges (198.51.100.0/24, 203.0.113.0/24) that exist only inside the net namespace.
# Needs root (sudo), iproute2, iptables (legacy and/or nft), python3, lua5.1. usage: sudo -E bash netns_test.sh <tmpdir>
D=${1:-/tmp/repg_ns}; TESTS=${TESTS:-$(cd "$(dirname "$0")" && pwd)}; WORK=${REPEATER_SH:?}
rm -rf $D; mkdir -p $D/www $D/bin $D/run $D/us/extensions/repeater; echo ok > $D/www/ok
LUA=$(command -v lua5.1 || command -v lua); rc=0
sed -e "s#/mnt/us#$D/us#g" -e "s#/tmp/repeater#$D/run#g" -e 's#^UP=wlan0#UP=u0#' $WORK > $D/repeater.sh
echo br0 > $D/run/go_if
PIDS=
cleanup() { for p in $PIDS; do kill $p 2>/dev/null; done; for n in cli pho rep net; do ip netns del $n 2>/dev/null; done; }
trap cleanup EXIT
cleanup
for n in cli pho rep net; do ip netns add $n || exit 2; done
ip link add c0 netns cli type veth peer name r0 netns rep
ip link add p0 netns pho type veth peer name r1 netns rep
ip link add u0 netns rep type veth peer name n0 netns net
ip -n rep link add br0 type bridge; ip -n rep link set r0 master br0; ip -n rep link set r1 master br0
for x in "rep br0" "rep r0" "rep r1" "rep u0" "rep lo" "cli c0" "cli lo" "pho p0" "pho lo" "net n0" "net lo"; do ip -n ${x% *} link set ${x#* } up; done
ip -n rep addr add 192.168.49.1/24 dev br0; ip -n cli addr add 192.168.49.10/24 dev c0; ip -n pho addr add 192.168.49.11/24 dev p0
ip -n cli route add default via 192.168.49.1; ip -n pho route add default via 192.168.49.1
ip -n rep addr add 10.99.0.1/30 dev u0; ip -n net addr add 10.99.0.2/30 dev n0
ip -n net route add 192.168.49.0/24 via 10.99.0.1   # (replies are NATed anyway)
for a in 198.51.100.10 198.51.100.11 203.0.113.5; do ip -n net addr add $a/32 dev lo; ip -n rep route add $a/32 via 10.99.0.2; done
ip netns exec rep sysctl -qw net.ipv4.ip_forward=1
for spec in "198.51.100.10 8080" "198.51.100.11 8080" "203.0.113.5 8080" "198.51.100.10 853"; do
	set -- $spec; ip netns exec net python3 -m http.server $2 --bind $1 --directory $D/www >/dev/null 2>&1 & PIDS="$PIDS $!"
done
sleep 1
for b in iptables-legacy iptables-nft; do
	command -v $b >/dev/null || { echo "netns[$b]: not installed, skipped"; continue; }
	rm -rf $D/bin; mkdir -p $D/bin; ln -s $(command -v $b) $D/bin/iptables
	echo "== backend $b"
	if ! ip netns exec rep env PATH=$D/bin:$PATH iptables -S >/dev/null 2>&1; then echo "netns[$b]: backend not usable in this kernel, skipped"; continue; fi
	# base rules like group_up of repeater.sh makes them
	ip netns exec rep env PATH=$D/bin:$PATH sh -c "
		iptables -F; iptables -t nat -F; iptables -P FORWARD DROP
		iptables -I INPUT -i br0 -j ACCEPT
		iptables -I FORWARD -i br0 -o u0 -j ACCEPT
		iptables -I FORWARD -i u0 -o br0 -m state --state RELATED,ESTABLISHED -j ACCEPT
		iptables -t nat -I PREROUTING -i br0 -p udp --dport 53 -j REDIRECT --to-ports 53
		iptables -t nat -A POSTROUTING -s 192.168.49.0/24 -o u0 -j MASQUERADE"
	CMAC=$(ip -n cli -o link show c0 | sed 's/.*link\/ether \([0-9a-f:]*\).*/\1/')
	echo "$CMAC" > $D/us/extensions/repeater/guarded.txt
	ip netns exec rep env PATH=$D/bin:$PATH D=$D TESTS=$TESTS DNS_LUA=$DNS_LUA SH_COPY=$D/repeater.sh $LUA $TESTS/netns_driver.lua || rc=1
done
[ $rc = 0 ] && echo "netns_test: OK" || echo "netns_test: FAILED"
exit $rc
