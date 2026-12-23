#!/bin/sh
# One-line runner:  sh tests/guard/run.sh   (needs lua5.1/lua, python3, sh, dash; netns test needs sudo + iptables)
D=$(cd "$(dirname "$0")" && pwd); W=$D/../../extensions/repeater; T=${TMPDIR:-/tmp}/repg.$$; mkdir -p $T
LUA=$(command -v lua5.1 || command -v lua); rc=0
export DNS_LUA=$W/web/dns.lua SERVER_LUA=$W/web/server.lua REPEATER_SH=$W/bin/repeater.sh INDEX_HTML=$W/web/index.html
export FAKE_IPT=$D/fake_iptables.sh FAKE_IPT_DIR=$T/ipt TESTS=$D
ORIG_DIR=${ORIG_DIR:-$D/orig}; export ORIG_DIR   # orig/bin/repeater.sh = the script before the guard
for t in dns_test dns_main_test server_test; do TMP=$T/$t $LUA $D/$t.lua || rc=1; done
sh $D/repeater_test.sh $T/rep || rc=1
sh $D/devices_test.sh $T/dev || rc=1
if [ -n "$NETNS" ]; then sudo -E sh $D/netns_test.sh $T/ns || rc=1; fi
rm -rf $T; [ $rc = 0 ] && echo ALL OK || echo SOME FAILED; exit $rc
