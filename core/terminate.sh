#!/bin/bash

# --------------------------------------------------
# Terminate one running case on purpose
#
#   allParametric -X <case...> [-W "reason"]       (--terminate, --reason)
#
# Use it when the log shows a case is not going to converge.  Only the solver of
# that case is stopped; the running suite goes on with every other case.  The
# case counts as FINISHED (state DONE) with the note "terminated manually by
# <user>: <reason>": its files are archived like those of any finished case and,
# for a case on another node, pulled back to the master into the normal place
# (tags/<tag>/parametricStudy/<case>).  The reason is asked for when it is not
# given, and is kept in the case status, the result table, the archive
# (TERMINATED.txt) and parametricHistory.txt.
# --------------------------------------------------

# Script run where the solver lives.  $1 = pid of the case's Allrun.
terminate_kill_script() {
    cat <<'EOS'
pid=$1
kt() {
    local c
    for c in $(pgrep -P "$1" 2>/dev/null); do kt "$c" "$2"; done
    kill -"$2" "$1" 2>/dev/null
}
kt "$pid" TERM
for i in 1 2 3 4 5 6 7 8 9 10; do
    kill -0 "$pid" 2>/dev/null || exit 0
    sleep 1
done
kt "$pid" KILL
sleep 1
kill -0 "$pid" 2>/dev/null && exit 1
exit 0
EOS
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
    local baseDir workDir termFile pidFile pid label body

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

    ui_info "Stopping the solver of $label on ${LOC_NODE:-this machine} (pid $pid)"
    if [ "$LOC_RUNTIME" == "container" ] && [ "$LOC_TRANSPORT" == "ssh" ] && [ -n "$LOC_CONTAINER" ]; then
        terminate_kill_script | terminate_on_node ssh "$LOC_NODE" "docker exec -i '$LOC_CONTAINER' bash -s $pid"
    else
        terminate_kill_script | terminate_on_node "$LOC_TRANSPORT" "$LOC_NODE" "bash -s $pid"
    fi
    if [ $? -ne 0 ]; then
        ui_error "$label: the solver did not stop; check the node"
        terminate_on_node "$LOC_TRANSPORT" "$LOC_NODE" "rm -f '$termFile'" </dev/null
        return 1
    fi

    ui_ok "Solver of $label stopped"
    return 0
}
