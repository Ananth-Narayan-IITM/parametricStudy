#!/bin/bash
# --------------------------------------------------
# Shared helpers for the allParametric test suite.
#
# Every test builds a throwaway suite in a temporary directory with a fake
# solver (no OpenFOAM solver, MPI, or SSH needed), so the whole suite runs in
# seconds and never touches a real study.  foamDictionary (OpenFOAM) is the only
# external requirement because the engine itself uses it to read paramDict.
# --------------------------------------------------

TESTS_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ENGINE_DIR=$(cd "$TESTS_DIR/.." && pwd)
ENGINE="$ENGINE_DIR/allParametric"

export NO_COLOR=1
export UI_WIDTH=100
export PARAMETRIC_HOST_USER=${PARAMETRIC_HOST_USER:-tester}
export PARAMETRIC_HOST_IP=${PARAMETRIC_HOST_IP:-127.0.0.1}

T_PASS=0
T_FAIL=0
T_FAILED_NAMES=()
T_CURRENT=""
T_ROOT=""

t_begin() {
    T_CURRENT=$1
    T_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/allParametricTest.XXXXXX")
    # The default model of the PC the tests run on (core/model/) must neither change a test nor be
    # changed by one: every test gets an empty model folder of its own (a test that needs data fills it).
    export PARAMETRIC_MODEL_DIR="$T_ROOT/defaultModel"
}

t_end() {
    [ -n "$T_ROOT" ] && rm -rf "$T_ROOT"
    T_ROOT=""
}

t_ok() {
    T_PASS=$((T_PASS + 1))
    [ "${T_VERBOSE:-0}" -eq 1 ] && printf '    ok   %s\n' "$1"
    return 0
}

t_fail() {
    T_FAIL=$((T_FAIL + 1))
    T_FAILED_NAMES+=("$T_CURRENT: $1")
    printf '    FAIL %s: %s\n' "$T_CURRENT" "$1" >&2
    [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/         | /' >&2
    return 1
}

# assert_eq <expected> <actual> <message>
assert_eq() {
    if [ "$1" == "$2" ]; then t_ok "$3"; else t_fail "$3 (expected '$1', got '$2')"; fi
}

# assert_contains <text> <needle> <message>
assert_contains() {
    if printf '%s' "$1" | grep -qF -- "$2"; then
        t_ok "$3"
    else
        t_fail "$3 (missing '$2')" "$(printf '%s' "$1" | tail -n 25)"
    fi
}

# assert_match <text> <extended regex> <message>
assert_match() {
    if printf '%s' "$1" | grep -Eq -- "$2"; then
        t_ok "$3"
    else
        t_fail "$3 (no match for /$2/)" "$(printf '%s' "$1" | tail -n 25)"
    fi
}

assert_not_contains() {
    if printf '%s' "$1" | grep -qF -- "$2"; then
        t_fail "$3 (unexpected '$2')" "$(printf '%s' "$1" | tail -n 25)"
    else
        t_ok "$3"
    fi
}

assert_exists()  { if [ -e "$1" ]; then t_ok "${2:-exists: $1}"; else t_fail "${2:-expected to exist: $1}"; fi; }
assert_missing() { if [ ! -e "$1" ]; then t_ok "${2:-missing: $1}"; else t_fail "${2:-expected to be gone: $1}"; fi; }

# assert_rc <expected rc> <actual rc> <message>
assert_rc() {
    if [ "$1" -eq "$2" ]; then t_ok "$3"; else t_fail "$3 (expected exit $1, got $2)"; fi
}

# like assert_rc, but shows the end of $OUT when it fails
assert_rc_out() {
    if [ "$1" -eq "$2" ]; then t_ok "$3"; else t_fail "$3 (expected exit $1, got $2)" "$(printf '%s' "$OUT" | sed 's/\x1b\[[0-9;]*m//g' | tail -n 40)"; fi
}

assert_file_contains() {
    if [ -f "$1" ] && grep -qF -- "$2" "$1"; then
        t_ok "${3:-$1 contains '$2'}"
    else
        t_fail "${3:-$1 should contain '$2'}" "$([ -f "$1" ] && tail -n 20 "$1" || echo "(no such file)")"
    fi
}

assert_file_lacks() {
    if [ -f "$1" ] && grep -qF -- "$2" "$1"; then
        t_fail "${3:-$1 must not contain '$2'}"
    else
        t_ok "${3:-$1 lacks '$2'}"
    fi
}

# Run the engine; captures combined output in $OUT and the exit code in $RC.
# stdin is /dev/null so interactive prompts behave as in a script.
run_engine() {
    OUT=$("$ENGINE" "$@" 2>&1 </dev/null)
    RC=$?
}

# Same, but feed text to stdin through a pseudo terminal is not possible here,
# so tests use --yes for confirmation paths.
run_engine_in() {
    local dir=$1
    shift
    OUT=$(cd "$dir" && "$ENGINE" "$@" 2>&1 </dev/null)
    RC=$?
}

# --------------------------------------------------
# Fixture: tagged suite with a fake solver
#
#   make_suite <dir> [tag ...]
#
# Each tag has parameters (M T) with M (1 2) and T (1 2)  -> 4 cases per tag.
# A case whose M equals 99 fails; set FAKE_SLEEP in the environment to slow
# the fake solver down (used by the interrupt tests).
# --------------------------------------------------
make_tag_dict() {
    local file=$1 prefix=$2 procs=$3 tagName=$4 mvals=${5:-"1 2"} tvals=${6:-"1 2"}
    cat > "$file" <<EOT
FoamFile
{
    version     2.0;
    format      ascii;
    class       dictionary;
    object      paramDict;
}
solver      fakeFoam;
studyType   parametricStudy;
prefix      $prefix;
processors  $procs;
coreScreening   false;
availableCores  auto;
maxConcurrentCases auto;
utilizationTarget 0.9;
continueFromPrevious false;
storeAllTime no;
logTimeZone UTC;
meshFile    "Mesh/x.geo";
meshOut     "Mesh/x.msh";
runComment  "comment-$tagName";
runTag      "runtag-$tagName";
authorNote  "note-$tagName";
parameters (M T);
M ($mvals);
T ($tvals);
EOT
}

make_tag_dir() {
    local dir=$1 prefix=$2 tagName=$3 mvals=${4:-"1 2"} tvals=${5:-"1 2"}
    mkdir -p "$dir/system" "$dir/constant" "$dir/0" "$dir/Mesh"
    make_tag_dict "$dir/system/paramDict" "$prefix" 1 "$tagName" "$mvals" "$tvals"
    cat > "$dir/calculationScript" <<'EOT'
FoamFile
{
    version     2.0;
    format      ascii;
    class       dictionary;
    object      calculationScript;
}
M 1;
T 1;
EOT
    cat > "$dir/Allrun" <<'EOT'
#!/bin/bash
# Fake solver: leaves a partial result, sleeps FAKE_SLEEP seconds, fails when
# M == 99, else writes the final time directory.
mkdir -p 0.5 processor0/0.5
echo "partial" > 0.5/partial
echo "decomposed" > processor0/0.5/U
echo "started" > started.txt
echo "solver iteration 1 residual 1e-3"
# like a solver whose controlDict watches the file ABORT (allParametric -X)
n=$(( ${FAKE_SLEEP:-0} * 5 ))
while [ "$n" -gt 0 ] && [ ! -f ABORT ]; do sleep 0.2; n=$((n - 1)); done
if [ -f ABORT ]; then exit 0; fi
M=$(foamDictionary calculationScript -entry M -value 2>/dev/null)
if [ "$M" == "99" ]; then
    echo "fake solver failure" >&2
    exit 1
fi
mkdir -p 1
echo "M=$M" > 1/result
exit 0
EOT
    chmod +x "$dir/Allrun"
    : > "$dir/Mesh/x.geo"
}

make_suite() {
    local dir=$1
    shift
    local -a tags=("$@")
    local tag
    [ ${#tags[@]} -eq 0 ] && tags=(alpha beta)

    mkdir -p "$dir/system" "$dir/tags"
    cat > "$dir/system/paramDict" <<EOT
FoamFile
{
    version     2.0;
    format      ascii;
    class       dictionary;
    object      paramDict;
}
solver      fakeFoam;
studyType   parametricStudy;
prefix      c;
processors  1;
tag         true;
tagCases    (${tags[*]});
tagMerge    false;
distributed false;
availableCores auto;
maxConcurrentCases auto;
utilizationTarget 0.9;
continueFromPrevious false;
storeAllTime no;
logTimeZone UTC;
runComment  "main-comment";
runTag      "main-runtag";
authorNote  "main-note";
parameters (M T);
EOT
    cp "$dir/system/paramDict" "$dir/system/paramDict.keep" 2>/dev/null
    rm -f "$dir/system/paramDict.keep"
    : > "$dir/calculationScript"
    for tag in "${tags[@]}"; do
        make_tag_dir "$dir/tags/$tag" c "$tag"
    done
}

# Run a full suite with the fake solver. $1 = suite dir, rest = engine args.
suite_run_fake() {
    local dir=$1
    shift
    OUT=$("$ENGINE" "$dir" "$@" 2>&1 </dev/null)
    RC=$?
}

# Number of case archives in a tag (or the main tree when $2 is empty).
count_archives() {
    local dir=$1 tag=${2:-}
    local base="$dir"
    [ -n "$tag" ] && base="$dir/tags/$tag"
    find "$base/parametricStudy" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' '
}

list_archives() {
    local dir=$1 tag=${2:-}
    local base="$dir"
    [ -n "$tag" ] && base="$dir/tags/$tag"
    find "$base/parametricStudy" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null | sort -V | tr '\n' ' ' | sed 's/ $//'
}

# --------------------------------------------------
# Golden fixtures: built once per test run, copied for every test.
#
#   golden_ok      3 tags (alpha beta gamma), 4 finished cases each (c1..c12)
#   golden_failed  alpha ok; beta has two failing cases (c5 c6) and two DONE
#                  cases that were never finalized (c7 c8); gamma ok
#   golden_single  one untagged study with 4 finished cases
#
# new_suite <kind> copies a golden fixture to $W (a fresh work directory).
# --------------------------------------------------
T_CACHE=${T_CACHE:-}

cache_dir() {
    if [ -z "$T_CACHE" ] || [ ! -d "$T_CACHE" ]; then
        T_CACHE=$(mktemp -d "${TMPDIR:-/tmp}/allParametricCache.XXXXXX")
        export T_CACHE
        T_CACHE_OWNER=1
    fi
    printf '%s' "$T_CACHE"
}

cache_cleanup() {
    [ "${T_CACHE_OWNER:-0}" -eq 1 ] && [ -n "$T_CACHE" ] && rm -rf "$T_CACHE"
}

make_single() {
    local dir=$1
    make_tag_dir "$dir" c single
    sed -i 's/^processors .*/processors  1;/' "$dir/system/paramDict"
    cat >> "$dir/system/paramDict" <<EOT
availableCores 4;
tag false;
EOT
}

golden_ok() {
    local g="$(cache_dir)/ok"
    if [ ! -d "$g" ]; then
        make_suite "$g" alpha beta gamma
        "$ENGINE" "$g" -d -y </dev/null >"$g.log" 2>&1 || { echo "golden_ok build failed"; tail -30 "$g.log"; return 1; }
    fi
    printf '%s' "$g"
}

golden_failed() {
    local g="$(cache_dir)/failed"
    if [ ! -d "$g" ]; then
        make_suite "$g" alpha beta gamma
        sed -i 's/^M (.*/M (99 2);/' "$g/tags/beta/system/paramDict"
        "$ENGINE" "$g" -d -y </dev/null >"$g.log" 2>&1
        # restore the dict; the caseMatrix keeps the values that were run
        sed -i 's/^M (.*/M (1 2);/' "$g/tags/beta/system/paramDict"
    fi
    printf '%s' "$g"
}

golden_single() {
    local g="$(cache_dir)/single"
    if [ ! -d "$g" ]; then
        make_single "$g"
        "$ENGINE" "$g" -d -y </dev/null >"$g.log" 2>&1 || { echo "golden_single build failed"; tail -30 "$g.log"; return 1; }
    fi
    printf '%s' "$g"
}

# new_suite ok|failed|single  -> W
new_suite() {
    local kind=${1:-ok} g
    case "$kind" in
        ok)     g=$(golden_ok) ;;
        failed) g=$(golden_failed) ;;
        single) g=$(golden_single) ;;
        empty)  W="$T_ROOT/suite"; rm -rf "$W"; make_suite "$W" alpha beta gamma; return 0 ;;
        *) echo "unknown fixture $kind" >&2; return 1 ;;
    esac
    W="$T_ROOT/suite"
    rm -rf "$W"
    cp -a "$g" "$W"
    return 0
}

# Distributed fixtures.  Local transport runs the distributed scheduler on this
# machine; "ssh" uses tests/bin/ssh,scp,rsync which run the "remote" command
# locally, so the whole SSH path is exercised without a second host.
#   make_distributed local|ssh
make_distributed() {
    local kind=${1:-local}
    sed -i 's/^distributed .*/distributed true;/' "$W/system/paramDict"
    REMOTE_ROOT="$T_ROOT/remote"
    if [ "$kind" == "ssh" ]; then
        printf 'fakenode ssh 1 auto %s\n' "$REMOTE_ROOT" > "$W/system/nodes.conf"
        export PATH="$TESTS_DIR/bin:$PATH"
    else
        printf 'localnode local 0 auto auto\n' > "$W/system/nodes.conf"
    fi
    grep -q '^nodesFile' "$W/system/paramDict" || echo 'nodesFile system/nodes.conf;' >> "$W/system/paramDict"
}

# Start the engine in the background, send SIGNAL once GLOB exists, wait for it.
#   interrupt_run <signal> <glob> <outfile> <engine args...>   -> sets IRC, OUT
interrupt_run() {
    local sig=$1 glob=$2 outfile=$3
    shift 3
    local result
    result=$(python3 "$TESTS_DIR/bin/interrupt_run.py" --signal "$sig" --wait-for "$glob" --after 1 \
        --timeout 90 "$outfile" -- "$ENGINE" "$@")
    IRC=${result#RC=}
    OUT=$(cat "$outfile")
}

# eng_tty <right|wrong|empty|text|yes|no> <args...> : run on a pseudo terminal and
# answer the interactive prompt.  Sets OUT and RC.
eng_tty() {
    local mode=$1
    shift
    OUT=$(python3 "$TESTS_DIR/bin/answer_prompt.py" "$mode" -- "$ENGINE" "$W" "$@" 2>&1)
    RC=$(printf '%s\n' "$OUT" | sed -n 's/^RC=//p' | tail -1)
}

# eng <args...>  : run the engine on $W
eng() {
    OUT=$("$ENGINE" "$W" "$@" 2>&1 </dev/null)
    RC=$?
}

# eng_cwd <args...> : run the engine from inside $W (no directory argument)
eng_cwd() {
    OUT=$(cd "$W" && "$ENGINE" "$@" 2>&1 </dev/null)
    RC=$?
}

# Run a command with the given text on stdin (for confirmation prompts)
eng_stdin() {
    local input=$1
    shift
    OUT=$(printf '%s\n' "$input" | "$ENGINE" "$W" "$@" 2>&1)
    RC=$?
}

tags_in_dict() {
    foamDictionary "$W/system/paramDict" -entry tagCases -value 2>/dev/null | tr -d '();\n' | sed 's/^ *//; s/ *$//; s/  */ /g'
}

history_text() {
    cat "$W/parametricHistory.txt" 2>/dev/null
}

# Newest history entry (first block after the header)
history_top() {
    awk 'NR>4 { print } /^----------------------------------------------------------------------$/ && NR>4 { exit }' "$W/parametricHistory.txt" 2>/dev/null
}

t_summary() {
    printf '\n%s: %d passed, %d failed\n' "${T_SUITE_NAME:-tests}" "$T_PASS" "$T_FAIL"
    if [ "$T_FAIL" -gt 0 ]; then
        printf 'Failures:\n'
        printf '  - %s\n' "${T_FAILED_NAMES[@]}"
        return 1
    fi
    return 0
}

trap 'cache_cleanup' EXIT
