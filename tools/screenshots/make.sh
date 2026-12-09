#!/bin/sh
# Make the README screenshots with the real plugin in KOReader's desktop build and a fake backend.
#   tools/screenshots/make.sh /path/to/KOReader.app
# macOS builds: https://github.com/koreader/koreader/releases/tag/ota (koreader-macos-11.0-arm64-*.7z)
set -eu
APP=${1:?usage: make.sh /path/to/KOReader.app}
HERE=$(cd "$(dirname "$0")" && pwd); REPO=$(cd "$HERE/../.." && pwd)
OUT=$REPO/docs; mkdir -p "$OUT"
KO=$APP/Contents/koreader; BIN=$APP/Contents/MacOS/koreader; PLUGINS=$KO/plugins
rm -rf "$PLUGINS/repeater.koplugin" "$PLUGINS/rpshots.koplugin"
cp -R "$REPO/koreader/repeater.koplugin" "$HERE/rpshots.koplugin" "$PLUGINS/"
trap 'rm -rf "$PLUGINS/rpshots.koplugin" "$PLUGINS/repeater.koplugin"' EXIT
W=${SHOT_W:-536}; H=${SHOT_H:-724}   # points; 2x on Retina = 1072 x 1448
shot() { # scene file [dialog]
    HOME_DIR=$(mktemp -d); MOCK=$(mktemp -d); cp -R "$HERE/mock/." "$MOCK/"
    N=$(date +%s); sed -i '' "s/^now=.*/now=$N/;s/^since=.*/since=$((N-2535))/" "$MOCK/status.$1"
    printf 'return { ["quickstart_shown_version"]=999999999, ["color_rendering"]=false, ["home_dir"]="%s", ["lastdir"]="%s" }\n' "$HOME_DIR" "$HOME_DIR" > "$HOME_DIR/settings.reader.lua"
    rm -f "$OUT/$2"
    (cd "$KO" && KO_HOME=$HOME_DIR REPEATER_EXT=$MOCK SCENE=$1 RP_SHOT="$OUT/$2" RP_SCENE=${3:-} \
        EMULATE_READER_W=$W EMULATE_READER_H=$H EMULATE_READER_DPI=300 "$BIN" >"$HOME_DIR/log.txt" 2>&1) || true
    [ -f "$OUT/$2" ] && echo "made $OUT/$2" || echo "NOT made: $2 (log: $HOME_DIR/log.txt)"
}
shot running kindle-running.png
shot off     kindle-off.png
shot running kindle-options.png options
