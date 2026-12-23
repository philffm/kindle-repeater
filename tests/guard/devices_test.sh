#!/bin/sh
# Device profile choice: a fake fingerprint() picks the right devices/*.conf; no devices folder = the first model's values.
W=${REPEATER_SH:-$(cd "$(dirname "$0")/../../extensions/repeater/bin" && pwd)/repeater.sh}; X=$(dirname "$W")/..
T=${1:-${TMPDIR:-/tmp}/repdev.$$}; rm -rf $T; mkdir -p $T/ext/bin $T/ext/devices $T/run; P=0; F=0
cp $X/devices/*.conf $T/ext/devices/
sed -e "s#^EXT=.*#EXT=$T/ext#" -e "s#^RUN=.*#RUN=$T/run#" -e "s#^LOG=.*#LOG=$T/log#" $W > $T/ext/bin/repeater.sh
chk() { if [ "$1" = "$2" ]; then P=$((P + 1)); else F=$((F + 1)); echo "FAIL: $3 (got '$1', want '$2')"; fi; }
pick() { sh -c "FP='$1'; . $T/ext/bin/repeater.sh >/dev/null 2>&1; echo \"\$DEVICE_NAME|\$STATUS|\$UP|\$P2PIF\"" ; }
# the script's fingerprint() is replaced through a wrapper that defines it before pick_device runs
w() { sed 's#^PROFILE=\$(pick_device)#fingerprint() { echo "$FP"; }; PROFILE=$(pick_device)#' $T/ext/bin/repeater.sh > $T/ext/bin/r2.sh
     sh -c "FP='$1'; . $T/ext/bin/r2.sh >/dev/null 2>&1; echo \"\$DEVICE_NAME|\$STATUS|\$UP|\$P2PIF|\$(basename \"\$PROFILE\")\""; }
chk "$(w 'bd71827_bat 1072x1448')" "Kindle 2022 (11th gen)|tested|wlan0|p2p0|kt5.conf" "KT5 fingerprint picks kt5.conf"
chk "$(w 'bd71827_bat 1272x1696')" "Kindle Paperwhite 2024 (12th gen)|untested|wlan0|p2p0|pw12.conf" "PW12 fingerprint picks pw12.conf"
chk "$(w 'other_bat 800x600')" "unknown Kindle|untested|wlan0|p2p0|generic.conf" "unknown model gets generic.conf"
rm -rf $T/ext/devices
chk "$(w 'bd71827_bat 1072x1448')" "unknown|untested|wlan0|p2p0|" "no devices folder: built-in defaults"
echo "devices_test: $P passed, $F failed"; rm -rf $T; [ $F = 0 ]
