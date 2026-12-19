#!/bin/bash
set -e
source "$(dirname "$0")/../_common.sh"
setup_study "$EXAMPLES/01_basic"
step "check"; ps -k
step "plan before the first run"; ps -P
step "run"; ps -y
step "status"; ps -l -v
step "what the model learned"; ps --show-timings
step "plan again, now with history"; ps -P -d
step "Excel report"; ps --excel "$WORK/report.xlsx"
echo; echo "Example finished; work folder: $WORK"
