#!/bin/bash
set -e
source "$(dirname "$0")/../_common.sh"
setup_study "$EXAMPLES/11_core_screening"
step "what would run"; ps -n
step "screening"; ps -y
step "result files"; cat "$STUDY/coreScalingLogs/coreScaling.csv"
echo; echo "Example finished; work folder: $WORK"
