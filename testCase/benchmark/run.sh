#!/bin/bash
# Calibrate all nodes of system/nodes.conf with the built-in benchmark and store the result as the DEFAULT model
# (models/default/).  Usage:  ./run.sh [extra parametricStudy options, e.g. --node taylor]
#   REPEAT=3 (default) runs every combination three times.
set -e
here="$(cd "$(dirname "$0")" && pwd)"
exec "$here/../../bin/parametricStudy" "$here" -C --default --repeat "${REPEAT:-3}" -y "$@"
