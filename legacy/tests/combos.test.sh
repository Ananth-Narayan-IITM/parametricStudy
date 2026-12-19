#!/bin/bash
# Every command against every modifier, and every pair of commands.
#
# The expectations below are written from the documented rules (help text and
# README section "Which options combine"), not derived from the code, so a
# change in behaviour shows up here.  PARAMETRIC_PARSE_ONLY=1 stops the engine
# after the command line is parsed and validated, so hundreds of combinations
# run in a few seconds without touching any study.

COMMANDS=("" "-m" "-l" "-r" "-R c1" "-c c1" "-D c1" "-t beta" "--renumber-tags beta" "-M" "-x" "-H" "-k" "-X c1" "-P" "-C" "--show-timings" "--forget-timings" "--append-from /tmp")
MODIFIERS=("-a" "-b" "-d" "-n" "-y" "-s" "--unlist" "--purge" "-T alpha" "-S 3" "-W why" "--schedule fifo" "--repeat 3" "--node nodeA" "--model" "--default" "--on-duplicate skip" "--prefer-model incoming")

cmd_kind() {
    case "$1" in
        "")                       echo run ;;
        "-m")                     echo metadata ;;
        "-l")                     echo status ;;
        "-r")                     echo resume ;;
        "-R c1")                  echo rerun ;;
        "-c c1")                  echo case ;;
        "-D c1")                  echo delcases ;;
        "-t beta")                echo deltags ;;
        "--renumber-tags beta")   echo rentags ;;
        "-M")                     echo merge ;;
        "-x")                     echo clean ;;
        "-H")                     echo history ;;
        "-k")                     echo check ;;
        "-X c1")                  echo terminate ;;
        "-P")                     echo plan ;;
        "-C")              echo calibrate ;;
        "--show-timings")         echo timings ;;
        "--forget-timings")       echo forget ;;
        "--append-from /tmp")     echo append ;;
    esac
}

# expected_valid <command kind> <modifier>  -> 0 valid, 1 must be rejected
expected_valid() {
    local kind=$1 mod=$2
    case "$mod" in
        -a|-b|-d)  [ "$kind" == run ] || [ "$kind" == plan ] ;;
        -y)        return 0 ;;
        -n)        case "$kind" in delcases|deltags|rentags|rerun|resume|clean|terminate|calibrate|forget|append) return 0 ;; *) return 1 ;; esac ;;
        -s)        return 0 ;;     # accepted and ignored: partial results are always written
        --unlist|--purge) [ "$kind" == deltags ] ;;
        "-T alpha") case "$kind" in run|clean|resume|merge|check|plan|calibrate|append) return 0 ;; *) return 1 ;; esac ;;
        "-S 3")    [ "$kind" == rentags ] ;;
        "-W why")  [ "$kind" == terminate ] ;;
        "--schedule fifo") case "$kind" in run|resume|plan) return 0 ;; *) return 1 ;; esac ;;
        "--repeat 3") [ "$kind" == calibrate ] ;;
        "--node nodeA") [ "$kind" == calibrate ] || [ "$kind" == forget ] ;;
        "--model") [ "$kind" == clean ] ;;
        "--default") [ "$kind" == calibrate ] || [ "$kind" == forget ] ;;
        "--on-duplicate skip"|"--prefer-model incoming") [ "$kind" == append ] ;;
    esac
}

parse_only() {
    OUT=$(PARAMETRIC_PARSE_ONLY=1 "$ENGINE" "$W" "$@" 2>&1 </dev/null)
    RC=$?
}

test_every_command_with_every_modifier() {
    new_suite ok
    local c m kind want bad=0 n=0
    for c in "${COMMANDS[@]}"; do
        kind=$(cmd_kind "$c")
        for m in "${MODIFIERS[@]}"; do
            # shellcheck disable=SC2086
            parse_only $c $m
            n=$((n + 1))
            if expected_valid "$kind" "$m"; then want=0; else want=1; fi
            if [ "$RC" -ne "$want" ]; then
                t_fail "[$c] with [$m]: expected exit $want, got $RC" "$OUT"
                bad=$((bad + 1))
            fi
        done
    done
    [ "$bad" -eq 0 ] && t_ok "all $n command/modifier combinations behave as documented"
}

test_every_pair_of_commands() {
    new_suite ok
    local a b ka kb bad=0 n=0 skip
    for a in "-m" "-l" "-r" "-R c1" "-c c1" "-D c1" "-t beta" "--renumber-tags beta" "-M" "-x" "-H" "-k" "-X c1" "-P" "-C" "--show-timings" "--forget-timings" "--append-from /tmp"; do
        for b in "-m" "-l" "-r" "-R c1" "-c c1" "-D c1" "-t beta" "--renumber-tags beta" "-M" "-x" "-H" "-k" "-X c1" "-P" "-C" "--show-timings" "--forget-timings" "--append-from /tmp"; do
            ka=$(cmd_kind "$a"); kb=$(cmd_kind "$b")
            # shellcheck disable=SC2086
            parse_only $a $b
            n=$((n + 1))
            if [ "$a" == "$b" ]; then
                # the same command twice is harmless
                [ "$RC" -eq 0 ] || { t_fail "[$a] twice rejected" "$OUT"; bad=$((bad + 1)); }
            else
                [ "$RC" -eq 1 ] || { t_fail "[$a] + [$b] must be rejected" "$OUT"; bad=$((bad + 1)); }
            fi
        done
    done
    [ "$bad" -eq 0 ] && t_ok "all $n command pairs behave as documented"
}

test_run_modes_are_mutually_exclusive() {
    new_suite ok
    local a b
    for a in -a -b -d; do
        for b in -a -b -d; do
            parse_only $a $b
            if [ "$a" == "$b" ]; then
                assert_rc 0 "$RC" "$a $b (same twice) is fine"
            else
                assert_rc 1 "$RC" "$a $b is rejected"
            fi
        done
    done
}

test_what_each_combination_means() {
    new_suite ok
    parse_only -t alpha beta --unlist -n
    assert_rc 0 "$RC" "-t with --unlist"
    assert_contains "$OUT" "command=delete-tags" "command"
    assert_contains "$OUT" "delete-tags=alpha beta" "tag list"
    assert_contains "$OUT" "unlist=1" "unlist"
    assert_contains "$OUT" "purge=0" "no purge"
    parse_only -t alpha --purge
    assert_contains "$OUT" "purge=1" "purge"
    assert_contains "$OUT" "unlist=1" "--purge implies --unlist"
    parse_only -T alpha beta -d -y
    assert_contains "$OUT" "mode=--delete" "run mode"
    assert_contains "$OUT" "tags=alpha beta" "tag filter"
    parse_only -R c1 c2 -y
    assert_contains "$OUT" "cases=c1 c2" "case list"
    parse_only -D c1 beta/c6 -n
    assert_contains "$OUT" "cases=c1 beta/c6" "delete-case list"
    parse_only -s
    assert_rc 0 "$RC" "-s is accepted and ignored"
}

test_flags_do_not_end_a_list() {
    new_suite ok
    parse_only -t alpha -n beta
    assert_contains "$OUT" "delete-tags=alpha beta" "a flag in the middle does not end the list"
    parse_only -R c1 -y c2
    assert_contains "$OUT" "cases=c1 c2" "same for -R"
    parse_only -T alpha -d beta
    assert_contains "$OUT" "tags=alpha beta" "same for -T"
    parse_only -t alpha -S 3 beta
    assert_rc 1 "$RC" "a value option does end the list (beta becomes a second case dir)"
}

test_a_value_never_looks_like_an_option() {
    new_suite ok
    parse_only -c -x
    assert_rc 1 "$RC" "-c followed by an option has no value"
    parse_only -S -y
    assert_rc 1 "$RC" "-S followed by an option has no value"
}

test_environment_does_not_leak_into_parsing() {
    new_suite ok
    # an exported variable with a command's name must not change anything
    COMMAND=clean MODE=--delete parse_only -m
    assert_contains "$OUT" "command=metadata" "environment COMMAND ignored"
    assert_contains "$OUT" "mode=none" "environment MODE ignored"
}
