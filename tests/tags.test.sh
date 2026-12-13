#!/bin/bash
# --delete-tags / -t : deleting tags, including the last one; no backups;
# history; positional tagNodes.conf; unlisted tag folders; mistakes.

no_backup_folders() {
    local n
    n=$(find "$W" -maxdepth 2 \( -name '\[backup*' -o -name '*backup-renumber*' \) | wc -l | tr -d ' ')
    assert_eq 0 "$n" "no backup folder anywhere"
}

test_delete_one_tag() {
    new_suite ok
    eng -t beta --unlist -y
    assert_rc 0 "$RC" "-t beta -y succeeds"
    assert_contains "$OUT" "Deleted the results of: beta" "confirmation printed"
    assert_eq "alpha gamma" "$(tags_in_dict)" "tagCases lost beta"
    assert_missing "$W/tags/beta/parametricStudy" "beta results removed"
    assert_missing "$W/tags/beta/paramDatabase" "beta database removed"
    assert_exists "$W/tags/beta/Allrun" "beta base case kept (no --purge)"
    assert_exists "$W/tags/alpha/parametricStudy/c1" "alpha untouched"
    assert_exists "$W/tags/gamma/parametricStudy/c12" "gamma untouched"
    no_backup_folders
    assert_missing "$W/[backup-renumber"* "no metadata backup"
    assert_missing "$W/parametricSuite/tags/beta.status" "beta status removed"
}

test_delete_several_tags() {
    new_suite ok
    eng -t alpha gamma --unlist -y
    assert_rc 0 "$RC" "two tags"
    assert_eq "beta" "$(tags_in_dict)" "only beta remains"
    assert_exists "$W/tags/beta/parametricStudy/c5" "beta intact"
    no_backup_folders
}

test_delete_last_tag_reported_bug() {
    # Reported: 'allParametric --delete-tags primal-stage1.4' on the last tag
    # failed with "Cannot delete every tag" and also made a backup.
    new_suite ok
    eng -t alpha beta --unlist -y
    assert_rc 0 "$RC" "first two tags"
    eng -t gamma --unlist -y
    assert_rc 0 "$RC" "the LAST tag can be deleted"
    assert_not_contains "$OUT" "Cannot delete every tag" "old error is gone"
    assert_not_contains "$OUT" "[backup" "no backup folder is announced"
    assert_contains "$OUT" "tagCases is now empty" "user is told what state the suite is in"
    assert_eq "" "$(tags_in_dict)" "tagCases is empty"
    assert_missing "$W/tags/gamma/parametricStudy" "last tag results removed"
    no_backup_folders
    # banner no longer claims '--backup' for a delete
    assert_not_contains "$OUT" "Mode                 --backup" "banner does not say --backup"
}

test_delete_all_tags_in_one_command() {
    new_suite ok
    eng -t alpha beta gamma --unlist -y
    assert_rc 0 "$RC" "all tags at once"
    assert_contains "$OUT" "Every tag is being removed" "warns about the empty suite"
    assert_eq "" "$(tags_in_dict)" "tagCases empty"
    eng -l
    assert_rc 0 "$RC" "status still works on an empty suite"
    assert_contains "$OUT" "Next case" "next case still shown"
}

test_empty_suite_run_message() {
    new_suite ok
    eng -t alpha beta gamma --unlist -y
    eng -a -y
    assert_rc 1 "$RC" "running with no tags fails"
    assert_contains "$OUT" "tagCases is empty" "explains why"
    assert_contains "$OUT" "tagCases (coarse fine)" "shows how to fix it"
    assert_contains "$OUT" "Existing tag directories" "lists tag folders that can be re-added"
}

test_purge_removes_tag_dir() {
    new_suite ok
    eng -t gamma --purge -y
    assert_rc 0 "$RC" "--purge accepted"
    assert_missing "$W/tags/gamma" "tag directory removed"
    assert_exists "$W/tags/alpha" "other tags kept"
    eng -t beta --remove-tag-dirs --unlist -y
    assert_missing "$W/tags/beta" "legacy --remove-tag-dirs still works"
}

test_dry_run_changes_nothing() {
    new_suite ok
    local before after
    before=$(cd "$W" && find . -type f | sort | md5sum)
    eng -t beta gamma -n
    assert_rc 0 "$RC" "dry run ok"
    assert_contains "$OUT" "Dry run; nothing was changed" "dry run says so"
    assert_contains "$OUT" "comment-beta" "shows the tag comment before deleting"
    assert_contains "$OUT" "comment-gamma" "shows every tag"
    after=$(cd "$W" && find . -type f | sort | md5sum)
    assert_eq "$before" "$after" "no file changed"
    assert_eq "alpha beta gamma" "$(tags_in_dict)" "tagCases unchanged"
}

test_unknown_tag_and_names() {
    new_suite ok
    eng -t nosuch --unlist -y
    assert_rc 1 "$RC" "unknown tag"
    assert_contains "$OUT" "Tag not found: nosuch" "message"
    assert_contains "$OUT" "Known tags: alpha beta gamma" "lists the valid tags"
    eng -t beta nosuch --unlist -y
    assert_rc 1 "$RC" "one bad name stops everything"
    assert_exists "$W/tags/beta/parametricStudy/c5" "beta not deleted when another name is wrong"
    eng -t ../etc --unlist -y
    assert_rc 1 "$RC" "path-like name rejected"
    assert_contains "$OUT" "Invalid tag name" "message"
    eng -t .hidden --unlist -y
    assert_rc 1 "$RC" "dot name rejected"
    eng -t "a/b" --unlist -y
    assert_rc 1 "$RC" "slash name rejected"
    assert_eq "alpha beta gamma" "$(tags_in_dict)" "tagCases untouched"
}

test_duplicate_tag_arguments() {
    new_suite ok
    local before after
    before=$(history_text | grep -c '^Tag results deleted')
    eng -t beta beta beta --unlist -y
    assert_rc 0 "$RC" "duplicates are harmless"
    assert_eq "alpha gamma" "$(tags_in_dict)" "deleted once"
    after=$(history_text | grep -c '^Tag results deleted')
    assert_eq $((before + 1)) "$after" "one new history entry"
}

test_no_terminal_needs_yes() {
    new_suite ok
    eng -t beta
    assert_rc 1 "$RC" "no -y and no terminal: refuse"
    assert_contains "$OUT" "needs confirmation" "message"
    assert_exists "$W/tags/beta/parametricStudy/c5" "nothing deleted"
}

test_wrong_safety_answer_cancels() {
    new_suite ok
    eng_stdin "wrong" -t beta
    # stdin is a pipe, not a terminal: the safety check refuses (cancels)
    assert_rc 1 "$RC" "pipe input is not accepted as an answer"
    assert_exists "$W/tags/beta/parametricStudy/c5" "nothing deleted"
}

test_delete_updates_indexes() {
    new_suite ok
    eng -t beta --unlist -y
    assert_file_lacks "$W/parametricSuite/caseIndex.csv" "beta" "case index lost beta"
    assert_file_contains "$W/parametricSuite/caseIndex.csv" "alpha,c1,1" "alpha stays indexed"
    assert_file_contains "$W/parametricSuite/sequence" "lastCase=12" "sequence file refreshed"
    assert_file_contains "$W/parametricSuite/sequence" "nextCase=13" "next case after the highest remaining"
    assert_file_contains "$W/parametricSuite/deletedCases.csv" "c5,beta" "deleted cases recorded"
    assert_file_lacks "$W/parametricSuite/summary.csv" "beta" "summary lost beta"
    eng -t gamma --unlist -y
    eng -l
    assert_contains "$OUT" "Highest case         c4" "highest case follows the deletion"
    assert_contains "$OUT" "Next case            c5" "next case is reused after deleting the top tags"
}

test_delete_history_entry() {
    new_suite ok
    eng -t beta --unlist -y
    local top
    top=$(history_top)
    assert_contains "$top" "Tag results deleted" "title"
    assert_contains "$top" "By: " "who ran it"
    assert_contains "$top" "Command: allParametric" "the command line is recorded"
    assert_contains "$top" "-t beta --unlist -y" "arguments are recorded"
    assert_contains "$top" "Tags: beta" "tag name"
    assert_contains "$top" "Cases deleted: 4" "number of cases"
    assert_contains "$top" "beta: 4 case(s) (c5-8)" "case range"
    assert_contains "$top" "Comment: comment-beta" "tag comment kept in the history"
    assert_contains "$top" "Run tag: runtag-beta" "run tag kept in the history"
    assert_contains "$top" "Note: note-beta" "note kept in the history"
    assert_contains "$top" "Remaining tags: alpha gamma" "remaining tags"
    assert_contains "$top" "Backup: none" "states that no backup exists"
}

test_tagcases_formats() {
    new_suite ok
    # multi-line list, comments around it, trailing comment
    cat > "$W/system/paramDict" <<'EOF'
FoamFile { version 2.0; format ascii; class dictionary; object paramDict; }
prefix c;
tag true;
// the tags of this study
tagCases
(
    alpha
    beta   // second
    gamma
);   // keep this comment
distributed false;
runComment "main";
EOF
    eng -t beta --unlist -y
    assert_rc 0 "$RC" "multi-line tagCases handled"
    assert_eq "alpha gamma" "$(tags_in_dict)" "list rewritten"
    assert_file_contains "$W/system/paramDict" "// the tags of this study" "comment before kept"
    assert_file_contains "$W/system/paramDict" "// keep this comment" "trailing comment kept"
    assert_file_contains "$W/system/paramDict" 'runComment "main";' "other entries untouched"
    assert_file_contains "$W/system/paramDict" "distributed false;" "later entries untouched"
}

test_tagcases_missing_entry() {
    # Without a tagCases entry every tag folder is "unlisted"; deleting one
    # still works and does not invent a tagCases line.
    new_suite ok
    sed -i '/^tagCases/d' "$W/system/paramDict"
    eng -t beta --unlist -y
    assert_rc 0 "$RC" "unlisted tag deleted"
    assert_missing "$W/tags/beta/parametricStudy" "its results are removed"
    assert_file_lacks "$W/system/paramDict" "tagCases" "no tagCases line was invented"
}

test_tag_nodes_positions() {
    # tagNodes.conf is positional.  Deleting the first tag must also remove the
    # first node line or beta/gamma would inherit the wrong nodes.
    new_suite ok
    cat > "$W/system/tagNodes.conf" <<'EOF'
# Positional tag -> preferred node names.
# tagCases: (alpha beta gamma)

# line 1 -> alpha
nodeA

# line 2 -> beta
nodeB nodeC

# line 3 -> gamma
all
EOF
    eng -t alpha --unlist -y
    assert_rc 0 "$RC" "deleted with a tag nodes file"
    assert_contains "$OUT" "Removed 1 entry line(s)" "user is told the positional file changed"
    local file="$W/system/tagNodes.conf"
    assert_file_lacks "$file" "nodeA" "alpha's line removed"
    assert_file_lacks "$file" "-> alpha" "alpha's label removed"
    assert_file_contains "$file" "nodeB nodeC" "beta's line kept"
    assert_file_contains "$file" "# line 1 -> beta" "labels renumbered"
    assert_file_contains "$file" "# line 2 -> gamma" "labels renumbered (gamma)"
    assert_file_contains "$file" "# tagCases: (beta gamma)" "header comment updated"
    assert_eq "2" "$(sed 's/#.*//' "$file" | grep -c '[^[:space:]]')" "two entries remain"

    eng -t gamma --unlist -y
    assert_file_contains "$file" "nodeB nodeC" "middle/last deletions keep the right line"
    assert_eq "1" "$(sed 's/#.*//' "$file" | grep -c '[^[:space:]]')" "one entry remains"
    assert_file_contains "$W/parametricHistory.txt" "positional file" "history mentions the nodes file edit"
}

test_unlisted_tag_directory() {
    # A tag folder that is no longer in tagCases (deleted earlier without
    # --purge) can still be removed.
    new_suite ok
    eng -t beta --unlist -y
    assert_exists "$W/tags/beta" "folder remains"
    eng -t beta --purge -y
    assert_rc 0 "$RC" "unlisted tag folder can be purged"
    assert_missing "$W/tags/beta" "folder gone"
    assert_eq "alpha gamma" "$(tags_in_dict)" "tagCases untouched by the second delete"
}

test_broken_other_tag_does_not_block_delete() {
    new_suite ok
    rm -rf "$W/tags/gamma/system"      # gamma is damaged
    eng -t beta --unlist -y
    assert_rc 0 "$RC" "a damaged tag does not block deleting a healthy one"
    assert_eq "alpha gamma" "$(tags_in_dict)" "only beta removed"
}

test_concurrent_lock_blocks() {
    new_suite ok
    mkdir -p "$W/parametricSuite"
    (
        exec 9>"$W/parametricSuite/suite.lock"
        flock -n 9
        OUT=$("$ENGINE" "$W" -t beta -y 2>&1 </dev/null)
        echo "RC=$?" > "$T_ROOT/rc.txt"
        echo "$OUT" > "$T_ROOT/out.txt"
    )
    assert_contains "$(cat "$T_ROOT/rc.txt")" "RC=1" "blocked while another suite operation runs"
    assert_contains "$(cat "$T_ROOT/out.txt")" "Another suite operation is running" "message"
    assert_exists "$W/tags/beta/parametricStudy/c5" "nothing deleted"
}

test_delete_merged_tag_results() {
    # tagMerge true: results live in the main tree with a tag column.
    new_suite ok
    eng -M -y
    assert_rc 0 "$RC" "merge tags"
    assert_exists "$W/parametricStudy/c5" "merged archive in the main tree"
    eng -t beta --unlist -y
    assert_rc 0 "$RC" "delete a merged tag"
    assert_missing "$W/parametricStudy/c5" "merged archive removed"
    assert_exists "$W/parametricStudy/c1" "other merged cases kept"
    assert_file_lacks "$W/paramDatabase/paramTable.csv" ",beta," "table rows removed"
    assert_file_contains "$W/paramDatabase/paramTable.csv" "c1,alpha" "other rows kept"
}

test_delete_then_run_continues() {
    new_suite ok
    eng -t beta --unlist -y
    sed -i 's/^M (.*/M (7 8);/' "$W/tags/alpha/system/paramDict"
    eng -a -y -T alpha
    assert_rc 0 "$RC" "a run still works after deleting a tag"
    # alpha re-runs its parameter combinations as a new batch: c13..c16
    assert_exists "$W/tags/alpha/parametricStudy/c13" "numbering continues after the highest case"
}

# ---------------- the new default: only the results go ----------------

test_default_keeps_the_tag_configured() {
    new_suite ok
    eng -t beta -y
    assert_rc 0 "$RC" "-t beta -y"
    assert_contains "$OUT" "Deleted the results of: beta" "message"
    assert_contains "$OUT" "still in tagCases" "the user is told the tag stays"
    assert_eq "alpha beta gamma" "$(tags_in_dict)" "tagCases is unchanged"
    assert_missing "$W/tags/beta/parametricStudy" "results removed"
    assert_missing "$W/tags/beta/paramDatabase" "database removed"
    assert_exists "$W/tags/beta/Allrun" "tag folder kept"
    assert_exists "$W/tags/alpha/parametricStudy/c1" "other tags untouched"
    assert_contains "$(history_top)" "Tags stay in tagCases: yes" "history says so"
}

test_default_keeps_tag_nodes_lines() {
    new_suite ok
    printf '# tagCases: (alpha beta gamma)\n# line 1 -> alpha\nnodeA\n# line 2 -> beta\nnodeB\n# line 3 -> gamma\nall\n' > "$W/system/tagNodes.conf"
    local before
    before=$(md5sum < "$W/system/tagNodes.conf")
    eng -t beta -y
    assert_eq "$before" "$(md5sum < "$W/system/tagNodes.conf")" "tagNodes.conf is not touched"
}

test_delete_then_rerun_the_same_tag() {
    # the use case: remove the results of a tag in order to run it again
    new_suite ok
    eng -t alpha -y
    assert_rc 0 "$RC" "results removed"
    sed -i 's/^M (.*/M (7 8);/' "$W/tags/alpha/system/paramDict"   # new values: no repeat of other tags
    eng -d -y -T alpha
    assert_rc 0 "$RC" "the tag runs again at once, nothing to re-add"
    assert_eq "c13 c14 c15 c16" "$(list_archives "$W" alpha)" "numbered after the highest remaining case"
}

test_unlist_only_removes_from_the_lists() {
    new_suite ok
    eng -t beta --unlist -y
    assert_rc 0 "$RC" "--unlist"
    assert_eq "alpha gamma" "$(tags_in_dict)" "removed from tagCases"
    assert_exists "$W/tags/beta/Allrun" "folder kept"
    assert_contains "$(history_top)" "Tags stay in tagCases: no (unlisted)" "history says so"
}

test_dry_run_states_what_happens_to_the_tag() {
    new_suite ok
    eng -t beta -n
    assert_contains "$OUT" "stay configured in tagCases" "default"
    eng -t beta --unlist -n
    assert_contains "$OUT" "removed from tagCases and tagNodes.conf (--unlist)" "with --unlist"
    assert_eq "alpha beta gamma" "$(tags_in_dict)" "dry run changes nothing"
}
