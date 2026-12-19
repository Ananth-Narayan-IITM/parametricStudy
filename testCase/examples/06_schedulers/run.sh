#!/bin/bash
set -e
source "$(dirname "$0")/../_common.sh"
setup_study "$EXAMPLES/06_schedulers"
step "first run (no history: queue order)"; ps -y --schedule fifo
for s in fifo longestFirst shortestFirst area bestFit auto; do step "plan with $s"; ps -P -d --schedule $s | grep -E "Plan|predicted lead time"; done
step "second run with auto"; ps -d -y
echo; echo "Example finished; work folder: $WORK"
