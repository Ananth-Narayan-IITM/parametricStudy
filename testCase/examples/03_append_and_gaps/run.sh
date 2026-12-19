#!/bin/bash
set -e
source "$(dirname "$0")/../_common.sh"
setup_study "$EXAMPLES/03_append_and_gaps"
step "first run"; ps -y
step "delete two cases: a gap appears"; ps -D ex2 ex3 -y
step "check warns about the gap"; ps -k | grep -A1 -i gap || true
step "add a value to tag a and append"; sed -i 's/^M (1 2);/M (1 2 5);/' "$STUDY/tags/a/system/paramDict"; ps -a -y
step "preview the fix"; ps --close-gaps -n
step "close the gaps"; ps --close-gaps -y
ps -l
echo; echo "Example finished; work folder: $WORK"
