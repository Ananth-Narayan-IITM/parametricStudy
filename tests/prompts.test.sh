#!/bin/bash
# The interactive paths: the arithmetic safety question for deletions and the
# [y/N] confirmation of --resume, answered on a real pseudo terminal.

test_safety_question_right_answer_deletes() {
    export PARAMETRIC_CONFIRM=math
    new_suite ok
    eng_tty right -t beta
    assert_rc 0 "$RC" "correct answer"
    assert_contains "$OUT" "Safety check: what is" "the question is asked"
    assert_contains "$OUT" "no backup is made" "the prompt says there is no backup"
    assert_missing "$W/tags/beta/parametricStudy" "beta deleted"
    assert_eq "alpha gamma" "$(tags_in_dict)" "tagCases updated"
}

test_safety_question_wrong_answer_cancels() {
    export PARAMETRIC_CONFIRM=math
    new_suite ok
    eng_tty wrong -t beta
    assert_rc 1 "$RC" "wrong answer cancels"
    assert_contains "$OUT" "Incorrect answer; cancelled" "message"
    assert_exists "$W/tags/beta/parametricStudy/c5" "nothing deleted"
}

test_safety_question_empty_and_text_cancel() {
    export PARAMETRIC_CONFIRM=math
    new_suite ok
    eng_tty empty -t beta
    assert_rc 1 "$RC" "empty answer cancels"
    assert_contains "$OUT" "Cancelled" "message"
    eng_tty text -t beta
    assert_rc 1 "$RC" "non-numeric answer cancels"
    assert_exists "$W/tags/beta/parametricStudy/c5" "nothing deleted"
}

test_safety_question_for_every_destructive_command() {
    export PARAMETRIC_CONFIRM=math
    new_suite ok
    eng_tty right -D c1
    assert_rc 0 "$RC" "-D asks and deletes"
    assert_missing "$W/tags/alpha/parametricStudy/c1" "c1 deleted"
    eng_tty wrong -D c2
    assert_rc 1 "$RC" "-D wrong answer"
    assert_exists "$W/tags/alpha/parametricStudy/c2" "c2 kept"
    eng_tty right --renumber-tags beta -S 20
    assert_rc 0 "$RC" "renumber asks and renames"
    assert_exists "$W/tags/beta/parametricStudy/c20" "renamed"
    eng_tty wrong -M
    assert_rc 1 "$RC" "merge wrong answer"
    assert_exists "$W/tags/alpha/parametricStudy/c2" "not merged"
    eng_tty right -M
    assert_rc 0 "$RC" "merge right answer"
    assert_exists "$W/parametricStudy/c2" "merged"
}

test_clean_scope_question() {
    export PARAMETRIC_CONFIRM=math
    new_suite ok
    eng_tty right -x
    assert_rc 0 "$RC" "-x interactive"
    assert_contains "$OUT" "Cleanup scope" "scope is asked"
}

test_resume_confirmation_prompt() {
    new_suite failed
    eng_tty no -r
    assert_rc 1 "$RC" "n cancels the resume"
    assert_contains "$OUT" "Cancelled" "message"
    assert_file_contains "$W/tags/beta/parametricStatus/c5.status" "state=FAILED" "nothing changed"
    sed -i 's/^c5,99,/c5,1,/; s/^c6,99,/c6,1,/' "$W/tags/beta/paramDatabase/caseMatrix.csv"
    eng_tty yes -r
    assert_rc 0 "$RC" "y runs the resume"
    assert_contains "$OUT" "Rerun 2 case(s) and finalize 2" "the prompt states what will happen"
    assert_exists "$W/tags/beta/paramDatabase/paramTable.csv" "finalized"
}

test_run_delete_asks_before_deleting_previous_results() {
    export PARAMETRIC_CONFIRM=math
    new_suite ok
    eng_tty wrong -d
    assert_rc 1 "$RC" "-d with a wrong answer aborts"
    assert_exists "$W/tags/alpha/parametricStudy/c1" "previous results kept"
}

# ---------------- type-to-confirm (the default for deletions) ----------------

test_type_to_confirm_tags() {
    new_suite ok
    eng_tty right -t beta
    assert_rc 0 "$RC" "typing the tag name confirms"
    assert_contains "$OUT" 'To confirm, type  "beta"' "the prompt names what will be lost"
    assert_contains "$OUT" "This cannot be undone" "warning shown"
    assert_missing "$W/tags/beta/parametricStudy" "deleted"
}

test_type_to_confirm_several_tags_and_case_insensitive() {
    new_suite ok
    eng_tty upper -t alpha beta
    assert_rc 0 "$RC" "upper case is accepted"
    assert_contains "$OUT" 'type  "alpha beta"' "all names must be typed"
    assert_eq "gamma" "$(tags_in_dict)" "both deleted"
}

test_type_to_confirm_rejects() {
    new_suite ok
    local mode
    for mode in wrong empty text; do
        eng_tty $mode -t beta
        assert_rc 1 "$RC" "$mode answer cancels"
        assert_exists "$W/tags/beta/parametricStudy/c5" "nothing deleted after a $mode answer"
    done
    eng_tty wrong -t beta
    assert_contains "$OUT" "nothing was changed" "message"
    eng_tty empty -t beta
    assert_contains "$OUT" "Cancelled; nothing was changed" "message for Enter"
}

test_type_to_confirm_cases_count() {
    new_suite ok
    eng_tty right -D c1 c2 c3
    assert_rc 0 "$RC" "typing 'delete 3' confirms"
    assert_contains "$OUT" 'type  "delete 3"' "the count of cases is the phrase"
    assert_missing "$W/tags/alpha/parametricStudy/c3" "deleted"
    eng_tty wrong -D c4
    assert_rc 1 "$RC" "wrong phrase cancels"
}

test_type_to_confirm_clean_uses_folder_name() {
    new_suite ok
    eng_tty wrong -x
    assert_rc 1 "$RC" "wrong"
    assert_exists "$W/tags/alpha/parametricStudy/c1" "kept"
    eng_tty right -x
    assert_rc 0 "$RC" "right"
    assert_contains "$OUT" 'type  "suite"' "the case folder name is the phrase"
}

test_math_is_still_available_and_used_for_milder_actions() {
    new_suite ok
    # renumbering and merging stay arithmetic even in the default mode
    eng_tty right --renumber-tags beta -S 20
    assert_rc 0 "$RC" "renumber"
    assert_contains "$OUT" "Safety check: what is" "arithmetic question"
}
