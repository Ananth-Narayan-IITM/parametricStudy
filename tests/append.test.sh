#!/bin/bash
# --append-from: cases of another study folder are added to this one with the next free numbers.

# The study that is read: tags alpha (new parameters, c1-c4) and beta (the same parameters as the
# beta of the default study, c5-c8).  Built once per test run; never changed by the tests.
golden_other() {
    local g="$(cache_dir)/other" tmp
    if [ ! -d "$g" ]; then
        tmp="$g.build.$$"
        make_suite "$tmp" alpha beta
        sed -i 's/^M (.*/M (5 6);/' "$tmp/tags/alpha/system/paramDict"
        "$ENGINE" "$tmp" -d -y </dev/null >"$tmp.log" 2>&1 || { echo "golden_other build failed"; tail -20 "$tmp.log"; }
        mv "$tmp" "$g" 2>/dev/null || rm -rf "$tmp"
    fi
    printf '%s' "$g"
}

# S = a private copy of the folder that is read
new_other() {
    local g
    g=$(golden_other)
    S="$T_ROOT/other"
    rm -rf "$S"
    cp -a "$g" "$S"
}

tree_sum() {
    ( cd "$1" && find . -type f -print0 | sort -z | xargs -0 md5sum 2>/dev/null | md5sum | cut -d' ' -f1 )
}

archives_of() { list_archives "$W" "$1"; }

clean_out() { printf '%s\n' "$OUT" | sed 's/\x1b\[[0-9;]*m//g'; }

test_append_dry_run_changes_nothing() {
    new_suite ok
    new_other
    local before after srcBefore
    before=$(tree_sum "$W"); srcBefore=$(tree_sum "$S")
    eng --append-from "$S" -n
    assert_rc_out 0 "$RC" "dry run"
    assert_contains "$OUT" "Append plan" "the plan is shown"
    assert_contains "$OUT" "Dry run; nothing was changed" "and says it changed nothing"
    assert_eq "$before" "$(tree_sum "$W")" "the study is untouched"
    assert_eq "$srcBefore" "$(tree_sum "$S")" "the folder is untouched"
}

test_append_numbers_continue_after_the_highest() {
    new_suite ok
    new_other
    local srcBefore
    srcBefore=$(tree_sum "$S")
    # the study ends at c12; the folder has c1..c8 (alpha c1-c4 new parameters, beta c5-c8 the same as here)
    eng --append-from "$S" --on-duplicate keep -y
    assert_rc_out 0 "$RC" "append"
    assert_contains "$OUT" "c13 .. c20" "the new numbers"
    assert_eq "c1 c2 c3 c4 c13 c14 c15 c16" "$(archives_of alpha)" "alpha holds its own cases and the new ones in order"
    assert_eq "c5 c6 c7 c8 c17 c18 c19 c20" "$(archives_of beta)" "beta likewise"
    assert_eq "c9 c10 c11 c12" "$(archives_of gamma)" "gamma is untouched"
    assert_eq "$srcBefore" "$(tree_sum "$S")" "the folder that was read is untouched"
    local caseM
    caseM=$(cut -d, -f1,2,3 "$W/tags/alpha/paramDatabase/caseMatrix.csv" | tr '\n' ' ')
    assert_contains "$caseM" "c13,5,1" "alpha matrix: the old c1 (M=5 T=1) is c13"
    assert_contains "$caseM" "c16,6,2" "alpha matrix: the old c4 (M=6 T=2) is c16"
    assert_eq "9" "$(wc -l < "$W/tags/alpha/paramDatabase/paramTable.csv" | tr -d ' ')" "paramTable has the 4 old and 4 new rows (+ header)"
    assert_contains "$(grep '^c13,' "$W/tags/alpha/paramDatabase/paramTable.csv")" "-c13" "the job id follows the new name"
    assert_not_contains "$(grep '^c13,' "$W/tags/alpha/paramDatabase/paramTable.csv")" "-c1," "and not the old one"
    assert_contains "$(cat "$W/parametricSuite/caseIndex.csv")" "alpha,c13,13" "the case index knows the new cases"
    assert_contains "$(cat "$W/parametricSuite/sequence")" "nextCase=21" "the next case number moved on"
    assert_contains "$(history_top)" "Cases appended from another study" "history entry"
    assert_contains "$(history_top)" "alpha: c1 -> c13" "the old -> new names are in the history"
    local jd
    jd=$(ls -d "$W"/parametricImport/*/ | head -1)
    assert_file_contains "${jd}map.tsv" "c1	alpha	c13	alpha" "the map is kept"
    assert_exists "${jd}backup" "the replaced tables are backed up"
}

test_append_keeps_the_result_folder_content() {
    new_suite ok
    new_other
    eng --append-from "$S" --on-duplicate keep -y
    assert_rc_out 0 "$RC" "append"
    assert_exists "$W/tags/alpha/parametricStudy/c13/1/result" "the solver output is there"
    assert_eq "$(cat "$S/tags/alpha/parametricStudy/c1/1/result")" "$(cat "$W/tags/alpha/parametricStudy/c13/1/result")" "and identical"
}

test_append_skips_duplicates_on_request() {
    new_suite ok
    new_other
    eng --append-from "$S" --on-duplicate skip -y
    assert_rc_out 0 "$RC" "append"
    assert_contains "$OUT" "4 skipped as duplicates" "the skipped count"
    assert_eq "c1 c2 c3 c4 c13 c14 c15 c16" "$(archives_of alpha)" "the new alpha cases"
    assert_eq "c5 c6 c7 c8" "$(archives_of beta)" "beta cases exist already: nothing added"
    assert_contains "$(clean_out)" "duplicate of c5: skipped" "the plan says which case it duplicates"
}

test_append_twice_adds_nothing_with_skip() {
    new_suite ok
    new_other
    eng --append-from "$S" --on-duplicate skip -y
    assert_rc_out 0 "$RC" "first append"
    local sum
    sum=$(tree_sum "$W")
    eng --append-from "$S" --on-duplicate skip -y
    assert_rc_out 0 "$RC" "second append"
    assert_contains "$OUT" "Nothing to append" "everything exists already"
    assert_eq "$sum" "$(tree_sum "$W")" "nothing changed"
}

test_append_duplicates_need_a_decision_without_a_terminal() {
    new_suite ok
    new_other
    local before
    before=$(tree_sum "$W")
    eng --append-from "$S"
    assert_rc 1 "$RC" "no answer possible"
    assert_contains "$OUT" "--on-duplicate keep" "tells what to say"
    assert_eq "$before" "$(tree_sum "$W")" "nothing changed"
}

test_append_asks_about_duplicates() {
    new_suite ok
    new_other
    eng_tty choose:s --append-from "$S"
    assert_eq "0" "$RC" "answered skip"
    assert_contains "$OUT" "Same tag and same parameter values" "the duplicates are listed"
    assert_eq "c5 c6 c7 c8" "$(archives_of beta)" "skipped"
    assert_eq "c1 c2 c3 c4 c13 c14 c15 c16" "$(archives_of alpha)" "the new ones are in"
}

test_append_asks_and_keeps() {
    new_suite ok
    new_other
    eng_tty choose:k --append-from "$S"
    assert_eq "0" "$RC" "answered keep"
    assert_eq "c5 c6 c7 c8 c17 c18 c19 c20" "$(archives_of beta)" "kept under new numbers"
}

test_append_enter_cancels() {
    new_suite ok
    new_other
    local before
    before=$(tree_sum "$W")
    eng_tty choose: --append-from "$S"
    assert_eq "1" "$RC" "Enter cancels"
    assert_contains "$OUT" "Cancelled" "said"
    assert_eq "$before" "$(tree_sum "$W")" "nothing changed"
}

test_append_confirmation_without_yes_needs_a_terminal() {
    new_suite ok
    new_other
    local before
    before=$(tree_sum "$W")
    eng --append-from "$S" --on-duplicate skip
    assert_rc 1 "$RC" "no terminal, no --yes"
    assert_contains "$OUT" "--yes" "tells to use it"
    assert_eq "$before" "$(tree_sum "$W")" "nothing changed"
}

test_append_everything_into_one_tag() {
    new_suite ok
    new_other
    eng --append-from "$S" --tag gamma --on-duplicate keep -y
    assert_rc_out 0 "$RC" "append into gamma"
    assert_eq "c9 c10 c11 c12 c13 c14 c15 c16 c17 c18 c19 c20" "$(archives_of gamma)" "all eight went to gamma"
    assert_eq "c1 c2 c3 c4" "$(archives_of alpha)" "alpha untouched"
    assert_contains "$(grep '^c13,' "$W/tags/gamma/paramDatabase/paramTable.csv")" ",gamma," "the tag column says gamma"
}

test_append_duplicates_are_judged_inside_the_target_tag() {
    new_suite ok
    new_other
    # the folder's beta has the parameters of the study's beta AND gamma; into alpha nothing is a duplicate
    # of the study's alpha for the folder's beta?  (alpha here has M 1 2: the same) -> it is
    eng --append-from "$S" --tag alpha -n
    assert_rc_out 0 "$RC" "dry run"
    assert_contains "$(clean_out)" "same as c1" "the folder's c5 equals the study's alpha c1"
}

test_append_tag_errors() {
    new_suite ok
    new_other
    eng --append-from "$S" --tag nosuch -y
    assert_rc 1 "$RC" "unknown tag"
    assert_contains "$OUT" "no tag 'nosuch'" "says which"
    eng --append-from "$S" --tag alpha beta -y
    assert_rc 1 "$RC" "two tags"
    assert_contains "$OUT" "takes one tag" "says why"
    eng --append-from "$S" --tag -y
    assert_rc 1 "$RC" "--tag without a name"
    # the folder has tag delta which the study does not have
    mkdir -p "$S/tags/delta/paramDatabase"
    printf 'caseName,M,T\nc9,1,1\n' > "$S/tags/delta/paramDatabase/caseMatrix.csv"
    eng --append-from "$S" -y --on-duplicate keep
    assert_rc 1 "$RC" "a tag of the folder that the study lacks"
    assert_contains "$OUT" "no tag 'delta'" "says which"
    assert_contains "$OUT" "--tag <tag>" "and the way out"
}

test_append_flat_folder_into_tagged_study_needs_a_tag() {
    new_suite ok
    local flat="$T_ROOT/flat"
    rm -rf "$flat"
    cp -a "$(golden_single)" "$flat"
    eng --append-from "$flat" -y --on-duplicate keep
    assert_rc 1 "$RC" "no --tag"
    assert_contains "$OUT" "say which tag receives the cases" "asks for it"
    eng --append-from "$flat" --tag alpha -y --on-duplicate keep
    assert_rc_out 0 "$RC" "with --tag"
    assert_contains "$(archives_of alpha)" "c13" "the flat cases are in alpha now"
}

test_append_tagged_folder_into_a_study_without_tags_is_refused() {
    new_suite single
    new_other
    eng --append-from "$S" -y --on-duplicate keep
    assert_rc 1 "$RC" "refused"
    assert_contains "$OUT" "has no tags" "says why"
}

test_append_flat_study() {
    new_suite single
    local flat="$T_ROOT/flat"
    rm -rf "$flat"
    cp -a "$(golden_single)" "$flat"
    local n
    n=$(ls "$W/parametricStudy" | grep -c '^c')
    eng --append-from "$flat" --on-duplicate keep -y
    assert_rc_out 0 "$RC" "append into a study without tags"
    assert_eq "$((n * 2))" "$(ls "$W/parametricStudy" | grep -c '^c')" "twice as many cases"
    assert_exists "$W/parametricStudy/c$((n + 1))" "the first new case follows the last one"
    eng --append-from "$flat" --tag x -y
    assert_rc 1 "$RC" "--tag does not apply"
}

test_append_history_follows_the_cases() {
    new_suite ok
    new_other
    local before
    before=$(wc -l < "$W/paramTimings/observations.csv" | tr -d ' ')
    eng --append-from "$S" --on-duplicate keep -y
    assert_rc_out 0 "$RC" "append"
    assert_eq "$((before + 8))" "$(wc -l < "$W/paramTimings/observations.csv" | tr -d ' ')" "eight rows more"
    assert_eq "1" "$(awk -F, '$2 == "alpha" && $3 == "c13"' "$W/paramTimings/observations.csv" | wc -l | tr -d ' ')" "the row of the old c1 carries the new name"
    assert_eq "0" "$(awk -F, 'NR > 1 && $3 == "c1" && $2 == "alpha" && $14 == "M=5;T=1"' "$W/paramTimings/observations.csv" | wc -l | tr -d ' ')" "and the old name is not used for it"
}

test_append_history_follows_the_target_tag() {
    new_suite ok
    new_other
    eng --append-from "$S" --tag gamma --on-duplicate keep -y
    assert_rc_out 0 "$RC" "append"
    assert_eq "8" "$(awk -F, '$2 == "gamma" && $3 ~ /^c(1[3-9]|20)$/' "$W/paramTimings/observations.csv" | wc -l | tr -d ' ')" "the rows belong to gamma"
}

model_conflict_setup() {
    new_suite ok
    new_other
    printf 'kind,name,value\nrho,alpha,1.2000\nspeed,nodeX,1.1000\n' > "$W/paramTimings/model.csv"
    printf 'kind,name,value\nrho,alpha,1.5000\nspeed,nodeX,1.1001\nspeed,nodeY,0.8000\nrho,beta,1.3000\nrho,zeta,2.0000\n' > "$S/paramTimings/model.csv"
}

test_append_model_conflict_needs_a_choice_without_a_terminal() {
    model_conflict_setup
    eng --append-from "$S" --on-duplicate keep -y
    # -y keeps the study's values
    assert_rc_out 0 "$RC" "-y"
    assert_contains "$OUT" "The two models disagree" "the conflict is shown"
    assert_contains "$OUT" "rho,alpha" "the entry is named"
    assert_contains "$OUT" "1.2000" "with the value of the study"
    assert_contains "$OUT" "1.5000" "and the value of the folder"
    assert_eq "1.2000" "$(awk -F, '$1 == "rho" && $2 == "alpha" { print $3 }' "$W/paramTimings/model.csv")" "the study's value is kept"
    assert_eq "0.8000" "$(awk -F, '$1 == "speed" && $2 == "nodeY" { print $3 }' "$W/paramTimings/model.csv")" "an entry only the folder has is added"
    assert_eq "1.3000" "$(awk -F, '$1 == "rho" && $2 == "beta" { print $3 }' "$W/paramTimings/model.csv")" "a tag that was imported brings its learned value"
    assert_eq "0" "$(grep -c zeta "$W/paramTimings/model.csv")" "a tag that was not imported does not"
    assert_eq "1" "$(grep -c 'nodeX' "$W/paramTimings/model.csv")" "equal values (within 0.5%) are no conflict"
    assert_not_contains "$(clean_out)" "nodeX" "and are not listed"
}

test_append_model_conflict_without_yes_or_terminal_is_an_error() {
    model_conflict_setup
    local before
    before=$(tree_sum "$W")
    eng --append-from "$S" --on-duplicate skip
    assert_rc 1 "$RC" "no terminal"
    assert_contains "$OUT" "--prefer-model" "tells what to say"
    assert_eq "$before" "$(tree_sum "$W")" "nothing changed"
}

test_append_prefer_model_incoming_and_existing() {
    model_conflict_setup
    eng --append-from "$S" --on-duplicate skip --prefer-model incoming -y
    assert_rc_out 0 "$RC" "incoming"
    assert_eq "1.5000" "$(awk -F, '$1 == "rho" && $2 == "alpha" { print $3 }' "$W/paramTimings/model.csv")" "the folder's value wins"
    model_conflict_setup
    eng --append-from "$S" --on-duplicate skip --prefer-model existing -y
    assert_rc_out 0 "$RC" "existing"
    assert_eq "1.2000" "$(awk -F, '$1 == "rho" && $2 == "alpha" { print $3 }' "$W/paramTimings/model.csv")" "the study's value wins"
}

test_append_asks_about_the_model() {
    model_conflict_setup
    eng_tty choose:s,i --append-from "$S"
    assert_eq "0" "$RC" "answered skip, then incoming"
    assert_eq "1.5000" "$(awk -F, '$1 == "rho" && $2 == "alpha" { print $3 }' "$W/paramTimings/model.csv")" "incoming was chosen"
    assert_contains "$OUT" "The two models disagree" "the question showed both models"
}

test_append_model_of_the_folder_is_used_when_the_study_has_none() {
    new_suite ok
    new_other
    rm -f "$W/paramTimings/model.csv"
    printf 'node,speed,host,wall,benchmark\nnodeZ,2.5000,,100,x\n' > "$S/paramTimings/nodeSpeed.csv"
    eng --append-from "$S" --on-duplicate skip -y
    assert_rc_out 0 "$RC" "append"
    assert_contains "$(cat "$W/paramTimings/nodeSpeed.csv")" "nodeZ,2.5000" "the node speed came along"
    assert_not_contains "$OUT" "disagree" "no conflict"
}

test_append_node_speed_conflict() {
    new_suite ok
    new_other
    printf 'node,speed,host,wall,benchmark\nnodeZ,1.0000,,100,x\n' > "$W/paramTimings/nodeSpeed.csv"
    printf 'node,speed,host,wall,benchmark\nnodeZ,2.0000,,100,x\nnodeW,0.5,,1,x\n' > "$S/paramTimings/nodeSpeed.csv"
    eng --append-from "$S" --on-duplicate skip --prefer-model incoming -y
    assert_rc_out 0 "$RC" "append"
    assert_contains "$(cat "$W/paramTimings/nodeSpeed.csv")" "nodeZ,2.0000" "incoming speed"
    assert_contains "$(cat "$W/paramTimings/nodeSpeed.csv")" "nodeW,0.5" "new node added"
    assert_eq "1" "$(grep -c nodeZ "$W/paramTimings/nodeSpeed.csv")" "one row per node"
}

test_append_the_default_model_is_never_touched() {
    new_suite ok
    new_other
    printf 'node,speed,host,wall,benchmark\nnodeZ,2.0000,,100,x\n' > "$S/paramTimings/nodeSpeed.csv"
    eng --append-from "$S" --on-duplicate skip -y
    assert_rc_out 0 "$RC" "append"
    assert_missing "$PARAMETRIC_MODEL_DIR/nodeSpeed.csv" "the default model gets nothing"
}

test_append_numbers_in_the_plan_match() {
    new_suite ok
    new_other
    eng --append-from "$S" --on-duplicate keep -y
    assert_rc_out 0 "$RC" "append"
    eng -P -a
    assert_rc_out 0 "$RC" "plan"
    assert_contains "$(clean_out)" "continues after c20" "-P -a continues after the appended cases"
}

test_append_crash_is_rolled_back_by_the_next_append() {
    new_suite ok
    new_other
    local before
    before=$(tree_sum "$W")
    PARAMETRIC_TEST_APPEND_CRASH=3 "$ENGINE" "$W" --append-from "$S" --on-duplicate keep -y >/dev/null 2>&1 </dev/null
    # killed half way: some folders were copied
    assert_exists "$(ls -d "$W"/parametricImport/*/ | head -1)IN_PROGRESS" "the journal says it did not finish"
    # the next append undoes it first, then does its own work with the numbers of a clean study
    eng --append-from "$S" --on-duplicate keep -y
    assert_rc_out 0 "$RC" "append again"
    assert_contains "$OUT" "rolling it back" "said"
    assert_eq "c1 c2 c3 c4 c13 c14 c15 c16" "$(archives_of alpha)" "alpha is complete and has no leftovers"
    assert_eq "c5 c6 c7 c8 c17 c18 c19 c20" "$(archives_of beta)" "beta likewise"
    assert_eq "21" "$(wc -l < "$W/paramTimings/observations.csv" | tr -d ' ')" "the history has each case once (header, 12 + 8 cases)"
    assert_contains "$(history_text)" "Interrupted import rolled back" "history mentions it"
}

test_append_refuses_bad_input() {
    new_suite ok
    new_other
    eng --append-from "$T_ROOT/does-not-exist" -y
    assert_rc 1 "$RC" "missing folder"
    assert_contains "$OUT" "Not a folder" "message"
    eng --append-from "$W" -y
    assert_rc 1 "$RC" "the study itself"
    assert_contains "$OUT" "this study itself" "message"
    mkdir -p "$T_ROOT/empty"
    eng --append-from "$T_ROOT/empty" -y
    assert_rc 1 "$RC" "a folder without cases"
    assert_contains "$OUT" "Nothing to append" "message"
    eng --append-from
    assert_rc 1 "$RC" "no folder named"
    eng --append-from "$S" --on-duplicate maybe -y
    assert_rc 1 "$RC" "bad --on-duplicate"
    eng --append-from "$S" --prefer-model both -y
    assert_rc 1 "$RC" "bad --prefer-model"
    eng --on-duplicate skip -P
    assert_rc 1 "$RC" "--on-duplicate belongs to --append-from"
    eng --append-from "$S" -a -y
    assert_rc 1 "$RC" "a run mode does not combine"
    eng --append-from "$S" -P
    assert_rc 1 "$RC" "two commands"
}

test_append_ignores_names_that_could_leave_the_folder() {
    new_suite ok
    new_other
    printf 'caseName,M,T\n../evil,1,1\nc1,5,1\n' > "$S/tags/alpha/paramDatabase/caseMatrix.csv"
    eng --append-from "$S" --on-duplicate keep -y
    assert_rc_out 0 "$RC" "append"
    assert_contains "$OUT" "unusual characters were ignored" "reported"
    assert_missing "$W/tags/evil" "nothing outside the study"
    assert_missing "$T_ROOT/evil" "nothing outside the study (2)"
}

test_append_refuses_a_folder_in_use() {
    new_suite ok
    new_other
    ( flock 8; sleep 6 ) 8>"$S/parametricSuite/suite.lock" &
    local pid=$!
    sleep 1
    eng --append-from "$S" --on-duplicate skip -y
    local rc=$RC
    kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
    assert_eq "1" "$rc" "refused while the folder is locked"
    assert_contains "$OUT" "in use" "message"
}

test_append_refuses_while_this_study_is_busy() {
    new_suite ok
    new_other
    ( flock 9; sleep 6 ) 9>"$W/parametricSuite/suite.lock" &
    local pid=$!
    sleep 1
    eng --append-from "$S" --on-duplicate skip -y
    local rc=$RC
    kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
    assert_eq "1" "$rc" "refused while another operation holds the suite lock"
    assert_contains "$OUT" "Another suite operation" "message"
}

test_append_into_the_merged_layout() {
    new_suite ok
    new_other
    eng -M -y
    assert_rc_out 0 "$RC" "merge the study into the main tree"
    eng --append-from "$S" --on-duplicate keep -y
    assert_rc_out 0 "$RC" "append"
    assert_exists "$W/parametricStudy/c13" "the new cases are in the main result tree"
    assert_contains "$(cut -d, -f1,2 "$W/paramDatabase/paramTable.csv" | tr '\n' ' ')" "c13,alpha" "with their tag"
    assert_contains "$(cut -d, -f1,2 "$W/paramDatabase/caseMatrix.csv" | tr '\n' ' ')" "c17,beta" "also in the matrix"
}

test_append_awk_table_merge_unit() {
    local d="$T_ROOT/awk" aw
    rm -rf "$d"; mkdir -p "$d"
    printf 'caseName,A,B\nc1,1,2\nc2,3,4\n' > "$d/dst.csv"
    printf 'caseName,B,C\nc1,20,30\nc2,40,50\nc3,60,70\n' > "$d/src.csv"
    printf 'c2\tc9\tt\nc1\tc8\tt\n' > "$d/map"
    for aw in awk mawk gawk; do
        command -v "$aw" >/dev/null 2>&1 || continue
        "$aw" -f "$ENGINE_DIR/core/append.awk" -v dst="$d/dst.csv" -v src="$d/src.csv" -v map="$d/map" -v tag=t -v wantTag=0 > "$d/out.csv"
        assert_eq "caseName,A,B,C|c1,1,2,|c2,3,4,|c9,,40,50|c8,,20,30" "$(tr '\n' '|' < "$d/out.csv" | sed 's/|$//')" "$aw: union of the columns, only the mapped cases, in the order of the map"
    done
    # no study table yet: the layout of the incoming one is used, with a tag column when asked
    for aw in awk mawk gawk; do
        command -v "$aw" >/dev/null 2>&1 || continue
        "$aw" -f "$ENGINE_DIR/core/append.awk" -v dst="" -v src="$d/src.csv" -v map="$d/map" -v tag=t -v wantTag=1 > "$d/out2.csv"
        assert_eq "caseName,tag,B,C|c9,t,40,50|c8,t,20,30" "$(tr '\n' '|' < "$d/out2.csv" | sed 's/|$//')" "$aw: new table with a tag column"
    done
    # a table that is not a case table
    printf 'x,y\n1,2\n' > "$d/bad.csv"
    ! awk -f "$ENGINE_DIR/core/append.awk" -v dst="" -v src="$d/bad.csv" -v map="$d/map" -v tag=t -v wantTag=0 > /dev/null 2>&1
    assert_rc 0 $? "a file that is not a case table is an error"
}

test_append_relative_path_means_where_you_are() {
    new_suite ok
    new_other
    local before
    # from the folder that holds both: the path is relative to it, not to the study
    ( cd "$T_ROOT" && "$ENGINE" "$W" --append-from other --on-duplicate skip -n >"$T_ROOT/rel.out" 2>&1 </dev/null )
    assert_rc 0 $? "a relative folder"
    assert_contains "$(cat "$T_ROOT/rel.out")" "Append plan" "found it"
}

test_append_folder_with_a_space_in_its_name() {
    new_suite ok
    new_other
    local sp="$T_ROOT/other copy"
    rm -rf "$sp"
    cp -a "$S" "$sp"
    eng --append-from "$sp" --on-duplicate skip -y
    assert_rc_out 0 "$RC" "append from a folder with a space"
    assert_eq "c1 c2 c3 c4 c13 c14 c15 c16" "$(archives_of alpha)" "the cases are in"
    assert_not_contains "$OUT" "assuming the same prefix" "the prefix of the folder was read"
}

test_append_a_prefix_that_differs() {
    new_suite ok
    new_other
    # the other machine called its cases v1..v8
    local d
    for d in "$S"/tags/*/parametricStudy; do
        for c in "$d"/c[0-9]*; do mv "$c" "$d/v${c##*/c}"; done
    done
    sed -i 's/^prefix .*/prefix v;/' "$S/system/paramDict"
    sed -i 's/^c\([0-9]\)/v\1/' "$S"/tags/*/paramDatabase/caseMatrix.csv "$S"/tags/*/paramDatabase/paramTable.csv
    eng --append-from "$S" --on-duplicate skip -y
    assert_rc_out 0 "$RC" "append"
    assert_eq "c1 c2 c3 c4 c13 c14 c15 c16" "$(archives_of alpha)" "the new cases take the prefix of this study"
}

test_append_a_study_with_failed_cases() {
    new_suite ok
    local f="$T_ROOT/failedcopy"
    rm -rf "$f"
    cp -a "$(golden_failed)" "$f"
    eng --append-from "$f" --on-duplicate keep -y
    assert_rc_out 0 "$RC" "append"
    assert_contains "$(cat "$W/tags/beta/paramDatabase/paramTable.csv")" "FAILED" "the failed case keeps its status"
    eng -l
    assert_rc_out 0 "$RC" "the study can be listed afterwards"
}

test_append_then_status_and_case_work() {
    new_suite ok
    new_other
    eng --append-from "$S" --on-duplicate keep -y
    assert_rc_out 0 "$RC" "append"
    eng -l
    assert_rc_out 0 "$RC" "-l"
    assert_contains "$(clean_out)" "c21" "-l shows the next case"
    eng -c c13
    assert_rc_out 0 "$RC" "-c on an appended case"
    eng -m
    assert_rc_out 0 "$RC" "-m"
}
