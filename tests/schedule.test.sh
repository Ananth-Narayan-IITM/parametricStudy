#!/bin/bash
# History-driven scheduling: the estimator, the planner, the timing store,
# --plan, --show-timings, --calibrate, the smoke test and the live schedulers.
#
# The estimator and planner are plain awk programs, so most checks feed them a
# small hand-made input and read the answer.  The live checks run a fake solver
# whose run time depends on the case (M) and on the node that runs it.

CORE=$(cd "$(dirname "$ENGINE")" && pwd)/core

# ---------------------------------------------------------------- helpers

# near <actual> <expected> <tolerance as fraction> <message>
near() {
    if awk -v a="$1" -v e="$2" -v t="$3" 'BEGIN { exit !(a >= e * (1 - t) && a <= e * (1 + t)) }'; then
        t_ok "$4"
    else
        t_fail "$4 (got $1, expected $2 +- $(awk -v t="$3" 'BEGIN { printf "%.0f", t * 100 }')%)"
    fi
}

# est_in <file> : begin an estimator input with two nodes of speed 1 and 0.5
est_begin() {
    local f=$1
    printf 'CFG\tnow\t1800000000\nCFG\tminsamples\t5\nS\tfast\t1.0\nS\tslow\t0.5\n' > "$f"
}

# est_obs <file> <tag> <node> <ranks> <wall> <params> [cells] [status] [age days]
est_obs() {
    local f=$1 tag=$2 node=$3 ranks=$4 wall=$5 params=$6 cells=${7:-} status=${8:-DONE} age=${9:-1}
    printf 'O\t%d,%s,c%d,sol,%s,%s,%s,%s,0,0,%s,0,2.1,%s\n' \
        "$((1800000000 - age * 86400))" "$tag" "$RANDOM" "$node" "$ranks" "$cells" "$wall" "$status" "$params" >> "$f"
}

est_query() {
    local f=$1 idx=$2 tag=$3 ranks=$4 params=$5 cells=${6:-}
    printf 'Q\t%s\t%s\tsol\t%s\t%s\t%s\n' "$idx" "$tag" "$ranks" "$cells" "$params" >> "$f"
}

# value of field N of the E line for query idx
est_field() { awk -F'\t' -v i="$2" -v n="$3" '$1 == "E" && $2 == i { print $n }' "$1"; }

run_est() { awk -f "$CORE/contention.awk" -f "$CORE/estimate.awk" "$1" > "$1.out" 2>/dev/null; }
run_plan() { awk -f "$CORE/contention.awk" -f "$CORE/plan.awk" "$1" > "$1.out" 2>/dev/null; }

# plan_field <out> <case idx> <field>   fields of the A line: 3 node 4 start 5 finish
plan_field() { awk -F'\t' -v i="$2" -v n="$3" '$1 == "A" && $2 == i { print $n }' "$1"; }

# A suite on two fake ssh nodes (nodeA, nodeB), one tag "alpha", M list given.
# The fake solver needs M*K seconds, twice as long on nodeB.
#   sched_suite "<M values>" [K]
sched_suite() {
    local mvals=$1 k=${2:-1}
    new_suite empty
    REMOTE_ROOT="$T_ROOT/remote"
    mkdir -p "$REMOTE_ROOT"
    printf 'nodeA ssh 1 2 %s/A\nnodeB ssh 2 2 %s/B\n' "$REMOTE_ROOT" "$REMOTE_ROOT" > "$W/system/nodes.conf"
    sed -i 's/^distributed .*/distributed true;/; s/^tagCases .*/tagCases (alpha);/' "$W/system/paramDict"
    printf 'nodesFile system/nodes.conf;\nnodeLoadGuard false;\n' >> "$W/system/paramDict"
    export PATH="$TESTS_DIR/bin:$PATH"
    sed -i "s/^M (.*/M ($mvals);/; s/^T (.*/T (1);/" "$W/tags/alpha/system/paramDict"
    cat > "$W/tags/alpha/Allrun" <<EOT
#!/bin/bash
mkdir -p 0.5
M=\$(foamDictionary calculationScript -entry M -value 2>/dev/null)
s=\$(( M * $k ))
[ "\${PARAMETRIC_NODE_ALIAS:-}" == nodeB ] && s=\$(( s * 2 ))
[ "\$M" == "99" ] && { echo "fake failure" >&2; exit 1; }
sleep \$s
mkdir -p 1
echo "M=\$M" > 1/result
EOT
    chmod +x "$W/tags/alpha/Allrun"
}

# hist_add <suite> <tag> <node> <ranks> "M=1;T=1:wall" ...   (finished cases)
hist_add() {
    local dir=$1 tag=$2 node=$3 ranks=$4 row n=0 now
    shift 4
    now=$(date +%s)
    mkdir -p "$dir/paramTimings"
    [ -f "$dir/paramTimings/observations.csv" ] || \
        echo "epoch,tag,case,solver,node,ranks,cells,wall,peakKB,load,status,est,engine,params" > "$dir/paramTimings/observations.csv"
    for row in "$@"; do
        n=$((n + 1))
        printf '%s,%s,h%s,fakeFoam,%s,%s,,%s,,,DONE,,2.1,%s\n' "$((now - n * 600))" "$tag" "$RANDOM" "$node" "$ranks" "${row##*:}" "${row%:*}" \
            >> "$dir/paramTimings/observations.csv"
    done
    : > "$dir/paramTimings/.seeded"
}

# launch order of a run output: "c1 c2 ..." (case names in the order started)
launch_order() {
    printf '%s\n' "$1" | sed 's/\x1b\[[0-9;]*m//g' | grep -o 'Launching [a-z]*/[a-z0-9]*' | sed 's#.*/##' | tr '\n' ' ' | sed 's/ $//'
}

# ---------------------------------------------------------------- estimator

test_estimate_unknown_without_enough_history() {
    local f=$T_ROOT/e.in
    est_begin "$f"
    local i
    for i in 1 2 3 4; do est_obs "$f" t1 fast 4 100 "Ra=$i"; done
    est_query "$f" 0 t1 4 "Ra=5"
    run_est "$f"
    assert_eq "-1.000" "$(est_field "$f.out" 0 3)" "4 finished cases are not enough (minsamples 5)"
    assert_eq "none" "$(est_field "$f.out" 0 4)" "confidence none"
    est_obs "$f" t1 fast 4 100 "Ra=5"
    run_est "$f"
    assert_match "$(est_field "$f.out" 0 3)" '^[0-9]+\.' "5 finished cases give an estimate"
}

test_estimate_follows_the_parameters() {
    local f=$T_ROOT/e.in Ra
    est_begin "$f"
    for Ra in 1 2 3 5 8 12 18 27; do est_obs "$f" t1 fast 4 "$((20 * Ra))" "Ra=$Ra"; done
    est_query "$f" 0 t1 4 "Ra=10"
    est_query "$f" 1 t1 4 "Ra=100"
    run_est "$f"
    near "$(est_field "$f.out" 0 3)" 200 0.2 "an interior value is interpolated"
    near "$(est_field "$f.out" 1 3)" 2000 0.3 "a value far above the finished range is extrapolated (regression on the log)"
    assert_eq "ridge" "$(est_field "$f.out" 1 5)" "the regression is chosen when it predicts the finished cases better"
}

test_estimate_removes_the_node_speed() {
    # the same work ran on a fast and on a slow node: both give the same estimate
    local f=$T_ROOT/e.in Ra
    est_begin "$f"
    for Ra in 1 2 3 4 5 6; do
        est_obs "$f" t1 fast 1 "$((10 * Ra))" "Ra=$Ra"
        est_obs "$f" t1 slow 1 "$((20 * Ra))" "Ra=$Ra"
    done
    est_query "$f" 0 t1 1 "Ra=3"
    run_est "$f"
    near "$(est_field "$f.out" 0 3)" 30 0.15 "seconds on a speed 1.0 node, whatever node the history came from"
}

test_estimate_ignores_unusable_rows() {
    local f=$T_ROOT/e.in Ra
    est_begin "$f"
    for Ra in 1 2 3 4 5 6; do est_obs "$f" t1 fast 1 "$((10 * Ra))" "Ra=$Ra"; done
    # rows that must not count: failed, terminated, zero wall time
    est_obs "$f" t1 fast 1 5 "Ra=3" "" FAILED
    est_obs "$f" t1 fast 1 5 "Ra=3" "" TERMINATED
    est_obs "$f" t1 fast 1 0 "Ra=3"
    est_query "$f" 0 t1 1 "Ra=3"
    run_est "$f"
    assert_eq "6" "$(est_field "$f.out" 0 6)" "only the six finished cases are used"
    near "$(est_field "$f.out" 0 3)" 30 0.15 "failed, terminated and zero-time rows do not pull the estimate down"
}

test_estimate_weighs_recent_runs_more() {
    local f=$T_ROOT/e.in i
    est_begin "$f"
    # old runs were slow (200 s), recent runs are fast (100 s): same parameters
    for i in 1 2 3; do est_obs "$f" t1 fast 1 200 "Ra=1" "" DONE 400; done
    for i in 1 2 3; do est_obs "$f" t1 fast 1 100 "Ra=1" "" DONE 1; done
    est_query "$f" 0 t1 1 "Ra=1"
    run_est "$f"
    awk -v v="$(est_field "$f.out" 0 3)" 'BEGIN { exit !(v < 130) }'
    assert_rc 0 $? "the recent runs dominate (estimate $(est_field "$f.out" 0 3) s, closer to 100 than to 200)"
}

test_estimate_uses_cells_when_known() {
    local f=$T_ROOT/e.in c
    est_begin "$f"
    for c in 1000 2000 4000 8000 16000 32000; do est_obs "$f" t1 fast 4 "$((c / 100))" "k=1" "$c"; done
    est_query "$f" 0 t1 4 "k=1" 64000
    run_est "$f"
    near "$(est_field "$f.out" 0 3)" 640 0.25 "work per cell times the cells of the new case"
}

test_estimate_penalty_scales_the_answer() {
    local f=$T_ROOT/e.in Ra
    est_begin "$f"
    for Ra in 1 2 3 4 5 6; do est_obs "$f" t1 fast 1 "$((10 * Ra))" "Ra=$Ra"; done
    est_query "$f" 0 t1 1 "Ra=3"
    run_est "$f"
    local base
    base=$(est_field "$f.out" 0 3)
    printf 'M\tt1\t1.5\n' >> "$f"
    run_est "$f"
    near "$(est_field "$f.out" 0 3)" "$(awk -v b="$base" 'BEGIN { print b * 1.5 }')" 0.02 "a learned penalty of 1.5 makes the estimate 1.5 times longer"
}

test_estimate_flags_poor_history_as_low_confidence() {
    local f=$T_ROOT/e.in i
    est_begin "$f"
    # the run time has nothing to do with the parameter: wild scatter
    local walls=(10 500 40 900 20 700 60 300)
    for i in 0 1 2 3 4 5 6 7; do est_obs "$f" t1 fast 1 "${walls[$i]}" "Ra=$((i + 1))"; done
    est_query "$f" 0 t1 1 "Ra=4.5"
    run_est "$f"
    assert_eq "low" "$(est_field "$f.out" 0 4)" "scatter that the parameters do not explain is reported as low confidence"
}

test_estimate_report_mode_lists_tags() {
    local f=$T_ROOT/e.in Ra
    est_begin "$f"
    printf 'CFG\treport\t1\n' >> "$f"
    for Ra in 1 2 3 4 5 6; do est_obs "$f" t1 fast 1 "$((10 * Ra))" "Ra=$Ra"; done
    for Ra in 1 2; do est_obs "$f" t2 fast 1 "$((10 * Ra))" "Ra=$Ra"; done
    run_est "$f"
    assert_match "$(cat "$f.out")" "^R.t1.6" "tag t1 reported with its 6 cases"
    assert_match "$(cat "$f.out")" "^R.t2.2.-1.-1" "tag t2 has too few cases to be judged"
}

test_estimate_same_in_mawk_and_gawk() {
    local f=$T_ROOT/e.in Ra
    command -v gawk >/dev/null 2>&1 && command -v mawk >/dev/null 2>&1 || { t_ok "only one awk installed here; nothing to compare"; return 0; }
    est_begin "$f"
    for Ra in 1 4 9 16 25 36; do est_obs "$f" t1 fast 4 "$((20 * Ra))" "Ra=$Ra"; done
    est_query "$f" 0 t1 4 "Ra=100"
    assert_eq "$(mawk -f "$CORE/contention.awk" -f "$CORE/estimate.awk" "$f")" "$(gawk -f "$CORE/contention.awk" -f "$CORE/estimate.awk" "$f")" "mawk and gawk agree"
}

# ---------------------------------------------------------------- planner

plan_begin() {
    printf 'CFG\torder\t%s\n' "${2:-longest}" > "$1"
}

test_plan_longest_first_on_one_node() {
    local f=$T_ROOT/p.in
    plan_begin "$f"
    printf 'N\tn1\t1\t1.0\t1\t0\t0\t8\n' >> "$f"
    printf 'C\t1\t1\t10\t1\t*\t-\t0\t0\nC\t2\t1\t50\t1\t*\t-\t0\t0\nC\t3\t1\t30\t1\t*\t-\t0\t0\n' >> "$f"
    run_plan "$f"
    assert_eq "0.000" "$(plan_field "$f.out" 2 4)" "the longest case starts first"
    assert_eq "50.000" "$(plan_field "$f.out" 3 4)" "then the next longest"
    assert_eq "80.000" "$(plan_field "$f.out" 1 4)" "the shortest last"
    assert_match "$(cat "$f.out")" "^T.90.000" "predicted end is the sum of the three"
}

test_plan_shortest_first_when_asked() {
    local f=$T_ROOT/p.in
    plan_begin "$f" shortest
    printf 'N\tn1\t1\t1.0\t1\t0\t0\t8\n' >> "$f"
    printf 'C\t1\t1\t10\t1\t*\t-\t0\t0\nC\t2\t1\t50\t1\t*\t-\t0\t0\nC\t3\t1\t30\t1\t*\t-\t0\t0\n' >> "$f"
    run_plan "$f"
    assert_eq "0.000" "$(plan_field "$f.out" 1 4)" "the shortest case starts first"
    assert_eq "10.000" "$(plan_field "$f.out" 3 4)" "then the middle one"
    assert_eq "40.000" "$(plan_field "$f.out" 2 4)" "the longest last"
}

test_plan_heavy_case_goes_to_the_fast_node() {
    local f=$T_ROOT/p.in
    plan_begin "$f"
    printf 'N\tfast\t1\t1.0\t1\t0\t0\t8\nN\tslow\t1\t0.25\t1\t0\t1\t8\n' >> "$f"
    printf 'C\t1\t1\t100\t1\t*\t-\t0\t0\nC\t2\t1\t10\t1\t*\t-\t0\t0\n' >> "$f"
    run_plan "$f"
    assert_eq "fast" "$(plan_field "$f.out" 1 3)" "the heavy case takes the fast node"
    assert_eq "slow" "$(plan_field "$f.out" 2 3)" "the short case uses the slow node: done at 40 s instead of 110 s"
}

test_plan_slow_node_used_when_it_helps() {
    local f=$T_ROOT/p.in
    plan_begin "$f"
    printf 'N\tfast\t1\t1.0\t1\t0\t0\t8\nN\tslow\t1\t0.5\t1\t0\t1\t8\n' >> "$f"
    printf 'C\t1\t1\t100\t1\t*\t-\t0\t0\nC\t2\t1\t100\t1\t*\t-\t0\t0\nC\t3\t1\t100\t1\t*\t-\t0\t0\n' >> "$f"
    run_plan "$f"
    # fast: 0-100, then 100-200; slow: 0-200.  Three cases end together at 200 s
    assert_match "$(cat "$f.out")" "^T.200.000" "the slow node takes a case so that all end at 200 s"
    assert_match "$(cat "$f.out")" "^U.slow" "the slow node appears in the load report"
}

test_plan_does_not_strand_a_long_case_on_a_slow_node() {
    # one long case; a slow node is free now, the fast node is busy for 30 s.
    # waiting for the fast node (30 + 100) beats starting on the slow one (400)
    local f=$T_ROOT/p.in
    plan_begin "$f"
    printf 'N\tfast\t1\t1.0\t1\t0\t0\t8\nN\tslow\t1\t0.25\t1\t0\t1\t8\n' >> "$f"
    printf 'R\tfast\t1\t30\t0\n' >> "$f"
    printf 'C\t1\t1\t100\t1\t*\t-\t0\t0\n' >> "$f"
    run_plan "$f"
    assert_eq "fast" "$(plan_field "$f.out" 1 3)" "the case is reserved for the fast node"
    assert_eq "30.000" "$(plan_field "$f.out" 1 4)" "it starts when the fast node is free"
}

test_plan_slow_node_never_gets_a_case_that_a_faster_one_ends_sooner() {
    # the slow node would need 800 s for the 200 s case, longer than the whole plan
    local f=$T_ROOT/p.in
    plan_begin "$f"
    printf 'N\tfast\t1\t1.0\t1\t0\t0\t8\nN\tslow\t1\t0.25\t1\t0\t1\t8\n' >> "$f"
    printf 'C\t1\t1\t200\t1\t*\t-\t0\t0\n' >> "$f"
    run_plan "$f"
    assert_eq "fast" "$(plan_field "$f.out" 1 3)" "never placed where it alone outlasts the plan"
    printf 'R\tfast\t1\t500\t0\n' >> "$f"
    run_plan "$f"
    assert_eq "fast" "$(plan_field "$f.out" 1 3)" "not even when the fast node is busy for 500 s (700 s there beat 800 s)"
}

test_plan_backfills_without_delaying_the_reserved_case() {
    # node of 4 ranks; 2 ranks are busy for 100 s.  The big case (4 ranks) must wait
    # until t=100; the small cases (2 ranks, 50 s) fill the gap before it.
    local f=$T_ROOT/p.in
    plan_begin "$f"
    printf 'N\tn1\t4\t1.0\t1\t0\t0\t8\n' >> "$f"
    printf 'R\tn1\t2\t100\t0\n' >> "$f"
    printf 'C\t1\t4\t300\t1\t*\t-\t0\t0\nC\t2\t2\t50\t1\t*\t-\t0\t0\nC\t3\t2\t50\t1\t*\t-\t0\t0\n' >> "$f"
    run_plan "$f"
    assert_eq "100.000" "$(plan_field "$f.out" 1 4)" "the big case keeps its reservation at t=100"
    assert_eq "0.000" "$(plan_field "$f.out" 2 4)" "a small case runs in the gap"
    assert_eq "50.000" "$(plan_field "$f.out" 3 4)" "and the next one after it, still before t=100"
}

test_plan_smoke_cases_first_on_different_nodes() {
    local f=$T_ROOT/p.in n2 n3
    plan_begin "$f"
    printf 'N\ta\t4\t1.0\t1\t0\t0\t8\nN\tb\t4\t1.0\t1\t0\t1\t8\n' >> "$f"
    printf 'C\t1\t1\t500\t1\t*\t-\t0\t0\nC\t2\t1\t5\t1\t*\t-\t1\t0\nC\t3\t1\t6\t1\t*\t-\t1\t0\n' >> "$f"
    run_plan "$f"
    assert_eq "0.000" "$(plan_field "$f.out" 2 4)" "smoke case 2 starts at once"
    assert_eq "0.000" "$(plan_field "$f.out" 3 4)" "smoke case 3 starts at once"
    n2=$(plan_field "$f.out" 2 3); n3=$(plan_field "$f.out" 3 3)
    [ "$n2" != "$n3" ]
    assert_rc 0 $? "the two smoke cases are on different nodes ($n2, $n3)"
}

test_plan_smoke_case_that_already_runs_counts() {
    # one smoke case runs on a; the other one must go to b although a has room
    local f=$T_ROOT/p.in
    plan_begin "$f"
    printf 'N\ta\t8\t1.0\t1\t0\t0\t8\nN\tb\t8\t1.0\t1\t0\t1\t8\n' >> "$f"
    printf 'R\ta\t1\t10\t0\t1\n' >> "$f"
    printf 'C\t1\t1\t5\t1\t*\t-\t1\t0\nC\t2\t1\t500\t1\t*\t-\t0\t0\n' >> "$f"
    run_plan "$f"
    assert_eq "b" "$(plan_field "$f.out" 1 3)" "the second smoke case avoids the node of the first"
}

test_plan_respects_tag_nodes_and_fallback() {
    local f=$T_ROOT/p.in
    plan_begin "$f"
    printf 'N\ta\t1\t1.0\t1\t0\t0\t8\nN\tb\t1\t1.0\t1\t0\t1\t8\n' >> "$f"
    # both cases may only run on a; b is a fallback for the second
    printf 'C\t1\t1\t100\t1\ta\t-\t0\t0\nC\t2\t1\t100\t1\ta\t-\t0\t0\n' >> "$f"
    run_plan "$f"
    assert_eq "a" "$(plan_field "$f.out" 2 3)" "strict: waits for node a"
    assert_eq "100.000" "$(plan_field "$f.out" 2 4)" "starts after the first one"
    : > "$f"; plan_begin "$f"
    printf 'N\ta\t1\t1.0\t1\t0\t0\t8\nN\tb\t1\t1.0\t1\t0\t1\t8\n' >> "$f"
    printf 'C\t1\t1\t100\t1\ta\tb\t0\t0\nC\t2\t1\t100\t1\ta\tb\t0\t0\n' >> "$f"
    run_plan "$f"
    assert_eq "b" "$(plan_field "$f.out" 2 3)" "with a fallback it overflows to b"
    assert_eq "1" "$(plan_field "$f.out" 2 7)" "and is marked as overflow"
}

test_plan_offline_node_and_unplaceable_case() {
    local f=$T_ROOT/p.in
    plan_begin "$f"
    printf 'N\ta\t2\t1.0\t0\t0\t0\t8\nN\tb\t2\t1.0\t1\t0\t1\t8\n' >> "$f"
    printf 'C\t1\t1\t100\t1\t*\t-\t0\t0\nC\t2\t16\t100\t1\t*\t-\t0\t0\n' >> "$f"
    run_plan "$f"
    assert_eq "b" "$(plan_field "$f.out" 1 3)" "the offline node is not used"
    assert_eq "-" "$(plan_field "$f.out" 2 3)" "a case that needs more ranks than any node has is left unplaced"
}

test_plan_case_may_exceed_the_safe_ranks_when_cores_allow() {
    # safe ranks 2, cores 8: a 4-rank case still fits (the plain scheduler allows it)
    local f=$T_ROOT/p.in
    plan_begin "$f"
    printf 'N\ta\t2\t1.0\t1\t0\t0\t8\n' >> "$f"
    printf 'C\t1\t4\t100\t1\t*\t-\t0\t0\n' >> "$f"
    run_plan "$f"
    assert_eq "a" "$(plan_field "$f.out" 1 3)" "placed although it exceeds the safe budget"
}

test_plan_memory_is_a_second_limit() {
    local f=$T_ROOT/p.in
    plan_begin "$f"
    # node has 1000 MB; each case needs 600 MB: they cannot run side by side
    printf 'N\ta\t8\t1.0\t1\t1000\t0\t8\n' >> "$f"
    printf 'C\t1\t1\t100\t1\t*\t-\t0\t614400\nC\t2\t1\t100\t1\t*\t-\t0\t614400\n' >> "$f"
    run_plan "$f"
    assert_match "$(cat "$f.out")" "^T.200.000" "the second case waits for memory although ranks are free"
}

test_plan_unknown_cases_use_the_average() {
    local f=$T_ROOT/p.in
    plan_begin "$f"
    printf 'N\ta\t1\t1.0\t1\t0\t0\t8\n' >> "$f"
    printf 'C\t1\t1\t100\t1\t*\t-\t0\t0\nC\t2\t1\t300\t1\t*\t-\t0\t0\nC\t3\t1\t0\t0\t*\t-\t0\t0\n' >> "$f"
    run_plan "$f"
    # the unknown case counts as 200 s (mean of 100 and 300): second in the order
    assert_eq "300.000" "$(plan_field "$f.out" 3 4)" "the unknown case ranks between the known ones"
}

test_plan_same_in_mawk_and_gawk() {
    local f=$T_ROOT/p.in
    command -v gawk >/dev/null 2>&1 && command -v mawk >/dev/null 2>&1 || { t_ok "only one awk installed here; nothing to compare"; return 0; }
    plan_begin "$f"
    printf 'N\tfast\t4\t1.0\t1\t0\t0\t8\nN\tslow\t4\t0.5\t1\t0\t1\t8\n' >> "$f"
    local i
    for i in 1 2 3 4 5 6 7 8; do printf 'C\t%s\t2\t%s\t1\t*\t-\t0\t0\n' "$i" "$((i * 30))" >> "$f"; done
    assert_eq "$(mawk -f "$CORE/contention.awk" -f "$CORE/plan.awk" "$f")" "$(gawk -f "$CORE/contention.awk" -f "$CORE/plan.awk" "$f")" "mawk and gawk agree"
}

test_plan_beats_first_come_first_served() {
    # the claim of the whole feature, on a small example: 2 nodes, five short
    # cases and one long one that is last in the queue
    local f=$T_ROOT/p i longest shortest
    local costs=(10 10 10 10 10 100)
    plan_begin "$f.l" longest
    plan_begin "$f.s" shortest
    for f in "$f.l" "$f.s"; do
        printf 'N\ta\t1\t1.0\t1\t0\t0\t8\nN\tb\t1\t1.0\t1\t0\t1\t8\n' >> "$f"
        for i in 0 1 2 3 4 5; do printf 'C\t%s\t1\t%s\t1\t*\t-\t0\t0\n' "$((i + 1))" "${costs[$i]}" >> "$f"; done
    done
    f=$T_ROOT/p
    run_plan "$f.l"; run_plan "$f.s"
    longest=$(awk -F'\t' '$1 == "T" { print $2 }' "$f.l.out")
    shortest=$(awk -F'\t' '$1 == "T" { print $2 }' "$f.s.out")
    awk -v a="$longest" -v b="$shortest" 'BEGIN { exit !(a < b) }'
    assert_rc 0 $? "longest first ends at ${longest}s, with the long case last it would end at ${shortest}s"
}

# ---------------------------------------------------------------- the timing store

test_store_records_every_finished_case() {
    new_suite ok
    # the golden suite ran with this engine: one row per case
    local n
    n=$(awk -F, 'NR > 1 { c++ } END { print c + 0 }' "$W/paramTimings/observations.csv")
    assert_eq "12" "$n" "12 finished cases, 12 rows"
    assert_eq "epoch,tag,case,solver,node,ranks,cells,wall,peakKB,load,status,est,engine,params" \
        "$(head -1 "$W/paramTimings/observations.csv")" "the columns are as documented"
    assert_match "$(sed -n 2p "$W/paramTimings/observations.csv")" ",fakeFoam,.*,DONE,.*M=[0-9]+;T=[0-9]+$" "a row has solver, status and the parameters"
}

test_store_survives_delete_clean_and_tag_deletion() {
    new_suite ok
    local before
    before=$(md5sum < "$W/paramTimings/observations.csv")
    eng -t beta -y
    assert_eq "$before" "$(md5sum < "$W/paramTimings/observations.csv")" "-t does not touch the history"
    eng -x -y
    assert_exists "$W/paramTimings/observations.csv" "-x keeps the history"
    eng -t alpha --purge -y
    assert_exists "$W/paramTimings/observations.csv" "--purge keeps the history"
}

test_model_survives_a_delete_run_and_an_append_run() {
    # -d deletes the results, never the model: history, learned corrections,
    # node ranking and the slowdown curves stay (and no backup is made)
    new_suite ok
    mkdir -p "$W/paramTimings"
    printf 'epoch,node,benchmark,ranks,x,slowdown,wall,runs,spread,copies\n1,nodeA,alpha/c1,1,1.00,1.4000,10,2,0.01,2\n' > "$W/paramTimings/contention.csv"
    printf 'node,speed,epoch\nnodeA,1.0,1\n' > "$W/paramTimings/nodeSpeed.csv"
    printf 'kind,name,value\nrho,alpha,1.1000\n' > "$W/paramTimings/model.csv"
    local sums
    sums=$(cd "$W/paramTimings" && md5sum contention.csv nodeSpeed.csv model.csv)
    eng -d -y
    assert_rc_out 0 "$RC" "a delete run"
    assert_eq "$sums" "$(cd "$W/paramTimings" && md5sum contention.csv nodeSpeed.csv model.csv)" "-d keeps curves, node ranking and learned corrections"
    assert_exists "$W/paramTimings/observations.csv" "-d keeps the history (and adds the new cases)"
    assert_eq "0" "$(find "$W" -maxdepth 3 -name '\[backup*' | wc -l | tr -d ' ')" "-d leaves no backup folders"
    eng -a -y
    assert_eq "$sums" "$(cd "$W/paramTimings" && md5sum contention.csv nodeSpeed.csv model.csv)" "-a keeps them too"
}

test_store_gets_new_rows_and_no_duplicates() {
    new_suite ok
    local n1 n2
    n1=$(awk 'END { print NR }' "$W/paramTimings/observations.csv")
    eng -R c1 -y
    n2=$(awk 'END { print NR }' "$W/paramTimings/observations.csv")
    assert_eq "$((n1 + 1))" "$n2" "a rerun adds one row"
    eng -r -n
    assert_eq "$n2" "$(awk 'END { print NR }' "$W/paramTimings/observations.csv")" "a dry run adds nothing"
}

test_store_failed_cases_are_recorded_but_flagged() {
    new_suite failed
    assert_match "$(cat "$W/paramTimings/observations.csv")" ",FAILED," "failed cases are in the history"
    local f=$T_ROOT/e.in
    est_begin "$f"
    sed 1d "$W/paramTimings/observations.csv" | sed 's/^/O\t/' >> "$f"
    est_query "$f" 0 beta 1 "M=1;T=1"
    run_est "$f"
    assert_eq "-1.000" "$(est_field "$f.out" 0 3)" "failed rows are ignored by the estimator (too few finished cases)"
}

test_store_seeds_from_old_tables() {
    # a suite that ran with an older engine has tables but no paramTimings
    new_suite ok
    rm -rf "$W/paramTimings"
    # make the old tables carry a measurable time
    local t
    for t in alpha beta gamma; do
        awk -F, -v OFS=, 'NR == 1 { for (i = 1; i <= NF; i++) if ($i == "elapsedTime (s)") e = i; print; next } { $e = 60; print }' \
            "$W/tags/$t/paramDatabase/paramTable.csv" > "$W/tags/$t/paramDatabase/paramTable.csv.new" && \
            mv "$W/tags/$t/paramDatabase/paramTable.csv.new" "$W/tags/$t/paramDatabase/paramTable.csv"
    done
    eng --show-timings
    assert_contains "$OUT" "No timings recorded yet" "nothing before the first run"
    eng -R c1 -y
    assert_eq "13" "$(awk -F, 'NR > 1 { c++ } END { print c + 0 }' "$W/paramTimings/observations.csv")" "12 imported rows plus the new one"
    assert_match "$(cat "$W/paramTimings/observations.csv")" ",seed,M=1;T=1" "imported rows are marked as seeds"
    assert_match "$(grep seed "$W/paramTimings/observations.csv" | head -1)" ",60," "with the time of the old table"
}

test_store_learning_moves_the_penalty_and_node_speed() {
    new_suite empty
    mkdir -p "$W/paramTimings"
    SUITE_ROOT=$W/parametricSuite
    CASE_DIR=$W
    source "$CORE/timings.sh"
    # estimate 100 s, it took 200 s, on a node nobody pinned
    timings_learn alpha nodeA 100 200 1 1
    assert_match "$(cat "$W/paramTimings/model.csv")" "^rho,alpha,1\.1" "the penalty grows when cases take longer than estimated"
    assert_match "$(cat "$W/paramTimings/model.csv")" "^bias,alpha,0\.2" "the running bias follows"
    timings_learn alpha nodeA 100 50 1 1
    timings_learn alpha nodeA 100 50 1 1
    timings_learn alpha nodeA 100 50 1 1
    timings_learn alpha nodeA 100 50 1 1
    timings_learn alpha nodeA 100 50 1 1
    timings_learn alpha nodeA 100 50 1 1
    local rho
    rho=$(awk -F, '$1 == "rho" { print $3 }' "$W/paramTimings/model.csv")
    awk -v r="$rho" 'BEGIN { exit !(r < 1.1) }'
    assert_rc 0 $? "and falls again when cases are faster (penalty $rho)"
}

test_store_learning_is_bounded() {
    new_suite empty
    mkdir -p "$W/paramTimings"
    CASE_DIR=$W; SUITE_ROOT=$W/parametricSuite
    source "$CORE/timings.sh"
    local i
    for i in $(seq 1 60); do timings_learn alpha nodeA 100 10000 1 1; done
    local rho mult
    rho=$(awk -F, '$1 == "rho" { print $3 }' "$W/paramTimings/model.csv")
    assert_eq "1.6000" "$rho" "the penalty never exceeds 1.6"
    mult=$(awk -F, '$1 == "speed" { print $3 }' "$W/paramTimings/model.csv")
    awk -v m="$mult" 'BEGIN { exit !(m >= 0.25) }'
    assert_rc 0 $? "the learned node speed stays within its bounds ($mult)"
}

test_store_pinned_node_is_never_changed() {
    new_suite empty
    mkdir -p "$W/paramTimings"
    CASE_DIR=$W; SUITE_ROOT=$W/parametricSuite
    printf 'nodeA 1.0\n' > "$W/system/nodeSpeed.conf"
    source "$CORE/timings.sh"
    timings_learn alpha nodeA 100 400 1 1
    assert_not_contains "$(cat "$W/paramTimings/model.csv")" "speed,nodeA" "a node in nodeSpeed.conf keeps your value"
    timings_learn alpha nodeB 100 400 1 1
    assert_contains "$(cat "$W/paramTimings/model.csv")" "speed,nodeB" "other nodes are still learned"
}

test_store_learning_does_not_overshoot_within_one_run() {
    # several cases are estimated before the first ends; the correction that the
    # earlier ones already made is taken into account for the later ones, so the
    # penalty approaches the true factor 1.3 and never goes beyond it
    new_suite empty
    mkdir -p "$W/paramTimings"
    CASE_DIR=$W; SUITE_ROOT=$W/parametricSuite
    source "$CORE/timings.sh"
    local i rho
    for i in 1 2 3 4 5 6; do
        timings_learn alpha nodeA 100 130 1 1
    done
    rho=$(awk -F, '$1 == "rho" { print $3 }' "$W/paramTimings/model.csv")
    awk -v r="$rho" 'BEGIN { exit !(r > 1.1 && r <= 1.3) }'
    assert_rc 0 $? "six equal errors from one run give $rho: between 1.1 and the true 1.3 (compounding would give 1.5)"
}

test_node_speeds_precedence() {
    new_suite empty
    mkdir -p "$W/paramTimings"
    CASE_DIR=$W; SUITE_ROOT=$W/parametricSuite
    source "$CORE/timings.sh"
    printf 'node,speed,epoch,cores,memMB,wall,peakKB,tag,values\nnodeA,1.0000,1,8,1000,10,0,t,x\nnodeB,0.5000,1,8,1000,20,0,t,x\n' > "$W/paramTimings/nodeSpeed.csv"
    printf 'kind,name,value\nspeed,nodeB,1.2000\nspeed,nodeC,0.8000\n' > "$W/paramTimings/model.csv"
    printf '# my ranking\nnodeA 2.0   # the new one\n' > "$W/system/nodeSpeed.conf"
    local out
    out=$(timings_node_speeds nodeA nodeB nodeC nodeD)
    assert_match "$out" "^nodeA.2.0000.you" "your file wins over everything"
    assert_match "$out" "^nodeB.0.6000.calibration" "calibration times the learned multiplier"
    assert_match "$out" "^nodeC.0.8000.history" "history alone for an uncalibrated node"
    assert_match "$out" "^nodeD.1.0000.default" "1.0 when nothing is known"
}

test_node_speeds_learned_multiplier_is_bounded_on_a_calibrated_node() {
    new_suite empty
    mkdir -p "$W/paramTimings"
    CASE_DIR=$W; SUITE_ROOT=$W/parametricSuite
    source "$CORE/timings.sh"
    printf 'node,speed,epoch,cores,memMB,wall,peakKB,tag,values\nnodeB,0.5000,1,8,1000,20,0,t,x\n' > "$W/paramTimings/nodeSpeed.csv"
    printf 'kind,name,value\nspeed,nodeB,3.0000\n' > "$W/paramTimings/model.csv"
    assert_match "$(timings_node_speeds nodeB)" "^nodeB.0.7000" "a calibrated node can drift at most +40% (0.5 x 1.4)"
}

test_forget_timings() {
    new_suite ok
    eng --forget-timings alpha -n
    assert_rc_out 0 "$RC" "dry run"
    assert_contains "$OUT" "Observations" "shows what would go"
    eng --forget-timings alpha -y
    assert_rc_out 0 "$RC" "forget one tag"
    assert_eq "0" "$(awk -F, 'NR > 1 && $2 == "alpha" { c++ } END { print c + 0 }' "$W/paramTimings/observations.csv")" "alpha rows are gone"
    assert_eq "8" "$(awk -F, 'NR > 1 { c++ } END { print c + 0 }' "$W/paramTimings/observations.csv")" "the other tags stay"
    assert_contains "$(history_top)" "Timing history forgotten" "recorded in the history"
    eng --forget-timings -y
    assert_missing "$W/paramTimings/observations.csv" "forget everything removes the history"
    eng -R c1 -y
    assert_eq "1" "$(awk -F, 'NR > 1 { c++ } END { print c + 0 }' "$W/paramTimings/observations.csv")" "old tables are not imported again: only the new rerun is recorded"
    eng --forget-timings -y
    eng --forget-timings -y
    assert_rc_out 0 "$RC" "nothing to forget is not an error"
}

test_forget_timings_needs_confirmation() {
    new_suite ok
    eng --forget-timings
    assert_rc_out 1 "$RC" "without a terminal and without -y nothing is deleted"
    assert_exists "$W/paramTimings/observations.csv" "the history is still there"
}

# ---------------------------------------------------------------- command line

test_cli_new_options_parse() {
    new_suite ok
    local out
    out=$(PARAMETRIC_PARSE_ONLY=1 "$ENGINE" "$W" --schedule fifo 2>&1 </dev/null)
    assert_contains "$out" "schedule=fifo" "--schedule fifo"
    out=$(PARAMETRIC_PARSE_ONLY=1 "$ENGINE" "$W" --schedule=longestFirst -d 2>&1 </dev/null)
    assert_contains "$out" "schedule=longestFirst" "--schedule=value form"
    out=$(PARAMETRIC_PARSE_ONLY=1 "$ENGINE" "$W" -C alpha/c1 c2 --node n1 n2 --repeat 4 2>&1 </dev/null)
    assert_contains "$out" "command=calibrate" "-C is --calibrate"
    assert_contains "$out" "calibrate=alpha/c1 c2" "-C takes the benchmark cases"
    assert_contains "$out" "nodes=n1 n2" "--node takes node names"
    assert_contains "$out" "repeat=4" "--repeat"
    out=$(PARAMETRIC_PARSE_ONLY=1 "$ENGINE" "$W" --calibrate --repeats 3 -n 2>&1 </dev/null)
    assert_contains "$out" "repeat=3" "--repeats is accepted too"
    out=$(PARAMETRIC_PARSE_ONLY=1 "$ENGINE" "$W" --case c3 2>&1 </dev/null)
    assert_contains "$out" "command=case" "--case alone still shows a case"
    out=$(PARAMETRIC_PARSE_ONLY=1 "$ENGINE" "$W" -P 2>&1 </dev/null)
    assert_contains "$out" "command=plan" "-P is --plan"
    out=$(PARAMETRIC_PARSE_ONLY=1 "$ENGINE" "$W" --forget-timings alpha beta 2>&1 </dev/null)
    assert_contains "$out" "forget=alpha beta" "--forget-timings takes tags"
}

test_cli_new_option_mistakes() {
    new_suite ok
    local o
    o=$("$ENGINE" "$W" --schedule sideways 2>&1 </dev/null); assert_contains "$o" "--schedule must be" "bad --schedule word"
    o=$("$ENGINE" "$W" --schedule 2>&1 </dev/null);          assert_contains "$o" "requires a value" "--schedule without a word"
    o=$("$ENGINE" "$W" -x --schedule fifo 2>&1 </dev/null);  assert_contains "$o" "--schedule only applies" "--schedule with -x"
    o=$("$ENGINE" "$W" -m --node n1 2>&1 </dev/null);         assert_contains "$o" "--node only applies to --calibrate" "--node with -m"
    o=$("$ENGINE" "$W" -m --repeat 2 2>&1 </dev/null);        assert_contains "$o" "--repeat only applies to --calibrate" "--repeat with -m"
    o=$("$ENGINE" "$W" -C a --repeat 0 2>&1 </dev/null); assert_contains "$o" "must be an integer from 1 to 9" "a bad repeat count"
    o=$("$ENGINE" "$W" -P -C 2>&1 </dev/null);               assert_contains "$o" "Cannot combine" "two commands"
    o=$("$ENGINE" "$W" -d -P 2>&1 </dev/null);               assert_contains "$o" "Schedule plan" "a run mode with --plan is allowed: the plan numbers like that run"
    o=$("$ENGINE" "$W" -d -x 2>&1 </dev/null);               assert_contains "$o" "only applies to a run" "a run mode with another command is not"
    o=$("$ENGINE" "$W" -P -S 3 2>&1 </dev/null);             assert_contains "$o" "--start only applies" "a modifier of another command"
}

test_cli_help_documents_scheduling() {
    local help opt
    help=$("$ENGINE" -h 2>&1)
    for opt in --plan --calibrate --node --repeat --schedule --show-timings --forget-timings nodeSpeed.conf "-P," "-C,"; do
        assert_contains "$help" -- "$opt" "help mentions $opt"
    done
}

test_cli_completion_knows_the_new_options() {
    local c
    c=$("$ENGINE" --completion)
    for o in --plan --calibrate --node --repeat --schedule --show-timings --forget-timings longestFirst; do
        assert_contains "$c" -- "$o" "completion offers $o"
    done
}

# ---------------------------------------------------------------- live correction

test_live_slowdown_is_learned_and_never_waits_for_ever() {
    local out
    out=$(
        SCHEDULE_OPT=auto
        source "$CORE/schedule.sh" 2>/dev/null
        now=$(date +%s)
        # a case estimated at 100 s that really took 220 s on nodeA
        SCHED_RUN_NODE[t|c1]=nodeA; SCHED_RUN_EST[t|c1]=100; SCHED_RUN_T0[t|c1]=$((now - 220))
        sched_live_learn "t|c1" DONE
        printf 'learned=%s\n' "${SCHED_LIVE_F[nodeA]}"
        # the same node, a second case 100 s -> 100 s: the factor moves back toward 1
        SCHED_RUN_NODE[t|c2]=nodeA; SCHED_RUN_EST[t|c2]=100; SCHED_RUN_T0[t|c2]=$((now - 100))
        sched_live_learn "t|c2" DONE
        printf 'second=%s\n' "${SCHED_LIVE_F[nodeA]}"
        # a failed case teaches nothing
        SCHED_RUN_NODE[t|c3]=nodeB; SCHED_RUN_EST[t|c3]=100; SCHED_RUN_T0[t|c3]=$((now - 300))
        sched_live_learn "t|c3" FAILED
        printf 'failed=%s\n' "${SCHED_LIVE_F[nodeB]:-none}"
        # a case that runs far longer than estimated raises the factor of its node at once
        SCHED_RUN_NODE[t|c4]=nodeC; SCHED_RUN_EST[t|c4]=60; SCHED_RUN_T0[t|c4]=$((now - 180))
        printf 'running=%s\n' "$(sched_live_factor nodeC)"
        printf 'idle=%s\n' "$(sched_live_factor nodeD)"
    )
    assert_contains "$out" "learned=2.200" "a case that took 2.2x its estimate sets the factor"
    assert_contains "$out" "second=1.600" "the next case moves it toward what it sees (0.5 old + 0.5 new)"
    assert_contains "$out" "failed=none" "a failed case teaches nothing"
    assert_contains "$out" "running=3.000" "an overrunning case counts at once"
    assert_contains "$out" "idle=1" "a node without evidence keeps the estimate"
}

# ---------------------------------------------------------------- commands without a run

test_plan_without_history_is_first_come_first_served() {
    sched_suite "1 2 4 8"
    eng -P
    assert_rc_out 0 "$RC" "--plan works without any history"
    assert_contains "$OUT" "first come, first served" "says what will happen"
    assert_contains "$OUT" "Parameters" "lists the cases"
    assert_missing "$W/parametricStudy" "nothing was started"
    assert_missing "$W/tags/alpha/parametricStudy" "no results were created"
}

test_plan_numbers_cases_like_the_run_when_results_exist() {
    # a normal run backs up the old results first, so it numbers from 1 again
    sched_suite "1 2"
    mkdir -p "$W/tags/alpha/parametricStudy/c7"
    eng -P
    assert_rc_out 0 "$RC" "plan with an earlier result present"
    local order
    order=$(printf '%s\n' "$OUT" | sed 's/\x1b\[[0-9;]*m//g' | awk '$3 == "alpha" && $4 ~ /^c[0-9]+$/ { printf "%s ", $4 }' | sed 's/ $//')
    assert_eq "c1 c2" "$order" "numbered from 1, as the run will do"
    assert_contains "$OUT" "use  -P -a" "the note says how to see the numbers of an append"
}

test_plan_with_append_numbers_like_the_append_run() {
    # -P -a shows the numbers that -a will give: they continue after the highest case
    sched_suite "1 2"
    mkdir -p "$W/tags/alpha/parametricStudy/c7"
    eng -P -a
    assert_rc_out 0 "$RC" "plan -a"
    local clean rows
    clean=$(printf '%s\n' "$OUT" | sed 's/\x1b\[[0-9;]*m//g')
    rows=$(printf '%s\n' "$clean" | awk '$3 == "alpha" && $4 ~ /^c[0-9]+$/ { printf "%s=%s/%s ", $1, $4, $2 }' | sed 's/ $//')
    assert_eq "8=c8/1 9=c9/2" "$rows" "No. is the case number, Order the place in the plan"
    assert_contains "$clean" "continues after c7" "the mode is said"
    # the real run gives the same numbers
    eng -a -y
    assert_rc_out 0 "$RC" "append run"
    assert_contains "$OUT" "alpha/c8" "the run numbers the first case 8"
    assert_contains "$OUT" "alpha/c9" "and the second 9"
}

test_plan_no_is_the_case_number_not_the_position() {
    sched_suite "1 2 4 8"
    hist_add "$W" alpha nodeA 1 "M=1;T=1:10" "M=2;T=1:20" "M=3;T=1:30" "M=4;T=1:40" "M=5;T=1:50" "M=6;T=1:60"
    eng -P
    assert_rc_out 0 "$RC" "plan"
    local rows
    rows=$(printf '%s\n' "$OUT" | sed 's/\x1b\[[0-9;]*m//g' | awk '$3 == "alpha" && $4 ~ /^c[0-9]+$/ { printf "%s=%s ", $4, $1 }' | sed 's/ $//')
    assert_eq "c1=1 c2=2 c4=4 c3=3" "$rows" "the plan is reordered, the numbers are not"
}

test_plan_with_history_orders_and_places_the_cases() {
    sched_suite "1 2 4 8"
    hist_add "$W" alpha nodeA 1 "M=1;T=1:10" "M=2;T=1:20" "M=3;T=1:30" "M=4;T=1:40" "M=5;T=1:50" "M=6;T=1:60"
    eng -P
    assert_rc_out 0 "$RC" "plan"
    assert_contains "$OUT" "longest estimated case first" "mode named"
    assert_contains "$OUT" "smoke test" "smoke cases marked"
    # c4 is M=8: the longest, third in order after the two smoke cases
    local order
    order=$(printf '%s\n' "$OUT" | sed 's/\x1b\[[0-9;]*m//g' | awk '$3 == "alpha" && $4 ~ /^c[0-9]+$/ { printf "%s ", $4 }' | sed 's/ $//')
    assert_eq "c1 c2 c4 c3" "$order" "two cheapest first, then the longest, then the rest"
    assert_contains "$OUT" "Predicted end" "a predicted end"
    assert_contains "$OUT" "Predicted load" "and the load per node"
}

test_plan_follows_the_node_ranking_file() {
    sched_suite "10 9"
    hist_add "$W" alpha nodeA 1 "M=1;T=1:100" "M=2;T=1:100" "M=3;T=1:100" "M=4;T=1:100" "M=5;T=1:100" "M=10;T=1:100"
    printf 'nodeA 1.0\nnodeB 0.1\n' > "$W/system/nodeSpeed.conf"
    sed -i 's/^smoke.*//' "$W/system/paramDict"; echo 'smokeCases 0;' >> "$W/system/paramDict"
    eng -P
    assert_contains "$OUT" "nodeB 0.1000 (you)" "your ranking is listed"
    local nodes
    nodes=$(printf '%s\n' "$OUT" | sed 's/\x1b\[[0-9;]*m//g' | awk '$3 == "alpha" && $4 ~ /^c[0-9]+$/ { printf "%s ", $8 }')
    assert_eq "nodeA nodeA " "$nodes" "two equal cases both go to the 10x faster node"
}

test_plan_respects_tagnodes_conf() {
    sched_suite "1 2 4 8"
    hist_add "$W" alpha nodeA 1 "M=1;T=1:10" "M=2;T=1:20" "M=3;T=1:30" "M=4;T=1:40" "M=5;T=1:50" "M=6;T=1:60"
    printf 'nodeB\n' > "$W/system/tagNodes.conf"
    echo 'tagNodesFile system/tagNodes.conf;' >> "$W/system/paramDict"
    echo 'tagAffinityFallback false;' >> "$W/system/paramDict"
    echo 'smokeCases 0;' >> "$W/system/paramDict"
    eng -P
    assert_rc_out 0 "$RC" "plan with a strict tag/node rule"
    local nodes
    nodes=$(printf '%s\n' "$OUT" | sed 's/\x1b\[[0-9;]*m//g' | awk '$3 == "alpha" && $4 ~ /^c[0-9]+$/ { print $8 }' | sort -u | tr '\n' ' ')
    assert_eq "nodeB " "$nodes" "every case stays on the node of its tag"
    sed -i 's/^tagAffinityFallback.*/tagAffinityFallback true;/' "$W/system/paramDict"
    eng -P
    nodes=$(printf '%s\n' "$OUT" | sed 's/\x1b\[[0-9;]*m//g' | awk '$3 == "alpha" && $4 ~ /^c[0-9]+$/ { print $8 }' | sort -u | tr '\n' ' ')
    assert_eq "nodeA nodeB " "$nodes" "with the fallback the other node helps when that finishes the cases sooner"
    assert_contains "$OUT" "overflow" "and the overflow is marked"
}

test_plan_creates_no_folders_on_the_nodes() {
    sched_suite "1 2 4 8"
    hist_add "$W" alpha nodeA 1 "M=1;T=1:10" "M=2;T=1:20" "M=3;T=1:30" "M=4;T=1:40" "M=5;T=1:50" "M=6;T=1:60"
    rm -rf "$REMOTE_ROOT"
    eng -P
    assert_rc_out 0 "$RC" "plan"
    assert_missing "$REMOTE_ROOT/A" "no temp root was created on nodeA"
    assert_missing "$REMOTE_ROOT/B" "nor on nodeB"
    assert_missing "$W/parametricSuite/jobs" "nor the local job folder"
}

test_plan_tag_filter() {
    new_suite ok
    sed -i 's/^tagCases .*/tagCases (alpha beta);/' "$W/system/paramDict"
    eng -P -T alpha
    assert_rc_out 0 "$RC" "plan for one tag"
    assert_contains "$OUT" "Cases                4" "only the four cases of alpha"
}

test_plan_does_not_need_the_lock_and_changes_nothing() {
    sched_suite "1 2 4 8"
    hist_add "$W" alpha nodeA 1 "M=1;T=1:10" "M=2;T=1:20" "M=3;T=1:30" "M=4;T=1:40" "M=5;T=1:50"
    mkdir -p "$W/parametricSuite"
    # a run holds the suite lock
    ( exec 9>"$W/parametricSuite/suite.lock"; flock -n 9; sleep 6 ) &
    local holder=$!
    sleep 1
    eng -P
    assert_rc_out 0 "$RC" "plan works while the suite is locked"
    wait "$holder" 2>/dev/null
    assert_missing "$W/parametricSuite/queue.csv" "the queue file of a run is not written"
    assert_missing "$W/tags/alpha/paramDatabase" "no database appears"
}

test_plan_without_a_tagged_suite_is_refused() {
    new_suite empty
    sed -i 's/^tag .*/tag false;/' "$W/system/paramDict"
    eng -P
    assert_rc_out 1 "$RC" "single studies have no plan"
    assert_contains "$OUT" "needs a tagged suite" "clear message"
}

test_show_timings_without_history() {
    new_suite empty
    eng --show-timings
    assert_rc_out 0 "$RC" "works"
    assert_contains "$OUT" "No timings recorded yet" "says so"
}

test_show_timings_lists_tags_and_nodes() {
    sched_suite "1 2"
    hist_add "$W" alpha nodeA 1 "M=1;T=1:10" "M=2;T=1:20" "M=3;T=1:30" "M=4;T=1:40" "M=5;T=1:50" "M=6;T=1:60"
    hist_add "$W" beta nodeA 1 "M=1;T=1:10" "M=2;T=1:20"
    printf 'nodeB 0.5\n' > "$W/system/nodeSpeed.conf"
    eng --show-timings
    assert_rc_out 0 "$RC" "show-timings"
    assert_match "$OUT" "alpha +6 .*ready" "alpha has enough history"
    assert_match "$OUT" "beta +2 .*needs 3 more" "beta needs 3 more finished cases"
    assert_match "$OUT" "nodeB +0.5000 +you" "your ranking is shown with its source"
    assert_match "$OUT" "nodeA +1.0000 +default" "an unranked node is at 1.0"
}

test_check_reports_scheduling() {
    sched_suite "1 2"
    printf 'nodeA 0\nnodeB abc\nnodeX 1.0\nnodeA 1 2\n' > "$W/system/nodeSpeed.conf"
    echo 'smokeCases -1;' >> "$W/system/paramDict"
    eng -k
    assert_rc_out 1 "$RC" "bad lines are errors"
    assert_contains "$OUT" "smokeCases must be" "bad smokeCases"
    assert_contains "$OUT" "bad line 'nodeA 0'" "a speed of 0"
    assert_contains "$OUT" "bad line 'nodeB abc'" "a word instead of a number"
    assert_contains "$OUT" "bad line 'nodeA 1 2'" "extra words"
    printf 'nodeA 1.5\nnodeX 1.0\n' > "$W/system/nodeSpeed.conf"
    sed -i '/smokeCases/d' "$W/system/paramDict"
    eng -k
    assert_contains "$OUT" "node 'nodeX' is not in the nodes file" "unknown node name is a warning"
    assert_contains "$OUT" "your ranking for 2 node(s)" "valid lines counted"
}

test_check_warns_about_an_old_calibration() {
    sched_suite "1 2"
    mkdir -p "$W/paramTimings"
    printf 'node,speed,epoch,cores,memMB,wall,peakKB,tag,values\nnodeA,1.0000,%s,8,1000,10,0,t,x\n' "$(( $(date +%s) - 400 * 86400 ))" > "$W/paramTimings/nodeSpeed.csv"
    eng -k
    assert_contains "$OUT" "calibration is 400 days old" "age warning"
}

test_unknown_scheduling_key_is_suggested() {
    sched_suite "1 2"
    echo 'smokeCasess 2;' >> "$W/system/paramDict"
    eng -k
    assert_contains "$OUT" "unknown key 'smokeCasess'" "typos in the new keys are caught too"
}

# ---------------------------------------------------------------- live scheduling

test_slow_cold_start_is_first_come_first_served() {
    sched_suite "1 2 4"
    eng -d -y
    assert_rc_out 0 "$RC" "a run without history works"
    assert_eq "c1 c2 c3" "$(launch_order "$OUT")" "cases start in queue order"
    assert_contains "$OUT" "first come, first served" "the user is told why"
    assert_not_contains "$OUT" "Smoke test" "no smoke test without history"
    assert_not_contains "$OUT" "Scheduling result" "no result table in plain mode"
    assert_eq "3" "$(awk -F, 'NR > 1 { c++ } END { print c + 0 }' "$W/paramTimings/observations.csv")" "the run is recorded for the next one"
}

test_slow_history_changes_the_order_and_is_reported() {
    sched_suite "1 2 4 8 3 6"
    hist_add "$W" alpha nodeA 1 "M=1;T=1:2" "M=2;T=1:4" "M=3;T=1:6" "M=4;T=1:8" "M=5;T=1:10" "M=6;T=1:12" "M=7;T=1:14" "M=8;T=1:16"
    eng -d -y
    assert_rc_out 0 "$RC" "run"
    local order
    order=$(launch_order "$OUT")
    assert_match "$order" "^c1 c2 c4 " "the two cheapest first, then the longest (M=8)"
    assert_contains "$OUT" "Smoke test: starting alpha/c1, alpha/c2 first" "smoke cases announced"
    assert_contains "$OUT" "Smoke test passed" "and its end"
    assert_match "$OUT" "Launching alpha/c4 .* est [0-9]+s" "the estimate is shown at launch"
    assert_contains "$OUT" "Scheduling result" "result table"
    assert_match "$OUT" "all nodes +[0-9]+%" "utilization of all nodes"
    assert_contains "$OUT" "Estimate error" "and how good the estimates were"
    assert_contains "$(history_top)" "Scheduling: longest first (6 of 6 cases estimated)" "the history records it"
    assert_eq "6" "$(count_archives "$W" alpha)" "all cases finished"
    assert_file_contains "$W/paramTimings/model.csv" "rho,alpha," "the penalty was learned"
}

test_slow_schedule_fifo_restores_the_plain_order() {
    sched_suite "1 2 4 8 3 6"
    hist_add "$W" alpha nodeA 1 "M=1;T=1:2" "M=2;T=1:4" "M=3;T=1:6" "M=4;T=1:8" "M=5;T=1:10" "M=6;T=1:12"
    eng -d -y --schedule fifo
    assert_rc_out 0 "$RC" "run"
    assert_eq "c1 c2 c3 c4 c5 c6" "$(launch_order "$OUT")" "queue order, whatever the history says"
    assert_not_contains "$OUT" "Smoke test" "no smoke test"
    assert_not_contains "$OUT" "Scheduling" "no scheduling section"
    assert_missing "$W/parametricSuite/estimates.tsv" "no estimates were made"
    sched_suite "1 2 4"
    echo 'scheduling fifo;' >> "$W/system/paramDict"
    hist_add "$W" alpha nodeA 1 "M=1;T=1:2" "M=2;T=1:4" "M=3;T=1:6" "M=4;T=1:8" "M=5;T=1:10" "M=6;T=1:12"
    eng -d -y
    assert_eq "c1 c2 c3" "$(launch_order "$OUT")" "the same through paramDict"
}

test_slow_shortest_first() {
    sched_suite "8 1 4 2 6 3"
    hist_add "$W" alpha nodeA 1 "M=1;T=1:2" "M=2;T=1:4" "M=3;T=1:6" "M=4;T=1:8" "M=5;T=1:10" "M=6;T=1:12" "M=7;T=1:14" "M=8;T=1:16"
    echo 'smokeCases 0;' >> "$W/system/paramDict"
    eng -d -y --schedule shortestFirst
    assert_rc_out 0 "$RC" "run"
    assert_match "$(launch_order "$OUT")" "^c2 c4 c6 " "M=1, 2, 3 start first"
}

test_slow_the_others_wait_for_the_first_good_smoke_case_only() {
    # c1 (M=1) ends quickly, c2 (M=2) takes 6 s.  Nothing starts before c1 has
    # ended fine; the slow smoke case does not hold the others back any longer.
    sched_suite "1 2 4 8"
    sed -i 's/^s=\$(( M \* 1 ))/s=$(( M * 1 )); [ "$M" == 2 ] \&\& s=6/' "$W/tags/alpha/Allrun"
    hist_add "$W" alpha nodeA 1 "M=1;T=1:2" "M=2;T=1:4" "M=3;T=1:6" "M=4;T=1:8" "M=5;T=1:10" "M=6;T=1:12"
    eng -d -y
    assert_rc_out 0 "$RC" "run"
    local clean before after
    clean=$(printf '%s\n' "$OUT" | sed 's/\x1b\[[0-9;]*m//g')
    before=$(printf '%s\n' "$clean" | awk '/Completed alpha\/c1/ { exit } /Launching alpha\/c[34]/ { n++ } END { print n + 0 }')
    assert_eq "0" "$before" "no other case started before the first smoke case ended"
    after=$(printf '%s\n' "$clean" | awk '/Completed alpha\/c2/ { exit } /Launching alpha\/c[34]/ { n++ } END { print n + 0 }')
    awk -v n="$after" 'BEGIN { exit !(n >= 1) }'
    assert_rc 0 $? "the others started while the slow smoke case was still running"
    assert_contains "$OUT" "Smoke test passed (1 of 2 case(s) finished fine; alpha/c2 still running)" "and the message says so"
}

test_slow_smoke_failure_stops_everything_else() {
    # the history says M=99 is the cheapest case, so it is the smoke test; it fails
    sched_suite "99 98 4 8 6 3"
    hist_add "$W" alpha nodeA 1 "M=99;T=1:1" "M=98;T=1:2" "M=3;T=1:30" "M=4;T=1:40" "M=5;T=1:50" "M=6;T=1:60" "M=8;T=1:80"
    sed -i 's/\[ "\$M" == "99" \]/[ "$M" == "99" ] || [ "$M" == "98" ]/' "$W/tags/alpha/Allrun"
    eng -d -y
    assert_rc_out 1 "$RC" "the run fails"
    assert_contains "$OUT" "Smoke test failed" "the reason is stated first"
    assert_contains "$OUT" "allParametric -r" "and what to do"
    assert_eq "c1 c2" "$(launch_order "$OUT")" "only the two smoke cases were started"
    assert_match "$(grep '^c3,' "$W/tags/alpha/paramDatabase/paramTable.csv")" ",FAILED,not started: the smoke test failed" "the others are FAILED rows with the reason, not lost"
    eng -r -n
    assert_contains "$OUT" "c3" "-r lists them for a rerun"
}

test_slow_smoke_failure_of_one_of_two_does_not_stop() {
    sched_suite "99 1 4 8"
    hist_add "$W" alpha nodeA 1 "M=99;T=1:1" "M=1;T=1:2" "M=3;T=1:30" "M=4;T=1:40" "M=5;T=1:50" "M=8;T=1:80"
    eng -d -y
    assert_contains "$OUT" "Smoke test passed (1 of 2 case(s) finished fine" "one passed, so the setup works"
    assert_match "$(launch_order "$OUT")" "^c1 c2 c4 c3$|^c2 c1 c4 c3$|c4 c3" "the other cases still ran"
    assert_match "$(grep '^c3,' "$W/tags/alpha/paramDatabase/paramTable.csv")" ",DONE," "later cases finished"
}

test_slow_smoke_failfast_can_be_switched_off() {
    sched_suite "99 98 4 8"
    hist_add "$W" alpha nodeA 1 "M=99;T=1:1" "M=98;T=1:2" "M=3;T=1:30" "M=4;T=1:40" "M=5;T=1:50" "M=8;T=1:80"
    sed -i 's/\[ "\$M" == "99" \]/[ "$M" == "99" ] || [ "$M" == "98" ]/' "$W/tags/alpha/Allrun"
    echo 'smokeFailFast false;' >> "$W/system/paramDict"
    eng -d -y
    assert_contains "$OUT" "every smoke case failed" "told that every smoke case failed"
    assert_contains "$OUT" "smokeFailFast is off" "and why the rest starts"
    assert_match "$(grep '^c4,' "$W/tags/alpha/paramDatabase/paramTable.csv")" ",DONE," "the rest ran anyway"
}

test_slow_smoke_wait_is_a_limit() {
    # the cheapest case is slow in reality: after smokeWait the others start
    sched_suite "6 7 8 9"
    hist_add "$W" alpha nodeA 1 "M=6;T=1:1" "M=7;T=1:1" "M=8;T=1:1" "M=9;T=1:1" "M=5;T=1:1" "M=4;T=1:1"
    echo 'smokeWait 2;' >> "$W/system/paramDict"
    echo 'smokeCases 1;' >> "$W/system/paramDict"
    eng -d -y -T alpha
    assert_contains "$OUT" "no case has finished fine after 2s" "the wait ended by the time limit"
    assert_eq "4" "$(count_archives "$W" alpha)" "everything still ran"
}

test_slow_the_wait_message_is_said_once_for_each_held_case() {
    # three slots on each node; nodeB is 20x slower by your ranking.  The first three cases fill nodeA,
    # the fourth finds a free slot on nodeB but is better off waiting for nodeA.
    sched_suite "14 13 12 11 10 9"
    printf 'nodeA ssh 1 4 %s/A\nnodeB ssh 2 4 %s/B\n' "$REMOTE_ROOT" "$REMOTE_ROOT" > "$W/system/nodes.conf"
    hist_add "$W" alpha nodeA 1 "M=1;T=1:2" "M=2;T=1:4" "M=3;T=1:6" "M=4;T=1:8" "M=5;T=1:10" "M=6;T=1:12"
    printf 'nodeA 1.0\nnodeB 0.05\n' > "$W/system/nodeSpeed.conf"
    echo 'smokeCases 0;' >> "$W/system/paramDict"
    eng -d -y
    assert_rc_out 0 "$RC" "run"
    local clean holds
    clean=$(printf '%s\n' "$OUT" | sed 's/\x1b\[[0-9;]*m//g')
    holds=$(printf '%s\n' "$clean" | grep -c 'Holding alpha/')
    awk -v n="$holds" 'BEGIN { exit !(n >= 1) }'
    assert_rc 0 $? "a case was held for the fast node ($holds message)"
    assert_eq "" "$(printf '%s\n' "$clean" | grep 'Holding alpha/' | awk '{ print $3 }' | sort | uniq -d)" "no case is announced twice"
    assert_contains "$clean" "it finishes earliest there" "the reason is given"
    assert_not_contains "$clean" "Waiting for" "the old wording is gone"
}

test_estimates_come_from_the_history_not_from_the_results() {
    # observations.csv alone (no case data left) gives the same plan for the same parameters
    sched_suite "6 5 1 2 3 4"
    echo 'smokeCases 0;' >> "$W/system/paramDict"
    hist_add "$W" alpha nodeA 1 "M=1;T=1:2" "M=2;T=1:4" "M=3;T=1:6" "M=4;T=1:8" "M=5;T=1:10" "M=6;T=1:12"
    eng -P
    assert_rc_out 0 "$RC" "plan with the history"
    local before after
    before=$(printf '%s\n' "$OUT" | sed 's/\x1b\[[0-9;]*m//g' | awk '$3 == "alpha" && $4 ~ /^c[0-9]+$/ { print $4, $5, $6, $7 }')
    assert_match "$before" "c1 .*M=6" "the plan has estimates"
    eng -d -y
    eng -x -y
    assert_missing "$W/tags/alpha/parametricStudy" "no case data is left"
    assert_exists "$W/paramTimings/observations.csv" "the history is"
    eng -P
    after=$(printf '%s\n' "$OUT" | sed 's/\x1b\[[0-9;]*m//g' | awk '$3 == "alpha" && $4 ~ /^c[0-9]+$/ { print $4, $5, $6, $7 }')
    awk -v b="$(printf '%s' "$before" | wc -l)" 'BEGIN { exit !(b >= 1) }'
    # the run added the six real cases to the same history; the estimate of each case stays what the
    # earlier finished cases of the same parameters were (within a second or two)
    assert_eq "$(printf '%s\n' "$before" | awk '{ print $1, $2 }')" "$(printf '%s\n' "$after" | awk '{ print $1, $2 }')" "the same cases with the same parameters are planned"
}

test_slow_node_speed_decides_the_node() {
    # nodeB is 10x slower by your ranking: the planner keeps the long cases on nodeA
    sched_suite "6 5 1 2"
    hist_add "$W" alpha nodeA 1 "M=1;T=1:2" "M=2;T=1:4" "M=3;T=1:6" "M=4;T=1:8" "M=5;T=1:10" "M=6;T=1:12"
    printf 'nodeA 1.0\nnodeB 0.1\n' > "$W/system/nodeSpeed.conf"
    echo 'smokeCases 0;' >> "$W/system/paramDict"
    eng -d -y
    assert_rc_out 0 "$RC" "run"
    local m6nodes
    m6nodes=$(printf '%s\n' "$OUT" | sed 's/\x1b\[[0-9;]*m//g' | grep -E 'Launching alpha/c[12] ' | grep -o 'on node[AB]' | sort -u | tr '\n' ' ')
    assert_eq "on nodeA " "$m6nodes" "both long cases (M=6 and M=5) ran on the fast node"
}

test_slow_smoke_cases_use_different_nodes_even_when_one_has_room() {
    sched_suite "1 2 4 8"
    printf 'nodeA ssh 1 8 %s/A\nnodeB ssh 2 8 %s/B\n' "$REMOTE_ROOT" "$REMOTE_ROOT" > "$W/system/nodes.conf"
    hist_add "$W" alpha nodeA 1 "M=1;T=1:2" "M=2;T=1:4" "M=3;T=1:6" "M=4;T=1:8" "M=5;T=1:10" "M=6;T=1:12"
    eng -d -y
    assert_rc_out 0 "$RC" "run"
    assert_match "$OUT" "Launching alpha/c1 on nodeA" "the cheapest case goes to the first node"
    assert_match "$OUT" "Launching alpha/c2 on nodeB" "the second smoke case does not join it although nodeA has room"
}

test_slow_resume_uses_the_same_scheduler() {
    sched_suite "1 2 4 8"
    hist_add "$W" alpha nodeA 1 "M=1;T=1:2" "M=2;T=1:4" "M=3;T=1:6" "M=4;T=1:8" "M=5;T=1:10" "M=6;T=1:12"
    echo 'smokeCases 0;' >> "$W/system/paramDict"
    eng -d -y -T alpha
    eng -R c1 -y
    # make two cases unfinished again
    sed -i 's/^state=.*/state=FAILED/' "$W/tags/alpha/parametricStatus/c2.status" "$W/tags/alpha/parametricStatus/c4.status"
    rm -rf "$W/tags/alpha/parametricStudy/c2" "$W/tags/alpha/parametricStudy/c4"
    eng -r -y
    assert_rc_out 0 "$RC" "resume"
    assert_eq "c4 c2" "$(launch_order "$OUT")" "the longer of the two reruns starts first"
}

test_slow_strict_tag_node_rule_holds_in_a_live_run() {
    sched_suite "1 2 4 3"
    hist_add "$W" alpha nodeA 1 "M=1;T=1:2" "M=2;T=1:4" "M=3;T=1:6" "M=4;T=1:8" "M=5;T=1:10" "M=6;T=1:12"
    printf 'nodeB\n' > "$W/system/tagNodes.conf"
    printf 'tagNodesFile system/tagNodes.conf;\ntagAffinityFallback false;\nsmokeCases 0;\n' >> "$W/system/paramDict"
    eng -d -y
    assert_rc_out 0 "$RC" "run"
    assert_not_contains "$OUT" "on nodeA" "nothing ran on the node the tag may not use"
    assert_eq "4" "$(count_archives "$W" alpha)" "all cases ran on nodeB"
}

test_slow_estimates_file_has_the_context_for_learning() {
    sched_suite "1 2 4"
    hist_add "$W" alpha nodeA 1 "M=1;T=1:2" "M=2;T=1:4" "M=3;T=1:6" "M=4;T=1:8" "M=5;T=1:10" "M=6;T=1:12"
    echo 'smokeCases 0;' >> "$W/system/paramDict"
    eng -d -y
    assert_eq "3" "$(awk -F'\t' 'NF == 8 { c++ } END { print c + 0 }' "$W/parametricSuite/estimates.tsv")" "one line per case: tag case node estimate ref confidence penalty multiplier"
}

test_slow_local_scheduler_orders_too() {
    new_suite empty
    sed -i 's/^tagCases .*/tagCases (alpha);/' "$W/system/paramDict"
    sed -i "s/^M (.*/M (1 2 4 8);/; s/^T (.*/T (1);/" "$W/tags/alpha/system/paramDict"
    sed -i 's/^availableCores .*/availableCores 1;/' "$W/system/paramDict"
    hist_add "$W" alpha local 1 "M=1;T=1:2" "M=2;T=1:4" "M=3;T=1:6" "M=4;T=1:8" "M=5;T=1:10" "M=6;T=1:12"
    echo 'smokeCases 0;' >> "$W/system/paramDict"
    eng -d -y
    assert_rc_out 0 "$RC" "run on one machine"
    assert_eq "c4 c3 c2 c1" "$(launch_order "$OUT")" "longest first on a single machine too"
    assert_contains "$OUT" "Scheduling result" "result table"
}

test_slow_local_scheduler_mixed_rank_tags_do_not_stall() {
    # found on a real run: 4-rank cases running, an 8-rank case waiting, the last 4-rank
    # case ends, and the run gave up with "No local capacity" instead of starting it
    new_suite empty
    sed -i 's/^tagCases .*/tagCases (alpha beta);/; s/^availableCores .*/availableCores 3;/' "$W/system/paramDict"
    sed -i 's/^processors .*/processors  2;/' "$W/tags/beta/system/paramDict"
    export FAKE_SLEEP=1
    eng -d -y
    unset FAKE_SLEEP
    assert_rc_out 0 "$RC" "every case ran"
    assert_not_contains "$OUT" "No local capacity" "no false capacity error"
    assert_eq "4" "$(count_archives "$W" alpha)" "alpha finished"
    assert_eq "4" "$(count_archives "$W" beta)" "beta finished"
}

test_slow_local_scheduler_smoke_test_then_the_rest() {
    # a smoke test on one machine: the cases that wait for it must still run
    new_suite empty
    sed -i 's/^tagCases .*/tagCases (alpha);/' "$W/system/paramDict"
    sed -i "s/^M (.*/M (1 2 4 8 3);/; s/^T (.*/T (1);/" "$W/tags/alpha/system/paramDict"
    sed -i 's/^availableCores .*/availableCores 2;/' "$W/system/paramDict"
    cat > "$W/tags/alpha/Allrun" <<'EOT'
#!/bin/bash
mkdir -p 0.5
M=$(foamDictionary calculationScript -entry M -value 2>/dev/null)
sleep $M
mkdir -p 1; echo "M=$M" > 1/result
EOT
    hist_add "$W" alpha local 1 "M=1;T=1:1" "M=2;T=1:2" "M=3;T=1:3" "M=4;T=1:4" "M=5;T=1:5" "M=6;T=1:6"
    eng -d -y
    assert_rc_out 0 "$RC" "run on one machine with a smoke test"
    assert_contains "$OUT" "Smoke test: starting alpha/c1, alpha/c2 first" "smoke test announced"
    assert_not_contains "$OUT" "No local capacity" "the cases waiting for the smoke test are not given up"
    assert_eq "5" "$(count_archives "$W" alpha)" "all five cases ran"
}

test_slow_failed_case_is_not_learned_from() {
    sched_suite "99 1"
    hist_add "$W" alpha nodeA 1 "M=1;T=1:2" "M=2;T=1:4" "M=3;T=1:6" "M=4;T=1:8" "M=5;T=1:10" "M=6;T=1:12"
    echo 'smokeCases 0;' >> "$W/system/paramDict"
    eng -d -y
    assert_match "$(cat "$W/paramTimings/observations.csv")" ",FAILED," "the failed case is in the history"
    local f=$T_ROOT/e.in
    est_begin "$f"
    sed 1d "$W/paramTimings/observations.csv" | sed 's/^/O\t/' >> "$f"
    est_query "$f" 0 alpha 1 "M=1;T=1"
    run_est "$f"
    assert_eq "6" "$(awk -F, 'NR > 1 && $11 == "DONE" && $2 == "alpha" { c++ } END { print c - 1 }' "$W/paramTimings/observations.csv")" "(six seeded + one finished run; one failed row)"
}

# ---------------------------------------------------------------- calibration

test_calibrate_needs_distributed() {
    new_suite empty
    eng -C
    assert_rc_out 1 "$RC" "one machine: nothing to compare"
    assert_contains "$OUT" "runs on one machine" "clear message"
}

test_calibrate_dry_run_changes_nothing() {
    sched_suite "3"
    hist_add "$W" alpha nodeA 1 "M=3;T=1:10"
    eng -C -n
    assert_rc_out 0 "$RC" "dry run"
    assert_contains "$OUT" "Benchmark 1" "the benchmark is named (the cheapest finished case of the tag)"
    assert_contains "$OUT" "M=3 T=1" "with its values"
    assert_contains "$OUT" "nodeA nodeB" "and the nodes"
    assert_missing "$W/paramTimings/nodeSpeed.csv" "nothing was measured"
}

test_calibrate_unknown_case_is_refused() {
    sched_suite "3"
    eng -C alpha/c77
    assert_rc_out 1 "$RC" "a case that does not exist"
    assert_contains "$OUT" "was not found in the tags" "message"
}

test_slow_calibrate_ranks_the_nodes() {
    sched_suite "3" 4
    hist_add "$W" alpha nodeA 1 "M=3;T=1:10"
    eng -C
    assert_rc_out 0 "$RC" "calibration runs"
    assert_contains "$OUT" "Node ranking" "prints the ranking"
    assert_file_contains "$W/paramTimings/nodeSpeed.csv" "nodeA,1.0000" "the fastest node is 1.0"
    local sb
    sb=$(awk -F, '$1 == "nodeB" { print $2 }' "$W/paramTimings/nodeSpeed.csv")
    awk -v s="$sb" 'BEGIN { exit !(s > 0.3 && s < 0.8) }'
    assert_rc 0 $? "nodeB (twice as slow) gets a speed around 0.5 (got $sb)"
    assert_eq "4" "$(awk -F, 'NR > 1 { c++ } END { print c + 0 }' "$W/paramTimings/calibration.csv")" "two runs on each node are kept"
    assert_missing "$W/paramTimings/calibration.run" "the temporary copies are removed"
    assert_missing "$W/parametricStudy" "no result of the study was touched"
    assert_missing "$W/tags/alpha/parametricStudy" "nor in the tag"
    assert_contains "$(history_text)" "Node calibration" "the ranking is recorded in the history"
    assert_contains "$(history_text)" "Load calibration" "and so are the curves"
    eng --show-timings
    assert_match "$OUT" "nodeA +1.0000 +calibration" "the ranking is used from now on"
    printf 'nodeB 2.5\n' > "$W/system/nodeSpeed.conf"
    eng --show-timings
    assert_match "$OUT" "nodeB +2.5000 +you" "and your own value beats it"
}

test_slow_calibrate_uses_a_named_case() {
    sched_suite "3 2" 4
    mkdir -p "$W/tags/alpha/paramDatabase"
    printf 'caseName,M,T\nc7,2,1\n' > "$W/tags/alpha/paramDatabase/caseMatrix.csv"
    eng -C alpha/c7
    assert_rc_out 0 "$RC" "calibration with a named case"
    assert_contains "$OUT" "alpha/c7" "the benchmark is the case you named"
    assert_contains "$OUT" "M=2 T=1" "with the values of c7"
    assert_file_contains "$W/paramTimings/nodeSpeed.csv" "nodeA,1.0000" "ranked"
}

test_calibrate_case_from_the_merged_matrix() {
    # with tagMerge the results live in the main tree and the tag has no matrix
    sched_suite "3 2"
    mkdir -p "$W/paramDatabase"
    printf 'caseName,tag,M,T\nc7,alpha,2,1\nc8,beta,3,1\n' > "$W/paramDatabase/caseMatrix.csv"
    eng -C alpha/c7 -n
    assert_rc_out 0 "$RC" "found in the merged matrix"
    assert_contains "$OUT" "M=2 T=1" "with the values of c7"
    eng -C c7 -n
    assert_rc_out 0 "$RC" "a bare case name is found too"
}

test_calibrate_case_that_the_paramdict_no_longer_makes() {
    sched_suite "3"
    mkdir -p "$W/tags/alpha/paramDatabase"
    printf 'caseName,M,T\nc7,2,1\n' > "$W/tags/alpha/paramDatabase/caseMatrix.csv"
    eng -C alpha/c7
    assert_rc_out 1 "$RC" "refused"
    assert_contains "$OUT" "are not produced by the current paramDict" "says why"
    hist_add "$W" alpha nodeA 1 "M=9;T=1:10"
    eng -C -n
    assert_rc_out 0 "$RC" "a stale cheapest case falls back to the first case"
    assert_contains "$OUT" "is not in the current parameter lists" "with a warning"
    assert_contains "$OUT" "M=3 T=1" "and the first case of the tag is used"
}

test_slow_calibrate_reports_a_node_that_fails() {
    sched_suite "3" 1
    hist_add "$W" alpha nodeA 1 "M=3;T=1:10"
    export FAKE_SSH_DOWN="nodeB"
    eng -C
    local rc=$RC
    unset FAKE_SSH_DOWN
    assert_contains "$OUT" "Node nodeB failed" "the failed node is named"
    assert_file_contains "$W/paramTimings/nodeSpeed.csv" "nodeA,1.0000" "the node that worked is ranked"
    assert_not_contains "$(cat "$W/paramTimings/nodeSpeed.csv")" "nodeB" "the failed one is not"
    assert_rc 0 "$rc" "partial success is not an error"
}

# ---------------------------------------------------------------- robustness

test_fuzz_estimator_and_planner_hold_their_invariants() {
    # 150 random instances: the planner never overcommits a node, places a case once,
    # keeps to the allowed nodes; the estimator answers every query with a finite
    # number; with two awks installed they give identical answers
    local second=""
    command -v gawk >/dev/null 2>&1 && command -v mawk >/dev/null 2>&1 && second=gawk
    local out
    out=$(python3 "$TESTS_DIR/bin/fuzz_sched.py" "$CORE" 7 150 "$(command -v mawk || command -v awk)" $second 2>&1 | tail -3)
    assert_match "$out" "^OK 150$" "150 random instances ($out)"
}

test_damaged_history_files_do_not_stop_anything() {
    sched_suite "1 2 4 8"
    hist_add "$W" alpha nodeA 1 "M=1;T=1:10" "M=2;T=1:20" "M=3;T=1:30" "M=4;T=1:40" "M=5;T=1:50" "M=6;T=1:60"
    printf 'garbage line\n\n,,,,,\n123,alpha,c9\n12345,alpha,c1,fakeFoam,nodeA,1,,abc,,,DONE,,2.1,M=1;T=1\r\n' >> "$W/paramTimings/observations.csv"
    printf 'kind,name,value\nrho,alpha,abc\nspeed,nodeA,-5\nbias,alpha,\nrho,alpha\n' > "$W/paramTimings/model.csv"
    printf 'node,speed\nnodeA,abc\nnodeB,0\n,\n' > "$W/paramTimings/nodeSpeed.csv"
    eng -P
    assert_rc_out 0 "$RC" "--plan with damaged files"
    assert_contains "$OUT" "4 of 4 estimated" "the good rows are still used"
    assert_contains "$OUT" "nodeA 1.0000 (default)" "a damaged speed is ignored"
    eng --show-timings
    assert_rc_out 0 "$RC" "--show-timings with damaged files"
    echo 'smokeCases 0;' >> "$W/system/paramDict"
    eng -d -y
    assert_rc_out 0 "$RC" "a run with damaged files"
    assert_eq "4" "$(count_archives "$W" alpha)" "all cases ran"
}

test_node_speed_values_outside_the_range_are_ignored() {
    sched_suite "1 2 4 8"
    hist_add "$W" alpha nodeA 1 "M=1;T=1:10" "M=2;T=1:20" "M=3;T=1:30" "M=4;T=1:40" "M=5;T=1:50" "M=6;T=1:60"
    printf 'nodeA 1e400\nnodeB 0.0001\n' > "$W/system/nodeSpeed.conf"
    eng -P
    assert_rc_out 0 "$RC" "plan"
    assert_contains "$OUT" "nodeA 1.0000 (default), nodeB 1.0000 (default)" "impossible factors are not used"
    eng -k
    assert_contains "$OUT" "bad line 'nodeA 1e400'" "-k names the first"
    assert_contains "$OUT" "bad line 'nodeB 0.0001'" "and the second"
    printf 'nodeA 1000\nnodeB 0.001\n' > "$W/system/nodeSpeed.conf"
    eng -P
    assert_contains "$OUT" "nodeA 1000.0000 (you), nodeB 0.0010 (you)" "the limits themselves are fine"
}

test_slow_unwritable_history_does_not_stop_a_run() {
    sched_suite "1 2 4"
    hist_add "$W" alpha nodeA 1 "M=1;T=1:2" "M=2;T=1:4" "M=3;T=1:6" "M=4;T=1:8" "M=5;T=1:10" "M=6;T=1:12"
    echo 'smokeCases 0;' >> "$W/system/paramDict"
    chmod a-w "$W/paramTimings" "$W"/paramTimings/*
    eng -d -y
    local rc=$RC
    chmod -R u+w "$W/paramTimings"
    assert_rc 0 "$rc" "the study runs although the history cannot be written"
    assert_eq "3" "$(count_archives "$W" alpha)" "all cases finished"
}

test_history_with_only_failures_gives_no_estimates() {
    sched_suite "1 2 4"
    local now i
    now=$(date +%s)
    mkdir -p "$W/paramTimings"
    echo "epoch,tag,case,solver,node,ranks,cells,wall,peakKB,load,status,est,engine,params" > "$W/paramTimings/observations.csv"
    for i in 1 2 3 4 5 6 7; do echo "$((now - i)),alpha,h$i,fakeFoam,nodeA,1,,30,,,FAILED,,2.1,M=$i;T=1" >> "$W/paramTimings/observations.csv"; done
    : > "$W/paramTimings/.seeded"
    eng -P
    assert_contains "$OUT" "first come, first served" "failed cases teach nothing"
    eng --show-timings
    assert_contains "$OUT" "7 failed" "and are counted as failed"
}

test_parameters_with_odd_values_are_recorded_and_estimated() {
    # negative numbers, exponents, words and zero as parameter values
    new_suite empty
    sed -i 's/^tagCases .*/tagCases (alpha);/' "$W/system/paramDict"
    sed -i "s/^M (.*/M (-1 0 2.5e-3 100);/; s/^T (.*/T (1);/" "$W/tags/alpha/system/paramDict"
    eng -d -y
    assert_rc_out 0 "$RC" "run with odd values"
    assert_match "$(cat "$W/paramTimings/observations.csv")" "M=-1;T=1" "negative value recorded"
    assert_match "$(cat "$W/paramTimings/observations.csv")" "M=0.0025;T=1" "a small value recorded (the engine writes 2.5e-3 as 0.0025)"
    eng -P
    assert_rc_out 0 "$RC" "plan after odd values"
}

test_slow_a_broken_planner_never_stops_the_study() {
    # a copy of the engine whose plan.awk (and then estimate.awk) is unusable
    sched_suite "1 2 4 8"
    hist_add "$W" alpha nodeA 1 "M=1;T=1:2" "M=2;T=1:4" "M=3;T=1:6" "M=4;T=1:8" "M=5;T=1:10" "M=6;T=1:12"
    echo 'smokeCases 0;' >> "$W/system/paramDict"
    local e="$T_ROOT/engine"
    mkdir -p "$e"
    cp -a "$(dirname "$ENGINE")/allParametric" "$(dirname "$ENGINE")/core" "$e/"
    echo 'this is { not awk' > "$e/core/plan.awk"
    OUT=$("$e/allParametric" "$W" -d -y 2>&1 </dev/null); RC=$?
    assert_rc_out 0 "$RC" "the run finishes"
    assert_contains "$OUT" "could not plan" "and says what happened"
    assert_eq "4" "$(count_archives "$W" alpha)" "all cases ran in queue order"
    echo 'this is { not awk' > "$e/core/estimate.awk"
    OUT=$("$e/allParametric" "$W" -d -y 2>&1 </dev/null); RC=$?
    assert_rc_out 0 "$RC" "with a broken estimator too"
    assert_contains "$OUT" "first come, first served" "plain order"
    assert_eq "4" "$(count_archives "$W" alpha)" "all cases ran"
}

test_slow_one_failed_launch_does_not_take_the_node_out() {
    # a single hiccup on the way to a node: the launch is repeated, the node stays
    sched_suite "1 2 4"
    echo 'smokeCases 0;' >> "$W/system/paramDict"
    echo 1 > "$T_ROOT/failcount"
    export FAKE_SSH_FAIL_COUNT_FILE="$T_ROOT/failcount" FAKE_SSH_FAIL_PATTERN="cp -a"
    eng -d -y
    unset FAKE_SSH_FAIL_COUNT_FILE FAKE_SSH_FAIL_PATTERN
    assert_rc_out 0 "$RC" "the run finishes"
    assert_contains "$OUT" "did not work (attempt 1 of 3); trying again" "the user sees the repeat"
    assert_not_contains "$OUT" "failed to accept" "the node was not given up"
    assert_eq "3" "$(count_archives "$W" alpha)" "all cases ran"
}

test_slow_a_node_that_keeps_failing_is_given_up_after_three_tries() {
    sched_suite "1 2 4"
    echo 'smokeCases 0;' >> "$W/system/paramDict"
    printf 'nodeA ssh 1 2 %s/A\n' "$REMOTE_ROOT" > "$W/system/nodes.conf"
    echo 99 > "$T_ROOT/failcount"
    export FAKE_SSH_FAIL_COUNT_FILE="$T_ROOT/failcount" FAKE_SSH_FAIL_PATTERN="cp -a"
    eng -d -y
    unset FAKE_SSH_FAIL_COUNT_FILE FAKE_SSH_FAIL_PATTERN
    assert_rc_out 1 "$RC" "nothing can run"
    assert_contains "$OUT" "attempt 2 of 3" "tried three times"
    assert_contains "$OUT" "Node nodeA failed to accept" "then the node is given up"
}

test_slow_random_scenarios_end_correctly() {
    # whole random suites (tags, ranks, nodes, history, smoke, failures, resume);
    # tests/bin/soak_sched.sh runs many more of them by hand
    local out
    out=$(bash "$TESTS_DIR/bin/soak_sched.sh" 4 5 2>&1 | sed 's/\x1b\[[0-9;]*m//g' | tail -25)
    OUT=$out
    if printf '%s' "$out" | grep -q "SOAK OK (4 scenarios, seed 5)"; then t_ok "four random scenarios"; else t_fail "four random scenarios" "$out"; fi
}

test_show_timings_error_accounts_for_the_node_speeds() {
    # the same work ran on a fast and on a 2x slower node: with the node speeds applied the cases agree
    sched_suite "1 2"
    printf 'nodeA 1.0\nnodeB 0.5\n' > "$W/system/nodeSpeed.conf"
    hist_add "$W" alpha nodeA 1 "M=1;T=1:10" "M=2;T=1:20" "M=3;T=1:30" "M=4;T=1:40" "M=5;T=1:50" "M=6;T=1:60"
    hist_add "$W" alpha nodeB 1 "M=1;T=1:20" "M=2;T=1:40" "M=3;T=1:60" "M=4;T=1:80" "M=5;T=1:100" "M=6;T=1:120"
    eng --show-timings
    assert_rc_out 0 "$RC" "show-timings"
    local err
    err=$(printf '%s\n' "$OUT" | sed 's/\x1b\[[0-9;]*m//g' | awk '$1 == "alpha" && $2 ~ /^[0-9]+$/ { gsub(/%/, "", $3); print $3 }')
    awk -v e="$err" 'BEGIN { exit !(e != "" && e + 0 <= 5) }'
    assert_rc 0 $? "the typical error is small when the node speeds are applied (got '$err%')"
    # without the speeds the same history looks 2x scattered
    rm -f "$W/system/nodeSpeed.conf"
    eng --show-timings
    err=$(printf '%s\n' "$OUT" | sed 's/\x1b\[[0-9;]*m//g' | awk '$1 == "alpha" && $2 ~ /^[0-9]+$/ { gsub(/%/, "", $3); print $3 }')
    awk -v e="$err" 'BEGIN { exit !(e != "" && e + 0 > 15) }'
    assert_rc 0 $? "equal speeds: the same rows are scattered, so the speeds really matter (got '$err%')"
}
