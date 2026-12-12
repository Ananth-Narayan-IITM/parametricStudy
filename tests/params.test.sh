#!/bin/bash
# Parameter handling: geoParameters (variables of the .geo file changed with
# sed), the checks that stop a run with a bad parameter, the -k / --check
# report, unknown-key warnings, and the warnings for -a and -r.

geo_tag() {
    # geo_tag <tag>: M stays in calculationScript, Nx and Ny live in the .geo file
    local d="$W/tags/$1"
    cat > "$d/Mesh/x.geo" <<'EOF'
L = 2;
  Nx = 10;   // cells in x
Ny=5; // cells in y
Point(1) = {0, 0, 0, 1.0};
EOF
    sed -i 's/^parameters .*/parameters (M Nx Ny);/; /^M (/d; /^T (/d' "$d/system/paramDict"
    cat >> "$d/system/paramDict" <<'EOF'
geoParameters (Nx Ny);
M (1 2);
Nx (50 100);
Ny (7);
EOF
}

test_slow_geo_parameters_are_changed_with_sed() {
    new_suite empty
    geo_tag alpha
    eng -d -y -T alpha
    assert_rc 0 "$RC" "run with geoParameters"
    # 2 M values x 2 Nx x 1 Ny = 4 cases; c1 = (M=1 Nx=50 Ny=7)
    local geo="$W/tags/alpha/parametricStudy/c1/Mesh/x.geo"
    assert_exists "$geo" "the changed .geo file is archived with the case"
    assert_file_contains "$geo" "  Nx = 50;   // cells in x" "Nx replaced; indentation and comment kept"
    assert_file_contains "$geo" "Ny=7;" "Ny replaced; the line style is kept"
    assert_file_contains "$geo" "L = 2;" "other lines untouched"
    assert_file_contains "$W/tags/alpha/parametricStudy/c4/Mesh/x.geo" "Nx = 100;" "last case has Nx 100"
    assert_file_contains "$W/tags/alpha/parametricStudy/c1/calculationScript" "M 1;" "M still comes from calculationScript"
    assert_file_lacks "$W/tags/alpha/parametricStudy/c1/calculationScript" "Nx" "geo parameters are not put into calculationScript"
    assert_file_contains "$W/tags/alpha/paramDatabase/caseMatrix.csv" "c1,1,50,7" "case matrix has all three values"
    assert_file_contains "$W/tags/alpha/Mesh/x.geo" "Nx = 10;" "the base .geo is never modified"
}

test_parameter_not_in_calculation_script_with_recommendation() {
    new_suite empty
    # Nx is in the .geo file but NOT declared as geoParameter
    cat > "$W/tags/alpha/Mesh/x.geo" <<'EOF'
Nx = 10;
EOF
    sed -i 's/^parameters .*/parameters (M Nx);/' "$W/tags/alpha/system/paramDict"
    echo 'Nx (50 100);' >> "$W/tags/alpha/system/paramDict"
    eng -d -y -T alpha
    assert_rc 1 "$RC" "the run is refused"
    assert_contains "$OUT" "parameter 'Nx' is not defined in calculationScript" "clear error"
    assert_contains "$OUT" "'Nx' is a variable of Mesh/x.geo" "it notices the variable is in the .geo file"
    assert_contains "$OUT" "geoParameters (Nx);" "and recommends the exact line to add"
    assert_contains "$OUT" "nothing was started" "nothing ran"
    assert_missing "$W/tags/alpha/parametricStudy" "no case was created"
    assert_missing "$W/tags/alpha/paramDatabase" "no database was created"
}

test_parameter_defined_nowhere() {
    new_suite empty
    sed -i 's/^parameters .*/parameters (M Zzz);/' "$W/tags/alpha/system/paramDict"
    echo 'Zzz (1 2);' >> "$W/tags/alpha/system/paramDict"
    eng -d -y -T alpha
    assert_rc 1 "$RC" "refused"
    assert_contains "$OUT" "parameter 'Zzz' is not defined in calculationScript" "error"
    assert_contains "$OUT" "add a line  Zzz <value>;  to calculationScript" "recommendation"
}

test_geo_parameter_missing_in_geo_file() {
    new_suite empty
    printf 'L = 2;\n' > "$W/tags/alpha/Mesh/x.geo"
    sed -i 's/^parameters .*/parameters (M Nx);/' "$W/tags/alpha/system/paramDict"
    printf 'Nx (50 100);\ngeoParameters (Nx);\n' >> "$W/tags/alpha/system/paramDict"
    eng -d -y -T alpha
    assert_rc 1 "$RC" "refused"
    assert_contains "$OUT" "no line 'Nx = <value>;' in Mesh/x.geo" "error names the file"
    assert_contains "$OUT" "add  Nx = <value>;" "recommendation"
}

test_geo_parameter_not_in_parameters() {
    new_suite empty
    echo 'geoParameters (Q);' >> "$W/tags/alpha/system/paramDict"
    eng -d -y -T alpha
    assert_rc 1 "$RC" "refused"
    assert_contains "$OUT" "geoParameters lists 'Q', which is not in parameters" "error"
}

test_calc_parameter_cannot_be_replaced() {
    new_suite empty
    echo 'M #calc "2.0*3";' >> "$W/tags/alpha/calculationScript"
    sed -i '/^M 1;/d' "$W/tags/alpha/calculationScript"
    eng -d -y -T alpha
    assert_rc 1 "$RC" "refused"
    assert_contains "$OUT" "defined with #calc" "error"
}

test_sets_row_width() {
    new_suite empty
    printf 'sets ( (1 2) (3) );\n' >> "$W/tags/alpha/system/paramDict"
    eng -d -y -T alpha
    assert_rc 1 "$RC" "refused"
    assert_contains "$OUT" "row(s) of 'sets' do not have 2 values" "error"
}

test_missing_value_list() {
    new_suite empty
    sed -i '/^T (/d' "$W/tags/alpha/system/paramDict"
    eng -d -y -T alpha
    assert_rc 1 "$RC" "refused"
    assert_contains "$OUT" "parameter 'T' has no value list" "error"
}

test_check_passes_on_a_good_suite() {
    new_suite ok
    eng -k
    assert_rc 0 "$RC" "-k on a healthy suite"
    assert_contains "$OUT" "tagged suite with 3 tag(s)" "suite summary"
    assert_contains "$OUT" "12 case(s) in total" "number of cases"
    assert_contains "$OUT" "parameters (M T) are all changeable" "parameters verified"
    assert_contains "$OUT" "foamDictionary available" "master check"
    assert_match "$OUT" "0 error" "no errors"
    assert_contains "$OUT" "everything needed for a run is in place" "verdict"
}

test_check_reports_everything_and_changes_nothing() {
    new_suite ok
    local before after
    before=$(cd "$W" && find . -type f -printf '%p %s %T@\n' | sort | md5sum)
    sed -i 's/^distributed false;/distibuted false;/' "$W/system/paramDict"
    rm -f "$W/tags/beta/Allrun"
    sed -i 's/^prefix .*/prefix zz;/' "$W/tags/gamma/system/paramDict"
    sed -i 's/^processors .*/processors 0;/' "$W/tags/alpha/system/paramDict"
    after=$(cd "$W" && find . -type f -printf '%p %s %T@\n' | sort | md5sum)
    eng -k
    assert_rc 1 "$RC" "errors give exit 1"
    assert_contains "$OUT" "unknown key 'distibuted' is ignored by the engine (did you mean 'distributed'?)" "typo in a key, with suggestion"
    assert_contains "$OUT" "tag beta: Allrun missing" "missing Allrun"
    assert_match "$OUT" "tag gamma: prefix 'zz' differs from" "prefix mismatch"
    assert_contains "$OUT" "tag alpha: processors '0' is not a positive integer" "processors"
    assert_match "$OUT" "[1-9][0-9]* error" "error count"
    # -k itself wrote nothing (history, suite files, ...)
    assert_missing "$W/parametricSuite/check" "no check files"
    assert_eq 0 "$(find "$W" -newer "$W/system/paramDict" -type f | grep -v 'system/paramDict$' | wc -l | tr -d ' ')" "no file changed after the paramDict edits"
}

test_check_tag_filter_and_plain_study() {
    new_suite ok
    eng -k -T alpha
    assert_contains "$OUT" "tagged suite with 1 tag(s): alpha" "only alpha"
    eng -k -T nosuch
    assert_rc 1 "$RC" "unknown tag"
    assert_contains "$OUT" "none of the requested tags" "message"
    new_suite single
    eng -k
    assert_rc 0 "$RC" "plain study"
    assert_contains "$OUT" "plain study, prefix c" "recognised"
}

test_check_geo_and_hints() {
    new_suite empty
    geo_tag alpha
    eng -k -T alpha
    assert_rc 0 "$RC" "a correct geoParameters setup passes"
    sed -i 's/^geoParameters .*/geoParameters (Nx);/' "$W/tags/alpha/system/paramDict"
    eng -k -T alpha
    assert_rc 1 "$RC" "Ny is no longer declared as geo parameter"
    assert_contains "$OUT" "parameter 'Ny' is not defined in calculationScript" "error"
    assert_contains "$OUT" "geoParameters (Ny);" "hint"
}

test_check_tag_nodes_positions() {
    new_suite empty
    make_distributed local
    printf 'all\nall\nall\nall\n' > "$W/system/tagNodes.conf"
    eng -k
    assert_contains "$OUT" "tagNodes file has 4 entries for 3 tag(s)" "too many entries"
    assert_rc 1 "$RC" "error"
    printf 'all\nall\n' > "$W/system/tagNodes.conf"
    eng -k
    assert_contains "$OUT" "tagNodes file has 2 entries for 3 tag(s); the rest use all nodes" "too few is a warning"
    printf 'all\nall\nall\n' > "$W/system/tagNodes.conf"
    eng -k
    assert_contains "$OUT" "tagNodes file: 3 entries match tagCases" "match"
}

test_check_nodes_local_and_ssh() {
    new_suite empty
    make_distributed ssh
    eng -k
    assert_rc 0 "$RC" "ssh node reachable"
    assert_contains "$OUT" "node fakenode (ssh)" "node listed"
    assert_contains "$OUT" "foamDictionary available in a non-interactive shell" "foamDictionary on the node"
    assert_contains "$OUT" "rsync and setsid present" "tools on the node"
    assert_contains "$OUT" "temp root writable" "temp root"
    assert_match "$OUT" "GB free" "disk space"
    OUT=$(FAKE_SSH_DOWN=fakenode "$ENGINE" "$W" -k 2>&1 </dev/null); RC=$?
    assert_rc 1 "$RC" "unreachable node is an error"
    assert_contains "$OUT" "node fakenode: cannot connect over ssh" "message"
    assert_contains "$OUT" "passwordless key" "hint"
    printf 'weird node line\n' > "$W/system/nodes.conf"
    eng -k
    assert_rc 1 "$RC" "bad nodes line"
    assert_contains "$OUT" "bad line" "message"
}

test_check_container_runtime_items() {
    new_suite empty
    make_distributed ssh
    printf 'workerRuntime container;\ncontainerImage no-such-image:0;\n' >> "$W/system/paramDict"
    eng -k
    assert_contains "$OUT" "node fakenode: docker" "docker is checked for the container runtime"
}

test_check_unknown_keys_warn_before_a_run() {
    new_suite empty
    sed -i 's/^availableCores .*/availableCoress auto;/' "$W/system/paramDict"
    eng -d -y -T alpha
    assert_contains "$OUT" "unknown key 'availableCoress'" "warned before the run"
    assert_contains "$OUT" "did you mean 'availableCores'" "with a suggestion"
}

test_resume_warns_when_matrix_and_paramdict_differ() {
    new_suite failed
    # beta's matrix holds M=99 (c5, c6) but the paramDict lists M (1 2)
    eng -r -n
    assert_contains "$OUT" "will run with values that system/paramDict does not list" "warning"
    assert_contains "$OUT" "beta/c5" "names the case"
    assert_contains "$OUT" "M=99" "and its value"
    assert_contains "$OUT" "caseMatrix.csv" "says how to change it"
    new_suite ok
    sed -i 's/^M (.*/M (1 2);/' "$W/tags/alpha/system/paramDict"
    mkdir -p "$W/tags/alpha/parametricStatus"
    printf 'state=FAILED\nstart=1\nend=2\nelapsed=1\nrc=1\nreason=x\nnode=n\n' > "$W/tags/alpha/parametricStatus/c1.status"
    eng -r -n
    assert_not_contains "$OUT" "does not list" "no warning when the values still match"
}

test_resume_warning_with_sets() {
    new_suite empty
    printf 'sets ( (1 1) (2 2) );\n' >> "$W/tags/alpha/system/paramDict"
    sed -i '/^M (/d; /^T (/d' "$W/tags/alpha/system/paramDict"
    printf 'caseMatrix\n' >/dev/null
    mkdir -p "$W/tags/alpha/paramDatabase" "$W/tags/alpha/parametricStatus"
    printf 'caseName,M,T\nc1,1,1\nc2,5,5\n' > "$W/tags/alpha/paramDatabase/caseMatrix.csv"
    mkdir -p "$W/tags/alpha/parametricStudy/c1" "$W/tags/alpha/parametricStudy/c2"
    printf 'state=FAILED\nstart=1\nend=2\nelapsed=1\nrc=1\nreason=x\nnode=n\n' > "$W/tags/alpha/parametricStatus/c1.status"
    printf 'state=FAILED\nstart=1\nend=2\nelapsed=1\nrc=1\nreason=x\nnode=n\n' > "$W/tags/alpha/parametricStatus/c2.status"
    eng -r -n
    assert_contains "$OUT" "alpha/c2" "c2 (5 5) is not one of the sets"
    assert_not_contains "$OUT" "alpha/c1: " "c1 (1 1) is"
}

test_slow_append_warns_about_repeated_values() {
    new_suite ok
    eng -a -y -T alpha
    assert_rc 0 "$RC" "-a runs"
    assert_contains "$OUT" "4 new case(s) repeat parameter values that already exist" "repeat warning"
    assert_match "$OUT" "c13 repeats c1 \(M=1 T=1\)" "names the repeated case"
    assert_contains "$OUT" "Was -a meant to add NEW values" "asks the question"
    # new values: no warning
    sed -i 's/^M (.*/M (3 4);/' "$W/tags/alpha/system/paramDict"
    eng -a -y -T alpha
    assert_not_contains "$OUT" "repeat parameter values" "new values are not flagged"
}

test_slow_single_study_geo_parameters() {
    new_suite single
    cat > "$W/Mesh/x.geo" <<'EOF'
Nx = 10;
EOF
    sed -i 's/^parameters .*/parameters (M Nx);/; /^T (/d' "$W/system/paramDict"
    printf 'geoParameters (Nx);\nNx (20 30);\n' >> "$W/system/paramDict"
    eng -d -y
    assert_rc 0 "$RC" "plain study with geoParameters"
    assert_file_contains "$W/parametricStudy/c1/Mesh/x.geo" "Nx = 20;" "changed in the archived .geo"
    assert_file_contains "$W/parametricStudy/c4/Mesh/x.geo" "Nx = 30;" "second value"
    sed -i 's/^geoParameters .*//' "$W/system/paramDict"
    eng -d -y
    assert_rc 1 "$RC" "without geoParameters the same setup is refused"
    assert_contains "$OUT" "geoParameters (Nx);" "with the recommendation"
}
