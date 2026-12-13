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
    assert_eq "alpha beta gamma" "$(tags_in_dict)" "tagCases is unchanged: the tag stays configured"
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
    assert_match "$(grep '^c5,' "$W/tags/beta/paramDatabase/paramTable.csv")" ",FAILED," "nothing changed"
    sed -i 's/^c5,99,/c5,1,/; s/^c6,99,/c6,1,/' "$W/tags/beta/paramDatabase/caseMatrix.csv"
    eng_tty yes -r
    assert_rc 0 "$RC" "y runs the resume"
    assert_contains "$OUT" "Rerun 2 case(s) and finalize 0" "the prompt states what will happen"
    assert_exists "$W/tags/beta/paramDatabase/paramTable.csv" "finalized"
}

test_run_delete_asks_before_deleting_previous_results() {
    export PARAMETRIC_CONFIRM=math
    new_suite ok
    eng_tty wrong -d
    assert_rc 1 "$RC" "-d with a wrong answer aborts"
    assert_exists "$W/tags/alpha/parametricStudy/c1" "previous results kept"
}

# ---------------- captcha (the default for deletions) ----------------

test_captcha_confirms_a_tag_deletion() {
    new_suite ok
    eng_tty right -t beta
    assert_rc 0 "$RC" "typing the captcha confirms"
    assert_match "$OUT" "Captcha: +. \| . \| . \| . \| . \| ." "six characters, separated by bars"
    assert_contains "$OUT" "About to delete: beta" "the prompt names what will be lost"
    assert_contains "$OUT" "This cannot be undone" "warning shown"
    assert_missing "$W/tags/beta/parametricStudy" "deleted"
}

test_captcha_names_what_is_deleted_for_each_command() {
    new_suite ok
    eng_tty right -t alpha beta
    assert_contains "$OUT" "About to delete: alpha beta" "several tags"
    new_suite ok
    eng_tty right -D c1 c2 c3
    assert_contains "$OUT" "About to delete: 3 case(s)" "cases are counted"
    assert_missing "$W/tags/alpha/parametricStudy/c3" "deleted"
    new_suite ok
    eng_tty right -x
    assert_contains "$OUT" "About to delete: suite" "clean names the case folder"
}

test_captcha_rejects() {
    new_suite ok
    local mode
    for mode in wrong empty text upper short; do
        eng_tty $mode -t beta
        assert_rc 1 "$RC" "$mode answer cancels"
        assert_exists "$W/tags/beta/parametricStudy/c5" "nothing deleted after a $mode answer"
    done
    eng_tty wrong -t beta
    assert_contains "$OUT" "not the captcha" "message for a wrong answer"
    eng_tty empty -t beta
    assert_contains "$OUT" "Cancelled; nothing was changed" "message for Enter"
}

test_captcha_case_matters() {
    new_suite ok
    eng_tty upper -t beta
    assert_rc 1 "$RC" "the swapped-case code is wrong (the code has upper and lower case letters)"
    assert_exists "$W/tags/beta/parametricStudy/c5" "kept"
}

test_captcha_accepts_the_displayed_form_with_spaces_and_bars() {
    new_suite ok
    eng_tty spaced -t beta
    assert_rc 0 "$RC" "typing it as shown (with bars and spaces) is tolerated"
    assert_missing "$W/tags/beta/parametricStudy" "deleted"
}

test_captcha_is_new_every_time() {
    new_suite ok
    local a b
    eng_tty empty -t beta; a=$(printf '%s' "$OUT" | grep 'Captcha:' | head -1)
    eng_tty empty -t beta; b=$(printf '%s' "$OUT" | grep 'Captcha:' | head -1)
    assert_match "$a" "Captcha:" "first shown"
    [ "$a" != "$b" ] && t_ok "two prompts show different codes" || t_fail "two prompts showed the same code: $a"
}

test_every_destructive_command_uses_the_captcha() {
    new_suite ok
    eng_tty right --renumber-tags beta -S 20
    assert_rc 0 "$RC" "renumber"
    assert_contains "$OUT" "Captcha:" "renumbering asks for the captcha"
    eng_tty right -M
    assert_rc 0 "$RC" "merge"
    assert_contains "$OUT" "Captcha:" "merging asks for the captcha"
}

test_math_is_still_available_with_an_environment_variable() {
    export PARAMETRIC_CONFIRM=math
    new_suite ok
    eng_tty right -t beta
    assert_rc 0 "$RC" "arithmetic answer accepted"
    assert_contains "$OUT" "Safety check: what is" "arithmetic question"
    assert_not_contains "$OUT" "Captcha:" "no captcha in math mode"
}
