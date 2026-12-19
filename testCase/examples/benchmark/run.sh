#!/bin/bash
set -e
source "$(dirname "$0")/../_common.sh"
setup_study "$EXAMPLES/benchmark"
ps -y
step "calibrate (temporary default model)"; ps -C ex1 --repeat 1 --default
cat "$PARAMETRIC_MODEL_DIR/nodeSpeed.csv"
echo; echo "Example finished; work folder: $WORK"
