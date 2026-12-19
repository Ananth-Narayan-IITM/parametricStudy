#!/bin/bash
# Run modes (-b -d -a), tag filter (-T), -R, and plain (untagged) studies.
# These start real (fake-solver) runs, so they are marked slow.

# New value lists for one tag so that a later partial run does not repeat the
# values of the other tags (that case is asked about; see params.test.sh).
retune() {
    sed -i "s/^M (.*/M ($2);/" "$W/tags/$1/system/paramDict"
}

test_slow_suite_modes() {
    new_suite empty
    eng -d -y
    assert_rc 0 "$RC" "-d on an empty suite"
    assert_eq "c1 c2 c3 c4" "$(list_archives "$W" alpha)" "alpha c1-c4"
    assert_eq "c5 c6 c7 c8" "$(list_archives "$W" beta)" "beta c5-c8"
    assert_eq "c9 c10 c11 c12" "$(list_archives "$W" gamma)" "gamma c9-c12"

    # -a keeps results and continues numbering
    retune alpha "3 4"
    eng -a -y -T alpha
    assert_rc 0 "$RC" "-a -T alpha"
    assert_eq "c1 c2 c3 c4 c13 c14 c15 c16" "$(list_archives "$W" alpha)" "alpha gained c13-c16"
    assert_eq "c5 c6 c7 c8" "$(list_archives "$W" beta)" "beta untouched by -T alpha"

    # -b (default) moves old results into [backupN] folders
    retune beta "5 6"
    eng -b -y -T beta
    assert_rc 0 "$RC" "-b -T beta"
    assert_exists "$W/tags/beta/[backup1]parametricStudy" "backup folder created"
    assert_eq 4 "$(list_archives "$W" beta | wc -w | tr -d ' ')" "beta has a fresh set"
    retune beta "7 8"
    eng -y -T beta
    assert_exists "$W/tags/beta/[backup2]parametricStudy" "default mode is --backup (second backup)"

    # -d removes results and backups, numbering restarts
    retune gamma "9 10"
    eng -d -y -T gamma
    assert_rc 0 "$RC" "-d -T gamma"
    assert_eq 4 "$(list_archives "$W" gamma | wc -w | tr -d ' ')" "gamma rerun"
}

test_slow_tag_filter_unknown() {
    new_suite empty
    eng -d -y -T nosuch
    assert_rc 1 "$RC" "unknown tag in -T"
    assert_contains "$OUT" "None of the requested tags" "message"
}

test_slow_failed_cases_still_write_the_database() {
    new_suite empty
    sed -i 's/^M (.*/M (99 2);/' "$W/tags/beta/system/paramDict"
    eng -d -y -T beta
    assert_rc 1 "$RC" "run with failures exits 1"
    assert_exists "$W/tags/beta/paramDatabase/paramTable.csv" "the database is written without asking and without -s"
    assert_contains "$(cat "$W/tags/beta/paramDatabase/paramTable.csv")" "FAILED" "failed cases are marked FAILED"
    assert_contains "$(cat "$W/tags/beta/paramDatabase/paramTable.csv")" "DONE" "finished cases are in it"
    assert_not_contains "$OUT" "[y/N]" "no question at the end of the run"
    eng -d -y -T beta -s
    assert_rc 1 "$RC" "-s from older scripts is accepted and changes nothing"
}

test_slow_single_study_modes() {
    new_suite single
    eng -a -y
    assert_rc 0 "$RC" "-a on a plain study"
    assert_eq 8 "$(find "$W/parametricStudy" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' ')" "eight cases after an append"
    assert_exists "$W/parametricStudy/c8" "numbering continued"
    eng -b -y
    assert_rc 0 "$RC" "-b"
    assert_exists "$W/[backup1]parametricStudy" "backup of the earlier results"
    eng -d -y
    assert_rc 0 "$RC" "-d"
    assert_missing "$W/[backup1]parametricStudy" "-d removes backups"
    assert_eq 4 "$(find "$W/parametricStudy" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' ')" "fresh four cases"
    assert_contains "$(history_text)" "Run completed" "history entry for a plain run"
}

test_slow_single_study_rerun_and_case() {
    new_suite single
    echo stale > "$W/parametricStudy/c2/stale"
    eng -R c2 -y
    assert_rc 0 "$RC" "-R c2"
    assert_missing "$W/parametricStudy/c2/stale" "old archive replaced"
    assert_exists "$W/parametricStudy/c2/1/result" "case ran again"
    eng -R c99 -y
    assert_rc 1 "$RC" "unknown case"
    eng -R c1 -n
    assert_rc 0 "$RC" "dry run"
    assert_contains "$OUT" "Rerun plan (dry run)" "plan"
}

test_case_dir_with_spaces_is_refused() {
    # foamDictionary drops spaces from paths; refuse early with a clear message
    new_suite empty
    local spaced="$T_ROOT/my study"
    mv "$W" "$spaced"
    W=$spaced
    eng -m
    assert_rc 1 "$RC" "case directory containing a space is refused"
    assert_contains "$OUT" "contains a space" "message explains why"
    assert_not_contains "$OUT" "processors must be a positive integer" "no misleading follow-up error"
}

test_slow_tag_filter_keeps_other_merged_results() {
    # With tagMerge the other tags' results live in the main tree; running one
    # tag from scratch must not wipe or move them.
    new_suite empty
    sed -i 's/^tagMerge .*/tagMerge true;/' "$W/system/paramDict"
    eng -d -y
    assert_rc 0 "$RC" "full run with tagMerge"
    assert_exists "$W/parametricStudy/c12" "everything merged into the main tree"

    retune alpha "7 8"
    eng -d -y -T alpha
    assert_rc 0 "$RC" "-d -T alpha"
    assert_exists "$W/parametricStudy/c5" "beta's merged results survive"
    assert_exists "$W/parametricStudy/c12" "gamma's merged results survive"
    assert_file_contains "$W/paramDatabase/paramTable.csv" "c5,beta" "beta rows survive"
    assert_missing "$W/parametricStudy/c1" "alpha's old numbers were deleted"
    assert_exists "$W/parametricStudy/c13" "alpha reran with new numbers after the highest case"

    retune beta "5 6"
    eng -b -y -T beta
    assert_rc 0 "$RC" "-b -T beta"
    assert_exists "$W/parametricStudy/c9" "-b -T beta leaves gamma's merged results in place"
    assert_exists "$W/parametricStudy/c5" "and beta's old merged results too (they are the backup)"
}
