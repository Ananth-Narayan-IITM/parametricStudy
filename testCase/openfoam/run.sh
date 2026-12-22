#!/bin/bash
# Runs the whole OpenFOAM test study through (almost) every option of allParametric.
#
#   bash testCase/openfoam/run.sh            every option, on a SMALL mesh (about 3 minutes)
#   bash testCase/openfoam/run.sh quick      check, plan, run, status, model, Excel on the small mesh (30 seconds)
#   bash testCase/openfoam/run.sh big        the study as delivered (22 500 to 90 000 cells, minutes per case):
#                                            calibrate the nodes with its own cases (-C) before anything ran, then run it
#
# It needs OpenFOAM (source its bashrc first), gmsh and mpirun.  The study is copied to a temporary folder
# (WORK=...), so this folder stays as it is.  The solver is the real simpleFoam.
set -e
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
source "$HERE/../examples/_common.sh"
MODE=${1:-all}

for tool in simpleFoam gmsh gmshToFoam blockMesh mpirun foamDictionary; do
    command -v "$tool" >/dev/null || { echo "$tool not found: source the OpenFOAM environment first"; exit 1; }
done

rm -rf "$STUDY"; mkdir -p "$WORK"
cp -r "$HERE" "$STUDY"; rm -f "$STUDY/run.sh" "$STUDY/README.md"
# a small PC is enough: two cases at a time
sed -i 's/^maxConcurrentCases .*/maxConcurrentCases  2;/' "$STUDY/system/paramDict"
if [ "$MODE" != big ]; then
    # the delivered study is a calibration load; testing the tool needs a mesh of a few hundred cells
    sed -i 's/^Nx (.*/Nx (40 80);/; s/^Ny (.*/Ny (20 40);/; s/^processors  4;/processors  2;/' "$STUDY/tags/tag1/system/paramDict"
    sed -i 's/^nIn .*/nIn    10;/; s/^nDown .*/nDown  40;/; s/^nVert .*/nVert  10;/' "$STUDY/tags/tag2/calculationScript"
    sed -i 's/^processors  2;/processors  1;/' "$STUDY/tags/tag2/system/paramDict"
    sed -i 's/^endTime .*/endTime         300;/' "$STUDY"/tags/*/system/controlDict
fi

if [ "$MODE" = big ]; then
    step "calibrate with the study's own cases BEFORE anything ran (several cases are allowed)"
    ps -C step1 step9 --repeat 1 --node local -y
    step "what the model learned"; ps --show-timings
fi
step "help"; ps -h | head -8
step "check everything before the run (parameters, mesh variables, nodes, disk)"; ps -k
step "what the study is"; ps -m
step "plan before the first run"; ps -P
step "dry run: nothing starts"; ps -n -y
step "run: 8 gmsh cases (tag1) and 4 blockMesh cases (tag2)"; ps -y
step "status"; ps -l -v
step "the mesh variables of every gmsh case are noted in its own .geo copy"
grep -H "^N[xy] *=" "$STUDY"/tags/tag1/parametricStudy/*/Mesh/step.geo | sort -V | head -20
step "...and in the status table"; head -4 "$STUDY/tags/tag1/paramDatabase/paramTable.csv"
step "the base case keeps its values"; grep -H "^N[xy] *=" "$STUDY/tags/tag1/Mesh/step.geo"
step "what the model learned"; ps --show-timings
step "plan again, now with history (every scheduler)"
for s in fifo longestFirst shortestFirst area bestFit; do ps -P -d --schedule "$s" | tail -4; done
step "one case with its log"; ps -c step1
step "Excel report"; ps --excel "$WORK/report.xlsx"
step "observations: notes in markdown, appended at any time (without text, -o opens your editor)"
ps -o "tag1 meshes look fine; the coarse one is the fastest\n\n- residuals flat after 300 iterations" --about tag1 step1
ps -o "**tag2** viscosity has little effect on the run time" --about tag2
ps -O --text
step "the same notes as a PDF (colours of the allParametric theme, template system/observationTemplate.json)"
ps --pdf "$WORK/observations.pdf" --no-open
[ "$MODE" = quick ] && { echo; echo "Quick run finished; work folder: $WORK"; exit 0; }
[ "$MODE" = big ] && { echo; echo "Big run finished; work folder: $WORK"; exit 0; }

step "rerun a case"; ps -R step3 -y
step "delete a case: its number becomes a gap"; ps -D step5 -y; ps -l -v | tail -6
step "append: the repeated values are listed and skipped (-y), only the missing combination gets a number"
ps -T tag1 -a -y | sed -n '/Repeated parameter values/,/^Running/p' | head -14
step "append again, now with --on-duplicate keep: tag2 runs its 4 combinations a second time"
ps -T tag2 -a --on-duplicate keep -y | sed -n '/Repeated parameter values/,/^Running/p' | head -10
step "toggle a case by hand"; ps --toggle F --case step2 -W "looks wrong"; ps -l -v | grep step2; ps --toggle P --case step2
step "history"; ps -H 4
step "close the gap (every case renumbered, results and tables follow)"; ps --close-gaps -y; ps -l -v | tail -5
step "one block of numbers per tag"; ps --close-gaps --by-tag -y | tail -2
step "only one tag"; ps -T tag1 -d -y | tail -5
step "delete the results of tag2"; ps -t tag2 -y; ps -l
step "run tag2 again (its results were deleted, the tag is still configured)"; ps -T tag2 -y | tail -4
step "stop a running case on purpose (-X)"
ps -T tag1 -d -y > "$WORK/long.log" 2>&1 &
BG=$!
for _ in $(seq 1 60); do grep -q "START" "$WORK/long.log" 2>/dev/null && break; sleep 1; done
CASE=$(grep -m1 -oE "step[0-9]+" "$WORK/long.log")
ps -X "$CASE" -W "demonstration"
wait "$BG" || true
tail -5 "$WORK/long.log"
ps -l -v | grep -E "TERMINATED|DONE" | head -4
ps -r -y | tail -3
step "calibrate the node with the built-in benchmark"; ps -C --bench-seconds 3 --repeat 1 --node local
step "calibrate with two cases of the study itself (several cases are allowed)"; ps -C step1 step9 --repeat 1 --node local -y
step "what is left on the nodes"; ps --clean-nodes -n
step "clean: results and the run state; the timing model and the history stay"; ps -x -y
ls "$STUDY"
step "delete the history on its own"; ps --clear-history -y; head -6 "$STUDY/parametricHistory.txt"
step "clean everything generated (results, run state, timing model, history)"; ps -x --all -y | tail -3
ls "$STUDY"
echo; echo "Test finished; work folder: $WORK"
