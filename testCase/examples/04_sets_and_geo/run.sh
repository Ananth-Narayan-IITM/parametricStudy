#!/bin/bash
set -e
source "$(dirname "$0")/../_common.sh"
setup_study "$EXAMPLES/04_sets_and_geo"
step "check"; ps -k
step "run"; ps -y
step "mesh parameter in each case"; grep -H "^Nx" "$STUDY"/tags/grid/parametricStudy/*/Mesh/x.geo
step "the base case keeps its value"; grep "^Nx" "$STUDY/tags/grid/Mesh/x.geo"
echo; echo "Example finished; work folder: $WORK"
