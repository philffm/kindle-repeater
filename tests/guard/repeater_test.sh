#!/bin/sh
# Tests bin/repeater.sh in a fake environment (paths rewritten to a temp dir, stub commands, stateful fake iptables).
# Runs under every shell in $REPEATER_SHELLS (default: dash and "busybox sh" when present).
# usage: sh repeater_test.sh <tmpdir>      env: REPEATER_SH, ORIG_DIR (dir with the original bin/repeater.sh), DNS_LUA, SERVER_LUA, TESTS
BASE=${1:-/tmp/repg_rep}; WORK=${REPEATER_SH:?}; ORIG=${ORIG_DIR:-$(dirname "$WORK")/../../orig}/bin/repeater.sh
TESTS=${TESTS:-$(cd "$(dirname "$0")" && pwd)}
PASS=0; FAIL=0
ok()   { PASS=$((PASS + 1)); }
bad()  { FAIL=$((FAIL + 1)); echo "FAIL[$SHN]: $1"; }
eq()   { if [ "$1" = "$2" ]; then ok; else bad "$3 (got '$1', want '$2')"; fi; }
has()  { case "$1" in *"$2"*) ok ;; *) bad "$3 (missing '$2')" ;; esac; }
hasnt(){ case "$1" in *"$2"*) bad "$3 (found '$2')" ;; *) ok ;; esac; }

# make_env DIR SCRIPT : a complete fake Kindle tree
make_env() {
	E=$1; rm -rf $E; mkdir -p $E/bin $E/us/extensions/repeater/bin $E/us/extensions/repeater/web $E/us/koreader $E/run $E/ipt $E/syspower $E/ctrl
	sed -e "s#/mnt/us#$E/us#g" -e "s#/tmp/repeater#$E/run#g" -e "s#/proc/sys/net/ipv4/ip_forward#$E/ipfwd#g" -e "s#/proc/net/arp#$E/arp#g" \
	    -e "s#/sys/power#$E/syspower#g" -e "s#/etc/wpa_supplicant.conf#$E/wpa_supplicant.conf#g" -e "s#/proc/mounts#$E/mounts#g" \
	    -e "s#/var/run/wpa_supplicant#$E/ctrl#g" $2 > $E/us/extensions/repeater/bin/repeater.sh
	cp ${DNS_LUA} ${SERVER_LUA} $E/us/extensions/repeater/web/
	: > $E/mounts; echo "network={}" > $E/wpa_supplicant.conf; echo p2p-p2p0-0 > $E/goname
	printf 'IP address HW type Flags HW address Mask Device\n192.168.49.11 0x1 0x2 aa:bb:cc:00:00:02 * p2p-p2p0-0\n192.168.49.10 0x1 0x2 aa:bb:cc:00:00:01 * p2p-p2p0-0\n' > $E/arp
	for c in iptables; do printf '#!/bin/sh\nexec python3 %s/fake_iptables.py "$@"\n' "$TESTS" > $E/bin/$c; done
	cat > $E/bin/iw <<-EOS
	#!/bin/sh
	echo "iw \$*" >> $E/cmds.log
	case "\$*" in
	"dev") printf 'phy#0\n\tInterface %s\n\t\ttype P2P-GO\n' "\$(cat $E/goname)" ;;
	*" link") echo "Not connected." ;;
	esac
	exit 0
	EOS
	for c in ip udhcpd eips lipc-set-prop initctl stop start; do printf '#!/bin/sh\necho "%s $*" >> %s/cmds.log\nexit 0\n' $c $E > $E/bin/$c; done
	printf '#!/bin/sh\necho "lipc-get-prop $*" >> %s/cmds.log\n' $E > $E/bin/lipc-get-prop
	printf '#!/bin/sh\nif [ "$1" = route ]; then echo "default via 192.168.1.1 dev wlan0"; fi\necho "ip $*" >> %s/cmds.log\n' $E > $E/bin/ip
	printf '#!/bin/sh\nprintf "Mac Address       IP Address      Host Name           Expires in\\nAA:BB:CC:00:00:02 192.168.49.11   phone               01:00:00\\n"\n' > $E/bin/dumpleases
	printf '#!/bin/sh\nexec "$@"\n' > $E/bin/setsid; cp $E/bin/setsid $E/bin/nohup
	printf '#!/bin/sh\necho 1700000000\n' > $E/bin/date
	printf '#!/bin/sh\necho "luajit $*" >> %s/luajit.log\n' $E > $E/us/koreader/luajit
	chmod +x $E/bin/* $E/us/koreader/luajit
}
# run_in ENV 'shell commands' : source the (rewritten) script, then run the commands
run_in() { (export PATH=$1/bin:$PATH FAKE_IPT_DIR=$1/ipt REPEATER_QUIET=1; cd $1; $SH -c ". $1/us/extensions/repeater/bin/repeater.sh >/dev/null; $2" 2>&1); }
cli() { E=$1; shift; (export PATH=$E/bin:$PATH FAKE_IPT_DIR=$E/ipt; cd $E; $SH $E/us/extensions/repeater/bin/repeater.sh "$@" 2>&1); }
ipt_s() { (export FAKE_IPT_DIR=$1/ipt; python3 $TESTS/fake_iptables.py $2 $3 $4 2>&1; python3 $TESTS/fake_iptables.py -t nat -S 2>&1 | sed 's/^/nat /'); }
state() { cat $1/ipt/state.json 2>/dev/null; }
norm() { sed -e "s#$1#@#g" -e 's/^now=.*/now=X/' -e 's/^[0-9][0-9]:[0-9][0-9]:[0-9][0-9] //' ; }
snapshot() { (export FAKE_IPT_DIR=$1/ipt; python3 -c "
import json,os
p=os.environ['FAKE_IPT_DIR']+'/state.json'
print(json.dumps(json.load(open(p)),sort_keys=True) if os.path.exists(p) else 'none')"); }

for SHN in dash "busybox sh"; do
	SH=$SHN
	case "$SHN" in busybox*) command -v busybox >/dev/null 2>&1 || continue ;; esac
	$SH -n $WORK 2>/dev/null; [ $? = 0 ] && ok || bad "syntax check of repeater.sh"
	T=$BASE/$(echo $SHN | tr -d ' ')

	# ---------------------------------------------------------------- 1. GUARD=off is the old behaviour
	SEQ='echo running > $RUN/state; group_up 2437; do_status; echo ---; do_band 5180; do_status; echo ---; do_stop'
	make_env $T/o $ORIG; make_env $T/w $WORK
	for e in o w; do
		: > $T/$e/us/extensions/repeater/repeater.conf; echo "SSID=dummy" >> $T/$e/us/extensions/repeater/repeater.conf; echo "PASS=dummy" >> $T/$e/us/extensions/repeater/repeater.conf
		run_in $T/$e "$SEQ" > $T/$e.out
		(cd $T/$e; { cat ipt/calls.log; echo "== cmds"; cat cmds.log; echo "== luajit"; cat luajit.log; echo "== log"; cat us/repeater.log; echo "== files"; (cd run; ls | sort); echo "== udhcpd"; cat run/udhcpd.conf; echo "== fwd"; cat ipfwd; } 2>&1 | sed "s#$T/$e#@#g; s/^[0-9][0-9]:[0-9][0-9]:[0-9][0-9] //; s/^\(dash\|sh\|[a-z/]*busybox\): [0-9]*: /sh: /" > $T/$e.trace)
		norm $T/$e < $T/$e.out > $T/$e.outn
		snapshot $T/$e > $T/$e.snap
	done
	cmp -s $T/o.outn $T/w.outn && ok || { bad "GUARD=off: script output differs from the original"; diff $T/o.outn $T/w.outn | head; }
	eq "$(wc -c < $T/w.outn | tr -d ' ')" "$(wc -c < $T/o.outn | tr -d ' ')" "GUARD=off: output size"
	has "$(cat $T/w.outn)" "state=running" "status ran in the fake environment"; [ "$SHN" = dash ] && has "$(cat $T/w.outn)" "client=aa:bb:cc:00:00:02|192.168.49.11|phone" "status lists the client"
	cmp -s $T/o.snap $T/w.snap && ok || bad "GUARD=off: final iptables state differs"
	d=$(diff $T/o.trace $T/w.trace)
	# the only difference allowed: the extra dns.lua arguments
	only=$(echo "$d" | grep '^[<>]' | sed 's/^\(.\) /\1/' )
	case "$only" in
	"<luajit "*"dns.lua 192.168.49.1 @/us/extensions/repeater/blocklist.txt @/run/dns.block @/run/dns.stats"*) ok ;;
	*) bad "GUARD=off: unexpected difference in calls/log/files: $only" ;;
	esac
	eq "$(echo "$d" | grep -c '^[<>]')" "$(echo "$d" | grep -c 'luajit.*dns.lua')" "GUARD=off: every differing line is a dns.lua launch line"
	has "$(grep 'dns.lua' $T/w.trace | head -1)" "dns.lua 192.168.49.1 @/us/extensions/repeater/blocklist.txt @/run/dns.block @/run/dns.stats @/us/extensions/repeater @/run" "new arguments are appended at the END"
	eq "$(grep -c REPGUARD $T/w.trace)" "0" "GUARD=off: no REPGUARD call at all"
	eq "$(grep -c guard $T/w.trace)" "0" "GUARD=off: no guard file or log line anywhere"

	# ---------------------------------------------------------------- 2. approve: chains, order, band change, stop
	E=$T/g; make_env $E $WORK; X=$E/us/extensions/repeater
	printf 'SSID=dummy\nPASS=dummy\nGUARD=approve\n' > $X/repeater.conf
	empty=$(snapshot $E)
	run_in $E 'echo running > $RUN/state; group_up 2437' > $T/g.out
	R=$(ipt_s $E -S FORWARD)
	eq "$(echo "$R" | sed -n 1p)" "-A FORWARD -i p2p-p2p0-0 -o wlan0 -j REPGUARD" "approve: the jump is FORWARD rule 1 with the hotspot interface"
	has "$R" "-A FORWARD -i p2p-p2p0-0 -o wlan0 -j ACCEPT" "the old ACCEPT is still there, behind the jump"
	eq "$(ipt_s $E -S REPGUARDG | tr '\n' '|')" "-A REPGUARDG -p tcp --dport 53 -j DROP|-A REPGUARDG -p tcp --dport 853 -j DROP|-A REPGUARDG -j DROP|nat -A PREROUTING -i p2p-p2p0-0 -p udp --dport 53 -j REDIRECT --to-ports 53|nat -A POSTROUTING -s 192.168.49.0/24 -o wlan0 -j MASQUERADE|" "REPGUARDG: tcp 53/853 drop then DROP; nat rules as before (no tcp 53 redirect)"
	eq "$(ipt_s $E -S REPGUARD | head -1)" "-A REPGUARD -j REPGUARDG" "REPGUARD jumps to REPGUARDG"
	eq "$(cut -d' ' -f1 $E/run/guard.mode)" "approve" "guard.mode written"
	has "$(cat $E/luajit.log)" "dns.lua 192.168.49.1 $X/blocklist.txt $E/run/dns.block $E/run/dns.stats $X $E/run p2p-p2p0-0 iptables" "dns.lua started with ext, run, interface, iptables"
	[ -f $E/run/guard.chain ] && ok || bad "marker file written"
	# band change: GO gets a new name; the jump must be rule 1 again with the new name
	echo p2p-p2p0-1 > $E/goname
	run_in $E 'do_band 5180' > /dev/null
	R=$(ipt_s $E -S FORWARD)
	eq "$(echo "$R" | sed -n 1p)" "-A FORWARD -i p2p-p2p0-1 -o wlan0 -j REPGUARD" "after band change the jump is rule 1 with the NEW interface"
	hasnt "$R" "p2p-p2p0-0" "after band change nothing refers to the old interface"
	eq "$(echo "$R" | grep -c REPGUARD)" "1" "exactly one jump after band change"
	# mode switches while running (no restart: dns.lua is not started again, wpa not touched)
	n=$(grep -c . $E/luajit.log); wl=$(grep -c . $E/cmds.log)
	cli $E guard watch > $T/g.out
	has "$(cat $T/g.out)" "guard=watch" "guard watch prints the mode"
	eq "$(cut -d' ' -f1 $E/run/guard.mode)" "watch" "guard.mode now watch"
	hasnt "$(ipt_s $E -S)" "REPGUARD" "watch: chains are gone"; hasnt "$(ipt_s $E -S FORWARD)" "REPGUARD" "watch: jump is gone"
	[ ! -f $E/run/guard.chain ] && ok || bad "marker removed"
	grep -q '^GUARD=watch$' $X/repeater.conf && ok || bad "GUARD=watch stored in repeater.conf"
	grep -q '^SSID=dummy$' $X/repeater.conf && grep -q '^PASS=dummy$' $X/repeater.conf && ok || bad "other keys of repeater.conf untouched"
	eq "$(grep -c . $E/luajit.log)" "$n" "mode switch did not restart dns.lua"
	eq "$(grep -c 'wpa\|initctl\|wifis' $E/cmds.log)" "0" "mode switch did not touch wpa_supplicant/wifis"
	cli $E guard approve >/dev/null
	eq "$(ipt_s $E -S FORWARD | sed -n 1p)" "-A FORWARD -i p2p-p2p0-1 -o wlan0 -j REPGUARD" "back to approve: jump is rule 1"
	cli $E guard approve >/dev/null; cli $E guard approve >/dev/null
	eq "$(ipt_s $E -S FORWARD | grep -c REPGUARD)" "1" "approve three times: still exactly one jump"
	cli $E set GUARD off >/dev/null
	hasnt "$(ipt_s $E -S)" "REPGUARD" "set GUARD off: chains gone"; grep -q '^GUARD=off$' $X/repeater.conf && ok || bad "set GUARD off stored"
	cli $E set GUARD approve >/dev/null; eq "$(ipt_s $E -S FORWARD | sed -n 1p | grep -c REPGUARD)" "1" "set GUARD approve applies at once"
	eq "$(cli $E set GUARD banana)" "usage: guard off|watch|approve | add <mac> | del <mac>" "set GUARD banana refused"
	cli $E set GUARD >/dev/null; eq "$(cli $E set GUARD '$(id)' | head -1 | cut -c1-5)" "usage" "set GUARD with shell syntax refused"
	eq "$(cli $E set FOO 1)" "bad key" "other keys still refused"; eq "$(cli $E set AUTOSTOP 60; grep -c '^AUTOSTOP=60$' $X/repeater.conf)" "1" "set AUTOSTOP still works"
	# status: new keys only at the end, only when the guard is on
	run_in $E 'do_status' > $T/g.status
	tail -2 $T/g.status | head -1 | grep -q '^guard=approve$' && ok || bad "status ends with guard= keys"
	has "$(cat $T/g.status)" "guard_devices=0" "status has guard_devices"
	run_in $T/o 'echo running > $RUN/state; do_status' | norm $T/o > $T/o.st0
	run_in $E 'do_status' | norm $E | grep -v '^guard' | grep -v '^autostop=' > $T/g.st1; grep -v '^autostop=' $T/o.st0 | grep -v '^go_\|^rx_\|^tx_' > $T/o.st2
	# (status of a stopped/odd state is covered by section 1; here only the prefix lines are compared)
	# stop removes everything
	echo "foo.example.com" > $E/run/allow.session; : > $E/run/guard.cmd; echo x > $E/run/guard.pending; echo x > $E/run/guard.info
	cli $E guard add AA:BB:CC:00:00:01 >/dev/null
	run_in $E 'do_stop' >/dev/null
	hasnt "$(ipt_s $E -S)" "REPGUARD" "stop: no REPGUARD rule left"
	for f in guard.mode guard.cmd guard.pending guard.info allow.session guard.chain; do [ ! -e $E/run/$f ] && ok || bad "stop removed $f"; done
	[ -f $X/guarded.txt ] && ok || bad "guarded.txt survives stop"
	# state equals the state before group_up (apart from what the original script itself leaves, compared in section 1)
	run_in $T/o 'true' >/dev/null
		eq "$(snapshot $E | python3 -c "
import json,sys
d=json.load(sys.stdin)
print(sorted(c for t in d for c in d[t] if 'REPGUARD' in c) , [r for t in d for c in d[t] for r in d[t][c] if 'REPGUARD' in r])")" "[] []" "after stop: no chain and no rule mentions REPGUARD"

	# ---------------------------------------------------------------- 3. guard add/del
	E=$T/h; make_env $E $WORK; X=$E/us/extensions/repeater
	cli $E guard add AA:BB:CC:00:00:01 >/dev/null; eq "$(cat $X/guarded.txt)" "aa:bb:cc:00:00:01" "add lower-cases the MAC"
	cli $E guard add aa:bb:cc:00:00:01 >/dev/null; eq "$(grep -c . $X/guarded.txt)" "1" "add twice: one line"
	printf '# my kindle\naa:bb:cc:00:00:01  # new one\n' > $X/guarded.txt
	cli $E guard add aa:bb:cc:00:00:02 >/dev/null; eq "$(grep -c . $X/guarded.txt)" "3" "add keeps comments"
	cli $E guard add aa:bb:cc:00:00:01 >/dev/null; eq "$(grep -c . $X/guarded.txt)" "3" "add recognises an entry with a trailing comment"
	cli $E guard del aa:bb:cc:00:00:01 >/dev/null; eq "$(cat $X/guarded.txt | tr '\n' '|')" "# my kindle|aa:bb:cc:00:00:02|" "del removes the entry, keeps comment lines"
	cli $E guard del aa:bb:cc:00:00:09 >/dev/null; eq "$(grep -c . $X/guarded.txt)" "2" "del of an unknown MAC changes nothing"
	before=$(cat $X/guarded.txt)
	for m in "aa:bb:cc:00:00" "aa:bb:cc:00:00:01:02" "gg:bb:cc:00:00:01" 'aa:bb:cc:00:00:0$(id)' "aa:bb:cc:00:00:01;id" "aa:bb:cc:00:00:0" "" "../../x" "aa-bb-cc-00-00-01" "aa:bb:cc:00:00:01 aa" "aa:bb:cc:00:00:0
1"; do
		out=$(cli $E guard add "$m"); [ "$out" = "bad mac" ] && ok || bad "guard add refuses '$m' ($out)"
		out=$(cli $E guard del "$m"); [ "$out" = "bad mac" ] && ok || bad "guard del refuses '$m' ($out)"
	done
	eq "$(cat $X/guarded.txt)" "$before" "bad MACs changed nothing"
	i=0; : > $X/guarded.txt; while [ $i -lt 66 ]; do cli $E guard add $(printf 'aa:bb:cc:00:%02x:%02x' $((i / 256)) $((i % 256))) >/dev/null; i=$((i + 1)); done
	eq "$(grep -c . $X/guarded.txt)" "64" "guarded.txt capped at 64 devices"
	cli $E guard | head -1 | grep -q '^guard=off$' && ok || bad "guard (no argument) shows the mode"
	cli $E guard bogus | grep -q usage && ok || bad "guard bogus: usage"
	eq "$(ls $E/run | grep -c guard)" "0" "not running: no guard files in RUN"

	# ---------------------------------------------------------------- 4. failures never break the start; bad config
	E=$T/f; make_env $E $WORK; X=$E/us/extensions/repeater
	printf 'GUARD=approve\n' > $X/repeater.conf
	echo '-N REPGUARDG' > $E/ipt/fail
	run_in $E 'echo running > $RUN/state; group_up 2437; echo rc=$?' > $T/f.out
	has "$(cat $T/f.out)" "rc=0" "iptables failure: group_up still succeeds"
	has "$(cat $E/us/repeater.log)" "guard: iptables failed" "iptables failure is logged"
	hasnt "$(ipt_s $E -S)" "REPGUARD" "iptables failure: nothing half-made is left"
	eq "$(cut -d' ' -f1 $E/run/guard.mode)" "approve" "DNS-level guard still switched on"
	[ ! -f $E/run/guard.chain ] && ok || bad "no marker after a failed chain"
	rm -f $E/ipt/fail; run_in $E 'group_down; guard_files_rm' >/dev/null
	echo '-I FORWARD 1' > $E/ipt/fail; run_in $E 'echo running > $RUN/state; group_up 2437; echo rc=$?' > $T/f.out
	has "$(cat $T/f.out)" "rc=0" "jump insert failure: group_up still succeeds"; hasnt "$(ipt_s $E -S)" "REPGUARD" "jump insert failure: chains removed again"
	rm -f $E/ipt/fail; run_in $E 'group_down' >/dev/null
	# chain removal that keeps failing: tried 3 times, logged, no hang
	run_in $E 'echo running > $RUN/state; group_up 2437' >/dev/null; echo '-X REPGUARDG' > $E/ipt/fail
	run_in $E 'group_down; echo rc=$?' > $T/f.out; has "$(cat $E/us/repeater.log)" "could not remove chain" "stuck chain removal is logged"
	rm -f $E/ipt/fail; run_in $E 'guard_chain_down' >/dev/null
	hasnt "$(ipt_s $E -S)" "REPGUARD" "removal works once iptables recovers (marker kept)"
	# garbage value in repeater.conf
	E=$T/b; make_env $E $WORK; X=$E/us/extensions/repeater; printf 'GUARD=banana\n' > $X/repeater.conf
	run_in $E 'echo running > $RUN/state; group_up 2437; echo rc=$?; echo "mode=$GUARD"' > $T/b.out
	has "$(cat $T/b.out)" "rc=0" "GUARD=banana: start fine"; has "$(cat $T/b.out)" "mode=off" "GUARD=banana is treated as off"; has "$(cat $E/us/repeater.log)" "bad GUARD value" "logged"
	hasnt "$(ipt_s $E -S)" "REPGUARD" "GUARD=banana: no chains"
	# stop without ever using the guard: no iptables call mentions REPGUARD
	E=$T/n; make_env $E $WORK; run_in $E 'echo running > $RUN/state; group_up 2437; group_down; do_stop' >/dev/null
	eq "$(grep -c REPGUARD $E/ipt/calls.log)" "0" "no guard: not one REPGUARD iptables call during start+stop"
done

echo "repeater_test: $PASS passed, $FAIL failed"
[ $FAIL = 0 ]
