#!/bin/bash
set -e
source "$(dirname "$0")/../_common.sh"
setup_study "$EXAMPLES/07_model_feedback"
for i in 1 2 3; do step "run $i"; ps -d -y | grep -E "estimate error|lead time|DONE" | tail -4; done
step "what was learned"; ps --show-timings
step "raw observations"; head -5 "$STUDY/paramTimings/observations.csv"
step "forget one tag"; ps --forget-timings a -y
echo; echo "Example finished; work folder: $WORK"
