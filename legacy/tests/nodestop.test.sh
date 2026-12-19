#!/bin/bash
# --stop-node / --start-node: take a node away from a RUNNING suite and give it
# back; --terminate stops the cases there at once (they become FAILED).  The
# comment given is written to the history.

# A suite on two fake ssh nodes (nodeA, nodeB), one tag alpha; every node runs one
# case at a time.  A case needs M seconds; M == 99 would fail.
ns_suite() {
    local mvals=$1
    new_suite empty
    REMOTE_ROOT="$T_ROOT/remote"
    mkdir -p "$REMOTE_ROOT"
    printf 'nodeA ssh 1 2 %s/A\nnodeB ssh 2 2 %s/B\n' "$REMOTE_ROOT" "$REMOTE_ROOT" > "$W/system/nodes.conf"
    sed -i 's/^distributed .*/distributed true;/; s/^tagCases .*/tagCases (alpha);/' "$W/system/paramDict"
    printf 'nodesFile system/nodes.conf;\nnodeLoadGuard false;\nsmokeCases 0;\nscheduling fifo;\n' >> "$W/system/paramDict"
    export PATH="$TESTS_DIR/bin:$PATH"
    sed -i "s/^M (.*/M ($mvals);/; s/^T (.*/T (1);/" "$W/tags/alpha/system/paramDict"
    cat > "$W/tags/alpha/Allrun" <<'EOT'
#!/bin/bash
mkdir -p 0.5
echo started > started.txt
M=$(foamDictionary calculationScript -entry M -value 2>/dev/null)
sleep "$M"
mkdir -p 1; echo "M=$M" > 1/result
EOT
    chmod +x "$W/tags/alpha/Allrun"
}

ns_bg() {
    setsid "$ENGINE" "$W" "$@" >"$T_ROOT/bg.out" 2>&1 </dev/null &
    BGPID=$!
}

# wait (at most N seconds) until a file contains a text
ns_wait_for() {
    local limit=$1 file=$2 text=$3 n=0
    while ! grep -qs -- "$text" "$file" 2>/dev/null; do
        sleep 0.5; n=$((n + 1)); [ "$n" -gt $((limit * 2)) ] && return 1
    done
    return 0
}

launch_nodes() { sed 's/\x1b\[[0-9;]*m//g' "$T_ROOT/bg.out" | grep -o 'Launching alpha/[a-z0-9]* on node[AB]' | sed 's/Launching alpha\///; s/ on / /'; }

# --- parsing and checks (fast) ---------------------------------------------

test_stop_node_options_parse() {
    new_suite ok
    local out
    out=$(PARAMETRIC_PARSE_ONLY=1 "$ENGINE" "$W" --stop-node n3 n4 -W "needed" 2>&1)
    assert_contains "$out" "command=stop-node" "--stop-node is a command"
    assert_contains "$out" "stop-node=n3 n4" "with its nodes"
    assert_contains "$out" "stop-terminate=0" "draining is the default"
    out=$(PARAMETRIC_PARSE_ONLY=1 "$ENGINE" "$W" --stop-node n3 --terminate -W x 2>&1)
    assert_contains "$out" "stop-terminate=1" "--terminate next to it is a modifier"
    out=$(PARAMETRIC_PARSE_ONLY=1 "$ENGINE" "$W" --terminate --stop-node n3 2>&1)
    assert_contains "$out" "stop-terminate=1" "in either order"
    out=$(PARAMETRIC_PARSE_ONLY=1 "$ENGINE" "$W" --start-node n3 n4 2>&1)
    assert_contains "$out" "command=start-node" "--start-node"
    assert_contains "$out" "start-node=n3 n4" "with its nodes"
    out=$(PARAMETRIC_PARSE_ONLY=1 "$ENGINE" "$W" --terminate c1 -W why 2>&1)
    assert_contains "$out" "command=terminate" "--terminate alone is still -X"
    assert_contains "$out" "cases=" "(its cases)"
    out=$(PARAMETRIC_PARSE_ONLY=1 "$ENGINE" "$W" --start 3 --renumber-tags alpha 2>&1)
    assert_contains "$out" "start=3" "--start N of --renumber-tags is untouched"
}

test_stop_node_option_mistakes() {
    new_suite ok
    local o
    o=$("$ENGINE" "$W" --stop-node 2>&1 </dev/null);              assert_contains "$o" "needs at least one node name" "no node"
    o=$("$ENGINE" "$W" --start-node 2>&1 </dev/null);             assert_contains "$o" "needs at least one node name" "no node for --start-node"
    o=$("$ENGINE" "$W" --stop-node n3 --terminate c1 2>&1 </dev/null); assert_contains "$o" "takes no case names" "cases next to --stop-node --terminate"
    o=$("$ENGINE" "$W" --stop-node n3 -x 2>&1 </dev/null);        assert_contains "$o" "Cannot combine" "two commands"
    o=$("$ENGINE" "$W" -m --terminate 2>&1 </dev/null);           assert_contains "$o" "Cannot combine --terminate" "--terminate with another command"
    o=$("$ENGINE" "$W" --stop-node n3 -a 2>&1 </dev/null);        assert_contains "$o" "only applies to a run" "run mode with --stop-node"
    o=$("$ENGINE" "$W" -l -W x 2>&1 </dev/null);                  assert_contains "$o" "--reason only applies to --terminate (-X), --stop-node and --start-node" "-W elsewhere"
}

test_stop_node_needs_a_running_suite() {
    ns_suite "1 2"
    eng --stop-node nodeB -W "needed"
    assert_rc_out 1 "$RC" "no suite is running"
    assert_contains "$OUT" "only applies to a running suite" "says so"
    assert_contains "$OUT" "system/nodes.conf" "and where to take a node out for the next run"
    eng --start-node nodeB
    assert_rc_out 1 "$RC" "same for --start-node"
}

test_stop_node_help_and_completion() {
    local h c
    h=$("$ENGINE" -h 2>&1); c=$("$ENGINE" --completion)
    local w
    for w in --stop-node --start-node "At once" ; do :; done
    assert_contains "$h" "--stop-node N..." "help lists --stop-node"
    assert_contains "$h" "--start-node N..." "help lists --start-node"
    assert_contains "$h" "With --stop-node: stop the cases running there at once" "and --terminate next to it"
    assert_contains "$c" "--stop-node" "completion offers --stop-node"
    assert_contains "$c" "--start-node" "and --start-node"
}

# --- the real thing (slow) --------------------------------------------------

test_slow_stop_node_drains_and_start_node_gives_it_back() {
    ns_suite "6 6 1 1 1 1 1 1 1 1"
    sed -i "s/^M (.*/M (6 5 4 3 2 1 7 8);/" "$W/tags/alpha/system/paramDict"
    ns_bg -d -y
    ns_wait_for 90 "$T_ROOT/bg.out" "Launching alpha/c2" || t_fail "the suite did not start"
    eng --stop-node nodeB -W "colleague needs the node for a test"
    assert_rc_out 0 "$RC" "--stop-node"
    assert_contains "$OUT" "Stopped: nodeB" "reported"
    assert_contains "$OUT" "finish; nothing new is started on the node" "says that running cases finish"
    ns_wait_for 30 "$T_ROOT/bg.out" "Node nodeB taken away by" || t_fail "the suite did not notice"
    local mark
    mark=$(sed 's/\x1b\[[0-9;]*m//g' "$T_ROOT/bg.out" | grep -c "Launching")
    ns_wait_for 90 "$T_ROOT/bg.out" "Completed alpha/c3" || t_fail "no progress"
    eng -l
    assert_contains "$OUT" "Stopped nodes" "-l shows the stopped node"
    assert_contains "$OUT" "nodeB" "named"
    eng --start-node nodeB -W "done"
    assert_rc_out 0 "$RC" "--start-node"
    wait "$BGPID"
    local rc=$?
    assert_rc 0 "$rc" "the suite finishes without failures: running cases were not touched"
    local after
    after=$(launch_nodes | tail -n +$((mark + 1)))
    assert_contains "$(sed 's/\x1b\[[0-9;]*m//g' "$T_ROOT/bg.out")" "Node nodeB is back" "the master reports the start"
    assert_eq "8" "$(count_archives "$W" alpha)" "all cases ran"
    local history
    history=$(history_text)
    assert_contains "$history" "Node(s) stopped in the running suite" "history: stop"
    assert_contains "$history" "Comment: colleague needs the node for a test" "with the comment"
    assert_contains "$history" "They finish; no new case starts on the node" "and what happened to the running cases"
    assert_contains "$history" "Node(s) started again in the running suite" "history: start"
    assert_missing "$W/parametricSuite/stopped.nodes" "the stop does not outlive the run"
}

test_slow_no_new_case_goes_to_a_stopped_node() {
    ns_suite "5 5 5 5 5 5"
    sed -i "s/^M (.*/M (5 4 3 2 1 6);/" "$W/tags/alpha/system/paramDict"
    ns_bg -d -y
    ns_wait_for 90 "$T_ROOT/bg.out" "Launching alpha/c2" || t_fail "the suite did not start"
    eng --stop-node nodeB -W "needed"
    ns_wait_for 30 "$T_ROOT/bg.out" "Node nodeB taken away by" || t_fail "the suite did not notice"
    local mark
    mark=$(launch_nodes | wc -l)
    wait "$BGPID"
    assert_eq "" "$(launch_nodes | tail -n +$((mark + 1)) | grep nodeB)" "nothing was started on nodeB after the stop"
    awk -v n="$(launch_nodes | wc -l)" -v m="$mark" 'BEGIN { exit !(n > m) }'
    assert_rc 0 $? "(cases were launched after the stop, so the check means something)"
    assert_eq "6" "$(count_archives "$W" alpha)" "the other node did all the rest"
}

test_slow_stop_node_terminate_fails_its_cases_at_once() {
    ns_suite "12 12 2 2 2 2"
    sed -i "s/^M (.*/M (12 11 2 3 4 5);/" "$W/tags/alpha/system/paramDict"
    ns_bg -d -y
    ns_wait_for 90 "$T_ROOT/bg.out" "Launching alpha/c2" || t_fail "the suite did not start"
    sleep 2
    eng --stop-node nodeB --terminate -W "the owner needs nodeB now"
    assert_rc_out 0 "$RC" "--stop-node --terminate"
    assert_contains "$OUT" "are stopped at once and counted as FAILED" "announced"
    assert_match "$OUT" "Stopped alpha/c[0-9]+@nodeB" "the case on nodeB was stopped"
    wait "$BGPID"
    local rc=$?
    assert_rc 1 "$rc" "the suite reports the failed case"
    assert_eq "1" "$(grep -c ',FAILED,' "$W/tags/alpha/paramDatabase/paramTable.csv")" "exactly one case is FAILED"
    assert_match "$(grep ',FAILED,' "$W/tags/alpha/paramDatabase/paramTable.csv")" "stopped: node nodeB was taken away by .*: the owner needs nodeB now" "with the reason and the comment"
    assert_eq "5" "$(grep -c ',DONE,' "$W/tags/alpha/paramDatabase/paramTable.csv")" "the other cases finished on nodeA"
    local history
    history=$(history_text)
    assert_contains "$history" "Comment: the owner needs nodeB now" "history keeps the comment"
    assert_match "$history" "Stopped at once \(FAILED\): alpha/c[0-9]+@nodeB" "and the case that was stopped"
    # -r runs exactly that case again
    eng -r -y
    assert_rc_out 0 "$RC" "resume"
    assert_eq "1" "$(launch_count "$OUT")" "only the failed case is run again"
    assert_eq "6" "$(grep -c ',DONE,' "$W/tags/alpha/paramDatabase/paramTable.csv")" "everything is DONE now"
}

launch_count() { printf '%s\n' "$1" | sed 's/\x1b\[[0-9;]*m//g' | grep -c 'Launching '; }

test_slow_terminate_gives_every_stopped_case_the_reason() {
    # several cases run on the node at once; each one is FAILED with the reason
    ns_suite "12 11 10 9 8 2"
    printf 'nodeA ssh 1 2 %s/A\nnodeB ssh 2 6 %s/B\n' "$REMOTE_ROOT" "$REMOTE_ROOT" > "$W/system/nodes.conf"
    ns_bg -d -y
    ns_wait_for 90 "$T_ROOT/bg.out" "Launching alpha/c4" || t_fail "the suite did not start"
    sleep 2
    eng --stop-node nodeB --terminate -W "needed now"
    wait "$BGPID"
    local failed matching
    failed=$(grep -c ',FAILED,' "$W/tags/alpha/paramDatabase/paramTable.csv")
    matching=$(grep -c ',FAILED,stopped: node nodeB was taken away by .*: needed now' "$W/tags/alpha/paramDatabase/paramTable.csv")
    awk -v n="$failed" 'BEGIN { exit !(n >= 2) }'
    assert_rc 0 $? "at least two cases were running on nodeB ($failed)"
    assert_eq "$failed" "$matching" "every one of them carries the reason"
}

test_slow_every_node_stopped_waits_for_start() {
    ns_suite "4 4 4 4"
    sed -i "s/^M (.*/M (4 3 2 1);/" "$W/tags/alpha/system/paramDict"
    ns_bg -d -y
    ns_wait_for 90 "$T_ROOT/bg.out" "Launching alpha/c2" || t_fail "the suite did not start"
    eng --stop-node nodeA nodeB -W "maintenance"
    assert_rc_out 0 "$RC" "both nodes"
    sleep 12
    assert_eq "1" "$(kill -0 "$BGPID" 2>/dev/null && echo 1 || echo 0)" "the suite is still waiting, not failed"
    assert_eq "0" "$(grep -c 'Failed' "$T_ROOT/bg.out")" "no case failed because the nodes are stopped"
    eng --start-node nodeA nodeB
    wait "$BGPID"
    assert_rc 0 "$?" "the suite finishes after the nodes are back"
    assert_eq "4" "$(count_archives "$W" alpha)" "all cases ran"
    assert_contains "$(sed 's/\x1b\[[0-9;]*m//g' "$T_ROOT/bg.out")" "Every node is stopped; waiting for" "the user is told why nothing starts"
}

test_slow_the_next_run_starts_with_every_node() {
    ns_suite "1 2 3 4"
    ns_bg -d -y
    ns_wait_for 90 "$T_ROOT/bg.out" "Launching alpha/c2" || t_fail "the suite did not start"
    eng --stop-node nodeB -W "needed"
    wait "$BGPID"
    assert_missing "$W/parametricSuite/stopped.nodes" "removed at the end of the run"
    # a stop left behind by a crashed master does not carry over either
    printf 'nodeB\t1\tx\told\n' > "$W/parametricSuite/stopped.nodes"
    eng -d -y
    assert_rc_out 0 "$RC" "next run"
    assert_contains "$OUT" "on nodeB" "nodeB is used again"
    assert_not_contains "$OUT" "taken away by" "no stop is carried over"
}

test_slow_stop_node_asks_for_a_comment() {
    ns_suite "6 6 3 3 3 3"
    sed -i "s/^M (.*/M (6 5 3 2 1 4);/" "$W/tags/alpha/system/paramDict"
    ns_bg -d -y
    ns_wait_for 90 "$T_ROOT/bg.out" "Launching alpha/c2" || t_fail "the suite did not start"
    eng_tty empty --stop-node nodeB
    assert_rc_out 1 "$RC" "Enter alone cancels"
    assert_contains "$OUT" "Comment for the history" "the question is asked"
    assert_contains "$OUT" "Cancelled; nothing was changed" "message"
    assert_missing "$W/parametricSuite/stopped.nodes" "nothing was stopped"
    eng_tty right --stop-node nodeB
    assert_rc_out 0 "$RC" "a typed comment is accepted"
    wait "$BGPID"
    assert_contains "$(history_text)" "Comment: residuals are diverging" "the typed comment is in the history"
    eng --stop-node nodeB
    assert_rc_out 1 "$RC" "no terminal and no -W: refused (the suite has ended anyway)"
}

test_slow_stop_node_dry_run_changes_nothing() {
    ns_suite "6 6 3 3"
    sed -i "s/^M (.*/M (6 5 3 2);/" "$W/tags/alpha/system/paramDict"
    ns_bg -d -y
    ns_wait_for 90 "$T_ROOT/bg.out" "Launching alpha/c2" || t_fail "the suite did not start"
    eng --stop-node nodeB --terminate -W "just looking" -n
    assert_rc_out 0 "$RC" "dry run"
    assert_contains "$OUT" "Dry run; nothing was changed" "message"
    assert_missing "$W/parametricSuite/stopped.nodes" "no stop was recorded"
    eng --stop-node nodeX -W "typo"
    assert_rc_out 1 "$RC" "an unknown node"
    assert_contains "$OUT" "Unknown node(s): nodeX" "named"
    assert_contains "$OUT" "nodeA nodeB" "with the nodes that exist"
    wait "$BGPID"
    assert_eq "4" "$(count_archives "$W" alpha)" "the suite was not disturbed"
}
