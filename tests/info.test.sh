#!/bin/bash
# Read-only views: --metadata (-m), --status (-l), --case (-c), --history (-H),
# and the history file written by every state-changing command.

test_metadata_sections() {
    new_suite ok
    eng -m
    assert_rc 0 "$RC" "-m works"
    assert_contains "$OUT" "Main metadata" "main section"
    assert_match "$OUT" "Run tag +main-runtag" "main run tag"
    assert_match "$OUT" "Comment +main-comment" "main comment"
    assert_match "$OUT" "Note +main-note" "main note"
    assert_contains "$OUT" "Suite summary" "summary section"
    assert_contains "$OUT" "All tags" "tag table"
    assert_contains "$OUT" "Case groups" "case groups"
    local tag
    for tag in alpha beta gamma; do
        assert_match "$OUT" "$tag +yes +4 +4 +0 +DONE +runtag-$tag +comment-$tag +note-$tag" "one compact row for tag $tag"
    done
    assert_match "$OUT" "c1-4 +alpha +DONE 4 +runtag-alpha +comment-alpha +note-alpha" "case group alpha on one line"
    assert_match "$OUT" "c9-12 +gamma +DONE 4 +runtag-gamma" "case group gamma on one line"
}

test_metadata_is_read_only() {
    new_suite ok
    local before after
    before=$(cd "$W" && find . -type f -printf '%p %s %T@\n' | sort | md5sum)
    eng -m
    after=$(cd "$W" && find . -type f -printf '%p %s %T@\n' | sort | md5sum)
    assert_eq "$before" "$after" "no file was touched (not even the history)"
}

test_metadata_shows_edited_comments() {
    # The comment in a tag's paramDict changes between batches; cases keep the
    # comment they ran with.  -m shows both so the user can decide.
    new_suite ok
    sed -i 's/^runComment .*/runComment "second batch: finer time step";/' "$W/tags/beta/system/paramDict"
    eng -m
    assert_contains "$OUT" "second batch: finer" "tag table shows the NEW tag comment (wrapped)"
    assert_match "$OUT" "c5-8 \\* +beta +DONE 4 +runtag-beta +comment-beta" "case group keeps the comment the cases ran with and is starred"
    assert_contains "$OUT" "differs from the tag's current paramDict" "the footnote explains the star"
}

test_metadata_groups_cases_by_comment() {
    new_suite ok
    # two cases of alpha were run with a different comment
    sed -i 's/^runComment .*/runComment "special";/' "$W/tags/alpha/parametricStudy/c2/system/paramDict"
    sed -i 's/^runComment .*/runComment "special";/' "$W/tags/alpha/parametricStudy/c3/system/paramDict"
    eng -m
    assert_match "$OUT" "c1 +alpha +DONE 1 +runtag-alpha +comment-alpha" "c1 alone"
    assert_match "$OUT" "c2-3 \\* +alpha +DONE 2 +runtag-alpha +special" "c2-3 grouped, starred, special comment shown"
    assert_match "$OUT" "c4 +alpha +DONE 1 +runtag-alpha +comment-alpha" "c4 alone"
}

test_metadata_unlisted_and_missing_tags() {
    new_suite ok
    mkdir -p "$W/tags/orphan/system"
    printf 'runComment "orphan comment";\nrunTag "ot";\nauthorNote "on";\n' > "$W/tags/orphan/system/paramDict"
    sed -i 's/^tagCases .*/tagCases (alpha beta gamma ghost);/' "$W/system/paramDict"
    eng -m
    assert_rc 0 "$RC" "-m never fails on odd suites"
    assert_match "$OUT" "orphan +no" "unlisted tag directory is shown with Listed=no"
    assert_contains "$OUT" "orphan comment" "its comment is visible"
    assert_match "$OUT" "ghost +yes" "tag listed but without a folder is shown"
    assert_contains "$OUT" "Missing:" "and marked missing"
    assert_match "$OUT" "ghost +yes" "listed tag without a folder is still in the table"
}

test_metadata_single_study() {
    new_suite single
    eng -m
    assert_rc 0 "$RC" "plain study"
    assert_match "$OUT" "Comment +comment-single" "comment shown"
    assert_contains "$OUT" "Done                 4" "case counts"
}

test_status_table() {
    new_suite failed
    eng -l
    assert_rc 0 "$RC" "-l works"
    assert_match "$OUT" "alpha +yes +4 +4 +0 +0 +0 +c1..c4" "alpha row"
    assert_match "$OUT" "beta +yes +4 +2 +2 +0 +0 +c5..c8" "beta row: two failed"
    assert_contains "$OUT" "Highest case         c12" "highest"
    assert_contains "$OUT" "Next case            c13" "next case number"
    assert_contains "$OUT" "2 case(s) are not DONE" "tells the user there is unfinished work"
    assert_contains "$OUT" "allParametric -r -n" "and how to preview a resume"
}

test_status_is_live_and_read_only() {
    new_suite ok
    local before after
    before=$(cd "$W" && find . -type f -printf '%p %s %T@\n' | sort | md5sum)
    eng -l
    after=$(cd "$W" && find . -type f -printf '%p %s %T@\n' | sort | md5sum)
    assert_eq "$before" "$after" "status leaves files alone"
    # a RUNNING case is shown without a lock
    mkdir -p "$W/tags/gamma/parametricStatus"
    printf 'state=RUNNING\nstart=1\nend=\nelapsed=\nrc=\nreason=\nnode=n\n' > "$W/tags/gamma/parametricStatus/c10.status"
    eng -l
    assert_match "$OUT" "gamma +yes +4 +3 +0 +1 +0" "running case counted"
}

test_status_single_study() {
    new_suite single
    eng -l
    assert_rc 0 "$RC" "plain study status"
    assert_contains "$OUT" "Case status (plain study)" "heading"
    assert_contains "$OUT" "Next case            c5" "next case"
}

test_case_view() {
    new_suite ok
    eng -c c6
    assert_rc 0 "$RC" "-c c6"
    assert_contains "$OUT" "c6" "case name"
    assert_contains "$OUT" "beta" "tag shown"
    assert_contains "$OUT" "runtag-beta" "run tag"
    eng -c nosuch
    assert_rc 1 "$RC" "unknown case"
    assert_contains "$OUT" "Case not found" "message"
    eng -c beta/c6
    assert_rc 0 "$RC" "tag/case form"
}

test_history_for_run() {
    new_suite empty
    eng -d -y
    assert_rc 0 "$RC" "run"
    local text
    text=$(history_text)
    assert_contains "$text" "Suite run started" "started entry"
    assert_contains "$text" "Suite execution" "execution entry"
    assert_contains "$text" "Suite run completed" "completed entry"
    assert_contains "$text" "Command: allParametric" "command recorded"
    assert_contains "$text" " -d -y" "options recorded"
    assert_contains "$text" "By: " "actor recorded"
    assert_contains "$text" "alpha: 4 case(s) c1-4" "per-tag case ranges in the execution entry"
    assert_contains "$text" "Tag alpha: 4 done, 0 failed (of 4)" "per-tag results"
    assert_contains "$text" "Elapsed: " "elapsed time"
    assert_contains "$text" "Comment: comment-alpha" "tag comments at start"
    assert_contains "$text" "Tag details:" "tag details block"
}

test_history_newest_first_and_bounded() {
    new_suite ok
    eng -t gamma -y
    eng -t beta -y
    local order
    order=$(grep -n '^Tag results deleted' "$W/parametricHistory.txt" | cut -d: -f1 | head -2 | tr '\n' ' ')
    local first second
    first=${order%% *}; second=${order#* }; second=${second% }
    assert_match "$first" '^[0-9]+$' "two entries"
    assert_contains "$(sed -n "$((first)),$((first+8))p" "$W/parametricHistory.txt")" "Tags: beta" "newest entry (beta) is on top"
    eng -H 1
    assert_contains "$OUT" "Tags: beta" "-H 1 shows the newest"
    assert_not_contains "$OUT" "Tags: gamma" "-H 1 hides older entries"
}

test_history_read_commands_do_not_log() {
    new_suite ok
    local before after
    before=$(grep -c '^-----' "$W/parametricHistory.txt")
    eng -m; eng -l; eng -c c1; eng -r -n; eng -t beta -n; eng -H
    after=$(grep -c '^-----' "$W/parametricHistory.txt")
    assert_eq "$before" "$after" "read-only commands and dry runs add no history entries"
}

test_history_records_cancelled_nothing() {
    new_suite ok
    local before after
    before=$(grep -c '^-----' "$W/parametricHistory.txt")
    eng -t beta
    assert_rc 1 "$RC" "refused (no terminal)"
    after=$(grep -c '^-----' "$W/parametricHistory.txt")
    assert_eq "$before" "$after" "a refused deletion is not recorded as an event"
}

test_history_migration_from_markdown() {
    new_suite ok
    rm -f "$W/parametricHistory.txt"
    cat > "$W/parametricHistory.md" <<'EOF'
# Parametric Study History

## 2026-01-01 10:00:00 UTC — Old entry
- Mode: --delete
EOF
    eng -t gamma -y
    assert_missing "$W/parametricHistory.md" "markdown history converted"
    assert_file_contains "$W/parametricHistory.txt" "Old entry" "old entries kept"
    assert_file_contains "$W/parametricHistory.txt" "Tag results deleted" "new entries added"
}

# ---------------- colours and layout ----------------

test_no_colour_when_piped_or_disabled() {
    new_suite failed
    eng -l
    assert_not_contains "$OUT" $'\033' "no escape codes when output is not a terminal"
}

test_colour_themes_differ_and_label_levels() {
    new_suite failed
    local dark light
    dark=$(env -u NO_COLOR PARAMETRIC_COLOR=always PARAMETRIC_THEME=dark TERM=xterm-256color "$ENGINE" "$W" -r -n 2>&1 </dev/null)
    light=$(env -u NO_COLOR PARAMETRIC_COLOR=always PARAMETRIC_THEME=light TERM=xterm-256color "$ENGINE" "$W" -r -n 2>&1 </dev/null)
    assert_contains "$dark" $'\033[' "colour codes present when forced"
    assert_contains "$dark" "38;5;203" "dark theme uses light red for FAILED"
    assert_contains "$light" "38;5;160" "light theme uses dark red for FAILED"
    assert_not_contains "$light" "38;5;203" "themes do not mix"
    assert_contains "$dark" "FAILED"$'\033' "the state word itself is coloured"
    # COLORFGBG picks the theme when PARAMETRIC_THEME is not set
    light=$(env -u NO_COLOR COLORFGBG='0;15' PARAMETRIC_COLOR=always TERM=xterm-256color "$ENGINE" "$W" -r -n 2>&1 </dev/null)
    assert_contains "$light" "38;5;160" "COLORFGBG with a white background selects the light theme"
    dark=$(env -u NO_COLOR COLORFGBG='15;0' PARAMETRIC_COLOR=always TERM=xterm-256color "$ENGINE" "$W" -r -n 2>&1 </dev/null)
    assert_contains "$dark" "38;5;203" "COLORFGBG with a black background selects the dark theme"
}

test_metadata_table_wraps_long_comments() {
    new_suite ok
    sed -i 's/^runComment .*/runComment "this comment is deliberately long so that it has to wrap inside its column";/' "$W/tags/beta/system/paramDict"
    eng -m
    assert_contains "$OUT" "deliberately long" "start of the long comment is shown"
    assert_contains "$OUT" "inside its" "continuation is on a following line, not cut"
    assert_not_contains "$OUT" "~" "nothing is truncated with ~ in the tables"
}

# ---------------- start, end and duration of a run ----------------

test_slow_run_shows_and_records_start_end_and_duration() {
    new_suite empty
    eng -d -y -T alpha
    assert_rc 0 "$RC" "run"
    assert_match "$(printf '%s\n' "$OUT" | sed 's/\x1b\[[0-9;]*m//g' | sed -n '/Suite plan/,/Cases/p')" "Start time +20[0-9][0-9]-[0-9][0-9]-[0-9][0-9] [0-9:]{8}" "the suite plan shows the start time"
    local summary
    summary=$(printf '%s\n' "$OUT" | sed 's/\x1b\[[0-9;]*m//g' | sed -n '/Suite summary/,$p')
    assert_match "$summary" "Start time +20[0-9][0-9]-" "the summary shows the start time"
    assert_match "$summary" "End time +20[0-9][0-9]-" "the end time"
    assert_match "$summary" "Duration +[0-9]{2}:[0-9]{2}:[0-9]{2}" "and the duration"
    local top
    top=$(history_top)
    assert_contains "$top" "Suite run completed" "history entry"
    assert_match "$top" "Started: 20[0-9][0-9]-" "the history has the start time"
    assert_match "$top" "Finished: 20[0-9][0-9]-" "the end time"
    assert_match "$top" "Elapsed: [0-9]{2}:[0-9]{2}:[0-9]{2}" "and the duration"
}

test_slow_resume_shows_and_records_start_end_and_duration() {
    new_suite failed
    eng -r -y
    assert_match "$(printf '%s\n' "$OUT" | sed 's/\x1b\[[0-9;]*m//g' | sed -n '/Resume plan/,/Cases/p')" "Start time +20[0-9][0-9]-" "the resume plan shows the start time"
    local summary
    summary=$(printf '%s\n' "$OUT" | sed 's/\x1b\[[0-9;]*m//g' | sed -n '/Resume summary/,$p')
    assert_match "$summary" "End time +20[0-9][0-9]-" "end time"
    assert_match "$summary" "Duration +[0-9]{2}:[0-9]{2}:[0-9]{2}" "duration"
    local top
    top=$(history_top)
    assert_match "$top" "Started: 20[0-9][0-9]-" "history start"
    assert_match "$top" "Finished: 20[0-9][0-9]-" "history end"
}
