#!/bin/bash
set -e
source "$(dirname "$0")/../_common.sh"
setup_study "$EXAMPLES/09_foreign_load"
N=10  # more than the safe cores of this study's node (6 cores): the warning is certain, also on a busy desktop
( sleep 3; for i in $(seq "$N"); do ( timeout 5 sh -c 'while :; do :; done' ) & done; wait ) &
step "run with foreign load"; ps -y
wait
echo; echo "Example finished; work folder: $WORK"
