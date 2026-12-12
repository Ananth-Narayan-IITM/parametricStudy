#!/bin/bash
# Renumbering: --renumber-tags and --renumber (-N A-B [-t tags]).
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

# ---------------- --renumber (-N A-B) ----------------

test_renumber_range_auto_deletes_tags_without_cases() {
    new_suite ok
    eng -N 5-12 -n
    assert_rc 0 "$RC" "plan"
    assert_contains "$OUT" "Tags to delete       alpha" "alpha has nothing in 5-12: planned for deletion"
    assert_contains "$OUT" "New range            1-8" "eight cases keep"
    assert_contains "$OUT" "c5               c1" "c5 becomes c1"
    assert_contains "$OUT" "c12              c8" "c12 becomes c8"
    eng -N 5-12 -y
    assert_rc 0 "$RC" "applied"
    assert_eq "beta gamma" "$(tags_in_dict)" "alpha left tagCases"
    assert_eq "c1 c2 c3 c4" "$(archives beta)" "beta renumbered"
    assert_eq "c5 c6 c7 c8" "$(archives gamma)" "gamma renumbered"
    assert_missing "$W/tags/alpha/parametricStudy" "alpha results deleted"
    assert_eq 0 "$(count_backups)" "no backup"
    local top
    top=$(history_top)
    assert_contains "$top" "Cases renumbered" "history title"
    assert_contains "$top" "Deleted tags: alpha" "deleted tags"
    assert_contains "$top" "beta: c5 -> c1" "mapping recorded"
    assert_contains "$top" "gamma: c12 -> c8" "mapping recorded (last)"
    assert_contains "$top" "Comment: comment-alpha" "deleted tag's comment kept in the history"
}

test_renumber_range_with_explicit_delete_tags() {
    new_suite ok
    eng -N 1-8 -t gamma -y
    assert_rc 0 "$RC" "keep 1-8, delete gamma"
    assert_eq "alpha beta" "$(tags_in_dict)" "gamma removed"
    assert_eq "c1 c2 c3 c4" "$(archives alpha)" "alpha unchanged"
    assert_eq "c5 c6 c7 c8" "$(archives beta)" "beta unchanged"
    assert_contains "$OUT" "Renumbered 0 case(s)" "no renames needed"
    eng -t beta -N 1-4 -y
    assert_rc 0 "$RC" "-t before -N works too"
}

test_renumber_range_start_offset() {
    new_suite ok
    eng -N 1-8 -t gamma -S 10 -y
    assert_rc 0 "$RC" "start 10"
    assert_eq "c10 c11 c12 c13" "$(archives alpha)" "alpha shifted"
    assert_eq "c14 c15 c16 c17" "$(archives beta)" "beta shifted"
    assert_file_contains "$W/parametricSuite/sequence" "nextCase=18" "next case"
}

test_renumber_range_start_overlaps_kept_cases() {
    # keep c1..c8 starting at 3: c1->c3 collides with the still-present c3.
    new_suite ok
    eng -N 1-8 -t gamma -S 3 -y
    assert_rc 0 "$RC" "overlap handled by the two-phase rename"
    assert_eq "c3 c4 c5 c6 c7 c8 c9 c10" "$(archives alpha) $(archives beta)" "all eight cases renamed 3..10"
    assert_file_contains "$W/tags/alpha/paramDatabase/paramTable.csv" "c3,alpha" "first alpha row"
    assert_file_contains "$W/tags/beta/paramDatabase/paramTable.csv" "c10,beta" "last beta row"
}

test_renumber_range_errors() {
    new_suite ok
    eng -N 5-12 -t beta -y
    assert_rc 1 "$RC" "deleting a tag with cases in the range needs --force"
    assert_contains "$OUT" "inside the keep range" "message"
    assert_contains "$OUT" "--force" "hint"
    assert_eq "alpha beta gamma" "$(tags_in_dict)" "nothing deleted"

    # range 3-6 cuts through alpha (c1-c4) and beta (c5-c8): both would keep
    # only some of their cases
    eng -N 3-6 -t gamma -y
    assert_rc 1 "$RC" "a remaining tag with cases outside the range is refused"
    assert_contains "$OUT" "outside the keep range" "message"
    assert_eq "alpha beta gamma" "$(tags_in_dict)" "nothing deleted"

    eng -N 90-99 -y
    assert_rc 1 "$RC" "range with no cases"
    assert_contains "$OUT" "No cases found in range" "message"

    eng -N 5-12 -t nosuch -y
    assert_rc 1 "$RC" "unknown tag"
    assert_contains "$OUT" "Tag not found in tagCases" "message"
}

test_renumber_range_force() {
    new_suite ok
    # beta (c5-c8) lies inside the range: deleting it needs --force
    eng -N 1-12 -t beta -y
    assert_rc 1 "$RC" "refused without --force"
    eng -N 1-12 -t beta -f -y
    assert_rc 0 "$RC" "--force deletes beta even though it has cases in the range"
    assert_eq "alpha gamma" "$(tags_in_dict)" "beta removed"
    assert_eq "c1 c2 c3 c4" "$(archives alpha)" "alpha unchanged"
    assert_eq "c5 c6 c7 c8" "$(archives gamma)" "gamma closes the gap (c9-c12 -> c5-c8)"
}

test_renumber_range_tag_nodes_file() {
    new_suite ok
    printf '# tagCases: (alpha beta gamma)\n# line 1 -> alpha\nn1\n# line 2 -> beta\nn2\n# line 3 -> gamma\nn3\n' > "$W/system/tagNodes.conf"
    eng -N 5-12 -y
    assert_rc 0 "$RC" "alpha dropped"
    assert_file_lacks "$W/system/tagNodes.conf" "n1" "alpha's node line removed"
    assert_file_contains "$W/system/tagNodes.conf" "n2" "beta kept"
    assert_file_contains "$W/system/tagNodes.conf" "# line 1 -> beta" "positions renumbered"
}

test_renumber_range_dry_run() {
    new_suite ok
    local before after
    before=$(cd "$W" && find . | sort | md5sum)
    eng -N 5-12 -n
    after=$(cd "$W" && find . | sort | md5sum)
    assert_eq "$before" "$after" "dry run changes nothing"
    assert_contains "$OUT" "Dry run; nothing was changed" "dry run message"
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
