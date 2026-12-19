#!/bin/bash
set -e
source "$(dirname "$0")/../_common.sh"
setup_study "$EXAMPLES/02_failure_resume"
step "run (everything fails)"; ps -y || echo "(exit code $?: some cases failed)"
step "look at a failed case"; ps -c ex1
step "repair the base case"; rm "$STUDY/tags/a/BROKEN"
step "resume: only the cases that are not DONE are started"; ps -r -y
step "rerun one case from the base case"; ps -R ex2 -y
ps -l -v
echo; echo "Example finished; work folder: $WORK"
