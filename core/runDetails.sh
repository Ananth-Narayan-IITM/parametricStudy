#!/bin/bash
# --------------------------------------------------
# Detailed run wrapper
#
# All timing, logging, progress, and summary code lives
# here.  The actual case commands stay in AllrunSimple.
# --------------------------------------------------

resolve_time_zone() {
    local tz=${1:-Asia/Kolkata}

    [ -n "$tz" ] || tz=Asia/Kolkata

    if [ -e "/usr/share/zoneinfo/$tz" ]; then
        printf '%s' "$tz"
        return 0
    fi
    case "$tz" in
        Asia/Kolkata|Asia/Calcutta) printf 'IST-5:30' ;;
        Asia/Dubai)                 printf '<+04>-4' ;;
        UTC|Etc/UTC|GMT|Etc/GMT)    printf 'UTC0' ;;
        [+-][0-9][0-9]:[0-9][0-9])
            if [ "${tz:0:1}" == "+" ]; then
                printf 'UTC-%s:%s' "${tz:1:2}" "${tz:4:2}"
            else
                printf 'UTC+%s:%s' "${tz:1:2}" "${tz:4:2}"
            fi
            ;;
        *) printf '%s' "$tz" ;;
    esac
}

log_timestamp() {
    TZ="${LOG_TIMEZONE:-Asia/Kolkata}" date '+%Y-%m-%d %H:%M:%S'
}

format_time() {
    local seconds=${1:-0}
    [ "$seconds" -lt 0 ] && seconds=0
    printf '%02d:%02d:%02d' \
        $((seconds / 3600)) \
        $(((seconds % 3600) / 60)) \
        $((seconds % 60))
}

print_header() {
    printf '\n'
    printf '%s\n' "------------------------------------------------------------"
    printf ' %-14s %s\n' "Case" "$CASE_NAME"
    printf ' %-14s %s\n' "Tag" "${PARAMETRIC_TAG:-untagged}"
    printf ' %-14s %s\n' "Solver" "$solver"
    printf ' %-14s %s\n' "User" "${runUserName:-unknown}"
    printf ' %-14s %s\n' "Node" "${nodeName:-unknown}"
    printf ' %-14s %s\n' "IP" "${runNodeIp:-unknown}"
    [ -n "${runSshIp:-}" ] && printf ' %-14s %s\n' "SSH from" "$runSshIp"
    printf ' %-14s %s\n' "Identity source" "${runIdentitySource:-unknown}"
    printf ' %-14s %s\n' "Cores" "$cores"
    printf ' %-14s %s\n' "Mode" "$([ "$RUN_PARALLEL" == "1" ] && echo parallel || echo serial)"
    printf ' %-14s %s\n' "Mesh" "$meshFile"
    printf ' %-14s %s\n' "Time zone" "${LOG_TIMEZONE:-Asia/Kolkata}"
    printf ' %-14s %s\n' "Log" "$LOG_FILE"
    printf '%s\n' "------------------------------------------------------------"
}

print_failure() {
    local rc=${1:-1}
    local elapsed=$(( $(date +%s) - TOTAL_START ))

    printf '%s\n' "------------------------------------------------------------"
    printf ' %-14s %s\n' "Status" "FAILED"
    printf ' %-14s %s\n' "Case" "$CASE_NAME"
    printf ' %-14s %s\n' "Elapsed" "$(format_time "$elapsed")"
    printf ' %-14s %s\n' "Log" "$LOG_FILE"
    printf '%s\n' "------------------------------------------------------------"
}

run_logged() {
    local label=$1
    shift

    local start end elapsed rc

    STEP=$((STEP + 1))

    printf '  [%d/%d] %-20s ' "$STEP" "$TOTAL_STEPS" "$label"

    {
        printf '\n===== %s =====\n' "$label"
        printf 'Command : %s\n' "$*"
        printf 'Started : %s\n' "$(log_timestamp)"
    } >> "$LOG_FILE"

    start=$(date +%s)

    if "$@" >> "$LOG_FILE" 2>&1; then
        rc=0
    else
        rc=$?
    fi

    end=$(date +%s)
    elapsed=$((end - start))

    {
        printf 'Finished: %s\n' "$(log_timestamp)"
        printf 'Status  : %s\n' "$rc"
    } >> "$LOG_FILE"

    if [ "$rc" -eq 0 ]; then
        printf 'ok    %s\n' "$(format_time "$elapsed")"
    else
        printf 'FAIL  %s\n' "$(format_time "$elapsed")"
    fi

    return "$rc"
}

run_step() {
    local label=$1
    shift

    run_logged "$label" "$@" || {
        RUN_RC=$?
        printf 'step "%s" failed with exit code %s\n' "$label" "$RUN_RC" > runFailure
        print_failure "$RUN_RC" | tee -a "$LOG_FILE"
        return "$RUN_RC"
    }
}

run_detailed_case() {

    PARAM_DICT="${PARAM_DICT:-system/paramDict}"
    paramTimeZone=$(foamDictionary "$PARAM_DICT" -entry logTimeZone -value 2>/dev/null | tr -d '"[:space:]')
    LOG_TIMEZONE=$(resolve_time_zone "${paramTimeZone:-${LOG_TIMEZONE:-Asia/Kolkata}}")
    export LOG_TIMEZONE
    # Child commands (AllrunSimple, runScript.py, foamRun, ...) inherit TZ,
    # so their own "Started on ..." lines are local time too.
    export TZ="$LOG_TIMEZONE"

    solver=$(foamDictionary "$PARAM_DICT" -entry solver -value 2>/dev/null)
    cores=${NP:-$(foamDictionary "$PARAM_DICT" -entry processors -value 2>/dev/null)}
    meshFile=$(foamDictionary "$PARAM_DICT" -entry meshFile -value 2>/dev/null | tr -d '"')
    nodeName=$(foamDictionary "$PARAM_DICT" -entry node -value 2>/dev/null | tr -d '"')
    runUserName=$(foamDictionary "$PARAM_DICT" -entry runUser -value 2>/dev/null | tr -d '"')
    runNodeIp=$(foamDictionary "$PARAM_DICT" -entry nodeIp -value 2>/dev/null | tr -d '"')
    runSshIp=$(foamDictionary "$PARAM_DICT" -entry sshIp -value 2>/dev/null | tr -d '"')
    runIdentitySource=$(foamDictionary "$PARAM_DICT" -entry identitySource -value 2>/dev/null | tr -d '"')

    runUserName=${runUserName:-${runUser:-unknown}}
    runNodeIp=${runNodeIp:-${nodeIp:-unknown}}
    runSshIp=${runSshIp:-${sshIp:-}}
    runIdentitySource=${runIdentitySource:-${identitySource:-unknown}}
    nodeName=${nodeName:-${node:-${runUserName}@${runNodeIp}}}

    if [ -z "$cores" ] || ! [[ "$cores" =~ ^[0-9]+$ ]] || [ "$cores" -lt 1 ]; then
        cores=1
    fi

    if [ "$cores" -gt 1 ]; then
        RUN_PARALLEL=1
    else
        RUN_PARALLEL=0
    fi

    LOG_FILE="${RUN_LOG_FILE:-${LOG_FILE:-log.Allrun.full}}"
    CASE_NAME="${CASE_NAME:-$(basename "$PWD")}"
    mkdir -p "$(dirname "$LOG_FILE")"
    rm -f runFailure
    : > "$LOG_FILE"

    TOTAL_STEPS=1
    STEP=0
    TOTAL_START=$(date +%s)

    print_header | tee -a "$LOG_FILE"

    run_step "Case run" bash ./AllrunSimple || return $?

    TOTAL_ELAPSED=$(( $(date +%s) - TOTAL_START ))

    {
        printf '%s\n' "------------------------------------------------------------"
        printf ' %-14s %s\n' "Status" "COMPLETE"
        printf ' %-14s %s\n' "Case" "$CASE_NAME"
        printf ' %-14s %s\n' "Elapsed" "$(format_time "$TOTAL_ELAPSED")"
        printf ' %-14s %s\n' "Log" "$LOG_FILE"
        printf '%s\n' "------------------------------------------------------------"
    } | tee -a "$LOG_FILE"

    return 0
}
