#!/bin/bash
# --------------------------------------------------
# allParametric test runner
#
#   tests/run_tests.sh [-v] [-q] [-j N] [-k pattern] [file ...]
#
#   -v          print every passed assertion
#   -q          quick: skip the slow tests that start real scheduler runs
#   -j N        run N tests in parallel (default 1; 'auto' = half of the CPUs)
#   -k pattern  run only tests whose name contains pattern
#   file ...    run only these test files (default: tests/*.test.sh)
#
# Parallel: tests/run_tests.sh -j auto  (about 2 minutes instead of 16; 'auto' = half the CPUs).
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
JOBS=1
ONE_FN=""

while [ $# -gt 0 ]; do
    case "$1" in
        -v) T_VERBOSE=1 ;;
        -q) T_QUICK=1 ;;
        -k) shift; PATTERN=$1 ;;
        -j) shift; JOBS=$1; [ "$JOBS" == auto ] && JOBS=$(( $(nproc) / 2 )) ;;
        --one) shift; ONE_FN=$1 ;;
        -h|--help) sed -n '3,17p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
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

# ---- parallel mode: one child process per test, fixtures built once up front
if [ "$JOBS" -gt 1 ] && [ -z "$ONE_FN" ]; then
    golden_ok >/dev/null; golden_failed >/dev/null; golden_single >/dev/null
    OUTDIR=$(mktemp -d "${TMPDIR:-/tmp}/allParametricRun.XXXXXX")
    : > "$OUTDIR/jobs"
    for file in "${FILES[@]}"; do
        [ -f "$file" ] || { echo "no such test file: $file" >&2; exit 2; }
        for fn in $(grep -o '^test_[A-Za-z0-9_]*' "$file" | sort -u); do
            [ -n "$PATTERN" ] && [[ "$fn" != *"$PATTERN"* ]] && continue
            [ "$T_QUICK" -eq 1 ] && [[ "$fn" == test_slow_* ]] && continue
            echo "$file $fn" >> "$OUTDIR/jobs"
        done
    done
    n=0
    while read -r file fn; do
        n=$((n + 1)); printf '%s %s %05d\n' "$file" "$fn" "$n"
    done < "$OUTDIR/jobs" > "$OUTDIR/jobs.n"
    export OUTDIR HERE JOBS_TOTAL=$n
    echo "Running $n tests, $JOBS at a time ..."
    # slow tests first so that the longest ones do not end up last
    awk '{print ($2 ~ /^test_slow_/ ? "0 " : "1 ") $0}' "$OUTDIR/jobs.n" | sort -s -k1,1 | cut -d' ' -f2- |
        xargs -P "$JOBS" -L 1 bash -c '
            "$HERE/run_tests.sh" $([ "$T_VERBOSE" = 1 ] && echo -v) --one "$1" "$0" > "$OUTDIR/$2.out" 2>&1
            rc=$?
            echo $rc > "$OUTDIR/$2.rc"
            name=$(basename "$0" .test.sh)
            {
                flock 9
                done=$(ls "$OUTDIR"/*.rc | wc -l)
                if [ $rc -eq 0 ]; then
                    printf "[%d/%d] ok    %s/%s\n" "$done" "$JOBS_TOTAL" "$name" "$1"
                else
                    printf "[%d/%d] FAIL  %s/%s\n" "$done" "$JOBS_TOTAL" "$name" "$1"
                    grep -E "^    |^         \|" "$OUTDIR/$2.out" | head -30
                fi
            } 9>"$OUTDIR/lock"'
    pass=0 fail=0 failed=()
    while read -r file fn num; do
        name=$(basename "$file" .test.sh)
        [ "$(cat "$OUTDIR/$num.rc")" -ne 0 ] && failed+=("$name/$fn")
        read -r p f < <(grep -o 'RESULT [0-9]* [0-9]*' "$OUTDIR/$num.out" | tail -1 | cut -d' ' -f2,3)
        pass=$((pass + ${p:-0})); fail=$((fail + ${f:-1}))
    done < <(awk '{print $1, $2, $3}' "$OUTDIR/jobs.n")
    rm -rf "$OUTDIR"
    echo
    echo "Elapsed: $(( $(date +%s) - total_start ))s (parallel -j $JOBS)"
    printf '\nallParametric tests: %d passed, %d failed\n' "$pass" "$fail"
    if [ ${#failed[@]} -gt 0 ]; then printf 'Failures:\n'; printf '  - %s\n' "${failed[@]}"; exit 1; fi
    exit 0
fi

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
        [ -n "$ONE_FN" ] && [ "$fn" != "$ONE_FN" ] && continue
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
echo "RESULT $T_PASS $T_FAIL"
T_SUITE_NAME="allParametric tests"
t_summary
