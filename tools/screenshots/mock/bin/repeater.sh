#!/bin/sh
# Fake backend for screenshots: prints the status file chosen by make.sh.
[ "$1" = status ] && cat "$(dirname "$0")/../status.$SCENE"
exit 0
