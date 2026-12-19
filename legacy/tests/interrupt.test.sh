#!/bin/bash
# Stopping a run (Ctrl-C / SIGTERM), recovering partial files from worker
# nodes, and distributed execution through the SSH path (ssh/scp/rsync are
# replaced by tests/bin doubles that run the "remote" command on this host).
#
# These tests start real scheduler runs and are slower; they are named
# test_slow_* so that tests/run_tests.sh -q skips them.

solver_processes() {
    # fake solver sleeping for this test's workspace
    pgrep -f "$T_ROOT" 2>/dev/null | grep -v "^$$\$" | wc -l | tr -d ' '
}

test_slow_local_interrupt_then_resume() {
    new_suite empty
    export FAKE_SLEEP=25
    interrupt_run INT "$W/tags/*/parametricWork/*/started.txt" "$T_ROOT/out.txt" "$W" -d -y
    unset FAKE_SLEEP

    assert_rc 130 "$IRC" "Ctrl-C ends the run with status 130"
    assert_contains "$OUT" "Interrupted; stopping active cases" "user is told"
    assert_contains "$OUT" "Stopped while running" "summary of stopped cases"
    assert_contains "$OUT" "Continue later with: allParametric -r" "tells how to continue"
    sleep 1
    assert_eq 0 "$(pgrep -f "$W" 2>/dev/null | wc -l | tr -d ' ')" "no worker or solver process is left"

    local status
    status=$(cat "$W"/tags/*/parametricStatus/*.status | grep -c 'state=FAILED')
    assert_match "$status" '^[1-9]' "stopped cases are marked FAILED"
    assert_match "$(cat "$W"/tags/*/parametricStatus/*.status)" "reason=interrupted by user" "reason says interrupted"
    assert_eq 0 "$(cat "$W"/tags/*/parametricStatus/*.status | grep -c 'state=RUNNING')" "no stale RUNNING status"
    assert_exists "$W/tags/alpha/parametricWork" "workspaces are kept"

    local top
    top=$(history_top)
    assert_contains "$top" "Suite run interrupted" "history entry"
    assert_match "$top" "Started: 20[0-9][0-9]-" "the interrupted run records when it started"
    assert_match "$top" "Elapsed: [0-9]{2}:[0-9]{2}:[0-9]{2}" "and how long it ran"
    assert_contains "$top" "Stopped while running:" "history lists the stopped cases"
    assert_contains "$top" "Resume with: allParametric -r" "history says how to continue"

    # -r (resume) finishes everything
    eng -r -y
    assert_rc 0 "$RC" "resume after the stop"
    assert_eq 12 "$(find "$W/tags" -path '*/parametricStudy/c*' -maxdepth 3 -type d | wc -l | tr -d ' ')" "all 12 cases exist"
    eng -r -n
    assert_contains "$OUT" "Nothing to resume" "nothing left to do"
    eng -l
    assert_match "$OUT" "alpha +yes +4 +4 +0" "alpha complete"
    assert_match "$OUT" "gamma +yes +4 +4 +0" "gamma complete"
}

test_slow_sigterm_behaves_like_ctrl_c() {
    new_suite empty
    export FAKE_SLEEP=25
    interrupt_run TERM "$W/tags/*/parametricWork/*/started.txt" "$T_ROOT/out.txt" "$W" -d -y
    unset FAKE_SLEEP
    assert_rc 130 "$IRC" "SIGTERM ends the run with status 130"
    assert_contains "$OUT" "Interrupted; stopping active cases" "message"
}

test_slow_distributed_local_interrupt_recovers_partial() {
    new_suite empty
    make_distributed local
    export FAKE_SLEEP=25
    interrupt_run INT "$W/parametricSuite/jobs/*/*/*/case/parametricWork/*/started.txt" "$T_ROOT/out.txt" "$W" -d -y
    unset FAKE_SLEEP

    assert_rc 130 "$IRC" "interrupted distributed run"
    assert_contains "$OUT" "Recovering" "recovery is announced"
    assert_match "$OUT" "Recovered (alpha|beta|gamma)/c[0-9]+ from localnode" "recovery is reported per case"
    local recovered
    recovered=$(find "$W/tags" -path '*/parametricWork/c*/started.txt' | wc -l | tr -d ' ')
    assert_match "$recovered" '^[1-9]' "partial workspaces were copied back"
    assert_match "$(find "$W/tags" -path '*/parametricWork/c*/0.5/partial' | head -1)" "partial" "time directories came back"
    assert_eq 0 "$(find "$W/parametricSuite/jobs" -name case 2>/dev/null | wc -l | tr -d ' ')" "local job folders were removed after recovery"
    assert_contains "$(history_top)" "Recovered from nodes:" "history records the recovery"
    assert_not_contains "$(history_top)" "Recovered from nodes: nothing" "history shows real paths"
}

test_slow_ssh_distributed_run() {
    new_suite empty
    make_distributed ssh
    sed -i 's/^M (.*/M (1 99);/' "$W/tags/beta/system/paramDict"
    eng -d -y -T alpha beta
    assert_rc 1 "$RC" "beta has failing cases (M=99): exit 1"
    assert_contains "$OUT" "Completed alpha/c1" "alpha cases completed through the ssh path"
    assert_contains "$OUT" "on fakenode" "the case ran on the remote node"
    assert_exists "$W/tags/alpha/parametricStudy/c1/1/result" "results were pulled back"
    assert_exists "$W/tags/alpha/paramDatabase/paramTable.csv" "alpha finalized"
    assert_contains "$OUT" "Failed beta/" "failures reported"
    # a failed remote case is archived locally like a local failure
    local failedArchives
    failedArchives=$(find "$W/tags/beta/parametricStudy" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' ')
    assert_match "$failedArchives" '^[1-9]' "failed remote cases are pulled back too"
    assert_eq 0 "$(find "$REMOTE_ROOT/jobs" -name case 2>/dev/null | wc -l | tr -d ' ')" "remote job folders are removed at the end"
}

test_slow_ssh_interrupt_recovers_files() {
    new_suite empty
    make_distributed ssh
    export FAKE_SLEEP=25
    interrupt_run INT "$REMOTE_ROOT/jobs/*/*/*/case/parametricWork/*/started.txt" "$T_ROOT/out.txt" "$W" -d -y -T alpha
    unset FAKE_SLEEP

    assert_rc 130 "$IRC" "interrupted ssh run"
    assert_match "$OUT" "Recovered alpha/c[0-9]+ from fakenode" "recovery from the node"
    assert_match "$(find "$W/tags/alpha/parametricWork" -name started.txt | wc -l | tr -d ' ')" '^[1-9]' "files are on the master"
    assert_match "$(find "$W/tags/alpha/parametricWork" -path '*0.5/partial' | wc -l | tr -d ' ')" '^[1-9]' "time directories are on the master"
    assert_exists "$W/tags/alpha/parametricLogs" "logs recovered"
    assert_eq 0 "$(find "$REMOTE_ROOT" -mindepth 1 -maxdepth 2 -name 'jobs' 2>/dev/null | wc -l | tr -d ' ')" "the node's work area was cleaned after recovery"
    assert_match "$(cat "$W"/tags/alpha/parametricStatus/*.status)" "interrupted by user; partial files in tags/alpha/parametricWork/" "status points at the recovered folder"

    # resume the stopped cases through the same node
    eng -r -y -T alpha
    assert_rc 0 "$RC" "resume after an ssh stop"
    assert_eq 4 "$(find "$W/tags/alpha/parametricStudy" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' ')" "alpha complete"
}

test_slow_ssh_node_down_fails_fast() {
    new_suite empty
    make_distributed ssh
    FAKE_SSH_DOWN=fakenode eng -d -y -T alpha
    OUT=$(FAKE_SSH_DOWN=fakenode "$ENGINE" "$W" -d -y -T alpha 2>&1 </dev/null); RC=$?
    assert_rc 1 "$RC" "unreachable node stops the run"
    assert_contains "$OUT" "cannot connect" "message names the problem"
}

test_slow_run_failure_exit_code_and_message() {
    new_suite empty
    sed -i 's/^M (.*/M (99 2);/' "$W/tags/beta/system/paramDict"
    eng -d -y -T beta
    assert_rc 1 "$RC" "failing cases give exit status 1"
    assert_contains "$OUT" "Failed beta/c1" "failure message"
    assert_exists "$W/tags/beta/paramDatabase/paramTable.csv" "the database is written although cases failed"
    assert_match "$(grep '^c1,' "$W/tags/beta/paramDatabase/paramTable.csv")" ",FAILED," "failed cases are FAILED rows"
    assert_not_contains "$OUT" "[y/N]" "nothing is asked"
    assert_contains "$(history_top)" "Suite run completed with failures" "history says so"
    assert_contains "$(history_top)" "Failed cases:" "history lists the failed cases"
    assert_contains "$(history_top)" "beta/c1" "history names the failed case"
}

# "-c" on the master for a case that runs on another node shows the details
# and the node's live log.
case_view_while_running() {
    local kind=$1
    new_suite empty
    make_distributed "$kind"
    export FAKE_SLEEP=40
    setsid "$ENGINE" "$W" -d -y -T alpha >"$T_ROOT/run.out" 2>&1 </dev/null &
    local pid=$!
    local n=0
    until ls "$W"/parametricSuite/running/alpha.c1 >/dev/null 2>&1 && \
          ls "$W"/parametricSuite/jobs/*/*/*/case/parametricWork/c1/parametricLogs/log.Allrun.c1 \
             "$REMOTE_ROOT"/jobs/*/*/*/case/parametricWork/c1/parametricLogs/log.Allrun.c1 >/dev/null 2>&1; do
        sleep 0.5; n=$((n + 1)); [ "$n" -gt 80 ] && break
    done
    unset FAKE_SLEEP
    eng -c c1
    local viewRc=$RC viewOut=$OUT
    kill -TERM "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
    OUT=$viewOut
    assert_rc 0 "$viewRc" "-c on a running remote case"
    assert_contains "$OUT" "running on $2" "says where it runs"
    assert_match "$OUT" "State +RUNNING" "state"
    assert_match "$OUT" "Node +$2" "node"
    assert_contains "$OUT" "comment-alpha" "tag comment shown"
    assert_contains "$OUT" "PARAMETERS" "parameter values shown"
    assert_contains "$OUT" "solver iteration 1 residual 1e-3" "the node's log is shown"
    assert_contains "$OUT" "on $2" "log heading names the node"
}

test_slow_case_view_remote_ssh() {
    case_view_while_running ssh fakenode
}

test_slow_case_view_local_node() {
    case_view_while_running local localnode
}
