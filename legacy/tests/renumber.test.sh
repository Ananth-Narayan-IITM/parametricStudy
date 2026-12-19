#!/bin/bash
# Renumbering: --renumber-tags (with -t to drop the old results first).
# No backups are made; the history records every old -> new name.

count_backups() {
    find "$W" -maxdepth 2 \( -name '\[backup*' -o -name '*backup-renumber*' \) | wc -l | tr -d ' '
}

archives() {
    list_archives "$W" "$1"
}

test_renumber_one_tag() {
    new_suite ok
    eng --renumber-tags beta gamma -S 1 -y
    # alpha holds c1-c4, so starting at 1 would collide with it
    assert_rc 1 "$RC" "collision with an untouched tag is refused"
    assert_contains "$OUT" "Target case already exists" "message"
    assert_contains "$OUT" "different --start" "hint"
    assert_eq "c1 c2 c3 c4" "$(archives alpha)" "alpha untouched"
    assert_eq "c5 c6 c7 c8" "$(archives beta)" "beta untouched after refusal"
}

test_renumber_tag_start_after_others() {
    new_suite ok
    eng --renumber-tags beta -S 20 -y
    assert_rc 0 "$RC" "renumber beta from 20"
    assert_eq "c20 c21 c22 c23" "$(archives beta)" "beta archives renamed"
    assert_eq "c1 c2 c3 c4" "$(archives alpha)" "alpha unchanged"
    assert_eq "c9 c10 c11 c12" "$(archives gamma)" "gamma unchanged"
    assert_file_contains "$W/tags/beta/paramDatabase/paramTable.csv" "c20,beta" "table row renamed"
    assert_file_lacks "$W/tags/beta/paramDatabase/paramTable.csv" "c5,beta" "old row gone"
    assert_file_contains "$W/tags/beta/paramDatabase/caseMatrix.csv" "c23," "matrix renamed"
    assert_file_contains "$W/tags/beta/paramDatabase/paramTable.csv" "-c20," "job id follows the case name"
    assert_file_contains "$W/parametricSuite/caseIndex.csv" "beta,c20,20" "index refreshed"
    assert_file_contains "$W/parametricSuite/sequence" "nextCase=24" "next case after the highest"
    assert_eq 0 "$(count_backups)" "renumbering makes no backup"
}

test_renumber_overlapping_new_names() {
    # c5..c8 -> c6..c9 : every new name is an old name of the same set.
    new_suite ok
    eng -t gamma -y       # free c9..c12 so c9 is available
    eng --renumber-tags beta -S 6 -y
    assert_rc 0 "$RC" "overlapping renumber works (two-phase rename)"
    assert_eq "c6 c7 c8 c9" "$(archives beta)" "shifted up by one"
    assert_file_contains "$W/tags/beta/paramDatabase/paramTable.csv" "c9,beta" "last row"
    assert_file_lacks "$W/tags/beta/paramDatabase/paramTable.csv" "c5," "c5 no longer exists"
    local rows
    rows=$(tail -n +2 "$W/tags/beta/paramDatabase/paramTable.csv" | cut -d, -f1 | tr '\n' ' ')
    assert_eq "c6 c7 c8 c9 " "$rows" "table rows are exactly c6..c9"
}

test_renumber_swap_order() {
    # Tags given in the opposite order: beta first, then alpha.
    new_suite ok
    eng -t gamma -y
    eng --renumber-tags beta alpha -S 1 -y
    assert_rc 0 "$RC" "beta then alpha from 1"
    assert_eq "c1 c2 c3 c4" "$(archives beta)" "beta took 1-4"
    assert_eq "c5 c6 c7 c8" "$(archives alpha)" "alpha took 5-8"
    assert_file_contains "$W/tags/alpha/paramDatabase/paramTable.csv" "c5,alpha" "alpha table"
    assert_file_contains "$W/tags/beta/paramDatabase/paramTable.csv" "c1,beta" "beta table"
}

test_renumber_dry_run() {
    new_suite ok
    local before after
    before=$(cd "$W" && find . -type f -o -type d | sort | md5sum)
    eng --renumber-tags beta -S 20 -n
    assert_rc 0 "$RC" "dry run"
    assert_contains "$OUT" "c5               c20" "plan lists old and new"
    assert_contains "$OUT" "Dry run; nothing was changed" "says so"
    after=$(cd "$W" && find . -type f -o -type d | sort | md5sum)
    assert_eq "$before" "$after" "no file or directory changed"
}

test_renumber_already_numbered() {
    new_suite ok
    eng --renumber-tags alpha -S 1 -y
    assert_rc 0 "$RC" "already correct"
    assert_contains "$OUT" "Nothing to do" "no-op is reported"
    assert_eq 0 "$(history_text | grep -c 'Cases renumbered')" "no history entry for a no-op"
}

test_renumber_default_start() {
    new_suite ok
    eng -t alpha gamma -y
    eng --renumber-tags beta -y
    assert_rc 0 "$RC" "default start is 1"
    assert_eq "c1 c2 c3 c4" "$(archives beta)" "beta from 1"
}

test_renumber_errors() {
    new_suite ok
    eng --renumber-tags nosuch -y
    assert_rc 1 "$RC" "unknown tag"
    assert_contains "$OUT" "Tag not found: nosuch" "message"
    assert_contains "$OUT" "Known tags" "list"
    eng --renumber-tags "../x" -y
    assert_rc 1 "$RC" "path-like name"
    mkdir -p "$W/tags/nodict"
    eng --renumber-tags nodict -y
    assert_rc 1 "$RC" "tag without paramDict"
    # no terminal and no -y
    eng --renumber-tags beta -S 20
    assert_rc 1 "$RC" "needs -y without a terminal"
    assert_eq "c5 c6 c7 c8" "$(archives beta)" "nothing renamed"
}

test_renumber_duplicate_tag_names() {
    new_suite ok
    eng --renumber-tags beta beta -S 20 -y
    assert_rc 0 "$RC" "listing a tag twice does not number it twice"
    assert_eq "c20 c21 c22 c23" "$(archives beta)" "numbered once"
}

test_renumber_refuses_running_cases() {
    new_suite ok
    mkdir -p "$W/tags/beta/parametricStatus"
    printf 'state=RUNNING\nstart=1\nend=\nelapsed=\nrc=\nreason=\nnode=x\n' > "$W/tags/beta/parametricStatus/c6.status"
    eng --renumber-tags beta -S 20 -y
    assert_rc 1 "$RC" "refuses while a case is RUNNING"
    assert_contains "$OUT" "is RUNNING" "message names the state"
    assert_eq "c5 c6 c7 c8" "$(archives beta)" "nothing renamed"
}

test_renumber_renames_everything_for_a_case() {
    new_suite ok
    mkdir -p "$W/tags/beta/parametricLogs" "$W/tags/beta/parametricStatus" "$W/tags/beta/parametricWork/c5" "$W/tags/beta/paramDatabase"
    touch "$W/tags/beta/parametricLogs/log.Allrun.c5" "$W/tags/beta/parametricLogs/full.c5.log" \
          "$W/tags/beta/parametricLogs/worker.c5.log" "$W/tags/beta/parametricLogs/c5_time.txt" \
          "$W/tags/beta/parametricLogs/c5_calc.txt" "$W/tags/beta/paramDatabase/c5_mesh.txt"
    printf 'state=DONE\nstart=1\nend=2\nelapsed=1\nrc=0\nreason=\nnode=x\n' > "$W/tags/beta/parametricStatus/c5.status"
    eng --renumber-tags beta -S 20 -y
    assert_rc 0 "$RC" "renumber"
    local f
    for f in parametricLogs/log.Allrun.c20 parametricLogs/full.c20.log parametricLogs/worker.c20.log \
             parametricLogs/c20_time.txt parametricLogs/c20_calc.txt parametricStatus/c20.status \
             parametricWork/c20 paramDatabase/c20_mesh.txt; do
        assert_exists "$W/tags/beta/$f" "renamed: $f"
    done
    assert_missing "$W/tags/beta/parametricLogs/log.Allrun.c5" "old log name gone"
    assert_missing "$W/tags/beta/parametricStatus/c5.status" "old status gone"
}

test_renumber_history_lists_every_rename() {
    new_suite ok
    eng --renumber-tags beta -S 20 -y
    local top
    top=$(history_top)
    assert_contains "$top" "Cases renumbered" "title"
    assert_contains "$top" "Command: allParametric" "command line"
    assert_contains "$top" "beta: c5 -> c20" "first rename"
    assert_contains "$top" "beta: c6 -> c21" "second rename"
    assert_contains "$top" "beta: c8 -> c23" "last rename"
    assert_contains "$top" "Backup: none" "no backup stated"
    assert_contains "$top" "Cases renamed: 4" "count"
    assert_not_contains "$top" "alpha:" "unchanged cases are not listed"
}

test_renumber_rollback_on_failure() {
    new_suite ok
    # Make the tag's archive folder read-only: the first rename fails.
    chmod a-w "$W/tags/beta/parametricStudy"
    eng --renumber-tags beta -S 20 -y
    chmod u+w "$W/tags/beta/parametricStudy"
    assert_rc 1 "$RC" "failure is reported"
    assert_contains "$OUT" "failed" "message"
    assert_eq "c5 c6 c7 c8" "$(archives beta)" "archives are back under the old names"
    local rows
    rows=$(tail -n +2 "$W/tags/beta/paramDatabase/paramTable.csv" | cut -d, -f1 | tr '\n' ' ')
    assert_eq "c5 c6 c7 c8 " "$rows" "tables are back under the old names"
    assert_contains "$(history_top)" "Case renumbering failed" "failure is recorded"
}

# ---------------- the two-step replacement of the removed -N ----------------

test_old_range_option_is_gone_with_a_pointer() {
    new_suite ok
    eng -N 5-12 -y
    assert_rc 1 "$RC" "-N was removed"
    assert_contains "$OUT" "was removed" "message"
    assert_contains "$OUT" "--renumber-tags" "points to the replacement"
    eng -f -y
    assert_rc 1 "$RC" "-f was removed"
}

test_drop_old_results_then_close_the_gap() {
    new_suite ok
    eng -t alpha -y
    assert_rc 0 "$RC" "1: delete the old results (the tag stays configured)"
    assert_eq "alpha beta gamma" "$(tags_in_dict)" "alpha is still in tagCases"
    eng --renumber-tags beta gamma -S 1 -y
    assert_rc 0 "$RC" "2: renumber what is left from 1"
    assert_eq "c1 c2 c3 c4" "$(archives beta)" "beta c5-c8 -> c1-c4"
    assert_eq "c5 c6 c7 c8" "$(archives gamma)" "gamma c9-c12 -> c5-c8"
    local top
    top=$(history_top)
    assert_contains "$top" "beta: c5 -> c1" "the history has the mapping"
    assert_contains "$top" "gamma: c12 -> c8" "to the last case"
    eng -l
    assert_contains "$OUT" "Next case            c9" "numbering continues after the last case"
}

test_renumber_after_delete_with_overlap() {
    new_suite ok
    eng -t alpha -y
    eng --renumber-tags beta gamma -S 3 -y
    assert_rc 0 "$RC" "the new range overlaps the old numbers: two-phase rename"
    assert_eq "c3 c4 c5 c6" "$(archives beta)" "beta"
    assert_eq "c7 c8 c9 c10" "$(archives gamma)" "gamma"
}

test_renumber_merged_results() {
    new_suite ok
    eng -M -y
    assert_rc 0 "$RC" "merge first"
    eng --renumber-tags beta -S 20 -y
    assert_rc 0 "$RC" "renumber merged tag"
    assert_exists "$W/parametricStudy/c20" "main tree archive renamed"
    assert_missing "$W/parametricStudy/c5" "old main archive gone"
    assert_file_contains "$W/paramDatabase/paramTable.csv" "c20,beta" "main table renamed"
    assert_file_lacks "$W/paramDatabase/paramTable.csv" "c5,beta" "old row gone"
}
