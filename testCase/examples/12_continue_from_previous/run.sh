#!/bin/bash
set -e
source "$(dirname "$0")/../_common.sh"
setup_study "$EXAMPLES/12_continue_from_previous"
step "run the chain"; ps -y
step "every case continued from the previous one"; for i in 1 2 3 4 5; do echo "ex$i: step $(cat "$STUDY/parametricStudy/ex$i/10/step")"; done
step "now break case 3 and run again"
sed -i 's/^M 2;/M 2;/' "$STUDY/calculationScript"
ps -d -y -n >/dev/null
sed -i 's/(3 1)/(99 1)/' "$STUDY/system/paramDict"
ps -d -y || echo "(exit code $?: the chain stopped)"
ps -l -v
step "repair case 3 and continue"
sed -i 's/(99 1)/(3 1)/' "$STUDY/system/paramDict"
sed -i 's/^ex3,99,/ex3,3,/' "$STUDY/paramDatabase/caseMatrix.csv"
ps -r -y
ps -l
echo; echo "Example finished; work folder: $WORK"
