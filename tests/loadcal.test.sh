#!/bin/bash
# Load of the nodes: the "load" column of the history, the slowdown curves of
# --calibrate --load, their use by the estimator and the planner.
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

# --------------------------------------------------------------- --calibrate --load

test_calibrate_load_options() {
    new_suite ok
    local out
    out=$(PARAMETRIC_PARSE_ONLY=1 "$ENGINE" "$W" --calibrate --load c1 c2 --repeat 3 2>&1)
    assert_contains "$out" "command=calibrate" "a command"
    assert_contains "$out" "load=c1 c2" "with its cases"
    assert_contains "$out" "repeat=3" "and the repeats"
    out=$("$ENGINE" "$W" --repeat 2 -l 2>&1 </dev/null)
    assert_contains "$out" "--repeat only applies to --calibrate" "repeat alone is refused"
    out=$("$ENGINE" "$W" --calibrate --load --repeat 0 2>&1 </dev/null)
    assert_contains "$out" "must be an integer from 1 to 9" "a bad count"
    out=$("$ENGINE" "$W" --calibrate --load -x 2>&1 </dev/null)
    assert_contains "$out" "Cannot combine" "one command per run"
    out=$("$ENGINE" -h 2>&1)
    assert_contains "$out" "--load C..." "help lists it"
    assert_contains "$("$ENGINE" --completion)" "--load" "completion offers it"
}

test_slow_calibrate_load_measures_the_slowdown() {
    lc_suite "6 7 8"
    eng -d -y
    assert_rc_out 0 "$RC" "a first run gives finished cases to name"
    eng --calibrate --load alpha/c1 --repeat 2 -y
    assert_rc_out 0 "$RC" "load calibration"
    assert_contains "$OUT" "Load calibration" "section"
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
    eng --calibrate --load alpha/c1 -n
    assert_rc_out 0 "$RC" "before any run: the case is named as the paramDict would name it"
    assert_contains "$OUT" "M=6 T=1" "with its values"
    eng -d -y
    eng --calibrate --load alpha/c1 -n
    assert_rc_out 0 "$RC" "dry run"
    assert_contains "$OUT" "Dry run; nothing was started" "message"
    assert_contains "$OUT" "b0x1 b0x2 b0x3" "levels of the benchmark (1, 2, 3 copies; nothing above the safe ranks)"
    assert_missing "$W/paramTimings/contention.csv" "nothing was measured"
    eng --calibrate --load alpha/nosuch -n
    assert_rc 1 "$RC" "unknown case"
    assert_contains "$OUT" "was not found" "says so"
}

# --------------------------------------------------------------- speed: several cases, --node

test_slow_calibrate_case_before_any_run_and_with_several_cases() {
    lc_suite "6 8"
    eng --calibrate --case c1 c2 --repeat 1 -y
    assert_rc_out 0 "$RC" "node speed from two named cases, before any run"
    assert_contains "$OUT" "Benchmark 1" "first benchmark"
    assert_contains "$OUT" "Benchmark 2" "second benchmark"
    local f="$W/paramTimings/nodeSpeed.csv" a b
    a=$(awk -F, '$1 == "nodeA" { print $2 }' "$f")
    b=$(awk -F, '$1 == "nodeB" { print $2 }' "$f")
    near "$a" 1.0 0.01 "nodeA is the reference"
    near "$b" 1.0 0.15 "nodeB runs the fake solver alone just as fast: a speed near 1 (got $b)"
    assert_eq "4" "$(awk -F, 'NR > 1 { c++ } END { print c + 0 }' "$W/paramTimings/calibration.csv")" "two benchmarks x two nodes x one repeat are kept"
}

test_slow_calibrate_node_measures_a_new_node_against_a_stored_one() {
    lc_suite "6 8"
    eng --calibrate --case c1 --repeat 1 -y
    assert_rc_out 0 "$RC" "full calibration"
    local f="$W/paramTimings/nodeSpeed.csv" a0 b0 a1 b1
    a0=$(awk -F, '$1 == "nodeA" { print $2 }' "$f"); b0=$(awk -F, '$1 == "nodeB" { print $2 }' "$f")
    # make the stored numbers recognisable, then measure nodeB only: nodeA is the reference
    sed -i 's/^nodeA,[0-9.]*,/nodeA,2.0000,/; s/^nodeB,[0-9.]*,/nodeB,9.9000,/' "$f"
    eng --calibrate --case c1 --node nodeB --repeat 1 -y
    assert_rc_out 0 "$RC" "calibration of one node"
    assert_contains "$OUT" "reference: nodeA" "the other node is the yardstick"
    a1=$(awk -F, '$1 == "nodeA" { print $2 }' "$f"); b1=$(awk -F, '$1 == "nodeB" { print $2 }' "$f")
    assert_eq "2.0000" "$a1" "nodeA keeps its stored speed"
    near "$b1" "$(awk -v a=2.0 -v r="$b0" -v s="$a0" 'BEGIN { printf "%.4f", a * r / s }')" 0.2 "nodeB is measured against nodeA's stored speed (got $b1)"
}

test_calibrate_node_needs_a_ranking_to_compare_with() {
    lc_suite "6 8"
    eng --calibrate --case c1 --node nodeB -n
    assert_rc_out 1 "$RC" "no stored speed for nodeA"
    assert_contains "$OUT" "No ranking to compare" "says so"
    eng --calibrate --case c1 --node nodeZ -n
    assert_rc 1 "$RC" "a node that is not in nodes.conf"
    assert_contains "$OUT" "Unknown node 'nodeZ'" "named"
    assert_contains "$OUT" "nodeA nodeB" "with the nodes that exist"
}

test_slow_calibrate_load_for_one_node_keeps_the_others() {
    lc_suite "6 7 8"
    eng -d -y
    eng --calibrate --load alpha/c1 --repeat 1 -y
    assert_rc_out 0 "$RC" "all nodes"
    local f="$W/paramTimings/contention.csv"
    sed -i 's/^\([0-9]*\),nodeA,/\1,nodeA,/' "$f"
    local before
    before=$(grep -c ',nodeA,' "$f")
    eng --calibrate --load alpha/c1 --node nodeB --repeat 1 -y
    assert_rc_out 0 "$RC" "one node"
    assert_eq "$before" "$(grep -c ',nodeA,' "$f")" "nodeA's rows are kept"
    assert_contains "$(grep ',nodeB,' "$f")" "alpha/c1" "nodeB has rows"
    assert_not_contains "$OUT" "Slowdown under load: nodeA" "only the measured node is reported"
}

# --------------------------------------------------------------- the base model of the engine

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
    assert_match "$out" "^nodeX.0.5000.base model" "a node of the base model"
    assert_match "$out" "^nodeY.1.0000.default" "a row of another host does not apply here"
    assert_match "$out" "^nodeZ.1.0000.default" "an unknown node stays at 1.0"
    assert_match "$out" "^local.1.0000.base model" "the master's own row applies on the master"
    out=$(tl "timings_contention_lines nodeX nodeY")
    assert_contains "$out" "H"$'\t'"nodeX"$'\t'"4.00:0.5000" "the base curve of nodeX"
    assert_not_contains "$out" "nodeY" "the row of another host is not used"
    # the study's own measurement wins over the base model
    mkdir -p "$W/paramTimings"
    printf 'node,speed,epoch\nnodeX,0.9000,1\n' > "$W/paramTimings/nodeSpeed.csv"
    out=$(tl "timings_node_speeds nodeX")
    assert_match "$out" "^nodeX.0.9000.calibration" "the study's calibration beats the base model"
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

test_shipped_base_model_is_well_formed() {
    local f
    for f in "$CORE/model/nodeSpeed.csv" "$CORE/model/contention.csv"; do
        assert_file_exists "$f" "$(basename "$f") ships with the engine"
    done
    assert_eq "0" "$(grep -v '^#' "$CORE/model/nodeSpeed.csv" | awk -F, 'NR > 1 && ($2 + 0 <= 0 || $2 + 0 > 1000) { n++ } END { print n + 0 }')" "every shipped speed is a sensible number"
    assert_eq "0" "$(grep -v '^#' "$CORE/model/contention.csv" | awk -F, 'NR > 1 && ($6 + 0 < 0.5 || $5 + 0 < 0) { n++ } END { print n + 0 }')" "every shipped slowdown is a sensible number"
    local out
    out=$(CASE_DIR="$T_ROOT" PARAMETRIC_CORE_DIR="$CORE" bash -c "parametric_node_label() { echo me@somewhere; }; source '$CORE/timings.sh'; timings_node_speeds pascal")
    assert_match "$out" "^pascal.[0-9.]+.base model" "the shipped nodes get their speed without any calibration"
}

test_calibrate_names_cases_across_tags_like_the_plan() {
    # the numbering runs on from tag to tag: alpha has c1..c3, so the first case of beta is c4
    lc_suite "6 7 8"
    sed -i 's/^tagCases .*/tagCases (alpha beta);/' "$W/system/paramDict"
    printf 'all\nall\n' > "$W/system/tagNodes.conf"
    sed -i "s/^M (.*/M (11 12);/; s/^T (.*/T (1);/" "$W/tags/beta/system/paramDict"
    eng --calibrate --case c4 -n
    assert_rc_out 0 "$RC" "a case of the second tag, before any run"
    assert_contains "$OUT" "beta/c4" "named as the plan names it"
    assert_contains "$OUT" "M=11 T=1" "with its values"
    eng --calibrate --case beta/c2 -n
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
    unset PARAMETRIC_MODEL_DIR
    assert_rc_out 0 "$RC" "--show-timings"
    assert_contains "$OUT" "No timings recorded yet" "no history"
    assert_match "$OUT" "nodeA +0.6000 +base model +engine" "the base model ranks nodeA anyway"
    assert_contains "$OUT" "Slowdown under load" "and its curve is listed"
    assert_match "$OUT" "nodeB +1.0000 +default" "a node the model does not know stays at 1.0"
}
