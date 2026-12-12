#!/bin/bash
# Sudden power loss: of the master (kill -9: no trap, no cleanup, the workers on
# the nodes keep running) and of a slave node (it vanishes, its processes die).
# Also: the files of a stopped case end up on the master, and a renumbering
# that is cut half way is rolled back.

bg_run() {
    # bg_run <args...> : start the engine detached; sets BGPID
    setsid "$ENGINE" "$W" "$@" >"$T_ROOT/bg.out" 2>&1 </dev/null &
    BGPID=$!
}

wait_for_files() {
    # wait_for_files <timeout s> <glob>...   (all globs must match)
    local limit=$1 g ok n=0
    shift
    while :; do
        ok=1
        for g in "$@"; do ls $g >/dev/null 2>&1 || ok=0; done
        [ "$ok" -eq 1 ] && return 0
        sleep 0.5; n=$((n + 1))
        [ "$n" -gt $((limit * 2)) ] && return 1
    done
}

nodes_alive() {
    pgrep -f "$T_ROOT" 2>/dev/null | grep -vx "$$" | wc -l | tr -d ' '
}

# ---------------- renumbering cut by a power loss ----------------

renumber_cut_after() {
    new_suite ok
    local before after
    before=$(cd "$W" && find . -not -path './parametricSuite/*' -not -name parametricHistory.txt | sort | md5sum)
    ( PARAMETRIC_TEST_CRASH_AFTER=$1 "$ENGINE" "$W" --renumber-tags beta -S 20 -y >/dev/null 2>&1 </dev/null ) 2>/dev/null
    assert_rc 137 "$?" "the renumbering was killed after $1 step(s)"
    assert_exists "$W/parametricSuite/renumber.journal" "journal left behind"

    eng -l
    assert_contains "$OUT" "renumbering was interrupted" "a read-only command warns"

    eng -r -n
    assert_rc 0 "$RC" "the next lock-taking command succeeds"
    assert_contains "$OUT" "rolling it back" "announces the repair"
    assert_contains "$OUT" "rolled back" "repair done"
    assert_missing "$W/parametricSuite/renumber.journal" "journal removed"
    assert_eq "c5 c6 c7 c8" "$(list_archives "$W" beta)" "archives are back under their old names"
    local rows
    rows=$(tail -n +2 "$W/tags/beta/paramDatabase/paramTable.csv" | cut -d, -f1 | tr '\n' ' ')
    assert_eq "c5 c6 c7 c8 " "$rows" "table rows are back"
    after=$(cd "$W" && find . -not -path './parametricSuite/*' -not -name parametricHistory.txt | sort | md5sum)
    assert_eq "$before" "$after" "the tree is exactly as before the renumbering"
    assert_contains "$(history_top)" "Interrupted renumbering rolled back" "history entry"

    # and the renumbering can simply be run again
    eng --renumber-tags beta -S 20 -y
    assert_rc 0 "$RC" "renumbering works afterwards"
    assert_eq "c20 c21 c22 c23" "$(list_archives "$W" beta)" "renamed"
}

test_power_cut_during_renumber_before_first_rename() { renumber_cut_after 0; }
test_power_cut_during_renumber_phase_one()           { renumber_cut_after 2; }
test_power_cut_during_renumber_phase_two()           { renumber_cut_after 5; }
test_power_cut_during_renumber_last_step()           { renumber_cut_after 7; }

test_power_cut_during_range_renumber() {
    new_suite ok
    ( PARAMETRIC_TEST_CRASH_AFTER=3 "$ENGINE" "$W" -N 5-12 -t alpha -y >/dev/null 2>&1 </dev/null ) 2>/dev/null
    assert_rc 137 "$?" "killed"
    eng -r -n
    assert_contains "$OUT" "rolled back" "repaired"
    # the tag deletion already happened (it cannot be undone); the case names
    # of the kept cases are back to c5..c12
    assert_eq "c5 c6 c7 c8" "$(list_archives "$W" beta)" "beta names restored"
    assert_eq "c9 c10 c11 c12" "$(list_archives "$W" gamma)" "gamma names restored"
}

# ---------------- master power cut ----------------

master_power_cut() {
    # master_power_cut <local|ssh> <fake solver seconds>
    new_suite empty
    make_distributed "$1"
    export FAKE_SLEEP=$2
    bg_run -d -y -T alpha
    local running="$REMOTE_ROOT/jobs/*/*/*/case/parametricWork/*/started.txt"
    [ "$1" == local ] && running="$W/parametricSuite/jobs/*/*/*/case/parametricWork/*/started.txt"
    wait_for_files 60 "$running" "$W/parametricSuite/running/alpha.c4" || t_fail "jobs did not start"
    kill -9 "$BGPID"          # the power cut: nothing is cleaned up
    wait "$BGPID" 2>/dev/null
    unset FAKE_SLEEP
}

test_slow_master_power_cut_leaves_state_and_live_workers() {
    master_power_cut ssh 40
    assert_match "$(nodes_alive)" '^[1-9]' "workers on the node keep running"
    assert_match "$(cat "$W"/tags/alpha/parametricStatus/*.status)" "state=RUNNING" "status files are stale RUNNING"
    assert_eq 4 "$(ls "$W/parametricSuite/running" | wc -l | tr -d ' ')" "the master remembers where the 4 jobs run"
    assert_missing "$W/tags/alpha/paramDatabase/paramTable.csv" "nothing was finalized"
    # the lock died with the master: another command can take it at once
    eng -l
    assert_rc 0 "$RC" "status works"
    pkill -9 -f "$T_ROOT" 2>/dev/null
}

test_slow_resume_after_master_power_cut_running_jobs() {
    master_power_cut ssh 40
    eng -r -y -T alpha
    assert_rc 0 "$RC" "resume after the power cut"
    assert_not_contains "$OUT" "Another suite operation is running" "the dead master's lock is not held"
    assert_contains "$OUT" "Recovering alpha/c" "partial files are pulled from the node"
    assert_match "$OUT" "Recovered alpha/c[0-9]+ from fakenode" "per case"
    assert_eq 0 "$(nodes_alive)" "orphaned workers and solver processes are stopped"
    assert_eq 4 "$(list_archives "$W" alpha | wc -w | tr -d ' ')" "all four cases completed"
    eng -r -n
    assert_contains "$OUT" "Nothing to resume" "nothing left"
    # the partial files of the lost run were kept, not deleted
    assert_match "$(ls "$W/tags/alpha/parametricRecovered" 2>/dev/null | wc -l | tr -d ' ')" '^[1-9]' "partial files kept under parametricRecovered/"
    assert_match "$(find "$W/tags/alpha/parametricRecovered" -name started.txt | wc -l | tr -d ' ')" '^[1-9]' "with the case files inside"
    assert_eq 0 "$(find "$REMOTE_ROOT/jobs" -name case 2>/dev/null | wc -l | tr -d ' ')" "the node's work folders are gone"
    local top
    top=$(history_text)
    assert_contains "$top" "master was lost" "history records the recovery"
}

test_slow_resume_after_master_power_cut_jobs_finished_meanwhile() {
    master_power_cut ssh 5
    sleep 9                                     # the nodes finish while the master is down
    assert_eq 0 "$(nodes_alive)" "jobs have finished"
    eng -r -y -T alpha
    assert_rc 0 "$RC" "resume"
    assert_match "$OUT" "Recovered finished case alpha/c[0-9]+ from fakenode" "finished results are pulled, not recomputed"
    assert_not_contains "$OUT" "Launching alpha/" "no case is run again"
    assert_eq 4 "$(list_archives "$W" alpha | wc -w | tr -d ' ')" "all four archived"
    assert_exists "$W/tags/alpha/paramDatabase/paramTable.csv" "the tag database was written"
    assert_file_contains "$W/tags/alpha/paramDatabase/paramTable.csv" "c4,alpha" "all rows present"
}

test_slow_master_power_cut_local_workers_do_not_hold_the_lock() {
    master_power_cut local 40
    # the workers are still alive; they must not keep the dead master's lock
    assert_match "$(nodes_alive)" '^[1-9]' "local workers are alive"
    eng -r -y -T alpha
    assert_rc 0 "$RC" "resume works while orphaned local workers existed"
    assert_not_contains "$OUT" "Another suite operation is running" "no stale lock"
    assert_eq 4 "$(list_archives "$W" alpha | wc -w | tr -d ' ')" "completed"
    assert_eq 0 "$(nodes_alive)" "no orphans remain"
}

test_slow_new_run_after_master_power_cut_stops_orphans() {
    master_power_cut ssh 40
    eng -d -y -T alpha
    assert_rc 0 "$RC" "a fresh -d run after the power cut"
    assert_eq 0 "$(nodes_alive)" "orphans were stopped first"
    assert_eq 4 "$(list_archives "$W" alpha | wc -w | tr -d ' ')" "run completed"
}

# ---------------- slave power cut ----------------

test_slow_slave_power_cut_then_resume() {
    new_suite empty
    sed -i 's/^distributed .*/distributed true;/' "$W/system/paramDict"
    echo 'nodesFile system/nodes.conf;' >> "$W/system/paramDict"
    printf 'nodeA ssh 1 auto %s\nnodeB ssh 2 auto %s\n' "$T_ROOT/remoteA" "$T_ROOT/remoteB" > "$W/system/nodes.conf"
    export PATH="$TESTS_DIR/bin:$PATH"
    export FAKE_SSH_DOWN_FILE="$T_ROOT/down"
    export FAKE_SLEEP=14
    bg_run -d -y -T alpha
    wait_for_files 60 "$T_ROOT/remoteA/jobs/*/*/*/case/parametricWork/*/started.txt" \
                      "$T_ROOT/remoteB/jobs/*/*/*/case/parametricWork/*/started.txt" || t_fail "both nodes should run jobs"

    # node A loses power: unreachable, its processes die, its disk content is lost
    echo nodeA > "$T_ROOT/down"
    pkill -9 -f "$T_ROOT/remoteA" 2>/dev/null
    rm -rf "$T_ROOT/remoteA"
    wait "$BGPID"
    local rc=$?
    unset FAKE_SLEEP
    OUT=$(cat "$T_ROOT/bg.out")

    assert_rc 1 "$rc" "the run ends with failures"
    assert_contains "$OUT" "node unreachable" "the lost node is reported"
    assert_match "$(cat "$W"/tags/alpha/parametricStatus/*.status)" "reason=node unreachable" "its cases are FAILED: node unreachable"
    assert_match "$(cat "$W"/tags/alpha/parametricStatus/*.status)" "state=DONE" "the cases on the healthy node finished"
    assert_match "$OUT" "Completed alpha/c[0-9]+ .* on nodeB" "node B kept working"

    # node A comes back (empty disk); resume reruns only what was lost
    rm -f "$T_ROOT/down"
    eng -r -n
    assert_match "$OUT" "FAILED .*rerun" "lost cases are rerun"
    assert_match "$OUT" "DONE .*finalize" "finished cases are only finalized"
    eng -r -y -T alpha
    assert_rc 0 "$RC" "resume completes"
    assert_eq 4 "$(list_archives "$W" alpha | wc -w | tr -d ' ')" "all four cases archived"
    assert_exists "$W/tags/alpha/paramDatabase/paramTable.csv" "database written"
}

# ---------------- files of a stopped case end up on the master ----------------

test_slow_stopped_case_files_are_kept_after_resume() {
    new_suite empty
    make_distributed ssh
    export FAKE_SLEEP=30
    interrupt_run INT "$REMOTE_ROOT/jobs/*/*/*/case/parametricWork/*/started.txt" "$T_ROOT/out.txt" "$W" -d -y -T alpha
    unset FAKE_SLEEP
    assert_rc 130 "$IRC" "stopped"
    assert_match "$(find "$W/tags/alpha/parametricWork" -name started.txt | wc -l | tr -d ' ')" '^[1-9]' "files are on the master, in tags/alpha/parametricWork/<case>"
    eng -r -y -T alpha
    assert_rc 0 "$RC" "resume"
    assert_match "$(find "$W/tags/alpha/parametricRecovered" -name started.txt | wc -l | tr -d ' ')" '^[1-9]' "the recovered files were moved to parametricRecovered/, not deleted"
    assert_eq 4 "$(list_archives "$W" alpha | wc -w | tr -d ' ')" "all cases finished"
    # -x removes them
    eng -x -y -T alpha
    assert_missing "$W/tags/alpha/parametricRecovered" "cleaned with -x"
}
