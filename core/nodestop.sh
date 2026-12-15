#!/bin/bash

# --------------------------------------------------
# Take a node away from a RUNNING suite
#
#   allParametric --stop-node n3 n4 [--terminate] [-W "comment"]
#   allParametric --start-node n3 n4 [-W "comment"]
#
# For the moment somebody else needs a node.  The running suite stops giving new
# cases to the node and plans the rest without it; --start-node gives it back.
# Cases already running there finish (the node drains), or with --terminate they
# are stopped at once and counted as FAILED ("stopped: node n3 was taken ...");
# -r runs them again later.
#
# The state lives in parametricSuite/stopped.nodes and only for the suite that is
# running: the next run starts with every node of nodes.conf (edit that file to
# change the nodes for good).  Every stop and start is written to the history with
# the comment that was given.
# --------------------------------------------------

declare -gA DIST_NODE_STOPPED=()
NODESTOP_SIG=""

nodestop_file() { printf '%s/stopped.nodes' "$SUITE_ROOT"; }

# ---------------------------------------------------------------- master side

# Called by the scheduler every round: pick up --stop-node / --start-node.
# Returns 0 when something changed (the plan has to be calculated again).
nodestop_refresh() {
    local f sig node epoch by comment running
    local -A now=()
    f=$(nodestop_file)

    if [ -f "$f" ]; then
        sig=$(stat -c '%Y.%s' "$f" 2>/dev/null)
    else
        sig=""
    fi
    [ "$sig" == "$NODESTOP_SIG" ] && return 1
    NODESTOP_SIG=$sig

    if [ -f "$f" ]; then
        while IFS=$'\t' read -r node epoch by comment; do
            [ -n "$node" ] || continue
            now[$node]=1
            if [ -z "${DIST_NODE_STOPPED[$node]:-}" ] || [ "${DIST_NODE_STOPPED[$node]}" -eq 0 ]; then
                running=$(nodestop_running_on "$node")
                ui_warn "Node $node taken away by ${by:-someone}${comment:+: $comment}; no new cases start there ($running still running)"
                DIST_NODE_STOPPED[$node]=1
            fi
        done < "$f"
    fi
    for node in "${!DIST_NODE_STOPPED[@]}"; do
        if [ "${DIST_NODE_STOPPED[$node]}" -eq 1 ] && [ -z "${now[$node]:-}" ]; then
            DIST_NODE_STOPPED[$node]=0
            ui_ok "Node $node is back; the scheduler plans with it again"
        fi
    done
    sched_mark_dirty
    return 0
}

# cases running on a node, from the registry of running jobs
nodestop_running_on() {
    local node=$1 f n=0 LOC_NODE
    shopt -s nullglob
    for f in "$SUITE_ROOT"/running/*; do
        LOC_NODE=""
        # shellcheck disable=SC1090
        . "$f" 2>/dev/null
        [ "$LOC_NODE" == "$node" ] && n=$((n + 1))
    done
    shopt -u nullglob
    printf '%s' "$n"
}

# True when every online node is stopped
nodestop_all_stopped() {
    local node any=0
    for node in "${DIST_RANK_ORDER[@]}"; do
        [ "${DIST_NODE_ONLINE[$node]:-0}" -eq 1 ] || continue
        any=1
        [ "${DIST_NODE_STOPPED[$node]:-0}" -eq 1 ] || return 1
    done
    [ "$any" -eq 1 ]
}

nodestop_reset() {
    DIST_NODE_STOPPED=()
    NODESTOP_SIG=""
    rm -f "$(nodestop_file)" 2>/dev/null
}

# ---------------------------------------------------------------- commands

# 0 when a suite run holds the suite lock
nodestop_suite_running() {
    [ -f "$SUITE_ROOT/suite.lock" ] || return 1
    ( exec 8>"$SUITE_ROOT/suite.lock" && ! flock -n 8 )
}

nodestop_known_nodes() {
    sched_nodes_conf 2>/dev/null | cut -f1
}

# the comment: -W, or asked for on a terminal (Enter alone cancels)
nodestop_comment() {
    local what=$1 comment=${TERMINATE_REASON:-}
    if [ -z "$comment" ]; then
        if [ -t 0 ]; then
            printf '\n  %s%s%s\n' "$UI_RED$UI_BOLD" "$what" "$UI_RESET"
            read -r -p "  Comment for the history (who needs the node and why; Enter alone cancels): " comment
        else
            ui_error "A comment is required: add  --reason \"why\"  (-W)"
            return 1
        fi
    fi
    comment=$(printf '%s' "$comment" | tr '\n\r\t' '   ' | sed -E 's/^ +//; s/ +$//')
    if [ -z "$comment" ]; then
        ui_info "Cancelled; nothing was changed"
        return 1
    fi
    NODESTOP_COMMENT=$comment
    return 0
}

nodestop_check_names() {
    local -a want=("$@")
    local node known bad=()
    mapfile -t known < <(nodestop_known_nodes)
    for node in "${want[@]}"; do
        printf '%s\n' "${known[@]}" | grep -qxF -- "$node" || bad+=("$node")
    done
    if [ ${#bad[@]} -gt 0 ]; then
        ui_error "Unknown node(s): ${bad[*]}"
        ui_info "Nodes of this study: ${known[*]}"
        return 1
    fi
    return 0
}

# Kill the solver of a running case on its node and make the case FAILED.
nodestop_kill_case() {
    local file=$1 reason=$2
    local LOC_NODE="" LOC_TRANSPORT=local LOC_RUNTIME=openfoam LOC_ROOT="" LOC_TAG="" LOC_CASE="" LOC_CONTAINER=""
    local workDir pid label

    # shellcheck disable=SC1090
    . "$file"
    label="$LOC_TAG/$LOC_CASE"
    workDir="$LOC_ROOT/case/parametricWork/$LOC_CASE"

    pid=$(terminate_on_node "$LOC_TRANSPORT" "$LOC_NODE" "cat '$workDir/.allrun.pid' 2>/dev/null" </dev/null || true)
    if ! [[ "$pid" =~ ^[0-9]+$ ]]; then
        ui_warn "$label: no solver is running yet (it is starting); it is not stopped"
        return 1
    fi
    # the reason that ends up in the case status: a note that the worker reads when
    # the solver is gone (a second try if the first ssh call fails)
    local note="$LOC_ROOT/case/parametricStatus/$LOC_CASE.nodestop" try ok=0
    for try in 1 2 3; do
        if printf '%s\n' "$reason" | terminate_on_node "$LOC_TRANSPORT" "$LOC_NODE" "cat > '$note'"; then ok=1; break; fi
        sleep 1
    done
    [ "$ok" -eq 1 ] || ui_warn "$label: the reason could not be written on the node; the case will say that the solver was killed"
    if [ "$LOC_RUNTIME" == "container" ] && [ "$LOC_TRANSPORT" == "ssh" ] && [ -n "$LOC_CONTAINER" ]; then
        nodestop_kill_script | terminate_on_node ssh "$LOC_NODE" "docker exec -i '$LOC_CONTAINER' bash -s $pid"
    else
        nodestop_kill_script | terminate_on_node "$LOC_TRANSPORT" "$LOC_NODE" "bash -s $pid"
    fi
}

nodestop_kill_script() {
    cat <<'EOS'
pid=$1
kt() {
    local c
    for c in $(pgrep -P "$1" 2>/dev/null); do kt "$c" "$2"; done
    kill -"$2" "$1" 2>/dev/null
}
kt "$pid" TERM
for i in 1 2 3 4 5; do
    kill -0 "$pid" 2>/dev/null || exit 0
    sleep 1
done
kt "$pid" KILL
sleep 1
kill -0 "$pid" 2>/dev/null && exit 1
exit 0
EOS
}

nodestop_stop_command() {
    local -a names=("${STOP_NODES[@]}")
    local node f by now line key
    local -a runFiles=() labels=()
    NODESTOP_COMMENT=""

    if ! nodestop_suite_running; then
        ui_error "No suite is running here: --stop-node only applies to a running suite"
        ui_info "For the next run, take the node out of system/nodes.conf"
        return 1
    fi
    if ! distributed_enabled; then
        ui_error "This study runs on one machine; there are no nodes to stop"
        return 1
    fi
    nodestop_check_names "${names[@]}" || return 1

    # running cases on those nodes
    local LOC_NODE LOC_TAG LOC_CASE
    shopt -s nullglob
    for f in "$SUITE_ROOT"/running/*; do
        LOC_NODE=""; LOC_TAG=""; LOC_CASE=""
        # shellcheck disable=SC1090
        . "$f" 2>/dev/null
        for node in "${names[@]}"; do
            if [ "$LOC_NODE" == "$node" ]; then
                runFiles+=("$f"); labels+=("$LOC_TAG/$LOC_CASE@$node")
            fi
        done
    done
    shopt -u nullglob

    ui_section "Stop node(s)"
    ui_kv "Nodes" "${names[*]}"
    if [ ${#labels[@]} -eq 0 ]; then
        ui_kv "Running there" "no case"
    else
        ui_kv "Running there" "${labels[*]}"
    fi
    if [ "${STOP_TERMINATE:-0}" -eq 1 ]; then
        ui_kv "Those cases" "are stopped at once and counted as FAILED (-r runs them again)"
    else
        ui_kv "Those cases" "finish; nothing new is started on the node"
    fi

    nodestop_comment "Take node(s) ${names[*]} away from the running suite" || return 1

    if [ "${DRY_RUN:-0}" -eq 1 ]; then
        ui_info "Dry run; nothing was changed"
        return 0
    fi

    by=$(history_actor)
    now=$(date +%s)
    ui_kv "Comment" "$NODESTOP_COMMENT"

    # record the stop first, so that the scheduler gives nothing more to the node
    (
        exec 7>"$SUITE_ROOT/stopped.nodes.lock"
        flock 7
        f=$(nodestop_file)
        touch "$f"
        for node in "${names[@]}"; do
            grep -v "^$node"$'\t' "$f" > "$f.tmp.$$" 2>/dev/null
            printf '%s\t%s\t%s\t%s\n' "$node" "$now" "$by" "$NODESTOP_COMMENT" >> "$f.tmp.$$"
            mv "$f.tmp.$$" "$f"
        done
    ) || { ui_error "Could not write $(nodestop_file)"; return 1; }
    ui_ok "Stopped: ${names[*]} (the running suite notices within a second)"

    local -a killed=() notKilled=()
    if [ "${STOP_TERMINATE:-0}" -eq 1 ] && [ ${#runFiles[@]} -gt 0 ]; then
        local reason i
        reason="stopped: node ${names[*]} was taken away by $by: $NODESTOP_COMMENT"
        for ((i=0;i<${#runFiles[@]};i++)); do
            if nodestop_kill_case "${runFiles[$i]}" "$reason"; then
                killed+=("${labels[$i]}"); ui_ok "Stopped ${labels[$i]}"
            else
                notKilled+=("${labels[$i]}"); ui_warn "Could not stop ${labels[$i]}"
            fi
        done
    fi

    history_log "Node(s) stopped in the running suite" \
        "Nodes: ${names[*]}" \
        "Comment: $NODESTOP_COMMENT" \
        "Cases running there: ${labels[*]:-none}" \
        "$([ "${STOP_TERMINATE:-0}" -eq 1 ] && printf 'Stopped at once (FAILED): %s' "${killed[*]:-none}" || printf 'They finish; no new case starts on the node')" \
        "$([ ${#notKilled[@]} -gt 0 ] && printf 'Could not be stopped: %s' "${notKilled[*]}")"
    [ ${#notKilled[@]} -gt 0 ] && return 1
    return 0
}

nodestop_start_command() {
    local -a names=("${START_NODES[@]}")
    local node f by now stopped=() not=()
    NODESTOP_COMMENT=${TERMINATE_REASON:-}

    if ! nodestop_suite_running; then
        ui_error "No suite is running here: --start-node only applies to a running suite"
        return 1
    fi
    nodestop_check_names "${names[@]}" || return 1
    f=$(nodestop_file)
    for node in "${names[@]}"; do
        if [ -f "$f" ] && grep -q "^$node"$'\t' "$f"; then stopped+=("$node"); else not+=("$node"); fi
    done
    if [ ${#stopped[@]} -eq 0 ]; then
        ui_info "Not stopped: ${not[*]}; nothing to do"
        return 0
    fi
    [ ${#not[@]} -gt 0 ] && ui_info "Was not stopped: ${not[*]}"
    ui_section "Start node(s)"
    ui_kv "Nodes" "${stopped[*]}"
    if [ "${DRY_RUN:-0}" -eq 1 ]; then
        ui_info "Dry run; nothing was changed"
        return 0
    fi
    NODESTOP_COMMENT=$(printf '%s' "$NODESTOP_COMMENT" | tr '\n\r\t' '   ')
    by=$(history_actor)
    (
        exec 7>"$SUITE_ROOT/stopped.nodes.lock"
        flock 7
        for node in "${stopped[@]}"; do
            grep -v "^$node"$'\t' "$f" > "$f.tmp.$$" 2>/dev/null
            mv "$f.tmp.$$" "$f"
        done
    ) || { ui_error "Could not write $f"; return 1; }
    ui_ok "Started: ${stopped[*]} (the running suite plans with them again within a second)"
    history_log "Node(s) started again in the running suite" \
        "Nodes: ${stopped[*]}" \
        "$([ -n "$NODESTOP_COMMENT" ] && printf 'Comment: %s' "$NODESTOP_COMMENT")"
    return 0
}
