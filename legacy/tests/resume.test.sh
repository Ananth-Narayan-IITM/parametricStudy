#!/bin/bash
# --resume / -r (rerun every unfinished case) and -R (rerun named cases).
#
# Regression: in the old --rerun-unfinished, only the first finished case was
# ever reported because the "tag|case" maps were not associative arrays, and
# DONE cases whose tag database had not been written were rerun needlessly.

# Make the failing cases succeed: the caseMatrix holds the values that were
# run, so the user "fixes" the data by editing the matrix.
fix_matrix() {
    sed -i 's/^c5,99,/c5,1,/; s/^c6,99,/c6,1,/' "$W/tags/beta/paramDatabase/caseMatrix.csv"
}

test_failed_fixture_shape() {
    new_suite failed
    assert_eq "c5 c6 c7 c8" "$(list_archives "$W" beta)" "beta archives exist (failed ones too)"
    # the failed tag is written like any other, nothing was asked
    assert_exists "$W/tags/beta/paramDatabase/paramTable.csv" "beta's database was written although two cases failed"
    assert_match "$(grep '^c5,' "$W/tags/beta/paramDatabase/paramTable.csv")" ",FAILED," "c5 is a FAILED row"
    assert_match "$(grep '^c7,' "$W/tags/beta/paramDatabase/paramTable.csv")" ",DONE," "c7 is a DONE row"
}

test_resume_dry_run_classifies() {
    new_suite failed
    eng -r -n
    assert_rc 0 "$RC" "dry run"
    assert_contains "$OUT" "Unfinished cases" "table shown"
    assert_match "$OUT" "c5 +5 +FAILED +yes +yes +yes +rerun" "c5 is rerun"
    assert_match "$OUT" "c6 +6 +FAILED +yes +yes +yes +rerun" "c6 is rerun"
    assert_not_contains "$OUT" "c7 " "finished cases are not listed"
    assert_match "$OUT" "To rerun +2" "two reruns"
    assert_match "$OUT" "Finalize only +0" "nothing waits for a database"
    assert_contains "$OUT" "Dry run; no cases were rerun" "message"
    assert_match "$(grep '^c5,' "$W/tags/beta/paramDatabase/paramTable.csv")" ",FAILED," "dry run changed nothing"
    assert_not_contains "$OUT" "alpha" "finished tags are not listed"
}

# A run that was stopped (Ctrl-C, power cut) leaves finished cases without a
# database row: they are finalized, not rerun.
make_finalize_only() {
    new_suite ok
    rm -rf "$W/tags/beta/paramDatabase/paramTable.csv"
    mkdir -p "$W/tags/beta/parametricStatus"
    local c
    for c in c5 c6 c7 c8; do
        printf 'state=DONE\nstart=1\nend=2\nelapsed=1\nrc=0\nreason=\nnode=n\n' > "$W/tags/beta/parametricStatus/$c.status"
    done
}

test_resume_finalizes_finished_cases_without_rerun() {
    make_finalize_only
    eng -r -n
    assert_match "$OUT" "c7 +7 +DONE +yes +no +yes +finalize" "c7 only needs finalizing"
    assert_match "$OUT" "Finalize only +4" "four finalize-only"
    eng -r -y
    assert_rc 0 "$RC" "resume"
    assert_not_contains "$OUT" "Launching" "no case was started"
    assert_exists "$W/tags/beta/paramDatabase/paramTable.csv" "the database was written"
    assert_file_contains "$W/tags/beta/paramDatabase/paramTable.csv" "c8,beta" "all rows present"
    assert_contains "$(history_top)" "Finalized only: 4" "history"
}

test_resume_reports_every_case_regression() {
    new_suite failed
    fix_matrix
    eng -r -y
    assert_rc 0 "$RC" "resume succeeds once the data is fixed"
    assert_contains "$OUT" "Completed beta/c5" "c5 reported"
    assert_contains "$OUT" "Completed beta/c6" "c6 reported (was swallowed by the old bug)"
    assert_not_contains "$OUT" "syntax error" "no shell arithmetic errors"
    assert_not_contains "$OUT" "bad array subscript" "no array errors"
    assert_contains "$OUT" "Finalized tag beta" "the tag database was written"
    assert_eq 2 "$(printf '%s\n' "$OUT" | grep -c 'Launching beta/')" "only the two failed cases were launched"
    assert_not_contains "$OUT" "Launching beta/c7" "finished c7 was NOT rerun"
    assert_not_contains "$OUT" "Launching beta/c8" "finished c8 was NOT rerun"
}

test_resume_final_state() {
    new_suite failed
    fix_matrix
    eng -r -y
    local rows
    rows=$(tail -n +2 "$W/tags/beta/paramDatabase/paramTable.csv" | cut -d, -f1,19 | tr '\n' ' ')
    assert_contains "$rows" "c5,DONE" "c5 DONE in the table"
    assert_contains "$rows" "c6,DONE" "c6 DONE in the table"
    assert_contains "$rows" "c7,DONE" "c7 DONE in the table"
    assert_contains "$rows" "c8,DONE" "c8 DONE in the table"
    assert_file_contains "$W/tags/beta/parametricStudy/c5/1/result" "M=1" "c5 reran with the corrected value"
    assert_file_contains "$W/parametricSuite/summary.csv" "beta,4,4,0,DONE" "summary shows beta DONE"
    eng -r -n
    assert_contains "$OUT" "Nothing to resume" "nothing left"
    eng -l
    assert_contains "$OUT" "beta             yes    4     4     0      0       0" "status table"
}

test_resume_replaces_stale_files() {
    new_suite failed
    fix_matrix
    echo stale > "$W/tags/beta/parametricStudy/c5/stale-file"
    mkdir -p "$W/tags/beta/parametricWork/c5"
    echo stale > "$W/tags/beta/parametricWork/c5/old"
    eng -r -y
    assert_missing "$W/tags/beta/parametricStudy/c5/stale-file" "stale archive content removed before the rerun"
    assert_missing "$W/tags/beta/parametricWork/c5" "stale workspace removed"
}

test_resume_still_failing_returns_error() {
    new_suite failed
    eng -r -y
    assert_rc 1 "$RC" "the cases still fail: exit 1"
    assert_contains "$OUT" "Failed beta/c5" "failure reported"
    assert_contains "$OUT" "Failed beta/c6" "second failure reported"
    assert_not_contains "$OUT" "[y/N]" "nothing is asked"
    assert_match "$(grep '^c5,' "$W/tags/beta/paramDatabase/paramTable.csv")" ",FAILED," "the tag database is written with the FAILED rows"
    assert_contains "$(history_top)" "Resume completed with failures" "history says so"
    assert_contains "$(history_top)" "beta/c5" "history names the failed cases"
}

test_resume_tag_filter() {
    new_suite failed
    eng -r -T alpha -n
    assert_rc 0 "$RC" "alpha only"
    assert_contains "$OUT" "Nothing to resume" "alpha is complete"
    eng -r -T beta -n
    assert_match "$OUT" "To rerun +2" "beta has work"
    eng -r -T nosuch -n
    assert_rc 1 "$RC" "unknown tag filter"
    assert_contains "$OUT" "None of the requested tags" "message"
}

test_resume_needs_confirmation() {
    new_suite failed
    eng -r
    assert_rc 1 "$RC" "no -y and no terminal"
    assert_contains "$OUT" "needs confirmation" "message"
    assert_match "$(grep '^c5,' "$W/tags/beta/paramDatabase/paramTable.csv")" ",FAILED," "nothing changed"
}

test_resume_nothing_to_do() {
    new_suite ok
    eng -r -y
    assert_rc 0 "$RC" "nothing to do is success"
    assert_contains "$OUT" "Nothing to resume" "message"
}

test_resume_missing_matrix_blocks() {
    new_suite failed
    rm -f "$W/tags/beta/paramDatabase/caseMatrix.csv"
    eng -r -n
    assert_contains "$OUT" "missing case matrix" "warns"
    assert_contains "$OUT" "blocked" "marks the cases blocked"
    eng -r -y
    assert_rc 1 "$RC" "cannot run anything"
    assert_contains "$OUT" "No unfinished case can be rerun" "message"
}

test_resume_history() {
    new_suite failed
    fix_matrix
    eng -r -y
    local top
    top=$(history_top)
    assert_contains "$top" "Resume completed" "title"
    assert_contains "$top" "Command: allParametric" "command recorded"
    assert_contains "$top" "Cases rerun: 2" "rerun count"
    assert_contains "$top" "Finalized only: 0" "finalize-only count"
    assert_contains "$top" "Tag beta: 4 done, 0 failed" "per-tag result"
    assert_file_contains "$W/parametricHistory.txt" "Resume started" "started entry exists"
    assert_file_contains "$W/parametricHistory.txt" "Cases to rerun (2): beta/c5 beta/c6" "started entry lists the cases"
}

test_resume_merged_suite() {
    new_suite failed
    fix_matrix
    sed -i 's/^tagMerge .*/tagMerge true;/' "$W/system/paramDict"
    eng -r -y
    assert_rc 0 "$RC" "resume with tagMerge true"
    assert_exists "$W/parametricStudy/c5" "merged into the main tree"
    assert_exists "$W/parametricStudy/c1" "other tags merged too"
}

test_resume_stale_running_status() {
    # A killed master leaves RUNNING status files behind.
    new_suite ok
    mkdir -p "$W/tags/alpha/parametricStatus"
    printf 'state=RUNNING\nstart=1\nend=\nelapsed=\nrc=\nreason=\nnode=x\n' > "$W/tags/alpha/parametricStatus/c2.status"
    eng -r -n
    assert_match "$OUT" "c2 +2 +RUNNING" "stale RUNNING case is unfinished"
    eng -r -y
    assert_rc 0 "$RC" "resume"
    assert_contains "$OUT" "Completed alpha/c2" "the stale case is rerun"
}

# ---------------- -R (named cases) ----------------

test_rerun_named_case() {
    new_suite ok
    echo stale > "$W/tags/alpha/parametricStudy/c2/stale"
    eng -R c2 -y
    assert_rc 0 "$RC" "-R c2"
    assert_missing "$W/tags/alpha/parametricStudy/c2/stale" "old files replaced"
    assert_exists "$W/tags/alpha/parametricStudy/c2/1/result" "case ran again"
    assert_contains "$(history_text)" "Rerun completed" "history records the rerun"
}

test_rerun_by_tag_slash_case() {
    new_suite ok
    eng -R alpha/c3 -y
    assert_rc 0 "$RC" "tag/case syntax"
    eng -R c3 beta/c6 -y
    assert_rc 0 "$RC" "mixed forms"
}

test_rerun_unknown_case() {
    new_suite ok
    eng -R c99 -y
    assert_rc 1 "$RC" "unknown case"
    assert_contains "$OUT" "Case not found or ambiguous: c99" "message"
}

test_rerun_dry_run_validates() {
    new_suite ok
    eng -R c2 c99 -n
    # dry run resolves names like a real run; unknown names are rejected
    assert_rc 1 "$RC" "unknown name rejected in a dry run too"
}

# ---------------- single (untagged) study ----------------

test_single_resume_nothing() {
    new_suite single
    eng -r -n
    assert_rc 0 "$RC" "single study resume dry run"
    assert_contains "$OUT" "Nothing to resume" "all done"
}

test_single_resume_after_failure() {
    new_suite single
    # c2 failed and was not recorded as DONE
    local table="$W/paramDatabase/paramTable.csv"
    sed -i 's/^\(c2,.*\),DONE,/\1,FAILED,/' "$table"
    rm -rf "$W/parametricStudy/c3"
    eng -r -n
    assert_rc 0 "$RC" "plan"
    assert_contains "$OUT" "c2" "failed case listed"
    assert_contains "$OUT" "c3" "case without an archive listed"
    assert_match "$OUT" "To rerun +2" "two cases"
    eng -r -y
    assert_rc 0 "$RC" "single study resume"
    assert_exists "$W/parametricStudy/c3/1/result" "c3 ran again"
    assert_contains "$OUT" "Resume complete" "finished"
    assert_file_contains "$W/paramDatabase/paramTable.csv" "c3," "table rebuilt"
}

test_single_resume_needs_matrix() {
    new_suite single
    rm -rf "$W/paramDatabase"
    eng -r -y
    assert_rc 1 "$RC" "no matrix, nothing to resume"
    assert_contains "$OUT" "caseMatrix.csv" "message"
}
