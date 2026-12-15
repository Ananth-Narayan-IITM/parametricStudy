#!/bin/bash
# soak_sched.sh -- random whole-suite scenarios for the schedulers (not part of the
# normal test run; it takes minutes):
#
#     tests/bin/soak_sched.sh [scenarios] [seed]
#
# Every scenario builds a suite with a random number of tags, ranks per case, cases,
# nodes (local machine or fake ssh nodes), history (none or some), scheduling
# settings and sometimes a failing case, runs it, and checks what must be true
# whatever the scheduler decided:
#
#   - the run ends (no stall, no endless wait)
#   - every case that does not fail is DONE, every failing case is FAILED,
#     and no case is started twice
#   - the history gained a row for every case
#   - -r afterwards runs exactly the failed case
#
# Prints one line per scenario and "SOAK OK", or the first problem (exit 1).

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
export TESTS_DIR=$HERE
ENGINE=$(cd "$HERE/.." && pwd)/allParametric
export ENGINE
source "$HERE/lib.sh"
source "$HERE/schedule.test.sh"

N=${1:-12}
SEED=${2:-1}
RANDOM=$SEED

die() { echo "SOAK FAIL (scenario $sc, seed $SEED): $*"; echo "suite kept in $W"; exit 1; }

pick() { local a=("$@"); printf '%s' "${a[$((RANDOM % ${#a[@]}))]}"; }

clean() { printf '%s\n' "$1" | sed 's/\x1b\[[0-9;]*m//g'; }

for ((sc=1; sc<=N; sc++)); do
    t_begin "soak$sc"
    new_suite empty
    ntags=$((RANDOM % 3 + 1))
    tags=(alpha beta gamma)
    tagList=${tags[*]:0:$ntags}
    sed -i "s/^tagCases .*/tagCases ($tagList);/" "$W/system/paramDict"
    distributed=$((RANDOM % 2))
    desc="tags=$ntags"
    expected=0
    failing=0
    for ((k=0; k<ntags; k++)); do
        tag=${tags[$k]}
        ranks=$(pick 1 1 2 3)
        nvals=$((RANDOM % 5 + 2))
        mvals=""
        for ((v=1; v<=nvals; v++)); do mvals+="$v "; done
        sed -i "s/^M (.*/M ($mvals);/; s/^T (.*/T (1);/; s/^processors .*/processors  $ranks;/" "$W/tags/$tag/system/paramDict"
        expected=$((expected + nvals))
        desc+=" $tag:${nvals}x${ranks}r"
        cat > "$W/tags/$tag/Allrun" <<'EOT'
#!/bin/bash
mkdir -p 0.5
M=$(foamDictionary calculationScript -entry M -value 2>/dev/null)
[ "$M" == "99" ] && { echo "fake failure" >&2; exit 1; }
sleep 0.$(( M % 9 + 1 ))
mkdir -p 1; echo "M=$M" > 1/result
EOT
        chmod +x "$W/tags/$tag/Allrun"
    done
    if [ $((RANDOM % 3)) -eq 0 ]; then
        tag=${tags[0]}
        sed -i "s/^M (\(.*\));/M (\1 99);/" "$W/tags/$tag/system/paramDict"
        expected=$((expected + 1)); failing=1; desc+=" +failing"
    fi
    if [ "$distributed" -eq 1 ]; then
        REMOTE_ROOT="$T_ROOT/remote"; mkdir -p "$REMOTE_ROOT"
        nn=$((RANDOM % 3 + 1)); : > "$W/system/nodes.conf"
        for ((k=1; k<=nn; k++)); do
            printf 'node%d ssh %d %d %s/n%d\n' "$k" "$k" "$(pick 3 4 6)" "$REMOTE_ROOT" "$k" >> "$W/system/nodes.conf"
        done
        sed -i 's/^distributed .*/distributed true;/' "$W/system/paramDict"
        printf 'nodesFile system/nodes.conf;\nnodeLoadGuard false;\n' >> "$W/system/paramDict"
        export PATH="$TESTS_DIR/bin:$PATH"
        desc+=" nodes=$nn"
    else
        sed -i "s/^availableCores .*/availableCores $(pick 3 4 6);/" "$W/system/paramDict"
        desc+=" local"
    fi
    hist=0
    case $((RANDOM % 4)) in
        0) ;;
        1) hist=1 ;;
        2) hist=1; echo "smokeCases $(pick 0 1 2 3);" >> "$W/system/paramDict"; desc+=" smoke" ;;
        3) hist=1; sch=$(pick fifo longestFirst shortestFirst); echo "scheduling $sch;" >> "$W/system/paramDict"; desc+=" $sch" ;;
    esac
    if [ "$hist" -eq 1 ]; then
        rows=()
        for v in 1 2 3 4 5 6 7; do rows+=("M=$v;T=1:$((v * 3))"); done
        for ((k=0; k<ntags; k++)); do
            nodeName=local; [ "$distributed" -eq 1 ] && nodeName=node1
            hist_add "$W" "${tags[$k]}" "$nodeName" 1 "${rows[@]}"
        done
        desc+=" history"
    fi
    OUT=$(timeout 300 "$ENGINE" "$W" -d -y 2>&1 </dev/null); RC=$?
    [ "$RC" -eq 124 ] && die "the run did not end (stall): $desc"
    done_n=$(cat "$W"/tags/*/paramDatabase/paramTable.csv 2>/dev/null | grep -c ',DONE,')
    failed_n=$(cat "$W"/tags/*/paramDatabase/paramTable.csv 2>/dev/null | grep -c ',FAILED,')
    want_done=$((expected - failing))
    [ "$done_n" -eq "$want_done" ] || die "DONE=$done_n, expected $want_done: $desc
$(clean "$OUT" | tail -12)"
    [ "$failed_n" -eq "$failing" ] || die "FAILED=$failed_n, expected $failing: $desc"
    if [ "$failing" -eq 1 ]; then
        [ "$RC" -eq 1 ] || die "rc=$RC with a failing case: $desc"
    else
        [ "$RC" -eq 0 ] || die "rc=$RC: $desc
$(clean "$OUT" | tail -15)"
    fi
    launches=$(clean "$OUT" | grep -c 'Launching ')
    [ "$launches" -eq "$expected" ] || die "$launches launches for $expected cases: $desc"
    dups=$(clean "$OUT" | grep -o 'Launching [a-z]*/[a-z0-9]*' | sort | uniq -d | head -1)
    [ -z "$dups" ] || die "case launched twice ($dups): $desc"
    rows_n=$(awk -F, 'NR > 1 { c++ } END { print c + 0 }' "$W/paramTimings/observations.csv" 2>/dev/null)
    [ "${rows_n:-0}" -ge "$expected" ] || die "history has $rows_n rows for $expected cases: $desc"
    if [ "$failing" -eq 1 ]; then
        sed -i "s/ 99);/);/" "$W/tags/${tags[0]}/system/paramDict"
        sed -i 's/^\[ "\$M" == "99" \].*//' "$W/tags/${tags[0]}/Allrun"
        RC2=0
        OUT2=$(timeout 300 "$ENGINE" "$W" -r -y 2>&1 </dev/null) || RC2=$?
        [ "$RC2" -eq 0 ] || die "resume rc=$RC2: $desc
$(clean "$OUT2" | tail -12)"
        l2=$(clean "$OUT2" | grep -c 'Launching ')
        [ "$l2" -eq 1 ] || die "resume launched $l2 cases, expected 1: $desc"
    fi
    printf 'scenario %-3s ok   %s\n' "$sc" "$desc"
    t_end
done
echo "SOAK OK ($N scenarios, seed $SEED)"
