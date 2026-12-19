#!/bin/bash

# --------------------------------------------------
# Terminate one running case on purpose
#
#   allParametric -X <case...> [-W "reason"]       (--terminate, --reason)
#
# Use it when the log shows a case is not going to converge.  The solver is not
# killed: an empty file ABORT is created in the working folder of the case, and the
# controlDict of the case makes OpenFOAM write its data and stop when that file
# appears (a kill can lose the data of the current write time).  Only that case
# is affected; the running suite goes on with every other case.  The
# case counts as FINISHED (state DONE) with the note "terminated manually by
# <user>: <reason>": its files are archived like those of any finished case and,
# for a case on another node, pulled back to the master into the normal place
# (tags/<tag>/parametricStudy/<case>).  The reason is asked for when it is not
# given, and is kept in the case status, the result table, the archive
# (TERMINATED.txt) and parametricHistory.txt.
# --------------------------------------------------

# Script run where the solver lives: wait until the solver (pid $1) has stopped,
# at most $2 seconds.  Exit 0 = stopped, 1 = still running.
terminate_wait_script() {
    cat <<'EOS'
pid=$1
limit=$2
i=0
while [ "$i" -lt "$limit" ]; do
    kill -0 "$pid" 2>/dev/null || exit 0
    sleep 1
    i=$((i + 1))
done
kill -0 "$pid" 2>/dev/null && exit 1
exit 0
EOS
}

# Seconds -X waits for the solver to stop after ABORT (paramDict terminateWait)
terminate_wait_seconds() {
    local v
    v=$(foamDictionary "$CASE_DIR/system/paramDict" -entry terminateWait -value 2>/dev/null | tr -d '"[:space:]')
    if [[ "$v" =~ ^[0-9]+$ ]] && [ "$((10#$v))" -ge 1 ]; then
        printf '%s' "$((10#$v))"
    else
        [ -n "$v" ] && ui_warn "terminateWait must be a number of seconds >= 1 (got '$v'); using 120" >&2
        printf '120'
    fi
}

# Run a command text on the node of a case.  Sets nothing; returns its status.
#   terminate_on_node <transport> <node> <command text>   (stdin is passed on)
terminate_on_node() {
    local transport=$1 node=$2
    shift 2

    if [ "$transport" == "local" ]; then
        bash -c "$*"
    else
        ssh -o BatchMode=yes -o ConnectTimeout=10 "$node" "$*"
    fi
}

# Find the running case.  Prints "tag<TAB>case" or returns 1.
terminate_resolve() {
    local query=$1 tag caseName statusFile st
    local -a hits=()

    if [[ "$query" == */* ]]; then
        tag=${query%%/*}
        caseName=${query#*/}
        statusFile="$CASE_DIR/tags/$tag/parametricStatus/$caseName.status"
        [ -f "$statusFile" ] || return 1
        printf '%s\t%s\n' "$tag" "$caseName"
        return 0
    fi

    if [ "${TAGGED_SUITE:-0}" -eq 1 ]; then
        shopt -s nullglob
        for statusFile in "$CASE_DIR"/tags/*/parametricStatus/"$query".status; do
            tag=${statusFile#"$CASE_DIR"/tags/}
            tag=${tag%%/*}
            hits+=("$tag")
        done
        shopt -u nullglob
        [ ${#hits[@]} -eq 1 ] || return 1
        printf '%s\t%s\n' "${hits[0]}" "$query"
    else
        [ -f "$CASE_DIR/parametricStatus/$query.status" ] || return 1
        printf -- '-\t%s\n' "$query"
    fi
}

terminate_cases() {
    local -a queries=("$@")
    local -a resolved=() tags=() names=()
    local query line tag caseName state statusDir
    local reason answer by now

    # ---- which cases ----
    for query in "${queries[@]}"; do
        if ! line=$(terminate_resolve "$query"); then
            ui_error "No such case under this study: $query"
            ui_info "Only a case that has been started can be terminated; -l shows the running ones"
            return 1
        fi
        IFS=$'\t' read -r tag caseName <<< "$line"
        [ "$tag" == "-" ] && tag=""
        suite_tag_in_list "$tag|$caseName" "${resolved[@]}" && continue
        resolved+=("$tag|$caseName")
        tags+=("$tag")
        names+=("$caseName")
    done

    # ---- must be RUNNING ----
    local i
    for ((i=0;i<${#names[@]};i++)); do
        tag=${tags[$i]}
        caseName=${names[$i]}
        statusDir="$CASE_DIR${tag:+/tags/$tag}/parametricStatus"
        PARAMETRIC_STATUS_DIR="$statusDir" status_load "$caseName"
        state=${ST_STATE:-unknown}
        if [ "$state" != "RUNNING" ]; then
            ui_error "${tag:+$tag/}$caseName is $state; only a RUNNING case can be terminated"
            case "$state" in
                QUEUED) ui_info "It has not started yet; remove it later with -D, or let it run" ;;
                DONE|FAILED) ui_info "It is already finished; -c ${caseName} shows how it ended" ;;
            esac
            return 1
        fi
    done

    # ---- the reason ----
    reason=${TERMINATE_REASON:-}
    if [ -z "$reason" ]; then
        if [ -t 0 ]; then
            printf '\n  %sTerminate%s %s\n' "$UI_RED$UI_BOLD" "$UI_RESET" "$(printf '%s ' "${names[@]}")"
            printf '  %sThe solver is stopped; the files that exist are kept and the case counts as finished.%s\n' "$UI_DIM" "$UI_RESET"
            read -r -p "  Reason for terminating (needed; Enter alone cancels): " reason
        else
            ui_error "A reason is required: add  --reason \"why\"  (-W)"
            return 1
        fi
    fi
    reason=$(printf '%s' "$reason" | tr '\n\r' '  ' | sed -E 's/^ +//; s/ +$//')
    if [ -z "$reason" ]; then
        ui_info "Cancelled; nothing was stopped"
        return 1
    fi

    by=$(history_actor)
    now=$(date +%s)

    ui_section "Terminate"
    ui_kv "Cases" "$(for ((i=0;i<${#names[@]};i++)); do printf '%s%s ' "${tags[$i]:+${tags[$i]}/}" "${names[$i]}"; done)"
    ui_kv "Reason" "$reason"

    if [ "${DRY_RUN:-0}" -eq 1 ]; then
        ui_info "Dry run; nothing was stopped"
        return 0
    fi

    local rc=0 failed=()
    local -a doneList=()
    for ((i=0;i<${#names[@]};i++)); do
        if terminate_one "${tags[$i]}" "${names[$i]}" "$reason" "$by" "$now"; then
            doneList+=("${tags[$i]:+${tags[$i]}/}${names[$i]}@${TERM_NODE:-local}")
        else
            failed+=("${tags[$i]:+${tags[$i]}/}${names[$i]}")
            rc=1
        fi
    done

    if [ ${#doneList[@]} -gt 0 ]; then
        history_log "Case terminated manually" \
            "Cases: ${doneList[*]}" \
            "Reason: $reason" \
            "Counted as finished (DONE); the files are archived and pulled back by the running suite"
        ui_info "The running suite archives the case and pulls its files back; follow it with -c <case> or -l"
    fi
    [ ${#failed[@]} -gt 0 ] && ui_error "Not terminated: ${failed[*]}"
    return "$rc"
}

# Stop the solver of one case.  Sets TERM_NODE.
terminate_one() {
    local tag=$1 caseName=$2 reason=$3 by=$4 now=$5
    local LOC_NODE="" LOC_TRANSPORT=local LOC_RUNTIME=openfoam LOC_ROOT="" LOC_CONTAINER=""
    local baseDir workDir termFile pidFile pid label body abortFile waitSec
    TERM_STILL_RUNNING=0

    label="${tag:+$tag/}$caseName"
    baseDir="$CASE_DIR${tag:+/tags/$tag}"

    if [ -f "$SUITE_ROOT/running/$tag.$caseName" ]; then
        # a job on another node (or a local worker of the distributed scheduler)
        # shellcheck disable=SC1090
        . "$SUITE_ROOT/running/$tag.$caseName"
        workDir="$LOC_ROOT/case/parametricWork/$caseName"
        termFile="$LOC_ROOT/case/parametricStatus/$caseName.terminate"
    else
        workDir="$baseDir/parametricWork/$caseName"
        termFile="$baseDir/parametricStatus/$caseName.terminate"
    fi
    pidFile="$workDir/.allrun.pid"
    TERM_NODE=${LOC_NODE:-local}

    pid=$(terminate_on_node "$LOC_TRANSPORT" "$LOC_NODE" "cat '$pidFile' 2>/dev/null" </dev/null || true)
    if ! [[ "$pid" =~ ^[0-9]+$ ]]; then
        ui_error "$label: no solver is running (it may still be starting, or it just finished); try again in a moment"
        return 1
    fi

    body=$(printf 'time=%s\nby=%s\ncomment=%s\n' "$now" "$by" "$reason")
    if ! printf '%s\n' "$body" | terminate_on_node "$LOC_TRANSPORT" "$LOC_NODE" "cat > '$termFile'"; then
        ui_error "$label: could not leave the termination note on ${LOC_NODE:-this machine}"
        return 1
    fi

    # ABORT in the working folder of the case: OpenFOAM writes and stops by itself
    abortFile="$workDir/ABORT"
    if ! terminate_on_node "$LOC_TRANSPORT" "$LOC_NODE" "touch '$abortFile'" </dev/null; then
        ui_error "$label: could not create $abortFile on ${LOC_NODE:-this machine}"
        terminate_on_node "$LOC_TRANSPORT" "$LOC_NODE" "rm -f '$termFile'" </dev/null
        return 1
    fi
    waitSec=$(terminate_wait_seconds)
    ui_info "Asked the solver of $label on ${LOC_NODE:-this machine} (pid $pid) to write and stop (file ABORT); waiting up to ${waitSec}s"
    if [ "$LOC_RUNTIME" == "container" ] && [ "$LOC_TRANSPORT" == "ssh" ] && [ -n "$LOC_CONTAINER" ]; then
        terminate_wait_script | terminate_on_node ssh "$LOC_NODE" "docker exec -i '$LOC_CONTAINER' bash -s $pid $waitSec"
    else
        terminate_wait_script | terminate_on_node "$LOC_TRANSPORT" "$LOC_NODE" "bash -s $pid $waitSec"
    fi
    if [ $? -ne 0 ]; then
        # not killed: it may be in the middle of a long write; the note stays, so the
        # case is recorded as terminated when the solver ends
        ui_warn "$label: the solver is still running after ${waitSec}s; ABORT stays in place and it stops at its next check"
        ui_info "It is recorded as terminated when it ends.  If it never stops, the controlDict does not watch the file ABORT"
        TERM_STILL_RUNNING=1
        return 0
    fi

    ui_ok "Solver of $label stopped"
    return 0
}
