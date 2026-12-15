#!/bin/bash
# -X / --terminate: stop one running case on purpose (it is not going to
# converge).  The case counts as finished, its files come back to the normal
# place, and the reason is stored and shown.

bg_run() {
    setsid "$ENGINE" "$W" "$@" >"$T_ROOT/bg.out" 2>&1 </dev/null &
    BGPID=$!
}

wait_for_files() {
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

# --- parsing (fast) --------------------------------------------------------

test_terminate_option_rules() {
    new_suite ok
    local out
    out=$(PARAMETRIC_PARSE_ONLY=1 "$ENGINE" "$W" -X c1 c2 -W "not converging" 2>&1); RC=$?
    assert_rc 0 "$RC" "-X with cases and a reason"
    out=$(PARAMETRIC_PARSE_ONLY=1 "$ENGINE" "$W" --terminate c1 --reason=diverged 2>&1); RC=$?
    assert_rc 0 "$RC" "long forms and --reason=value"
    "$ENGINE" "$W" -X 2>&1 </dev/null | grep -q "needs at least one running case"; assert_rc 0 "$?" "-X needs a case"
    out=$("$ENGINE" "$W" -W text 2>&1 </dev/null); RC=$?
    assert_rc 1 "$RC" "--reason alone is refused"
    assert_contains "$out" "--reason only applies to --terminate" "message"
    out=$("$ENGINE" "$W" -X c1 -x 2>&1 </dev/null); RC=$?
    assert_rc 1 "$RC" "two commands are refused"
    out=$("$ENGINE" "$W" -X c1 -a 2>&1 </dev/null); RC=$?
    assert_rc 1 "$RC" "run mode with -X is refused"
    out=$("$ENGINE" "$W" -X c1 -S 3 2>&1 </dev/null); RC=$?
    assert_rc 1 "$RC" "modifiers of other commands are refused"
    out=$("$ENGINE" "$W" -X c1 -W 2>&1 </dev/null); RC=$?
    assert_rc 1 "$RC" "-W without text"
}

test_terminate_refuses_cases_that_are_not_running() {
    new_suite ok
    eng -X c1 -W "x"
    assert_rc 1 "$RC" "a finished case"
    assert_contains "$OUT" "No such case" "no status of a running case exists"
    mkdir -p "$W/tags/alpha/parametricStatus"
    printf 'state=QUEUED\nstart=\nend=\nelapsed=\nrc=\nreason=\nnode=\n' > "$W/tags/alpha/parametricStatus/c1.status"
    eng -X c1 -W "x"
    assert_rc 1 "$RC" "a queued case"
    assert_contains "$OUT" "c1 is QUEUED; only a RUNNING case can be terminated" "message"
    printf 'state=DONE\nstart=1\nend=2\nelapsed=1\nrc=0\nreason=\nnode=n\n' > "$W/tags/alpha/parametricStatus/c1.status"
    eng -X c1 -W "x"
    assert_contains "$OUT" "already finished" "hint for finished cases"
}

test_terminate_needs_a_reason_without_a_terminal() {
    new_suite ok
    mkdir -p "$W/tags/alpha/parametricStatus"
    printf 'state=RUNNING\nstart=1\nend=\nelapsed=\nrc=\nreason=\nnode=n\n' > "$W/tags/alpha/parametricStatus/c1.status"
    eng -X c1
    assert_rc 1 "$RC" "no reason, no terminal"
    assert_contains "$OUT" "A reason is required" "message"
    eng -X c1 -W "   "
    assert_rc 1 "$RC" "blank reason cancels"
    assert_contains "$OUT" "Cancelled; nothing was stopped" "message"
}

test_terminate_dry_run_and_missing_solver() {
    new_suite ok
    mkdir -p "$W/tags/alpha/parametricStatus"
    printf 'state=RUNNING\nstart=1\nend=\nelapsed=\nrc=\nreason=\nnode=n\n' > "$W/tags/alpha/parametricStatus/c1.status"
    eng -X c1 -W "just checking" -n
    assert_rc 0 "$RC" "dry run"
    assert_contains "$OUT" "Dry run; nothing was stopped" "message"
    assert_contains "$OUT" "just checking" "the reason is shown"
    eng -X c1 -W "x"
    assert_rc 1 "$RC" "no solver process is registered"
    assert_contains "$OUT" "no solver is running" "message"
    assert_missing "$W/tags/alpha/parametricStatus/c1.terminate" "no note is left behind"
}

# --- the real thing (slow) ---------------------------------------------------

check_terminated_case() {
    # check_terminated_case <where the case ran> <reason fragment>
    assert_exists "$W/tags/alpha/parametricStudy/c1/TERMINATED.txt" "archive explains the termination"
    assert_file_contains "$W/tags/alpha/parametricStudy/c1/TERMINATED.txt" "Reason:      $2" "reason stored in the archive"
    assert_exists "$W/tags/alpha/parametricStudy/c1/0.5/partial" "files the solver had written are in the archive"
    assert_exists "$W/tags/alpha/parametricStudy/c1/processor0/0.5/U" "decomposed data is kept when it cannot be reconstructed"
    assert_file_contains "$W/tags/alpha/paramDatabase/paramTable.csv" "c1,alpha" "the case has a table row"
    assert_match "$(grep '^c1,' "$W/tags/alpha/paramDatabase/paramTable.csv")" ",DONE,terminated manually by [^,]*: $2," "state DONE and the reason are in the result table"
    # other cases are untouched
    assert_exists "$W/tags/alpha/parametricStudy/c2/1/result" "other cases ran normally"
    assert_missing "$W/tags/alpha/parametricStudy/c2/TERMINATED.txt" "and are not marked"
}

terminate_while_running() {
    # terminate_while_running <local|ssh> <how to give the reason>
    new_suite empty
    [ "$1" == ssh ] && make_distributed ssh
    [ "$1" == dist ] && make_distributed local
    export FAKE_SLEEP=12
    bg_run -d -y -T alpha
    local ready="$W/tags/alpha/parametricWork/c1/started.txt"
    [ "$1" == ssh ] && ready="$REMOTE_ROOT/jobs/*/*/*/case/parametricWork/c1/started.txt"
    [ "$1" == dist ] && ready="$W/parametricSuite/jobs/*/*/*/case/parametricWork/c1/started.txt"
    wait_for_files 60 "$ready" || t_fail "case c1 did not start"
    unset FAKE_SLEEP
    sleep 1
    eng -X c1 -W "residuals diverge after 200 iterations"
    TERM_OUT=$OUT TERM_RC=$RC
    wait "$BGPID"
    BG_RC=$?
    BG_OUT=$(cat "$T_ROOT/bg.out")
}

test_slow_terminate_local_case() {
    terminate_while_running local
    assert_rc 0 "$TERM_RC" "-X succeeds"
    assert_contains "$TERM_OUT" "Solver of alpha/c1 stopped" "reported"
    assert_contains "$TERM_OUT" "(file ABORT)" "says that the solver was asked, not killed"
    assert_rc 0 "$BG_RC" "the suite finishes normally: a terminated case is not a failure"
    assert_contains "$BG_OUT" "Completed alpha/c1" "reported as completed"
    assert_contains "$BG_OUT" "terminated manually by" "with the note"
    assert_contains "$BG_OUT" "residuals diverge after 200 iterations" "and the reason"
    check_terminated_case local "residuals diverge after 200 iterations"
    assert_eq 4 "$(list_archives "$W" alpha | wc -w | tr -d ' ')" "all four cases have an archive"
    assert_exists "$W/tags/alpha/paramDatabase/paramTable.csv" "the tag was finalized (no failed case)"
}

test_slow_terminate_case_on_a_node() {
    terminate_while_running ssh
    assert_rc 0 "$TERM_RC" "-X succeeds against the node"
    assert_contains "$TERM_OUT" "Asked the solver of alpha/c1 on fakenode" "names the node"
    assert_rc 0 "$BG_RC" "the suite finishes normally"
    assert_contains "$BG_OUT" "Completed alpha/c1" "completed"
    check_terminated_case ssh "residuals diverge after 200 iterations"
    assert_eq 0 "$(find "$REMOTE_ROOT/jobs" -name case 2>/dev/null | wc -l | tr -d ' ')" "the node's work folder was cleaned"
}

test_slow_terminate_case_of_the_local_scheduler_node() {
    terminate_while_running dist
    assert_rc 0 "$TERM_RC" "-X succeeds"
    assert_rc 0 "$BG_RC" "suite ok"
    check_terminated_case dist "residuals diverge after 200 iterations"
}

test_slow_terminate_uses_the_abort_file_not_a_signal() {
    # the solver gets no signal: it stops by itself when ABORT appears, and the
    # archive says so
    new_suite empty
    export FAKE_SLEEP=30
    bg_run -d -y -T alpha
    wait_for_files 60 "$W/tags/alpha/parametricWork/c1/started.txt" || t_fail "case c1 did not start"
    unset FAKE_SLEEP
    sleep 1
    eng -X c1 -W "stop through ABORT"
    assert_rc 0 "$RC" "-X"
    wait "$BGPID"
    assert_file_contains "$W/tags/alpha/parametricStudy/c1/TERMINATED.txt" "stopped on request through the file ABORT" "the archive records the way it stopped"
    assert_file_contains "$W/tags/alpha/parametricStudy/c1/TERMINATED.txt" "Solver exit: 0" "the solver ended normally (exit 0), it was not killed"
    assert_missing "$W/tags/alpha/parametricStudy/c1/ABORT" "the ABORT file is not left in the archive"
    assert_exists "$W/tags/alpha/parametricStudy/c1/0.5/partial" "the data it wrote is there"
}

test_slow_terminate_when_the_solver_ignores_abort() {
    # a controlDict without the ABORT trigger: nothing is killed, the user is told
    new_suite empty
    sed -i 's/^while \[ "\$n" -gt 0 \] \&\& \[ ! -f ABORT \]; do/while [ "$n" -gt 0 ]; do/' "$W/tags/alpha/Allrun"
    grep -q 'if \[ -f ABORT \]' "$W/tags/alpha/Allrun" && sed -i 's/^if \[ -f ABORT \]; then exit 0; fi//' "$W/tags/alpha/Allrun"
    echo 'terminateWait 2;' >> "$W/system/paramDict"
    export FAKE_SLEEP=8
    bg_run -d -y -T alpha
    wait_for_files 60 "$W/tags/alpha/parametricWork/c1/started.txt" || t_fail "case c1 did not start"
    unset FAKE_SLEEP
    sleep 1
    eng -X c1 -W "solver without ABORT trigger"
    assert_rc 0 "$RC" "-X does not fail"
    assert_contains "$OUT" "still running after 2s" "the user is told the solver did not stop"
    assert_contains "$OUT" "does not watch the file ABORT" "and why that may be"
    wait "$BGPID"
    assert_file_contains "$W/tags/alpha/parametricStudy/c1/TERMINATED.txt" "Reason:      solver without ABORT trigger" "when the solver ends the case is recorded as terminated"
}

test_terminate_wait_key_is_checked() {
    new_suite ok
    echo 'terminateWait soon;' >> "$W/system/paramDict"
    eng -X c1 -W x -n
    assert_rc 1 "$RC" "no running case here"
    echo 'terminateWordd 1;' >> "$W/system/paramDict"
    eng -k
    assert_contains "$OUT" "unknown key 'terminateWordd'" "typos next to the new key are caught"
}

test_slow_terminated_case_is_shown_and_not_rerun() {
    terminate_while_running local
    eng -c c1
    assert_match "$OUT" "State +DONE \(terminated manually\)" "-c shows the state"
    assert_match "$OUT" "Reason +terminated manually by .*: residuals diverge" "and the reason"
    eng -l
    assert_contains "$OUT" "1 terminated manually" "-l counts it"
    assert_match "$OUT" "alpha +yes +4 +4 +0" "it counts as done"
    eng -m
    assert_contains "$OUT" "(1 term)" "-m case groups mark it"
    eng -r -n
    assert_contains "$OUT" "Nothing to resume" "a terminated case is finished: resume leaves it alone"
    local top
    top=$(history_text)
    assert_contains "$top" "Case terminated manually" "history entry"
    assert_contains "$top" "Reason: residuals diverge after 200 iterations" "history keeps the reason"
    assert_contains "$top" "alpha/c1@local" "and the case"
    assert_contains "$top" "Command: allParametric" "and the command"
}

test_slow_terminate_asks_for_the_reason() {
    new_suite empty
    export FAKE_SLEEP=12
    bg_run -d -y -T alpha
    wait_for_files 60 "$W/tags/alpha/parametricWork/c1/started.txt" || t_fail "case c1 did not start"
    unset FAKE_SLEEP
    sleep 1
    eng_tty right -X c1
    assert_rc 0 "$RC" "prompted for the reason on a terminal"
    assert_contains "$OUT" "Reason for terminating" "the question is asked"
    wait "$BGPID"
    assert_file_contains "$W/tags/alpha/parametricStudy/c1/TERMINATED.txt" "Reason:      residuals are diverging" "the typed reason is stored"
}

test_slow_terminate_empty_reason_cancels() {
    new_suite empty
    export FAKE_SLEEP=8
    bg_run -d -y -T alpha
    wait_for_files 60 "$W/tags/alpha/parametricWork/c1/started.txt" || t_fail "case c1 did not start"
    unset FAKE_SLEEP
    sleep 1
    eng_tty empty -X c1
    assert_rc 1 "$RC" "Enter alone cancels"
    assert_contains "$OUT" "Cancelled; nothing was stopped" "message"
    wait "$BGPID"
    assert_missing "$W/tags/alpha/parametricStudy/c1/TERMINATED.txt" "c1 ran to the end"
    assert_exists "$W/tags/alpha/parametricStudy/c1/1/result" "normal result"
}

test_slow_terminate_two_cases_at_once() {
    new_suite empty
    export FAKE_SLEEP=12
    bg_run -d -y -T alpha
    wait_for_files 60 "$W/tags/alpha/parametricWork/c1/started.txt" "$W/tags/alpha/parametricWork/c2/started.txt" || t_fail "cases did not start"
    unset FAKE_SLEEP
    sleep 1
    eng -X c1 alpha/c2 -W "bad mesh"
    assert_rc 0 "$RC" "both stopped"
    wait "$BGPID"
    assert_file_contains "$W/tags/alpha/parametricStudy/c1/TERMINATED.txt" "Reason:      bad mesh" "c1"
    assert_file_contains "$W/tags/alpha/parametricStudy/c2/TERMINATED.txt" "Reason:      bad mesh" "c2"
    assert_missing "$W/tags/alpha/parametricStudy/c3/TERMINATED.txt" "c3 untouched"
    assert_contains "$(history_text)" "alpha/c1@local alpha/c2@local" "one history entry for both"
}

test_slow_terminate_plain_study() {
    new_suite single
    export FAKE_SLEEP=10
    setsid "$ENGINE" "$W" -d -y >"$T_ROOT/bg.out" 2>&1 </dev/null &
    local pid=$!
    wait_for_files 60 "$W/parametricWork/c1/started.txt" || t_fail "case c1 did not start"
    unset FAKE_SLEEP
    sleep 1
    eng -X c1 -W "plain study test"
    assert_rc 0 "$RC" "-X on a plain study"
    wait "$pid"
    assert_file_contains "$W/parametricStudy/c1/TERMINATED.txt" "Reason:      plain study test" "archived with the reason"
    assert_match "$(grep '^c1,' "$W/paramDatabase/paramTable.csv")" ",DONE,terminated manually" "table row"
}
