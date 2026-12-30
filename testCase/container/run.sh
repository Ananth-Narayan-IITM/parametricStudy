#!/bin/bash
# Tries (almost) every option of allParametric on the cavity study, in a throw-away copy (this folder stays clean).
#
#   bash run.sh            "local": the SAME study on this PC without docker (OpenFOAM on PATH: source its bashrc first)
#   bash run.sh container-local   the real container runtime with docker on THIS PC only (the node "local"): verify the
#                          image, the env script and the whole scenario here before using other nodes
#   bash run.sh container  the real container runtime: edit system/nodes.conf and paramDict (image, source) first;
#                          every node needs docker, the image and ssh access;  -k says what is missing
#
# Nothing is installed on the nodes; the work folder is printed at the end.
set -e
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
source "$HERE/../examples/_common.sh"
MODE=${1:-local}

rm -rf "$STUDY"; mkdir -p "$WORK"
copy_study "$HERE" "$STUDY"
if [ "$MODE" = container-local ]; then
    command -v docker >/dev/null || { echo "docker not found"; exit 1; }
    SRC="$WORK/containerSource"; mkdir -p "$SRC"
    # the user inside the container must be able to write the tree: its group (containerGroup) or everybody
    G=$(awk '$1=="containerGroup" {gsub(";","",$2); print $2}' "$STUDY/system/paramDict")
    if [ -n "$G" ] && chgrp "$G" "$SRC" 2>/dev/null; then chmod 2775 "$SRC"; else chmod 777 "$SRC"; fi
    printf 'local local 0 auto %s/.parametricWork none\n' "$SRC" > "$STUDY/system/nodes.conf"
    sed -i "s|^containerSource .*|containerSource $SRC;|" "$STUDY/system/paramDict"
    echo "calibrationIdleMax 100;" >> "$STUDY/system/paramDict"
fi
if [ "$MODE" = local ]; then
    for tool in blockMesh icoFoam mpirun foamDictionary; do
        command -v "$tool" >/dev/null || { echo "$tool not found: source the OpenFOAM environment first"; exit 1; }
    done
    printf 'local local 0 auto none\n' > "$STUDY/system/nodes.conf"
    sed -i 's/^workerRuntime .*/workerRuntime local;/' "$STUDY/system/paramDict"
    # -C only measures an idle node (others <= calibrationIdleMax cores); this demo may run on a desktop
    echo "calibrationIdleMax 100;" >> "$STUDY/system/paramDict"
fi

step "help"; ps -h | head -8
step "check the configuration, the nodes (container mode: docker, image, source tree)"; ps -k || [ "$MODE" = container ]  # container: nodes you still have to prepare may fail the check
step "what the study is: every tag with its comments, every case, the numbering"; ps -m
step "plan: which case would start where"; ps -P
step "dry run: nothing starts"; ps -n -y

step "calibrate the nodes with the study's own cases BEFORE anything ran (one cheap case of each tag)"
ps -C cav1 cav5 --repeat 1 -y || echo "(a busy node is ignored by -C: calibrate it when it is idle)"
step "what the model learned"; ps --show-timings

step "run all 8 cases (smoke case first)"; ps -y
step "status"; ps -l -v
step "one case with its log"; ps -c cav5
step "history of the commands"; ps -H 5

step "rerun a case"; ps -R cav2 -y
step "delete a case: its number becomes a gap; -m suggests how to renumber"; ps -D cav3 -y; ps -m | tail -9
step "append: repeated values are listed, a new combination gets the free number"
sed -i 's/^U   (1 2);/U   (1 2 3);/' "$STUDY/tags/coarse/system/paramDict"
ps -T coarse -a -y | sed -n '/Repeated parameter values/,/^Running/p' | head -12
step "close the gaps"; ps --close-gaps -y; ps -l | tail -8

step "notes (markdown + LaTeX), appended at any time; without text -o opens vim"
cat > "$WORK/note1.md" <<'NOTE'
## Mesh refinement

Both meshes give the same vortex centre. The Reynolds number of a case is $Re = \frac{U L}{\nu}$ with $L = 0.1\,\mathrm{m}$:

$$ \frac{\partial \mathbf{u}}{\partial t} + (\mathbf{u}\cdot\nabla)\mathbf{u} = -\nabla p + \nu \nabla^2 \mathbf{u} $$

| tag | cells | run time |
|---|---|---|
| coarse | 400 | 2 s |
| fine | 10 000 | 30 s |
NOTE
ps -o --from-file "$WORK/note1.md" --about coarse fine
ps -o "**fine** needs a 5 times smaller time step to keep the Courant number below 1\n- see \`controlDict\`" --about fine
step "the notes and the study as a PDF (template system/observationTemplate.json, colours of the theme)"
ps --pdf "$WORK/observations.pdf" --no-open --about fine coarse
ps --pdf-template-init 2>&1 | tail -1 || true

step "Excel report"; ps --excel "$WORK/report.xlsx"
step "what is left on the nodes (nothing is removed with -n)"; ps --clean-nodes -n
[ "$MODE" != local ] && { step "kept containers"; ps --clean-containers -n; }

step "clean: results, tables and the timing model (the notes are never removed)"; ps -x --model -y
ls "$STUDY"
echo; echo "Test finished; work folder: $WORK"
