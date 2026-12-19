#!/bin/bash
# Deleting cases (-D), cleaning (-x), merging (-M), and the safety questions.

test_delete_one_case() {
    new_suite ok
    eng -D c6 -y
    assert_rc 0 "$RC" "-D c6 -y"
    assert_missing "$W/tags/beta/parametricStudy/c6" "archive removed"
    assert_eq "c5 c7 c8" "$(list_archives "$W" beta)" "other beta cases remain"
    assert_file_lacks "$W/tags/beta/paramDatabase/paramTable.csv" "c6," "table row removed"
    assert_file_lacks "$W/tags/beta/paramDatabase/caseMatrix.csv" "c6," "matrix row removed"
    assert_file_lacks "$W/parametricSuite/caseIndex.csv" ",c6," "index refreshed"
    assert_file_contains "$W/parametricSuite/deletedCases.csv" "c6,beta" "deletion recorded"
    assert_eq 0 "$(find "$W" -maxdepth 2 -name '*backup*' | wc -l | tr -d ' ')" "no backup"
}

test_delete_several_cases_and_forms() {
    new_suite ok
    eng -D c1 beta/c6 gamma/c12 -y
    assert_rc 0 "$RC" "mixed name forms"
    assert_missing "$W/tags/alpha/parametricStudy/c1" "c1 removed"
    assert_missing "$W/tags/beta/parametricStudy/c6" "c6 removed"
    assert_missing "$W/tags/gamma/parametricStudy/c12" "c12 removed"
    assert_eq 3 "$(history_top | grep -c 'comment-')" "history lists the three cases with their comments"
}

test_delete_case_history() {
    new_suite ok
    eng -D c2 c3 -y
    local top
    top=$(history_top)
    assert_contains "$top" "Cases deleted" "title"
    assert_contains "$top" "Cases: 2" "count"
    assert_contains "$top" "alpha/c2; Run tag: runtag-alpha; Comment: comment-alpha; Note: note-alpha" "case with its metadata"
    assert_contains "$top" "Backup: none" "no backup"
    assert_contains "$top" "Command: allParametric" "command"
}

test_delete_case_errors() {
    new_suite ok
    eng -D c99 -y
    assert_rc 1 "$RC" "unknown case"
    assert_contains "$OUT" "Case not found or ambiguous: c99" "message"
    eng -D c1 c99 -y
    assert_rc 1 "$RC" "one bad name stops all"
    assert_exists "$W/tags/alpha/parametricStudy/c1" "c1 kept"
    eng -D "../x" -y
    assert_rc 1 "$RC" "path traversal refused"
    eng -D "alpha/../beta/c5" -y
    assert_rc 1 "$RC" "dotdot refused"
    assert_exists "$W/tags/beta/parametricStudy/c5" "nothing removed"
}

test_delete_case_dry_run_and_duplicates() {
    new_suite ok
    local before after
    before=$(cd "$W" && find . | sort | md5sum)
    eng -D c1 c1 c2 -n
    assert_rc 0 "$RC" "dry run"
    assert_contains "$OUT" "Dry run; nothing was changed" "message"
    after=$(cd "$W" && find . | sort | md5sum)
    assert_eq "$before" "$after" "unchanged"
    eng -D c1 c1 -y
    assert_rc 0 "$RC" "duplicates are harmless"
    assert_eq 1 "$(history_top | grep -c 'alpha/c1')" "listed once in the history"
}

test_delete_case_needs_confirmation() {
    new_suite ok
    eng -D c1
    assert_rc 1 "$RC" "no terminal, no -y"
    assert_exists "$W/tags/alpha/parametricStudy/c1" "kept"
}

test_delete_case_in_merged_tree() {
    new_suite ok
    eng -M -y
    eng -D c6 -y
    assert_rc 0 "$RC" "delete a merged case"
    assert_missing "$W/parametricStudy/c6" "removed from the main tree"
    assert_file_lacks "$W/paramDatabase/paramTable.csv" "c6,beta" "main table updated"
}

test_delete_case_single_study() {
    new_suite single
    eng -D c2 -y
    assert_rc 0 "$RC" "plain study"
    assert_missing "$W/parametricStudy/c2" "removed"
    assert_file_lacks "$W/paramDatabase/paramTable.csv" "c2," "row removed"
    assert_contains "$(history_top)" "Cases deleted" "history entry"
    eng -D c2 -y
    assert_rc 1 "$RC" "already gone"
}

# ---------------- clean ----------------

test_clean_whole_suite() {
    new_suite ok
    eng -x -y
    assert_rc 0 "$RC" "-x -y"
    assert_missing "$W/parametricSuite" "suite files removed"
    local t
    for t in alpha beta gamma; do
        assert_missing "$W/tags/$t/parametricStudy" "$t results removed"
        assert_missing "$W/tags/$t/paramDatabase" "$t database removed"
        assert_exists "$W/tags/$t/Allrun" "$t base case kept"
    done
    assert_eq "alpha beta gamma" "$(tags_in_dict)" "tagCases untouched by a clean"
    assert_contains "$(history_top)" "Cleanup completed" "history entry"
}

test_clean_whole_suite_includes_tags_not_in_tagcases() {
    # a tag with results that is no longer (or not yet) in tagCases is part of the study folder:
    # -x without -t cleans every tag folder, not only the listed ones
    new_suite ok
    foamDictionary "$W/system/paramDict" -entry tagCases -set "(alpha beta)" >/dev/null 2>&1
    assert_eq "alpha beta" "$(tags_in_dict)" "gamma is not listed"
    assert_exists "$W/tags/gamma/parametricStudy" "but its results exist"
    eng -x -n -y
    assert_contains "$OUT" "gamma" "the plan names the unlisted tag"
    assert_contains "$OUT" "not in tagCases" "and says why it is there"
    eng -x -y
    assert_rc 0 "$RC" "-x -y"
    assert_missing "$W/tags/gamma/parametricStudy" "the unlisted tag's results are removed too"
    assert_missing "$W/tags/gamma/paramDatabase" "and its database"
    assert_exists "$W/tags/gamma/Allrun" "its base case stays"
    assert_missing "$W/parametricSuite" "suite files removed"
    assert_eq "alpha beta" "$(tags_in_dict)" "tagCases untouched"
    assert_contains "$(history_top)" "gamma" "the history names every cleaned tag"
}

test_clean_with_tag_filter_leaves_unlisted_tags() {
    new_suite ok
    foamDictionary "$W/system/paramDict" -entry tagCases -set "(alpha beta)" >/dev/null 2>&1
    eng -x -y -T beta
    assert_rc 0 "$RC" "clean one tag"
    assert_missing "$W/tags/beta/parametricStudy" "beta cleaned"
    assert_exists "$W/tags/gamma/parametricStudy" "an unlisted tag is only cleaned when no -T is given"
    assert_exists "$W/tags/alpha/parametricStudy" "alpha kept"
}

test_clean_selected_tag() {
    new_suite ok
    eng -x -y -T beta
    assert_rc 0 "$RC" "clean one tag"
    assert_missing "$W/tags/beta/parametricStudy" "beta cleaned"
    assert_exists "$W/tags/alpha/parametricStudy/c1" "alpha kept"
    assert_exists "$W/parametricSuite" "suite files kept"
    assert_file_lacks "$W/parametricSuite/caseIndex.csv" "beta" "index refreshed"
}

test_clean_dry_run() {
    new_suite ok
    local before after
    before=$(cd "$W" && find . | sort | md5sum)
    eng -x -n
    assert_rc 0 "$RC" "dry run"
    assert_contains "$OUT" "Clean plan" "plan shown"
    assert_contains "$OUT" "Dry run; nothing was changed" "message"
    eng -x -n -y
    assert_contains "$OUT" "whole suite" "whole-suite scope with -y"
    after=$(cd "$W" && find . | sort | md5sum)
    assert_eq "$before" "$after" "unchanged"
}

test_clean_needs_confirmation() {
    new_suite ok
    eng -x
    assert_rc 1 "$RC" "no terminal, no -y"
    assert_exists "$W/tags/alpha/parametricStudy/c1" "kept"
}

test_clean_single_study() {
    new_suite single
    eng -x -n
    assert_contains "$OUT" "would remove: parametricStudy" "plan"
    eng -x -y
    assert_rc 0 "$RC" "clean"
    assert_missing "$W/parametricStudy" "removed"
    assert_missing "$W/paramDatabase" "removed"
}

# ---------------- merge ----------------

test_merge_tags() {
    new_suite ok
    eng -M -y
    assert_rc 0 "$RC" "-M -y"
    assert_exists "$W/parametricStudy/c1" "alpha merged"
    assert_exists "$W/parametricStudy/c12" "gamma merged"
    assert_missing "$W/tags/alpha/parametricStudy" "tag result folders removed after merging"
    assert_eq 12 "$(tail -n +2 "$W/paramDatabase/paramTable.csv" | wc -l | tr -d ' ')" "12 rows in the main table"
    eng -l
    assert_match "$OUT" "alpha +yes +4 +4 +0" "status still counts the merged cases"
    eng -M -y
    assert_rc 0 "$RC" "second merge is a no-op"
}

test_merge_needs_confirmation() {
    new_suite ok
    eng -M
    assert_rc 1 "$RC" "no terminal, no -y"
    assert_exists "$W/tags/alpha/parametricStudy/c1" "unchanged"
}

test_merge_not_in_plain_study() {
    new_suite single
    eng -M -y
    assert_rc 1 "$RC" "plain study"
    assert_contains "$OUT" "requires tag=true" "message"
}

test_delete_case_with_wrong_tag_prefix() {
    # c5 belongs to beta; "alpha/c5" must not resolve (also in the merged tree)
    new_suite ok
    eng -D alpha/c5 -y
    assert_rc 1 "$RC" "wrong tag for a case"
    assert_exists "$W/tags/beta/parametricStudy/c5" "case kept"
    eng -M -y
    eng -D alpha/c5 -y
    assert_rc 1 "$RC" "wrong tag for a merged case"
    assert_exists "$W/parametricStudy/c5" "merged case kept"
    assert_file_contains "$W/paramDatabase/paramTable.csv" "c5,beta" "row kept"
    eng -D beta/c5 -y
    assert_rc 0 "$RC" "right tag works"
    assert_missing "$W/parametricStudy/c5" "merged case deleted"
}
