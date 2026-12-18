#!/bin/bash
# Load of the nodes: the "load" column of the history, the slowdown curves of
# --calibrate, their use by the estimator and the planner.
#
# The fake solver slows down with the number of copies that run on the same node
# (progress per second = 1 / (1 + F * others), F = 0.5 on nodeA, 0.25 on nodeB),
# so the measured curves have a known answer.

CORE=$(cd "$(dirname "$ENGINE")" && pwd)/core

near() {
    if awk -v a="$1" -v e="$2" -v t="$3" 'BEGIN { exit !(a >= e * (1 - t) && a <= e * (1 + t)) }'; then
        t_ok "$4"
    else
        t_fail "$4 (got $1, expected $2 +- $(awk -v t="$3" 'BEGIN { printf "%.0f", t * 100 }')%)"
    fi
}

# A suite on two fake ssh nodes with 3 safe ranks each, tag alpha with 1 rank per case
lc_suite() {
    local mvals=$1
    new_suite empty
    REMOTE_ROOT="$T_ROOT/remote"
    mkdir -p "$REMOTE_ROOT"
    export REMOTE_ROOT
    printf 'nodeA ssh 1 4 %s/A\nnodeB ssh 2 4 %s/B\n' "$REMOTE_ROOT" "$REMOTE_ROOT" > "$W/system/nodes.conf"
    sed -i 's/^distributed .*/distributed true;/; s/^tagCases .*/tagCases (alpha);/' "$W/system/paramDict"
    printf 'nodesFile system/nodes.conf;\nnodeLoadGuard false;\nsmokeCases 0;\nscheduling fifo;\n' >> "$W/system/paramDict"
    export PATH="$TESTS_DIR/bin:$PATH"
    sed -i "s/^M (.*/M ($mvals);/; s/^T (.*/T (1);/" "$W/tags/alpha/system/paramDict"
    cat > "$W/tags/alpha/Allrun" <<'EOT'
#!/bin/bash
mkdir -p 0.5
M=$(foamDictionary calculationScript -entry M -value 2>/dev/null)
node=${PARAMETRIC_NODE_ALIAS:-nodeA}
F=0.5; [ "$node" == nodeB ] && F=0.25
R="$REMOTE_ROOT/busy.$node"
mkdir -p "$R"
me="$R/$$"; : > "$me"
prog=0
while awk -v p="$prog" -v m="$M" 'BEGIN { exit !(p < m) }'; do
    others=$(( $(ls "$R" | wc -l) - 1 ))
    sleep 1
    prog=$(awk -v p="$prog" -v o="$others" -v f="$F" 'BEGIN { printf "%.3f", p + 1 / (1 + f * o) }')
done
rm -f "$me"
mkdir -p 1
echo "M=$M" > 1/result
EOT
    chmod +x "$W/tags/alpha/Allrun"
}

# --------------------------------------------------------------- the curve (awk)

test_contention_curve_interpolates_and_extends() {
    local q
    q() { awk -v H_QUERY=1 -v H_CURVE="$1" -v H_X="$2" -f "$CORE/contention.awk"; }
    near "$(q "4:0.5,8:1.5" 2)" 0.25 0.01 "below the first point: a line from the origin"
    near "$(q "4:0.5,8:1.5" 4)" 0.5 0.01 "at a point"
    near "$(q "4:0.5,8:1.5" 6)" 1.0 0.01 "between two points"
    near "$(q "4:0.5,8:1.5" 10)" 2.0 0.01 "beyond the last point: its slope continues"
    near "$(q "4:0.5,8:1.5" 100)" 3.5 0.01 "... for at most as far again (x = 16)"
    near "$(q "4:0.5" 0)" 0 0.01 "no load, no slowdown"
    assert_eq "0.0000" "$(q "" 5)" "no curve, no slowdown"
}

test_contention_curve_from_the_stored_points() {
    new_suite ok
    local d="$W/paramTimings"
    mkdir -p "$d"
    cat > "$d/contention.csv" <<'EOF'
epoch,node,benchmark,ranks,x,slowdown,wall,runs,spread,copies
1,n1,a/c1,4,0.00,1.0000,100,2,0.01,1
1,n1,a/c1,4,4.00,1.3000,130,2,0.02,2
1,n1,a/c1,4,8.00,1.2500,125,2,0.05,3
1,n1,a/c2,4,4.20,1.3200,132,2,0.02,2
1,n2,a/c1,4,4.00,2.0000,200,2,0.02,2
EOF
    # shellcheck disable=SC1090
    local out
    out=$(CASE_DIR="$W" bash -c "source '$CORE/timings.sh'; timings_contention_lines n1 n2")
    assert_contains "$out" "H"$'\t'"n1"$'\t'"4.10:0.3100,8.00:0.3100" "points within half a rank merge; the curve never falls"
    assert_contains "$out" "H"$'\t'"n2"$'\t'"4.00:1.0000" "another node"
    out=$(CASE_DIR="$W" bash -c "source '$CORE/timings.sh'; timings_contention_lines n2")
    assert_not_contains "$out" "n1" "only the nodes asked for"
}

# --------------------------------------------------------------- estimates

test_estimate_removes_the_load_from_old_cases() {
    local f=$T_ROOT/e.in n
    printf 'CFG\tnow\t1800000000\nCFG\tminsamples\t5\nS\tfast\t1.0\nH\tfast\t4:1.0\n' > "$f"
    # six cases that really need 100 s alone; they ran with 4 other ranks: 200 s
    for n in 1 2 3 4 5 6; do
        printf 'O\t%d,t1,c%d,sol,fast,4,,200,0,4.00,DONE,0,2.1,Ra=%d\n' "$((1800000000 - n * 86400))" "$n" "$((n * 10))" >> "$f"
    done
    printf 'Q\t0\tt1\tsol\t4\t\tRa=35\n' >> "$f"
    awk -f "$CORE/contention.awk" -f "$CORE/estimate.awk" "$f" > "$f.out"
    local ref
    ref=$(awk -F'\t' '$1 == "E" && $2 == 0 { print $3 }' "$f.out")
    near "$ref" 100 0.05 "the estimate is the time alone (200 s under load 4, slowdown 2.0)"
    # without the curve nothing changes
    sed -i '/^H/d' "$f"
    awk -f "$CORE/contention.awk" -f "$CORE/estimate.awk" "$f" > "$f.out"
    ref=$(awk -F'\t' '$1 == "E" && $2 == 0 { print $3 }' "$f.out")
    near "$ref" 200 0.05 "no curve: the walls are used as they are (as before)"
}

# --------------------------------------------------------------- planner

test_plan_counts_the_slowdown_of_a_full_node() {
    local f=$T_ROOT/p.in
    # one node with room for 3 cases of 1 rank; a 3-ranks-busy node is 3x slower
    printf 'CFG\torder\tlongest\nH\tn1\t1:0.5,2:1.0\nN\tn1\t3\t1.0\t1\t0\t0\t8\n' > "$f"
    printf 'C\t1\t1\t100\t1\t*\t-\t0\t0\nC\t2\t1\t100\t1\t*\t-\t0\t0\nC\t3\t1\t100\t1\t*\t-\t0\t0\n' >> "$f"
    awk -f "$CORE/contention.awk" -f "$CORE/plan.awk" "$f" > "$f.out"
    local fin
    fin=$(awk -F'\t' '$1 == "T" { print $2 }' "$f.out")
    # first case alone (100 s); the second shares with 1 (150 s); the third with 2 others
    # (the first ends at 100 s, so the others see less than two cases on average)
    awk -v t="$fin" 'BEGIN { exit !(t > 140 && t < 200) }'
    assert_rc 0 $? "the last case is planned with the slowdown of a busy node ($fin s, not 100)"
    # a second node removes the effect: the cases spread out
    printf 'N\tn2\t3\t1.0\t1\t0\t1\t8\nH\tn2\t1:0.5,2:1.0\n' >> "$f"
    awk -f "$CORE/contention.awk" -f "$CORE/plan.awk" "$f" > "$f.out"
    fin=$(awk -F'\t' '$1 == "T" { print $2 }' "$f.out")
    awk -v t="$fin" 'BEGIN { exit !(t < 250) }'
    assert_rc 0 $? "with two nodes the plan ends sooner ($fin s)"
}

test_plan_without_a_curve_is_as_before() {
    local f=$T_ROOT/p.in
    printf 'CFG\torder\tlongest\nN\tn1\t3\t1.0\t1\t0\t0\t8\n' > "$f"
    printf 'C\t1\t1\t100\t1\t*\t-\t0\t0\nC\t2\t1\t100\t1\t*\t-\t0\t0\nC\t3\t1\t100\t1\t*\t-\t0\t0\n' >> "$f"
    awk -f "$CORE/contention.awk" -f "$CORE/plan.awk" "$f" > "$f.out"
    assert_eq "100.000" "$(awk -F'\t' '$1 == "T" { print $2 }' "$f.out")" "three cases side by side take 100 s"
}

test_plan_replay_counts_what_later_cases_cost_the_earlier_ones() {
    local f=$T_ROOT/p.in
    printf 'CFG\torder\tlongest\nH\tn1\t1:0.5,2:1.0\nN\tn1\t3\t1.0\t1\t0\t0\t8\n' > "$f"
    printf 'C\t1\t1\t100\t1\t*\t-\t0\t0\nC\t2\t1\t100\t1\t*\t-\t0\t0\nC\t3\t1\t100\t1\t*\t-\t0\t0\n' >> "$f"
    awk -f "$CORE/contention.awk" -f "$CORE/plan.awk" "$f" > "$f.out"
    # the plan itself is as before: the first case was placed on an empty node
    near "$(awk -F'\t' '$1 == "A" && $2 == 1 { print $5 }' "$f.out")" 100 0.01 "the plan: the first case ends at 100 s (decisions are unchanged)"
    # the replay: all three run together, each slowed by the other two (curve at 2 other ranks: 2x)
    near "$(awk -F'\t' '$1 == "S" && $2 == 1 { print $5 }' "$f.out")" 200 0.01 "the replay: the first case really takes 200 s"
    near "$(awk -F'\t' '$1 == "V" { print $2 }' "$f.out")" 200 0.01 "the replay ends at 200 s"
    local planned
    planned=$(awk -F'\t' '$1 == "T" { print $2 }' "$f.out")
    awk -v t="$planned" 'BEGIN { exit !(t < 190) }'
    assert_rc 0 $? "the plan alone said $planned s: too optimistic"
}

test_plan_replay_equals_the_plan_without_a_curve() {
    local f=$T_ROOT/p.in
    printf 'CFG\torder\tlongest\nN\tn1\t3\t1.0\t1\t0\t0\t8\n' > "$f"
    printf 'C\t1\t1\t100\t1\t*\t-\t0\t0\nC\t2\t1\t60\t1\t*\t-\t0\t0\nC\t3\t1\t100\t1\t*\t-\t0\t0\n' >> "$f"
    awk -f "$CORE/contention.awk" -f "$CORE/plan.awk" "$f" > "$f.out"
    assert_eq "$(awk -F'\t' '$1 == "T" { print $2 }' "$f.out")" "$(awk -F'\t' '$1 == "V" { print $2 }' "$f.out")" "same end"
    assert_eq "$(awk -F'\t' '$1 == "A" { print $2, $4, $5 }' "$f.out" | sort)" "$(awk -F'\t' '$1 == "S" { print $2, $4, $5 }' "$f.out" | sort)" "same times for every case"
}

test_plan_replay_waits_for_ranks_and_keeps_the_order() {
    local f=$T_ROOT/p.in
    # room for two 1-rank cases; the third waits for the first to end; slowdown 2x when two run together
    printf 'CFG\torder\tlongest\nH\tn1\t1:1.0\nN\tn1\t2\t1.0\t1\t0\t0\t8\n' > "$f"
    printf 'C\t1\t1\t100\t1\t*\t-\t0\t0\nC\t2\t1\t100\t1\t*\t-\t0\t0\nC\t3\t1\t100\t1\t*\t-\t0\t0\n' >> "$f"
    awk -f "$CORE/contention.awk" -f "$CORE/plan.awk" "$f" > "$f.out"
    local s3 f1
    s3=$(awk -F'\t' '$1 == "S" && $2 == 3 { print $4 }' "$f.out")
    f1=$(awk -F'\t' '$1 == "S" && $2 == 1 { print $5 }' "$f.out")
    near "$f1" 200 0.01 "two cases together take 200 s each"
    awk -v a="$s3" -v b="$f1" 'BEGIN { exit !(a >= b - 0.5) }'
    assert_rc 0 $? "the third case starts when a slot is free ($s3 s, after $f1 s)"
    # nothing is lost or started twice
    assert_eq "3" "$(awk -F'\t' '$1 == "S"' "$f.out" | wc -l | tr -d ' ')" "one replay line per case"
}

test_plan_replay_running_cases_are_part_of_it() {
    local f=$T_ROOT/p.in
    printf 'CFG\torder\tlongest\nH\tn1\t1:1.0\nN\tn1\t4\t1.0\t1\t0\t0\t8\nR\tn1\t1\t100\t0\t0\n' > "$f"
    printf 'C\t1\t1\t100\t1\t*\t-\t0\t0\n' >> "$f"
    awk -f "$CORE/contention.awk" -f "$CORE/plan.awk" "$f" > "$f.out"
    # the new case shares the node with the running one for its first part
    local fin
    fin=$(awk -F'\t' '$1 == "S" && $2 == 1 { print $5 }' "$f.out")
    awk -v t="$fin" 'BEGIN { exit !(t > 100 && t <= 200.01) }'
    assert_rc 0 $? "the case is slowed by the running one ($fin s)"
}

test_plan_replay_mawk_and_gawk_agree() {
    command -v gawk >/dev/null 2>&1 && command -v mawk >/dev/null 2>&1 || { t_ok "only one awk installed here"; return 0; }
    local f=$T_ROOT/p.in
    printf 'CFG\torder\tlongest\nH\tn1\t1:0.5,2:1.0,4:2.5\nN\tn1\t4\t1.0\t1\t0\t0\t8\nN\tn2\t2\t0.5\t1\t0\t1\t8\nR\tn1\t2\t50\t0\t0\n' > "$f"
    printf 'C\t1\t1\t100\t1\t*\t-\t0\t0\nC\t2\t1\t80\t1\t*\t-\t0\t0\nC\t3\t1\t60\t1\t*\t-\t0\t0\nC\t4\t2\t40\t1\t*\t-\t0\t0\nC\t5\t1\t30\t1\t*\t-\t0\t0\n' >> "$f"
    assert_eq "$(mawk -f "$CORE/contention.awk" -f "$CORE/plan.awk" "$f" | grep -c '^[SV]')" "6" "six replay lines"
    assert_eq "$(mawk -f "$CORE/contention.awk" -f "$CORE/plan.awk" "$f")" "$(gawk -f "$CORE/contention.awk" -f "$CORE/plan.awk" "$f")" "the same replay in mawk and gawk"
}

test_contention_mawk_and_gawk_agree() {
    command -v gawk >/dev/null 2>&1 && command -v mawk >/dev/null 2>&1 || { t_ok "only one awk installed here"; return 0; }
    local f=$T_ROOT/p.in
    printf 'CFG\torder\tlongest\nH\tn1\t1:0.5,2:1.0,4:2.5\nN\tn1\t4\t1.0\t1\t0\t0\t8\n' > "$f"
    printf 'C\t1\t1\t100\t1\t*\t-\t0\t0\nC\t2\t1\t80\t1\t*\t-\t0\t0\nC\t3\t1\t60\t1\t*\t-\t0\t0\nC\t4\t2\t40\t1\t*\t-\t0\t0\n' >> "$f"
    assert_eq "$(mawk -f "$CORE/contention.awk" -f "$CORE/plan.awk" "$f")" "$(gawk -f "$CORE/contention.awk" -f "$CORE/plan.awk" "$f")" "same plan in mawk and gawk"
}

# --------------------------------------------------------------- the load column

test_slow_a_run_records_the_load_of_every_case() {
    lc_suite "6 7 8"
    printf 'nodeA ssh 1 4 %s/A\n' "$REMOTE_ROOT" > "$W/system/nodes.conf"
    eng -d -y
    assert_rc_out 0 "$RC" "run on one node, three cases side by side"
    local obs="$W/paramTimings/observations.csv" rows
    assert_file_exists "$obs" "history written"
    rows=$(awk -F, 'NR > 1 && $11 == "DONE" && $10 ~ /^[0-9]+(\.[0-9]+)?$/ { n++ } END { print n + 0 }' "$obs")
    assert_eq "3" "$rows" "every case has a load value"
    # the three cases overlap almost completely: each saw about 2 other ranks
    local mean
    mean=$(awk -F, 'NR > 1 && $11 == "DONE" { s += $10; n++ } END { if (n) printf "%.2f", s / n }' "$obs")
    awk -v m="$mean" 'BEGIN { exit !(m >= 1.0 && m <= 2.0) }'
    assert_rc 0 $? "mean load of the cases is between 1 and 2 other ranks (got $mean)"
}

# --------------------------------------------------------------- --calibrate

test_calibrate_options() {
    new_suite ok
    local out
    out=$(PARAMETRIC_PARSE_ONLY=1 "$ENGINE" "$W" --calibrate c1 c2 --repeat 3 2>&1)
    assert_contains "$out" "command=calibrate" "a command"
    assert_contains "$out" "calibrate=c1 c2" "with its cases"
    assert_contains "$out" "repeat=3" "and the repeats"
    out=$(PARAMETRIC_PARSE_ONLY=1 "$ENGINE" "$W" --calibrate 2>&1)
    assert_contains "$out" "command=calibrate" "without names: the cheapest finished case of every tag"
    out=$("$ENGINE" "$W" --repeat 2 -l 2>&1 </dev/null)
    assert_contains "$out" "--repeat only applies to --calibrate" "repeat alone is refused"
    out=$("$ENGINE" "$W" --calibrate c1 --repeat 0 2>&1 </dev/null)
    assert_contains "$out" "must be an integer from 1 to 9" "a bad count"
    out=$("$ENGINE" "$W" --calibrate c1 -x 2>&1 </dev/null)
    assert_contains "$out" "Cannot combine" "one command per run"
    out=$("$ENGINE" "$W" --load c1 2>&1 </dev/null)
    assert_contains "$out" "Unknown option: --load" "there is no --load any more"
    out=$("$ENGINE" -h 2>&1)
    assert_contains "$out" "-C, --calibrate [C...]" "help lists it"
    assert_contains "$("$ENGINE" --completion)" "--calibrate" "completion offers it"
}

test_slow_calibrate_load_measures_the_slowdown() {
    lc_suite "6 7 8"
    eng -d -y
    assert_rc_out 0 "$RC" "a first run gives finished cases to name"
    eng --calibrate alpha/c1 --repeat 2 -y
    assert_rc_out 0 "$RC" "load calibration"
    assert_contains "$OUT" "Calibration" "section"
    assert_contains "$OUT" "Node ranking" "the node speed comes out of the same runs"
    assert_contains "$OUT" "Slowdown under load: nodeA" "report of nodeA"
    assert_contains "$OUT" "Slowdown under load: nodeB" "report of nodeB"
    local f="$W/paramTimings/contention.csv"
    assert_file_exists "$f" "contention.csv written"
    # nodeA: F = 0.5 -> with 3 copies each case has 2 others: slowdown 2.0 (load 2)
    local sA sB
    sA=$(awk -F, '$2 == "nodeA" && $10 == 3 { print $6 }' "$f")
    sB=$(awk -F, '$2 == "nodeB" && $10 == 3 { print $6 }' "$f")
    near "$sA" 2.0 0.25 "nodeA, three copies: slowdown 1 + 0.5 * 2"
    near "$sB" 1.5 0.20 "nodeB, three copies: slowdown 1 + 0.25 * 2"
    local s1
    s1=$(awk -F, '$2 == "nodeA" && $10 == 1 { print $6 }' "$f")
    near "$s1" 1.0 0.01 "alone is the reference"
    assert_missing "$W/paramTimings/calibration.load.run" "the private copies are removed"
    assert_missing "$W/paramTimings/calibration.logs" "no logs are kept when every level went well"
    assert_not_contains "$OUT" "went wrong" "nothing is reported as wrong"
    assert_contains "$(history_text)" "Load calibration" "in the history"
    # the scheduler picks the curve up
    eng --show-timings
    assert_contains "$OUT" "Slowdown under load" "--show-timings lists the curves"
}

test_slow_calibrate_load_dry_run_and_refusals() {
    lc_suite "6 7 8"
    eng --calibrate alpha/c1 -n
    assert_rc_out 0 "$RC" "before any run: the case is named as the paramDict would name it"
    assert_contains "$OUT" "M=6 T=1" "with its values"
    assert_missing "$W/parametricSuite" "a dry run leaves no folder in the study"
    assert_missing "$W/paramTimings" "nor a timing folder"
    eng -d -y
    eng --calibrate alpha/c1 -n
    assert_rc_out 0 "$RC" "dry run"
    assert_contains "$OUT" "Dry run; nothing was started" "message"
    assert_contains "$OUT" "b0x1 b0x2 b0x3" "levels of the benchmark (1, 2, 3 copies; nothing above the safe ranks)"
    assert_missing "$W/paramTimings/contention.csv" "nothing was measured"
    eng --calibrate alpha/nosuch -n
    assert_rc 1 "$RC" "unknown case"
    assert_contains "$OUT" "was not found" "says so"
}

# --------------------------------------------------------------- speed: several cases, --node

test_slow_calibrate_case_before_any_run_and_with_several_cases() {
    lc_suite "6 8"
    eng --calibrate c1 c2 --repeat 1 -y
    assert_rc_out 0 "$RC" "node speed from two named cases, before any run"
    assert_contains "$OUT" "Benchmark 1" "first benchmark"
    assert_contains "$OUT" "Benchmark 2" "second benchmark"
    local f="$W/paramTimings/nodeSpeed.csv" a b
    a=$(awk -F, '$1 == "nodeA" { print $2 }' "$f")
    b=$(awk -F, '$1 == "nodeB" { print $2 }' "$f")
    near "$(awk -v a="$a" -v b="$b" 'BEGIN { print (a > b) ? a : b }')" 1.0 0.01 "the fastest node is 1.0"
    near "$a" 1.0 0.25 "nodeA runs the fake solver alone about as fast as nodeB (got $a)"
    near "$b" 1.0 0.25 "nodeB: a speed near 1 (got $b)"
    assert_eq "4" "$(awk -F, 'NR > 1 { c++ } END { print c + 0 }' "$W/paramTimings/calibration.csv")" "two benchmarks x two nodes x one repeat are kept"
}

test_slow_calibrate_node_measures_a_new_node_against_a_stored_one() {
    lc_suite "6 8"
    eng --calibrate c1 --repeat 1 -y
    assert_rc_out 0 "$RC" "full calibration"
    local f="$W/paramTimings/nodeSpeed.csv" a0 b0 a1 b1
    a0=$(awk -F, '$1 == "nodeA" { print $2 }' "$f"); b0=$(awk -F, '$1 == "nodeB" { print $2 }' "$f")
    # make the stored numbers recognisable, then measure nodeB only: nodeA is the reference
    sed -i 's/^nodeA,[0-9.]*,/nodeA,2.0000,/; s/^nodeB,[0-9.]*,/nodeB,9.9000,/' "$f"
    eng --calibrate c1 --node nodeB --repeat 1 -y
    assert_rc_out 0 "$RC" "calibration of one node"
    assert_contains "$OUT" "yardstick: nodeA" "the other node is the yardstick"
    a1=$(awk -F, '$1 == "nodeA" { print $2 }' "$f"); b1=$(awk -F, '$1 == "nodeB" { print $2 }' "$f")
    assert_eq "2.0000" "$a1" "nodeA keeps its stored speed"
    near "$b1" "$(awk -v a=2.0 -v r="$b0" -v s="$a0" 'BEGIN { printf "%.4f", a * r / s }')" 0.2 "nodeB is measured against nodeA's stored speed (got $b1)"
}

test_calibrate_node_needs_a_ranking_to_compare_with() {
    lc_suite "6 8"
    eng --calibrate c1 --node nodeB -n
    assert_rc_out 1 "$RC" "no stored speed for nodeA"
    assert_contains "$OUT" "No ranking to compare" "says so"
    eng --calibrate c1 --node nodeZ -n
    assert_rc 1 "$RC" "a node that is not in nodes.conf"
    assert_contains "$OUT" "Unknown node 'nodeZ'" "named"
    assert_contains "$OUT" "nodeA nodeB" "with the nodes that exist"
}

test_slow_calibrate_load_for_one_node_keeps_the_others() {
    lc_suite "6 7 8"
    eng -d -y
    eng --calibrate alpha/c1 --repeat 1 -y
    assert_rc_out 0 "$RC" "all nodes"
    local f="$W/paramTimings/contention.csv"
    sed -i 's/^\([0-9]*\),nodeA,/\1,nodeA,/' "$f"
    local before
    before=$(grep -c ',nodeA,' "$f")
    eng --calibrate alpha/c1 --node nodeB --repeat 1 -y
    assert_rc_out 0 "$RC" "one node"
    assert_eq "$before" "$(grep -c ',nodeA,' "$f")" "nodeA's rows are kept"
    assert_contains "$(grep ',nodeB,' "$f")" "alpha/c1" "nodeB has rows"
    assert_not_contains "$OUT" "Slowdown under load: nodeA" "only the measured node is reported"
}

# --------------------------------------------------------------- the default model of the engine

test_base_model_is_used_when_the_study_has_no_measurement() {
    new_suite ok
    local m=$T_ROOT/model me
    me=$(hostname -s | tr 'A-Z' 'a-z')
    mkdir -p "$m"
    printf 'node,speed,host\nnodeX,0.5000,\nnodeY,3.0000,otherhost\nlocal,1.0000,%s\n' "$me" > "$m/nodeSpeed.csv"
    printf 'epoch,node,benchmark,ranks,x,slowdown,wall,runs,spread,copies,host\n1,nodeX,b,4,4.00,1.5000,10,2,0.01,2,\n1,nodeY,b,4,4.00,1.5000,10,2,0.01,2,otherhost\n' > "$m/contention.csv"
    tl() { CASE_DIR="$W" PARAMETRIC_CORE_DIR="$CORE" PARAMETRIC_MODEL_DIR="$m" bash -c "parametric_node_label() { echo me@$me; }; source '$CORE/timings.sh'; $1"; }
    local out
    out=$(tl "timings_node_speeds nodeX nodeY nodeZ local")
    assert_match "$out" "^nodeX.0.5000.default model" "a node of the default model"
    assert_match "$out" "^nodeY.1.0000.default" "a row of another host does not apply here"
    assert_match "$out" "^nodeZ.1.0000.default" "an unknown node stays at 1.0"
    assert_match "$out" "^local.1.0000.default model" "the master's own row applies on the master"
    out=$(tl "timings_contention_lines nodeX nodeY")
    assert_contains "$out" "H"$'\t'"nodeX"$'\t'"4.00:0.5000" "the base curve of nodeX"
    assert_not_contains "$out" "nodeY" "the row of another host is not used"
    # the study's own measurement wins over the default model
    mkdir -p "$W/paramTimings"
    printf 'node,speed,epoch\nnodeX,0.9000,1\n' > "$W/paramTimings/nodeSpeed.csv"
    out=$(tl "timings_node_speeds nodeX")
    assert_match "$out" "^nodeX.0.9000.calibration" "the study's calibration beats the default model"
    printf 'epoch,node,benchmark,ranks,x,slowdown,wall,runs,spread,copies\n1,nodeX,b,4,4.00,2.0000,10,2,0.01,2\n' > "$W/paramTimings/contention.csv"
    out=$(tl "timings_contention_lines nodeX")
    assert_contains "$out" "4.00:1.0000" "and so does the study's curve"
    printf 'nodeX 2.5\n' > "$W/system/nodeSpeed.conf"
    out=$(tl "timings_node_speeds nodeX")
    assert_match "$out" "^nodeX.2.5000.you" "your own file beats both"
    # on another master the row of local does not apply
    out=$(CASE_DIR="$W" PARAMETRIC_CORE_DIR="$CORE" PARAMETRIC_MODEL_DIR="$m" bash -c "parametric_node_label() { echo me@elsewhere; }; source '$CORE/timings.sh'; timings_node_speeds local")
    assert_match "$out" "^local.1.0000.default" "on another master the base row of local is not used"
}

test_the_engine_ships_without_node_data() {
    # the default model is the data of one PC: git does not track it, copyToNodes does not copy it
    if git -C "$CORE" rev-parse --git-dir >/dev/null 2>&1; then
        assert_eq "" "$(git -C "$CORE" ls-files 'model/*.csv')" "no node data is tracked in core/model"
        assert_contains "$(git -C "$CORE" check-ignore -v model/nodeSpeed.csv model/contention.csv 2>&1)" "model" "the csv files are ignored by git"
    else
        t_ok "not a git checkout; nothing to check"
    fi
    assert_contains "$(cat "$CORE/../copyToNodes")" "core/model/*.csv" "copyToNodes leaves the model alone"
    assert_contains "$(cat "$CORE/distributed.sh")" "model/*.csv" "the engine staged on the workers has none either"
}

test_slow_the_default_model_is_not_staged_on_the_workers() {
    lc_suite "6 7"
    local e=$T_ROOT/eng
    mkdir -p "$e"
    cp -a "$CORE/../allParametric" "$e/"
    cp -a "$CORE" "$e/core"
    mkdir -p "$e/core/model"
    printf 'node,speed,host\nnodeA,0.5,\n' > "$e/core/model/nodeSpeed.csv"
    # the fake solver reports what the engine folder on the worker holds
    sed -i 's|^mkdir -p 0.5$|mkdir -p 0.5; ls "${PARAMETRIC_CORE_DIR:-/none}/model" > "$REMOTE_ROOT/modelseen.$$" 2>\&1|' "$W/tags/alpha/Allrun"
    OUT=$("$e/allParametric" "$W" -d -y 2>&1 </dev/null); RC=$?
    assert_rc_out 0 "$RC" "a run with a default model present"
    assert_exists "$e/core/model/nodeSpeed.csv" "the master keeps it"
    local seen
    seen=$(cat "$REMOTE_ROOT"/modelseen.* 2>/dev/null)
    assert_contains "$seen" "README.md" "the worker has the engine folder (core/model/README.md)"
    assert_not_contains "$seen" "nodeSpeed.csv" "but not the data of the master's default model"
}

# --------------------------------------------------------------- --default: store in the default model

test_slow_calibrate_default_stores_in_the_default_model() {
    lc_suite "6 8"
    local m=$T_ROOT/model
    export PARAMETRIC_MODEL_DIR="$m"
    eng --calibrate c1 c2 --repeat 1 --default -y
    assert_rc_out 0 "$RC" "speed calibration into the default model"
    assert_contains "$OUT" "Saved in the default model of this PC" "says where"
    assert_eq "1" "$(grep -c '^nodeA,[0-9.]*,' "$m/nodeSpeed.csv")" "nodeA has one row in the default model (the fastest node is 1.0; here the two are equal)"
    assert_file_contains "$m/nodeSpeed.csv" "nodeB," "both nodes"
    assert_missing "$W/paramTimings" "no timing folder appears in the study"
    assert_missing "$W/parametricSuite" "nor a suite folder"
    assert_missing "$W/parametricHistory.txt" "nor a history file"
    assert_contains "$(cat "$m/model.log")" "Node calibration" "the default model keeps its own log"
    assert_contains "$(cat "$m/model.log")" "Load calibration" "of both measurements"
    # another run for one node replaces its row and keeps the other
    sed -i 's/^nodeA,[0-9.]*,/nodeA,7.7000,/; s/^nodeB,[0-9.]*,/nodeB,5.5000,/' "$m/nodeSpeed.csv"
    eng --calibrate c1 --node nodeB --repeat 1 --default -y
    assert_rc_out 0 "$RC" "one node, again"
    assert_file_contains "$m/nodeSpeed.csv" "nodeA,7.7000," "the other node keeps its row"
    assert_eq "1" "$(grep -c '^nodeB,' "$m/nodeSpeed.csv")" "the row of the measured node is replaced, not added twice"
    assert_not_contains "$(grep '^nodeB,' "$m/nodeSpeed.csv")" "5.5000" "with the new measurement"
    # a study that has no data of its own uses the default model
    eng --show-timings
    assert_match "$OUT" "nodeA +7.7000 +default model" "the study ranks nodeA from the default model"
    export PARAMETRIC_MODEL_DIR="$T_ROOT/defaultModel"
}

test_slow_calibrate_load_default_stores_in_the_default_model() {
    lc_suite "6 7 8"
    local m=$T_ROOT/model
    export PARAMETRIC_MODEL_DIR="$m"
    eng --calibrate alpha/c1 --repeat 1 --default -y
    assert_rc_out 0 "$RC" "load calibration into the default model"
    assert_file_contains "$m/contention.csv" "nodeA,alpha/c1" "curve rows in the default model"
    assert_missing "$W/paramTimings" "nothing in the study"
    local before
    before=$(grep -c ',nodeA,' "$m/contention.csv")
    eng --calibrate alpha/c1 --node nodeB --repeat 1 --default -y
    assert_eq "$before" "$(grep -c ',nodeA,' "$m/contention.csv")" "nodeA's rows are kept when only nodeB is measured"
    assert_eq "1" "$(head -1 "$m/contention.csv" | grep -c ',host$')" "the file has the host column"
    eng --show-timings
    assert_contains "$OUT" "Slowdown under load" "the study sees the curves"
    export PARAMETRIC_MODEL_DIR="$T_ROOT/defaultModel"
}

test_the_default_model_must_be_writable() {
    lc_suite "6 8"
    export PARAMETRIC_MODEL_DIR="/proc/nonexistent/model"
    eng --calibrate c1 --repeat 1 --default -y
    export PARAMETRIC_MODEL_DIR="$T_ROOT/defaultModel"
    assert_rc 1 "$RC" "refused"
    assert_contains "$OUT" "The default model cannot be written" "says so"
}

# --------------------------------------------------------------- deleting: the pattern

dm_setup() {
    lc_suite "6 7 8"
    DM=$T_ROOT/model
    mkdir -p "$DM" "$W/paramTimings"
    printf 'node,speed,host,wall,benchmark\nnodeA,0.9000,,10,x\nnodeB,0.5000,,20,x\n' > "$DM/nodeSpeed.csv"
    printf 'epoch,node,benchmark,ranks,x,slowdown,wall,runs,spread,copies,host\n1,nodeA,b,1,1.00,1.5000,10,2,0.01,2,\n1,nodeB,b,1,1.00,1.2000,10,2,0.01,2,\n' > "$DM/contention.csv"
    printf 'node,speed,epoch\nnodeA,0.8000,1\nnodeB,0.4000,1\n' > "$W/paramTimings/nodeSpeed.csv"
    printf 'epoch,node,benchmark,ranks,x,slowdown,wall,runs,spread,copies\n1,nodeA,b,1,1.00,1.6000,10,2,0.01,2\n1,nodeB,b,1,1.00,1.3000,10,2,0.01,2\n' > "$W/paramTimings/contention.csv"
    printf 'epoch,node,repeat,wall,peakKB,status,tag,values\n1,nodeA,1,10,0,ok,alpha,6_1\n1,nodeB,1,20,0,ok,alpha,6_1\n' > "$W/paramTimings/calibration.csv"
    printf 'kind,name,value\nspeed,nodeA,1.0500\nspeed,nodeB,0.9500\nrho,alpha,1.1000\n' > "$W/paramTimings/model.csv"
    export PARAMETRIC_MODEL_DIR="$DM"
}

test_slow_results_commands_keep_both_models() {
    dm_setup
    eng -d -y
    assert_rc_out 0 "$RC" "-d"
    assert_exists "$W/paramTimings/nodeSpeed.csv" "-d keeps the study's model"
    assert_exists "$DM/nodeSpeed.csv" "and the default model"
    eng -a -y
    eng -t alpha -y
    eng -x -y
    assert_rc_out 0 "$RC" "-x"
    assert_exists "$W/paramTimings/contention.csv" "-x keeps the study's model"
    assert_exists "$W/paramTimings/observations.csv" "and its history"
    assert_exists "$DM/contention.csv" "and the default model"
    export PARAMETRIC_MODEL_DIR="$T_ROOT/defaultModel"
}

test_slow_clean_with_model_removes_the_study_model_only() {
    dm_setup
    eng -d -y
    eng -x --model -n
    assert_rc_out 0 "$RC" "dry run"
    assert_contains "$OUT" "Dry run; nothing was changed" "says so"
    assert_exists "$W/paramTimings/nodeSpeed.csv" "nothing removed by a dry run"
    eng -x --model -y
    assert_rc_out 0 "$RC" "-x --model"
    assert_missing "$W/paramTimings/nodeSpeed.csv" "the study's calibration is gone"
    assert_missing "$W/paramTimings/contention.csv" "and its curves"
    assert_missing "$W/paramTimings/observations.csv" "and its history"
    assert_exists "$DM/nodeSpeed.csv" "the default model of this PC stays"
    assert_exists "$DM/contention.csv" "also its curves"
    export PARAMETRIC_MODEL_DIR="$T_ROOT/defaultModel"
}

test_slow_clean_with_model_and_default_removes_everything() {
    dm_setup
    eng -d -y
    eng -x --model --default -y
    assert_rc_out 0 "$RC" "-x --model --default"
    assert_missing "$W/paramTimings/nodeSpeed.csv" "the study's model is gone"
    assert_missing "$DM/nodeSpeed.csv" "the default model of this PC is gone too"
    assert_missing "$DM/contention.csv" "its curves also"
    assert_exists "$W/tags/alpha/Allrun" "the base cases stay"
    export PARAMETRIC_MODEL_DIR="$T_ROOT/defaultModel"
}

test_forget_timings_nodes_and_default() {
    dm_setup
    eng --forget-timings --node nodeB -y
    assert_rc_out 0 "$RC" "--forget-timings --node"
    assert_not_contains "$(cat "$W/paramTimings/nodeSpeed.csv")" "nodeB" "the study forgot nodeB's speed"
    assert_not_contains "$(cat "$W/paramTimings/contention.csv")" "nodeB" "and its curve"
    assert_not_contains "$(cat "$W/paramTimings/model.csv")" "speed,nodeB" "and the learned correction"
    assert_contains "$(cat "$W/paramTimings/model.csv")" "speed,nodeA" "nodeA is untouched"
    assert_contains "$(cat "$W/paramTimings/model.csv")" "rho,alpha" "so is the penalty of the tag"
    assert_exists "$DM/nodeSpeed.csv" "the default model is not touched"
    assert_contains "$(cat "$DM/nodeSpeed.csv")" "nodeB" "nodeB is still in it"
    eng --forget-timings --default --node nodeA -n
    assert_contains "$OUT" "Dry run; nothing was changed" "dry run"
    assert_contains "$(cat "$DM/nodeSpeed.csv")" "nodeA" "nothing was removed"
    eng --forget-timings --default --node nodeA -y
    assert_rc_out 0 "$RC" "--forget-timings --default --node"
    assert_not_contains "$(cat "$DM/nodeSpeed.csv")" "nodeA," "nodeA is out of the default model"
    assert_contains "$(cat "$DM/nodeSpeed.csv")" "nodeB," "nodeB stays"
    assert_not_contains "$(cat "$DM/contention.csv")" ",nodeA," "its curve too"
    # removing the last rows removes the files
    eng --forget-timings --default --node nodeB -y
    assert_missing "$DM/nodeSpeed.csv" "no node left: the file is gone"
    assert_missing "$DM/contention.csv" "curves too"
    printf 'node,speed,host,wall,benchmark\nnodeA,0.9000,,10,x\nnodeB,0.5000,,20,x\n' > "$DM/nodeSpeed.csv"
    printf 'epoch,node,benchmark,ranks,x,slowdown,wall,runs,spread,copies,host\n1,nodeA,b,1,1.00,1.5000,10,2,0.01,2,\n' > "$DM/contention.csv"
    eng --forget-timings --default -y
    assert_rc_out 0 "$RC" "--forget-timings --default"
    assert_missing "$DM/nodeSpeed.csv" "the whole default model is gone"
    assert_missing "$DM/contention.csv" "curves too"
    assert_exists "$W/paramTimings/nodeSpeed.csv" "the study keeps its own"
    eng --forget-timings --default -y
    assert_rc_out 0 "$RC" "an empty default model is not an error"
    assert_contains "$OUT" "is empty" "says so"
    export PARAMETRIC_MODEL_DIR="$T_ROOT/defaultModel"
}

test_forget_and_model_options_are_checked() {
    new_suite ok
    local o
    o=$("$ENGINE" "$W" --forget-timings alpha --node n1 2>&1 </dev/null); assert_contains "$o" "not tags together with nodes" "tags and nodes"
    o=$("$ENGINE" "$W" --forget-timings alpha --default 2>&1 </dev/null); assert_contains "$o" "not tags together with nodes" "tags and --default"
    o=$("$ENGINE" "$W" -x --default 2>&1 </dev/null);                     assert_contains "$o" "--default with -x needs --model" "-x --default"
    o=$("$ENGINE" "$W" -l --model 2>&1 </dev/null);                       assert_contains "$o" "--model only applies to -x" "--model elsewhere"
    o=$("$ENGINE" "$W" -l --default 2>&1 </dev/null);                     assert_contains "$o" "--default only applies to" "--default elsewhere"
    o=$("$ENGINE" "$W" -l --node n1 2>&1 </dev/null);                     assert_contains "$o" "--node only applies to --calibrate" "--node elsewhere"
    o=$("$ENGINE" "$W" --calibrate-case a 2>&1 </dev/null);               assert_contains "$o" "Unknown option: --calibrate-case" "the old option is simply unknown"
    o=$("$ENGINE" "$W" --calibrate-load a 2>&1 </dev/null);               assert_contains "$o" "Unknown option: --calibrate-load" "so is the old load option"
    o=$(PARAMETRIC_PARSE_ONLY=1 "$ENGINE" "$W" -x --model --default 2>&1 </dev/null)
    assert_contains "$o" "model=1" "-x --model parses"
    assert_contains "$o" "default=1" "with --default"
}

test_calibrate_names_cases_across_tags_like_the_plan() {
    # the numbering runs on from tag to tag: alpha has c1..c3, so the first case of beta is c4
    lc_suite "6 7 8"
    sed -i 's/^tagCases .*/tagCases (alpha beta);/' "$W/system/paramDict"
    printf 'all\nall\n' > "$W/system/tagNodes.conf"
    sed -i "s/^M (.*/M (11 12);/; s/^T (.*/T (1);/" "$W/tags/beta/system/paramDict"
    eng --calibrate c4 -n
    assert_rc_out 0 "$RC" "a case of the second tag, before any run"
    assert_contains "$OUT" "beta/c4" "named as the plan names it"
    assert_contains "$OUT" "M=11 T=1" "with its values"
    eng --calibrate beta/c2 -n
    assert_rc 1 "$RC" "beta has c4 and c5 only"
}

test_show_timings_lists_the_ranking_without_any_history() {
    lc_suite "6 7"
    local m=$T_ROOT/model
    mkdir -p "$m"
    printf 'node,speed,host\nnodeA,0.6000,\n' > "$m/nodeSpeed.csv"
    printf 'epoch,node,benchmark,ranks,x,slowdown,wall,runs,spread,copies,host\n1,nodeA,b,4,4.00,1.5000,10,2,0.01,2,\n' > "$m/contention.csv"
    export PARAMETRIC_MODEL_DIR="$m"
    eng --show-timings
    export PARAMETRIC_MODEL_DIR="$T_ROOT/defaultModel"
    assert_rc_out 0 "$RC" "--show-timings"
    assert_contains "$OUT" "No timings recorded yet" "no history"
    assert_match "$OUT" "nodeA +0.6000 +default model +engine" "the default model ranks nodeA anyway"
    assert_contains "$OUT" "Slowdown under load" "and its curve is listed"
    assert_match "$OUT" "nodeB +1.0000 +default" "a node the model does not know stays at 1.0"
}

# --------------------------------------------------------------- no history: the model of the nodes decides

test_plan_uses_the_neutral_time_scale_when_no_case_has_an_estimate() {
    local f=$T_ROOT/p.in
    printf 'CFG\torder\tmodel\nCFG\tneutral\t200\nN\tfast\t1\t1.0\t1\t0\t0\t8\nN\tslow\t1\t0.5\t1\t0\t1\t8\n' > "$f"
    printf 'C\t1\t1\t0\t0\t*\t-\t0\t0\nC\t2\t1\t0\t0\t*\t-\t0\t0\nC\t3\t1\t0\t0\t*\t-\t0\t0\n' >> "$f"
    awk -f "$CORE/contention.awk" -f "$CORE/plan.awk" "$f" > "$f.out"
    # 200 s on the fast node, 400 s on the slow one: two cases on the fast node (200 + 200 = 400 s) and one on the slow node
    near "$(awk -F'\t' '$1 == "T" { print $2 }' "$f.out")" 400 0.02 "the plan ends after 400 s with the scale of 200 s"
    assert_eq "fast" "$(awk -F'\t' '$1 == "A" && $2 == 1 { print $3 }' "$f.out")" "the first case goes to the fast node"
    assert_eq "2" "$(awk -F'\t' '$1 == "A" && $3 == "fast" { n++ } END { print n + 0 }' "$f.out")" "two of the three cases are on the fast node"
}

test_the_prior_time_scale_comes_from_the_stored_calibration() {
    new_suite ok
    local m=$T_ROOT/model me
    me=$(hostname -s | tr 'A-Z' 'a-z')
    mkdir -p "$m"
    # wall x speed: 100 x 1.0, 200 x 0.5, 300 x 0.3 -> 100, 100, 90 (a node of another host is ignored)
    printf 'node,speed,host,wall,benchmark\nnodeA,1.0,,100,x\nnodeB,0.5,,200,x\nnodeC,0.3,,300,x\nnodeD,1.0,elsewhere,5000,x\n' > "$m/nodeSpeed.csv"
    local out
    out=$(CASE_DIR="$W" PARAMETRIC_CORE_DIR="$CORE" PARAMETRIC_MODEL_DIR="$m" bash -c "parametric_node_label() { echo me@$me; }; source '$CORE/timings.sh'; timings_prior_ref")
    assert_eq "100" "$out" "the median of wall x speed (100, 100, 90)"
    out=$(CASE_DIR="$W" PARAMETRIC_CORE_DIR="$CORE" PARAMETRIC_MODEL_DIR="$T_ROOT/none" bash -c "parametric_node_label() { echo me@$me; }; source '$CORE/timings.sh'; timings_prior_ref")
    assert_eq "" "$out" "nothing stored: no prior"
}

test_slow_without_history_the_model_places_the_cases() {
    lc_suite "6 7 8 9 10 11"
    sed -i 's/^scheduling .*/scheduling auto;/' "$W/system/paramDict"
    local m=$T_ROOT/model
    mkdir -p "$m"
    printf 'node,speed,host,wall,benchmark\nnodeA,1.0000,,10,x\nnodeB,0.2500,,40,x\n' > "$m/nodeSpeed.csv"
    export PARAMETRIC_MODEL_DIR="$m"
    eng -P
    assert_rc_out 0 "$RC" "plan from the model alone"
    assert_contains "$OUT" "by the model of the nodes" "says what decides"
    assert_contains "$OUT" "no timing history yet" "and that the durations are unknown"
    assert_not_contains "$OUT" "first come, first served" "it is not first come, first served"
    assert_contains "$OUT" "Placement only" "the plan says that it shows placement only"
    assert_contains "$OUT" "Starts" "the table says when a case starts: at once or when a slot is free"
    assert_not_contains "$OUT" "Predicted end" "no predicted end"
    assert_not_contains "$OUT" "Predicted load" "no predicted load"
    assert_not_contains "$OUT" "Estimate" "no estimate column"
    assert_not_contains "$OUT" "~" "no placeholder times"
    assert_contains "$OUT" "Finished cases per tag: alpha 0" "and says how many finished cases each tag has"
    eng -d -y
    assert_rc_out 0 "$RC" "the run"
    assert_contains "$OUT" "queue order; the model of the nodes decides" "the run says the same"
    assert_contains "$OUT" "placement only, no times are shown" "and that no times are shown"
    assert_not_contains "$(printf '%s\n' "$OUT" | sed 's/\x1b\[[0-9;]*m//g' | grep 'Launching')" " est " "launch lines carry no estimate"
    assert_not_contains "$OUT" "free in about" "and no wait message with a made-up time"
    local first
    first=$(printf '%s\n' "$OUT" | sed 's/\x1b\[[0-9;]*m//g' | grep -m1 'Launching' )
    assert_contains "$first" "on nodeA" "the first case goes to the fast node"
    local onA onB
    onA=$(printf '%s\n' "$OUT" | sed 's/\x1b\[[0-9;]*m//g' | grep -c 'Launching .* on nodeA')
    onB=$(printf '%s\n' "$OUT" | sed 's/\x1b\[[0-9;]*m//g' | grep -c 'Launching .* on nodeB')
    awk -v a="$onA" -v b="$onB" 'BEGIN { exit !(a > b) }'
    assert_rc 0 $? "the fast node got more cases than the slow one ($onA against $onB)"
    assert_eq "6" "$(count_archives "$W" alpha)" "every case ran"
    export PARAMETRIC_MODEL_DIR="$T_ROOT/defaultModel"
}

test_slow_estimates_arrive_during_the_run_for_the_cases_still_waiting() {
    # 8 slots (two nodes, 4 ranks each), 14 cases of 2-3 s: the first 8 start by the model alone,
    # the other 6 wait; when the first ones have finished, they are planned by estimates
    lc_suite "2.0 2.1 2.2 2.3 2.4 2.5 2.6 2.7 2.8 2.9 3.0 3.1 3.2 3.3"
    sed -i 's/^scheduling .*/scheduling auto;/' "$W/system/paramDict"
    local m=$T_ROOT/model
    mkdir -p "$m"
    printf 'node,speed,host,wall,benchmark\nnodeA,1.0000,,10,x\nnodeB,0.5000,,20,x\n' > "$m/nodeSpeed.csv"
    export PARAMETRIC_MODEL_DIR="$m"
    export PARAMETRIC_REFRESH_SECONDS=1
    eng -d -y
    export PARAMETRIC_MODEL_DIR="$T_ROOT/defaultModel"
    unset PARAMETRIC_REFRESH_SECONDS
    assert_rc_out 0 "$RC" "the run"
    local clean
    clean=$(printf '%s\n' "$OUT" | sed 's/\x1b\[[0-9;]*m//g')
    assert_contains "$clean" "Estimates are available for tag alpha now" "said when the tag has enough finished cases"
    assert_eq "1" "$(printf '%s\n' "$clean" | grep -c 'Estimates are available for tag alpha')" "said once"
    assert_contains "$clean" "Scheduling by timing history from here on" "the switch is said"
    local before after
    before=$(printf '%s\n' "$clean" | sed -n '1,/Scheduling by timing history/p' | grep 'Launching')
    after=$(printf '%s\n' "$clean" | sed -n '/Scheduling by timing history/,$p' | grep 'Launching')
    assert_not_contains "$before" " est " "no times before the estimates exist"
    assert_contains "$after" " est " "later launch lines carry the estimate"
    assert_eq "14" "$(count_archives "$W" alpha)" "every case ran"
}

test_slow_the_switch_never_happens_while_nothing_waits() {
    # every case starts at once: no estimates come during the run, nothing changes
    lc_suite "2.0 2.1 2.2"
    sed -i 's/^scheduling .*/scheduling auto;/' "$W/system/paramDict"
    local m=$T_ROOT/model
    mkdir -p "$m"
    printf 'node,speed,host,wall,benchmark\nnodeA,1.0000,,10,x\nnodeB,0.5000,,20,x\n' > "$m/nodeSpeed.csv"
    export PARAMETRIC_MODEL_DIR="$m"
    export PARAMETRIC_REFRESH_SECONDS=1
    eng -d -y
    export PARAMETRIC_MODEL_DIR="$T_ROOT/defaultModel"
    unset PARAMETRIC_REFRESH_SECONDS
    assert_rc_out 0 "$RC" "the run"
    assert_not_contains "$OUT" "Scheduling by timing history from here on" "no switch"
    assert_not_contains "$(printf '%s\n' "$OUT" | sed 's/\x1b\[[0-9;]*m//g' | grep 'Launching')" " est " "no times at all"
}

test_slow_without_history_and_without_a_model_it_stays_first_come() {
    lc_suite "6 7 8"
    sed -i 's/^scheduling .*/scheduling auto;/' "$W/system/paramDict"
    export PARAMETRIC_MODEL_DIR="$T_ROOT/none"
    eng -P
    export PARAMETRIC_MODEL_DIR="$T_ROOT/defaultModel"
    assert_rc_out 0 "$RC" "plan"
    assert_contains "$OUT" "first come, first served" "no model, no history"
    assert_contains "$OUT" "--calibrate" "and the way out is named"
}

test_scheduling_fifo_ignores_the_model() {
    lc_suite "6 7 8"
    local m=$T_ROOT/model
    mkdir -p "$m"
    printf 'node,speed,host,wall,benchmark\nnodeA,1.0000,,10,x\nnodeB,0.2500,,40,x\n' > "$m/nodeSpeed.csv"
    export PARAMETRIC_MODEL_DIR="$m"
    eng -P --schedule fifo
    export PARAMETRIC_MODEL_DIR="$T_ROOT/defaultModel"
    assert_rc_out 0 "$RC" "plan with fifo"
    assert_contains "$OUT" "first come, first served" "fifo is first come, first served"
}
