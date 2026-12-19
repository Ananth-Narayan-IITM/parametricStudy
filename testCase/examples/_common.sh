# Shared by the example scripts (source it; do not run it).
EXAMPLES=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO=$(cd "$EXAMPLES/../.." && pwd)
PS="$REPO/bin/parametricStudy"
# every example works in a throw-away copy, with its own default model: the repo stays clean
WORK=${WORK:-$(mktemp -d "${TMPDIR:-/tmp}/parametricStudy-example.XXXXXX")}
export PARAMETRIC_MODEL_DIR="$WORK/defaultModel"
export NO_COLOR=${NO_COLOR:-1}
export PS_PROBE_SLEEP=${PS_PROBE_SLEEP:-0.2}
STUDY="$WORK/study"
setup_study() { rm -rf "$STUDY"; mkdir -p "$WORK"; cp -r "$1/study" "$STUDY"; }
step() { printf '\n\033[1m### %s\033[0m\n' "$*"; }
ps() { printf '$ parametricStudy %s\n' "$*"; "$PS" "$STUDY" "$@"; }
