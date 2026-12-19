#!/bin/bash
set -e
source "$(dirname "$0")/../_common.sh"
setup_study "$EXAMPLES/05_nodes"
sed -i "s#__WORK__#$WORK#g" "$STUDY/system/nodes.conf"
export PARAMETRICSTUDY_SSH="$REPO/tests/bin/ssh" PARAMETRICSTUDY_RSYNC="$REPO/tests/bin/rsync"
step "check the nodes"; ps -k
step "run on three nodes"; ps -y
step "which node ran what"; ps -l -v
step "take nodeA away"; ps --stop-node nodeA -W "owner needs it"
ps -d -y
ps -l -v | grep -c nodeA || true
ps --start-node nodeA
echo; echo "Example finished; work folder: $WORK"
