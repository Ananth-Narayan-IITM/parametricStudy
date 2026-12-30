#!/bin/bash
set -e
source "$(dirname "$0")/../_common.sh"
setup_study "$EXAMPLES/14_continue_fan_out"
step "run: the parent alone, then the three children together"; ps -y
step "who started from whom, and how many steps"
for i in 1 2 3 4; do echo "fan$i: step $(cat "$STUDY/parametricStudy/fan$i/10/step") from $(cat "$STUDY/parametricStudy/fan$i/10/from")"; done
step "rerun the parent: the children are warned about"
ps -R fan1 -y
step "rerun one child only: it starts from the parent again"
ps -R fan3 -y
echo "fan3: from $(cat "$STUDY/parametricStudy/fan3/10/from")"
step "a failing parent skips all children"
sed -i 's/(1 1)/(99 1)/' "$STUDY/system/paramDict"
ps -x --all -y >/dev/null
ps -y || echo "(exit code $?: the parent failed)"
ps -l
echo; echo "Example finished; work folder: $WORK"
