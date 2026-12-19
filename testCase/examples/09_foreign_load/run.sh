#!/bin/bash
set -e
source "$(dirname "$0")/../_common.sh"
setup_study "$EXAMPLES/09_foreign_load"
N=4  # more than the 2 cores of this study's node
( sleep 3; for i in $(seq "$N"); do ( timeout 5 sh -c 'while :; do :; done' ) & done; wait ) &
step "run with foreign load"; ps -y
wait
echo; echo "Example finished; work folder: $WORK"
