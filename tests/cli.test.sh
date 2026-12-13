#!/bin/bash
# Command-line parsing: every option, its short form, aliases, and the human
# mistakes (conflicting commands, missing values, misplaced modifiers).
# Everything here uses --dry-run or fails before touching a suite.

# expect_error <expected text> <engine args...>   (runs without a case dir)
expect_error() {
    local needle=$1
    shift
    OUT=$("$ENGINE" "$@" 2>&1 </dev/null)
    RC=$?
    assert_rc 1 "$RC" "exit 1 for: $*"
    assert_contains "$OUT" "$needle" "message for: $*"
}

test_help_and_version() {
    local flag
    for flag in -h --help help; do
        OUT=$("$ENGINE" $flag 2>&1)
        RC=$?
        assert_rc 0 "$RC" "$flag exits 0"
        assert_contains "$OUT" "Usage:" "$flag prints usage"
        assert_contains "$OUT" "--metadata" "$flag documents --metadata"
        assert_contains "$OUT" "Examples" "$flag has examples"
    done
    OUT=$("$ENGINE" -V 2>&1); RC=$?
    assert_rc 0 "$RC" "-V exits 0"
    assert_contains "$OUT" "allParametric 2." "-V prints the version"
    OUT=$("$ENGINE" --version 2>&1)
    assert_contains "$OUT" "allParametric" "--version prints the version"

    # help wins even next to bad options
    OUT=$("$ENGINE" --bogus -h 2>&1); RC=$?
    assert_rc 0 "$RC" "-h wins over an unknown option"
    OUT=$("$ENGINE" -x -m -h 2>&1); RC=$?
    assert_rc 0 "$RC" "-h wins over conflicting commands"
}

test_help_covers_every_option() {
    local opt help
    help=$("$ENGINE" -h 2>&1)
    for opt in --append --backup --delete --metadata --status --resume --clean \
               --delete-tags --delete-cases --terminate --reason --rerun --case --renumber \
               --renumber-tags --start --force --purge --merge-tags --tag \
               --dry-run --yes --save-on-failure --check --export --history --version \
               --help --completion; do
        assert_contains "$help" -- "$opt" "help mentions $opt"
    done
    for opt in "-a," "-b," "-d," "-m," "-l," "-r," "-x," "-t," "-D," "-X," "-W," "-R," "-c," "-N," "-S," \
               "-f," "-M," "-T," "-n," "-y," "-s," "-k," "-e," "-H," "-V," "-h,"; do
        assert_contains "$help" "$opt" "help lists short $opt"
    done
}

test_unknown_and_malformed() {
    expect_error "Unknown option: --bogus" --bogus
    expect_error "Unknown option: -Z" -Z
    expect_error "Unknown option: -Q" -yQ
    expect_error "requires a value" -c
    expect_error "requires a value" -S
    expect_error "requires a value" --start -y
    expect_error "requires a value" --renumber
}

test_conflicting_commands() {
    local pair
    for pair in "-x -m" "-m -l" "-r -x" "-x -t a" "-m -c c1" "-l -M" "-r -R c1" "-D c1 -t a" "-t a --renumber-tags b" "-N 1-5 --renumber-tags b" "-e -m" "-H -m"; do
        OUT=$("$ENGINE" $pair 2>&1 </dev/null); RC=$?
        assert_rc 1 "$RC" "conflict rejected: $pair"
        assert_contains "$OUT" "Cannot combine" "conflict message: $pair"
    done
}

test_run_mode_conflicts() {
    expect_error "Cannot combine" -a -d
    expect_error "Cannot combine" -d -b
    expect_error "Cannot combine" -b -a
    expect_error "only applies to a run" -a -x
    expect_error "only applies to a run" -d -m
    expect_error "only applies to a run" -b -t a
    expect_error "only applies to a run" -a -r
    expect_error "only applies to a run" -d -l
}

test_missing_lists() {
    expect_error "needs at least one case name" -R
    expect_error "needs at least one case name" -D
    expect_error "needs at least one tag" -t
    expect_error "needs at least one tag" --renumber-tags
    expect_error "needs at least one tag" -T
    expect_error "needs at least one tag" -N 1-5 -t
}

test_value_validation() {
    expect_error "Invalid range" -N abc
    expect_error "Invalid range" -N 5
    expect_error "Invalid range" -N 1-
    expect_error "requires a value" -N -5
    expect_error "start must not exceed end" -N 10-5
    expect_error "positive integer" --renumber-tags a -S 0
    expect_error "positive integer" --renumber-tags a -S abc
    expect_error "requires a value" --renumber-tags a -S -3
    expect_error "positive integer" -N 1-5 -S 1.5
}

test_modifier_misuse() {
    expect_error "--start only applies" -S 3 -x
    expect_error "--start only applies" -S 3
    expect_error "--force only applies" -f -x
    expect_error "--force only applies" -t a -f
    expect_error "--purge only applies" --purge -x
    expect_error "--purge only applies" --purge -D c1
    expect_error "does not apply" -n -m
    expect_error "does not apply" -n -l
    expect_error "does not apply" -n -c c1
    expect_error "does not apply" -n
    expect_error "--tag does not apply" -T a -m
    expect_error "--tag does not apply" -T a -l
    expect_error "name the tags directly" -T a -t b
    expect_error "name the tags directly" -T a --renumber-tags b
    expect_error "name the tags directly" -T a -N 1-5
    expect_error "--save-on-failure only applies" -s -x
    expect_error "--save-on-failure only applies" -s -m
}

test_positional_mistakes() {
    new_suite ok
    eng -r c1 c2
    assert_rc 1 "$RC" "-r with case names rejected"
    assert_contains "$OUT" "use -R <case...>" "hint points to -R"

    OUT=$("$ENGINE" "$W" "$W" -m 2>&1 </dev/null); RC=$?
    assert_rc 1 "$RC" "two case directories rejected"
    assert_contains "$OUT" "Unexpected argument" "message names the extra argument"

    OUT=$("$ENGINE" "$W/nope" -m 2>&1 </dev/null); RC=$?
    assert_rc 1 "$RC" "missing case dir"
    assert_contains "$OUT" "Case directory not found" "missing dir message"

    mkdir -p "$T_ROOT/plain"
    OUT=$("$ENGINE" "$T_ROOT/plain" -m 2>&1 </dev/null); RC=$?
    assert_rc 1 "$RC" "dir without paramDict rejected"
    assert_contains "$OUT" "paramDict not found" "paramDict message"
}

test_case_dir_after_list_option() {
    new_suite ok
    OUT=$("$ENGINE" -t beta "$W" -n 2>&1 </dev/null); RC=$?
    assert_rc 0 "$RC" "case dir after a list option is recognised"
    assert_contains "$OUT" "Delete tags" "tag deletion plan shown"
    assert_contains "$OUT" "Tags to keep         alpha gamma" "beta only"
}

test_options_any_order_and_bundles() {
    new_suite ok
    local variant
    for variant in "-t beta -n" "-n -t beta" "-nt beta" "-tn beta" "--dry-run --delete-tags beta" "--delete-tags=beta --dry-run"; do
        OUT=$("$ENGINE" "$W" $variant 2>&1 </dev/null); RC=$?
        assert_rc 0 "$RC" "accepted: $variant"
        assert_contains "$OUT" "Tags to keep         alpha gamma" "same plan: $variant"
    done
    assert_eq "alpha beta gamma" "$(tags_in_dict)" "dry runs changed nothing"
}

test_equals_forms() {
    new_suite ok
    OUT=$("$ENGINE" "$W" --renumber-tags=beta --start=20 -n 2>&1 </dev/null); RC=$?
    assert_rc 0 "$RC" "--name=value accepted"
    assert_contains "$OUT" "c5               c20" "start 20 applied"
}

test_legacy_aliases() {
    new_suite ok
    local alias
    for alias in --suite-status --status -l; do
        eng $alias
        assert_rc 0 "$RC" "$alias works"
        assert_contains "$OUT" "Tag status" "$alias prints the status table"
    done
    for alias in --run-info --metadata -m; do
        eng $alias
        assert_rc 0 "$RC" "$alias works"
        assert_contains "$OUT" "Main metadata" "$alias prints metadata"
    done
    for alias in --rerun-unfinished --resume -r; do
        eng $alias --dry-run
        assert_rc 0 "$RC" "$alias --dry-run works"
        assert_contains "$OUT" "Nothing to resume" "$alias reports a finished suite"
    done
    eng --tags beta -r -n
    assert_rc 0 "$RC" "--tags alias accepted"
    eng --renumber-cases 1-4 -t beta gamma -n
    assert_rc 0 "$RC" "--renumber-cases alias accepted"
    eng --delete-tags beta --remove-tag-dirs -n
    assert_rc 0 "$RC" "--remove-tag-dirs alias accepted"
    eng --reset-sequence
    assert_rc 0 "$RC" "--reset-sequence still answers"
    assert_contains "$OUT" "no longer needed" "--reset-sequence explains the removal"
    assert_contains "$OUT" "Next case" "--reset-sequence shows the next case"
}

test_run_from_inside_case_dir() {
    new_suite ok
    eng_cwd -l
    assert_rc 0 "$RC" "no case dir argument uses the current directory"
    assert_contains "$OUT" "Tag status" "status printed"
    eng_cwd -t beta -n
    assert_rc 0 "$RC" "-t works from inside the case"
}

test_banner_shows_command() {
    new_suite ok
    eng -l
    assert_contains "$OUT" "Command              suite-status" "banner shows the command"
    assert_not_contains "$OUT" "--backup" "banner does not claim --backup for a status query"
}

test_double_dash_ends_options() {
    new_suite ok
    OUT=$("$ENGINE" -t beta -n -- "$W" 2>&1 </dev/null); RC=$?
    assert_rc 0 "$RC" "positional after -- becomes the case dir"
    assert_contains "$OUT" "Delete tags" "plan shown"
}

test_history_option() {
    new_suite ok
    eng -H
    assert_rc 0 "$RC" "-H works"
    assert_contains "$OUT" "Suite run completed" "history shows the run"
    eng -H 1
    assert_rc 0 "$RC" "-H 1 works"
    assert_contains "$OUT" "Showing the newest 1 of" "limited to one entry"
    eng --history 2
    assert_contains "$OUT" "Showing the newest 2 of" "--history N works"
    # -H does not swallow a following directory
    OUT=$("$ENGINE" -H "$W" 2>&1 </dev/null); RC=$?
    assert_rc 0 "$RC" "-H followed by a directory"
}

test_completion_script_printed() {
    OUT=$("$ENGINE" --completion 2>&1); RC=$?
    assert_rc 0 "$RC" "--completion exits 0"
    assert_contains "$OUT" "complete -F _allParametric allParametric" "registers the completion"
}

test_worker_mode_ignores_cli() {
    # Workers are started by the engine with a bare case directory.
    new_suite ok
    OUT=$(PARAMETRIC_WORKER=1 PARAMETRIC_JOB_FILE=/nonexistent "$ENGINE" "$W" 2>&1 </dev/null); RC=$?
    assert_rc 1 "$RC" "worker without a job file fails"
    assert_contains "$OUT" "Worker job file not found" "worker message"
}

test_static_syntax() {
    local f
    for f in "$ENGINE_DIR"/allParametric "$ENGINE_DIR"/core/*.sh "$ENGINE_DIR"/core/completion.bash \
             "$ENGINE_DIR"/tests/*.sh; do
        if bash -n "$f" 2>/dev/null; then t_ok "syntax $f"; else t_fail "syntax error in $f"; fi
    done
}

test_numbers_are_normalised_and_bounded() {
    new_suite ok
    expect_error "below 1000000000" --renumber-tags a -S 99999999999999999999
    expect_error "too large" -N 1-99999999999999999999
    OUT=$(PARAMETRIC_PARSE_ONLY=1 "$ENGINE" "$W" --renumber-tags beta -S 08 2>&1 </dev/null); RC=$?
    assert_rc 0 "$RC" "-S 08 accepted (not read as octal)"
    assert_contains "$OUT" "start=8" "normalised to 8"
    OUT=$(PARAMETRIC_PARSE_ONLY=1 "$ENGINE" "$W" -N 081-100 2>&1 </dev/null); RC=$?
    assert_contains "$OUT" "range=81-100" "range normalised"
    OUT=$(PARAMETRIC_PARSE_ONLY=1 "$ENGINE" "$W" -N 010-9 2>&1 </dev/null); RC=$?
    assert_rc 1 "$RC" "010-9 is 10-9 and rejected, not 8-9"
}
