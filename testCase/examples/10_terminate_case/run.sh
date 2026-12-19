#!/bin/bash
set -e
source "$(dirname "$0")/../_common.sh"
setup_study "$EXAMPLES/10_terminate_case"
"$PS" "$STUDY" -y > "$WORK/run.log" 2>&1 &
RUNPID=$!
for i in $(seq 40); do grep -q "START  a/ex1" "$WORK/run.log" 2>/dev/null && break; sleep 0.5; done
step "stop ex1"; ps -X ex1 -W "not converging"
kill -INT $RUNPID 2>/dev/null; wait $RUNPID || true
ps -l -v
ps -H 3
echo; echo "Example finished; work folder: $WORK"
