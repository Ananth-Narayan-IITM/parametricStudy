#!/bin/bash
# --------------------------------------------------
# allParametric test runner
#
#   tests/run_tests.sh [-v] [-q] [-k pattern] [file ...]
#
#   -v          print every passed assertion
#   -q          quick: skip the slow tests that start real scheduler runs
#   -k pattern  run only tests whose name contains pattern
#   file ...    run only these test files (default: tests/*.test.sh)
#
# Each tests/<name>.test.sh defines functions called test_*.  Every test runs
# in its own temporary directory.  The fake solver needs no MPI or SSH.
# Exit status is 0 only when every assertion passed.
# --------------------------------------------------

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
source "$HERE/lib.sh"

T_VERBOSE=0
T_QUICK=0
PATTERN=""
FILES=()

while [ $# -gt 0 ]; do
    case "$1" in
        -v) T_VERBOSE=1 ;;
        -q) T_QUICK=1 ;;
        -k) shift; PATTERN=$1 ;;
        -h|--help) sed -n '3,16p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) FILES+=("$1") ;;
    esac
    shift
done
export T_VERBOSE T_QUICK

[ ${#FILES[@]} -eq 0 ] && FILES=("$HERE"/*.test.sh)

if ! command -v foamDictionary >/dev/null 2>&1; then
    echo "foamDictionary not found: source OpenFOAM first" >&2
    exit 2
fi

cache_dir >/dev/null
total_start=$(date +%s)

for file in "${FILES[@]}"; do
    [ -f "$file" ] || { echo "no such test file: $file" >&2; exit 2; }
    name=$(basename "$file" .test.sh)
    echo "== $name"

    # A test file defines test_* functions; load into this shell.
    for fn in $(declare -F | awk '{print $3}' | grep '^test_'); do unset -f "$fn"; done
    # shellcheck disable=SC1090
    source "$file"

    for fn in $(declare -F | awk '{print $3}' | grep '^test_' | sort); do
        [ -n "$PATTERN" ] && [[ "$fn" != *"$PATTERN"* ]] && continue
        if [ "$T_QUICK" -eq 1 ] && [[ "$fn" == test_slow_* ]]; then
            continue
        fi
        before_fail=$T_FAIL
        saved_home=$HOME saved_shell=${SHELL:-} saved_path=$PATH
        t_begin "$name/$fn"
        "$fn"
        t_end
        # tests may change the environment (HOME, SHELL, PATH, ...)
        export HOME=$saved_home SHELL=$saved_shell PATH=$saved_path
        unset PARAMETRIC_NO_RELOAD FAKE_SLEEP FAKE_SSH_DOWN PARAMETRIC_CONFIRM PARAMETRIC_THEME PARAMETRIC_COLOR
        if [ "$T_FAIL" -eq "$before_fail" ]; then
            printf '  ok   %s\n' "$fn"
        else
            printf '  FAIL %s\n' "$fn"
        fi
    done
done

echo
echo "Elapsed: $(( $(date +%s) - total_start ))s"
T_SUITE_NAME="allParametric tests"
t_summary
