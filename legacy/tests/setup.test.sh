#!/bin/bash
# -e / --export (PATH + tab completion in the start-up file) and the bash
# completion function itself.

export_home() {
    HOME_DIR="$T_ROOT/home"
    mkdir -p "$HOME_DIR"
    export HOME="$HOME_DIR"
    export SHELL=/bin/bash
    export PARAMETRIC_NO_RELOAD=1
}

test_export_writes_bashrc() {
    export_home
    OUT=$("$ENGINE" -e 2>&1 </dev/null); RC=$?
    assert_rc 0 "$RC" "-e succeeds"
    assert_contains "$OUT" "Added PATH and tab completion" "reports the action"
    assert_file_contains "$HOME/.bashrc" "export PATH=\"$ENGINE_DIR:\$PATH\"" "PATH line written"
    assert_file_contains "$HOME/.bashrc" "core/completion.bash" "completion sourced"
    assert_contains "$OUT" "source $HOME/.bashrc" "tells the user to source it"
    assert_contains "$OUT" "THIS terminal" "explains scope"
}

test_export_is_idempotent() {
    export_home
    "$ENGINE" -e >/dev/null 2>&1 </dev/null
    OUT=$("$ENGINE" -e 2>&1 </dev/null)
    assert_contains "$OUT" "Updated" "second run updates in place"
    assert_eq 1 "$(grep -c '>>> allParametric >>>' "$HOME/.bashrc")" "one managed block"
    assert_eq 1 "$(grep -c "export PATH=\"$ENGINE_DIR" "$HOME/.bashrc")" "one PATH line"
}

test_export_keeps_existing_content_and_migrates_old_line() {
    export_home
    printf '# my settings\nalias ll="ls -l"\n\n# OpenFOAM parametric study engine\nexport PATH="%s:$PATH"\n' "$ENGINE_DIR" > "$HOME/.bashrc"
    OUT=$("$ENGINE" -e 2>&1 </dev/null)
    assert_contains "$OUT" "Migrated" "old-style entry migrated"
    assert_file_contains "$HOME/.bashrc" 'alias ll="ls -l"' "user content kept"
    assert_eq 1 "$(grep -c "export PATH=\"$ENGINE_DIR" "$HOME/.bashrc")" "no duplicate PATH line"
}

test_export_updates_moved_directory() {
    export_home
    printf '%s\n' '# >>> allParametric >>>' \
        'export PATH="/old/location:$PATH"' \
        '[ -f "/old/location/core/completion.bash" ] && . "/old/location/core/completion.bash"' \
        '# <<< allParametric <<<' > "$HOME/.bashrc"
    "$ENGINE" -e >/dev/null 2>&1 </dev/null
    assert_file_lacks "$HOME/.bashrc" "/old/location" "stale path removed"
    assert_file_contains "$HOME/.bashrc" "$ENGINE_DIR" "new path written"
}

test_export_creates_missing_bashrc() {
    export_home
    rm -f "$HOME/.bashrc"
    "$ENGINE" -e >/dev/null 2>&1 </dev/null
    assert_exists "$HOME/.bashrc" "created"
}

test_export_zsh_has_no_bash_completion() {
    export_home
    export SHELL=/usr/bin/zsh
    "$ENGINE" -e >/dev/null 2>&1 </dev/null
    assert_exists "$HOME/.zshrc" "zsh start-up file used"
    assert_file_lacks "$HOME/.zshrc" "completion.bash" "bash-only completion is not written to zshrc"
    assert_file_contains "$HOME/.zshrc" "export PATH" "PATH line written"
}

test_export_unwritable_rc() {
    export_home
    mkdir -p "$HOME/.bashrc"      # a directory: cannot be written
    OUT=$("$ENGINE" -e 2>&1 </dev/null); RC=$?
    assert_rc 1 "$RC" "failure is reported"
    assert_contains "$OUT" "Could not write" "message"
}

test_sourced_export_applies_immediately() {
    export_home
    OUT=$(bash -c "PATH=/usr/bin:/bin; source '$ENGINE' -e; echo PATH=\$PATH; type -t _allParametric; command -v allParametric" 2>&1 </dev/null)
    assert_contains "$OUT" "PATH=$ENGINE_DIR:" "PATH updated in the sourcing shell"
    assert_contains "$OUT" "function" "completion function loaded"
    assert_contains "$OUT" "Active in this shell" "message"
    assert_file_contains "$HOME/.bashrc" "allParametric" "bashrc written as well"
}

test_sourcing_other_commands_does_not_kill_the_shell() {
    export_home
    OUT=$(bash -c "source '$ENGINE' -m; echo STILL_ALIVE rc=\$?" 2>&1 </dev/null)
    assert_contains "$OUT" "only '-e' can be sourced" "refused with a message"
    assert_contains "$OUT" "STILL_ALIVE" "the calling shell survives"
    OUT=$(bash -c "source '$ENGINE' --bogus; echo STILL_ALIVE" 2>&1 </dev/null)
    assert_contains "$OUT" "STILL_ALIVE" "even for an unknown option"
    OUT=$(bash -c "source '$ENGINE' -h >/dev/null; echo STILL_ALIVE" 2>&1 </dev/null)
    assert_contains "$OUT" "STILL_ALIVE" "help can be sourced safely"
}

# --- the completion function ---------------------------------------------

complete_words() {
    # complete_words <cword index> words...  (the first word is the command)
    local idx=$1
    shift
    ENGINE_DIR=$ENGINE_DIR bash -c '
        source "$ENGINE_DIR/core/completion.bash"
        idx=$1; shift
        COMP_WORDS=("$@")
        COMP_CWORD=$idx
        _allParametric
        printf "%s\n" "${COMPREPLY[@]}"
    ' _ "$idx" "$@" 2>/dev/null
}

test_completion_options() {
    local out
    out=$(complete_words 1 allParametric --de)
    assert_contains "$out" "--delete" "--de -> --delete"
    assert_contains "$out" "--delete-tags" "--de -> --delete-tags"
    assert_contains "$out" "--delete-cases" "--de -> --delete-cases"
    out=$(complete_words 1 allParametric -)
    assert_contains "$out" "--metadata" "lists --metadata"
    assert_contains "$out" "-m" "lists -m"
    out=$(complete_words 1 allParametric --res)
    assert_eq "--resume" "$out" "--res -> --resume"
}

test_completion_tag_and_case_names() {
    new_suite ok
    local out
    out=$(complete_words 3 allParametric "$W" -t "")
    assert_contains "$out" "alpha" "tags offered after -t"
    assert_contains "$out" "gamma" "all tags offered"
    out=$(complete_words 3 allParametric "$W" -T "b")
    assert_eq "beta" "$out" "prefix filters tags"
    out=$(complete_words 3 allParametric "$W" -R "c1")
    assert_contains "$out" "c1" "cases offered after -R"
    assert_contains "$out" "c10" "c1 prefix includes c10"
    assert_not_contains "$out" "c2" "and filters others"
    out=$(complete_words 3 allParametric "$W" -D "c1")
    assert_contains "$out" "c12" "cases offered after -D"
    out=$(complete_words 3 allParametric "$W" -c "c9")
    assert_contains "$out" "c9" "cases offered after -c"
    out=$(complete_words 3 allParametric "$W" -S "")
    assert_eq "" "$out" "nothing offered for a number"
}

test_completion_uses_current_directory() {
    new_suite ok
    local out
    out=$(cd "$W" && ENGINE_DIR=$ENGINE_DIR bash -c '
        source "$ENGINE_DIR/core/completion.bash"
        COMP_WORDS=(allParametric -t ""); COMP_CWORD=2
        _allParametric; printf "%s\n" "${COMPREPLY[@]}"' 2>/dev/null)
    assert_contains "$out" "beta" "tags come from the current directory when no case dir is given"
}

test_completion_registered_for_both_spellings() {
    local out
    out=$(ENGINE_DIR=$ENGINE_DIR bash -c 'source "$ENGINE_DIR/core/completion.bash"; complete -p allParametric ./allParametric' 2>&1)
    assert_contains "$out" "allParametric" "registered for allParametric"
    assert_contains "$out" "./allParametric" "registered for ./allParametric"
}
