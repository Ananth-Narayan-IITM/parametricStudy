#!/bin/bash

# --------------------------------------------------
# History-driven scheduling
#
#   core/timings.sh    what finished cases took (the memory)
#   core/estimate.awk  wall-clock estimate of a new case from that memory
#   core/plan.awk      which case goes to which node, and when
#   core/schedule.sh   this file: glue for the two schedulers, the --plan,
#                      --show-timings and --calibrate commands
#
# Without enough history (or with "scheduling fifo") nothing in here changes
# how cases are started: the schedulers keep their first-come order.
# --------------------------------------------------

declare -gA SCHED_PEAK_KB=()
declare -gA TIMINGS_SOLVER=()
declare -gA SCHED_SPEED=()
declare -gA SCHED_SPEED_SRC=()
declare -gA SCHED_NODE_MEM=()
declare -gA SCHED_BASE_CELLS=()
declare -gA SCHED_RUN_NODE=()
declare -gA SCHED_RUN_RANKS=()
declare -gA SCHED_RUN_EST=()
declare -gA SCHED_RUN_T0=()
declare -gA SCHED_RUN_MEM=()
declare -gA SCHED_RUN_SMOKE=()
# how much slower than estimated the cases of this run really are on a node (learned live)
declare -gA SCHED_LIVE_F=()
# slowdown curve of each node under load ("x:h,x:h", from --calibrate --load)
declare -gA SCHED_H=()
declare -gA SCHED_PLAN_NODE=()
declare -gA SCHED_PLAN_START_MS=()
declare -gA SCHED_PLAN_OVER=()
declare -gA SCHED_PLAN_UTIL=()
declare -gA SCHED_SMOKE_SET=()
declare -gA SCHED_RHO=()
declare -gA SCHED_WARNED=()
declare -gA SCHED_MULT=()
declare -gA SCHED_PLAN_FIN_MS=()
# the same plan replayed in time (plan.awk S / V records): the times that are shown
declare -gA SCHED_SIM_START_MS=()
declare -gA SCHED_SIM_FIN_MS=()
SCHED_SIM_END=""
declare -gA SUITE_CASE_NODE

# SCHEDULE_OPT is set by the option parser (allParametric) before this file is sourced
SCHED_ACTIVE=0
SCHED_RESUME=0
SCHED_MODE=fifo
SCHED_MODE_CFG=auto
SCHED_SMOKE=2
SCHED_SMOKE_WAIT=120
SCHED_SMOKE_FAILFAST=1
SCHED_MIN_SAMPLES=5
SCHED_HALFLIFE=90
SCHED_CFG_ERRORS=()
SCHED_SMOKE_PHASE=0
SCHED_SMOKE_T0=0
SCHED_PLAN_DIRTY=1
SCHED_PLAN_AT=0
SCHED_PLAN_T0_MS=0
SCHED_PLAN_END=0
SCHED_PLAN_ORDER=()
SCHED_HOLDING=0
SCHED_LAST_HOLD_KEY=""
SCHED_NEUTRAL_REF=0
SCHED_EST_TEXT=""
SCHED_PICK_IDX=-1
SCHED_PICK_NODE=""
SCHED_PICK_OVER=0
SCHED_SMOKE_FAILED_LIST=""

sched_main_value() {
    foamDictionary "$CASE_DIR/system/paramDict" -entry "$1" -value 2>/dev/null | tr -d '"[:space:]'
}

# auto | fifo | longest | shortest  (empty on a wrong word)
sched_norm_mode() {
    case "${1,,}" in
        auto)                       printf 'auto' ;;
        fifo|legacy)                printf 'fifo' ;;
        longest|longestfirst|lpt)   printf 'longest' ;;
        shortest|shortestfirst|spt) printf 'shortest' ;;
        *) return 1 ;;
    esac
}

# Reads the scheduling keys of the main paramDict.  Wrong values are collected
# in SCHED_CFG_ERRORS and replaced by the default.
sched_load_config() {
    local v m
    SCHED_MODE_CFG=auto; SCHED_SMOKE=2; SCHED_SMOKE_WAIT=120; SCHED_SMOKE_FAILFAST=1
    SCHED_MIN_SAMPLES=5; SCHED_HALFLIFE=90
    SCHED_CFG_ERRORS=()

    v=$(sched_main_value scheduling)
    if [ -n "$v" ]; then
        if m=$(sched_norm_mode "$v"); then SCHED_MODE_CFG=$m
        else SCHED_CFG_ERRORS+=("scheduling must be auto, fifo, longestFirst or shortestFirst (got '$v')"); fi
    fi
    if [ -n "$SCHEDULE_OPT" ] && m=$(sched_norm_mode "$SCHEDULE_OPT"); then
        SCHED_MODE_CFG=$m
    fi

    v=$(sched_main_value smokeCases)
    if [ -n "$v" ]; then
        if [[ "$v" =~ ^[0-9]+$ ]]; then SCHED_SMOKE=$((10#$v))
        else SCHED_CFG_ERRORS+=("smokeCases must be an integer >= 0 (got '$v')"); fi
    fi
    # a resume reruns cases that are known to be troublesome: no smoke test there
    [ "${SCHED_RESUME:-0}" -eq 1 ] && SCHED_SMOKE=0
    v=$(sched_main_value smokeWait)
    if [ -n "$v" ]; then
        if [[ "$v" =~ ^[0-9]+$ ]]; then SCHED_SMOKE_WAIT=$((10#$v))
        else SCHED_CFG_ERRORS+=("smokeWait must be a number of seconds >= 0 (got '$v')"); fi
    fi
    v=$(sched_main_value smokeFailFast)
    if [ -n "$v" ]; then
        case "${v,,}" in
            true|yes|on|1) SCHED_SMOKE_FAILFAST=1 ;;
            false|no|off|0) SCHED_SMOKE_FAILFAST=0 ;;
            *) SCHED_CFG_ERRORS+=("smokeFailFast must be true or false (got '$v')") ;;
        esac
    fi
    v=$(sched_main_value minSamples)
    if [ -n "$v" ]; then
        if [[ "$v" =~ ^[0-9]+$ ]] && [ "$((10#$v))" -ge 1 ]; then SCHED_MIN_SAMPLES=$((10#$v))
        else SCHED_CFG_ERRORS+=("minSamples must be an integer >= 1 (got '$v')"); fi
    fi
    v=$(sched_main_value timingHalfLife)
    if [ -n "$v" ]; then
        if [[ "$v" =~ ^[0-9]+$ ]] && [ "$((10#$v))" -ge 1 ]; then SCHED_HALFLIFE=$((10#$v))
        else SCHED_CFG_ERRORS+=("timingHalfLife must be a number of days >= 1 (got '$v')"); fi
    fi
}

sched_now_ms() {
    local t=${EPOCHREALTIME/./}
    printf '%s' "$((t / 1000))"
}

sched_nodes() {
    if [ "${DIST_ENABLED:-0}" -eq 1 ]; then
        printf '%s\n' "${DIST_RANK_ORDER[@]}"
    else
        printf 'local\n'
    fi
}

sched_fmt() {
    # seconds -> 1h02m / 5m30s / 40s
    local s=${1%%.*}
    [[ "$s" =~ ^[0-9]+$ ]] || { printf '?'; return; }
    if [ "$s" -ge 3600 ]; then printf '%dh%02dm' $((s / 3600)) $(((s % 3600) / 60))
    elif [ "$s" -ge 60 ]; then printf '%dm%02ds' $((s / 60)) $((s % 60))
    else printf '%ds' "$s"; fi
}

sched_load_contention() {
    local tag curve kind
    SCHED_H=()
    while IFS=$'\t' read -r kind tag curve; do
        [ "$kind" == "H" ] && [ -n "$tag" ] && SCHED_H[$tag]=$curve
    done < <(timings_contention_lines $(sched_nodes | tr '\n' ' '))
}

# extra time (fraction) of a case on a node that shares it with <x> other ranks
sched_h_at() {
    local node=$1 x=${2:-0}
    if [ -z "${SCHED_H[$node]:-}" ] || [ "$x" == "0" ]; then printf '0'; return; fi
    awk -v H_QUERY=1 -v H_CURVE="${SCHED_H[$node]}" -v H_X="$x" -f "$PARAMETRIC_CORE_DIR/contention.awk"
}

sched_load_speeds() {
    local n s src
    SCHED_SPEED=(); SCHED_SPEED_SRC=()
    while IFS=$'\t' read -r n s src; do
        [ -n "$n" ] || continue
        SCHED_SPEED[$n]=$s
        SCHED_SPEED_SRC[$n]=$src
    done < <(timings_node_speeds $(sched_nodes | tr '\n' ' '))
}

# Total memory of a node in MB (0 = unknown)
sched_node_mem_mb() {
    local node=$1 out=""
    if [ "${DIST_ENABLED:-0}" -eq 1 ] && [ "${DIST_NODE_TRANSPORT[$node]:-local}" == "ssh" ]; then
        out=$(distributed_ssh "$node" "awk '/MemTotal/{print int(\$2/1024)}' /proc/meminfo" </dev/null 2>/dev/null | head -1)
    else
        out=$(awk '/MemTotal/{print int($2/1024)}' /proc/meminfo 2>/dev/null | head -1)
    fi
    [[ "$out" =~ ^[0-9]+$ ]] || out=0
    printf '%s' "$out"
}

# --------------------------------------------------
# Estimates for the queue
# --------------------------------------------------

sched_tag_base_cells() {
    local tag=$1
    if [ -z "${SCHED_BASE_CELLS[$tag]+x}" ]; then
        SCHED_BASE_CELLS[$tag]=$(timings_cells "$CASE_DIR/tags/$tag")
    fi
    printf '%s' "${SCHED_BASE_CELLS[$tag]}"
}

# Estimates for entries i of the queue arrays: SCHED_REF (seconds on a speed 1.0
# node, -1 unknown), SCHED_CONF, SCHED_METHOD, SCHED_NUSED, SCHED_MEM, SCHED_ERR
sched_estimate_queue() {
    local i n=${#SUITE_Q_TAG[@]} tag in out line idx ref conf method used mem err kind
    local f model

    SCHED_REF=(); SCHED_CONF=(); SCHED_METHOD=(); SCHED_NUSED=(); SCHED_MEM=(); SCHED_ERR=(); SCHED_OK=()
    for ((i=0;i<n;i++)); do
        SCHED_REF[i]=-1; SCHED_CONF[i]=none; SCHED_METHOD[i]=none; SCHED_NUSED[i]=0; SCHED_MEM[i]=0; SCHED_ERR[i]=-1; SCHED_OK[i]=0
    done
    [ "$n" -gt 0 ] || return 0
    f=$(timings_obs_file)
    [ -f "$f" ] || return 0

    mkdir -p "$SUITE_ROOT" 2>/dev/null
    SCHED_RHO=(); SCHED_MULT=()
    if [ -f "$(timings_model_file)" ]; then
        while IFS=, read -r kind tag idx; do
            case "$kind" in
                rho)   SCHED_RHO[$tag]=$idx ;;
                speed) SCHED_MULT[$tag]=$idx ;;
            esac
        done < "$(timings_model_file)"
    fi
    in="$SUITE_ROOT/sched.estimate.in"
    out="$SUITE_ROOT/sched.estimate.out"
    model=$(timings_model_file)

    {
        printf 'CFG\tnow\t%s\n' "$(date +%s)"
        printf 'CFG\thalflife\t%s\n' "$SCHED_HALFLIFE"
        printf 'CFG\tminsamples\t%s\n' "$SCHED_MIN_SAMPLES"
        for tag in "${!SCHED_SPEED[@]}"; do printf 'S\t%s\t%s\n' "$tag" "${SCHED_SPEED[$tag]}"; done
        [ -f "$model" ] && awk -F, '$1 == "rho" { printf "M\t%s\t%s\n", $2, $3 }' "$model"
        for tag in "${!SCHED_H[@]}"; do printf 'H\t%s\t%s\n' "$tag" "${SCHED_H[$tag]}"; done
        sed 1d "$f" | sed 's/^/O\t/'
        for ((i=0;i<n;i++)); do
            tag=${SUITE_Q_TAG[$i]}
            printf 'Q\t%s\t%s\t%s\t%s\t%s\t%s\n' "$i" "$tag" "$(timings_solver_of "$tag")" \
                "$(suite_tag_processors_of "$tag")" "$(sched_tag_base_cells "$tag")" \
                "$(timings_params_string "$tag" "${SUITE_Q_VALUES[$i]}")"
        done
    } > "$in"

    awk -f "$PARAMETRIC_CORE_DIR/contention.awk" -f "$PARAMETRIC_CORE_DIR/estimate.awk" "$in" > "$out" 2>/dev/null || { rm -f "$in" "$out"; return 0; }

    while IFS=$'\t' read -r kind idx ref conf method used mem err; do
        [ "$kind" == "E" ] || continue
        [[ "$idx" =~ ^[0-9]+$ ]] || continue
        SCHED_REF[$idx]=$ref; SCHED_CONF[$idx]=$conf; SCHED_METHOD[$idx]=$method
        SCHED_NUSED[$idx]=$used; SCHED_MEM[$idx]=$mem; SCHED_ERR[$idx]=$err
        case "$conf" in
            medium|high) [[ "$ref" =~ ^[0-9]+\.[0-9]+$ ]] && [ "$ref" != "0.000" ] && SCHED_OK[$idx]=1 ;;
        esac
    done < "$out"
    rm -f "$in" "$out"
    return 0
}

# 0 when the estimate of queue entry i may drive decisions
sched_usable() {
    [ "${SCHED_OK[$1]:-0}" -eq 1 ]
}

# Resolve auto / fifo / longest / shortest for this queue
sched_resolve() {
    local i n=${#SUITE_Q_TAG[@]} known=0 sum=0 cnt=0
    for ((i=0;i<n;i++)); do
        if sched_usable "$i"; then
            known=$((known + 1))
            sum=$(awk -v s="$sum" -v r="${SCHED_REF[$i]}" 'BEGIN { printf "%.3f", s + r }')
        fi
    done
    SCHED_KNOWN=$known
    SCHED_NEUTRAL_REF=1
    if [ "$known" -gt 0 ]; then
        SCHED_NEUTRAL_REF=$(awk -v s="$sum" -v k="$known" 'BEGIN { printf "%.3f", s / k }')
    else
        # nobody has measured these cases: the time scale of the calibration benchmark
        local prior
        prior=$(timings_prior_ref)
        SCHED_NEUTRAL_REF=${prior:-600}
    fi

    case "$SCHED_MODE_CFG" in
        fifo) SCHED_MODE=fifo ;;
        auto)
            if [ "$known" -gt 0 ]; then SCHED_MODE=longest
            elif sched_model_available; then SCHED_MODE=model
            else SCHED_MODE=fifo; fi
            ;;
        *)    SCHED_MODE=$SCHED_MODE_CFG ;;
    esac
}

# 0 when the nodes are known well enough to place cases without any timing history:
# several nodes, and a speed (yours, calibrated or from the default model) or a slowdown
# curve for at least one of them
sched_model_available() {
    local node n=0 informed=0
    [ "${DIST_ENABLED:-0}" -eq 1 ] || return 1
    for node in $(sched_nodes); do
        n=$((n + 1))
        case "${SCHED_SPEED_SRC[$node]:-default}" in default|history) ;; *) informed=1 ;; esac
        [ -n "${SCHED_H[$node]:-}" ] && informed=1
    done
    [ "$n" -gt 1 ] && [ "$informed" -eq 1 ]
}

# --------------------------------------------------
# Start of a run
# --------------------------------------------------

SCHED_OBS_ROWS=0
SCHED_REFRESH_AT=0

sched_begin() {
    local node k i parts=""
    SCHED_ACTIVE=0
    SCHED_MODE=fifo
    SCHED_SMOKE_PHASE=0
    SCHED_PLAN_DIRTY=1
    SCHED_HOLDING=0
    SCHED_RUN_NODE=(); SCHED_RUN_RANKS=(); SCHED_RUN_EST=(); SCHED_RUN_T0=(); SCHED_RUN_MEM=(); SCHED_RUN_SMOKE=(); SCHED_LIVE_F=()
    lt_reset
    SCHED_SMOKE_SET=(); SCHED_PEAK_KB=(); SCHED_WARNED=(); SCHED_RESULT_TEXT=""; SCHED_LAST_HOLD_KEY=""
    rm -f "$SUITE_ROOT/estimates.tsv" 2>/dev/null

    sched_load_config
    for k in "${SCHED_CFG_ERRORS[@]}"; do ui_warn "$k; using the default"; done

    [ "$SCHED_MODE_CFG" == "fifo" ] && return 0
    [ "${#SUITE_Q_TAG[@]}" -gt 1 ] || return 0

    timings_seed
    sched_load_speeds
    sched_load_contention
    sched_estimate_queue
    sched_resolve
    SCHED_OBS_ROWS=$(wc -l < "$(timings_obs_file)" 2>/dev/null | tr -d ' ')
    SCHED_OBS_ROWS=${SCHED_OBS_ROWS:-0}
    SCHED_REFRESH_AT=$(date +%s)

    if [ "$SCHED_MODE" == "fifo" ]; then
        ui_info "Scheduling: first come, first served (no timing history for these cases yet and no model of the nodes: see --calibrate; this run is recorded for the next one)"
        return 0
    fi

    SCHED_NODE_MEM=()
    for node in $(sched_nodes); do
        SCHED_NODE_MEM[$node]=$(sched_node_mem_mb "$node")
    done

    SCHED_ACTIVE=1
    ui_section "Scheduling"
    case "$SCHED_MODE" in
        longest)  ui_kv "Order" "longest estimated case first" ;;
        shortest) ui_kv "Order" "shortest estimated case first" ;;
        model)    ui_kv "Order" "queue order; the model of the nodes decides where each case runs" ;;
    esac
    if [ "$SCHED_MODE" == "model" ]; then
        ui_kv "Estimates" "none: no finished cases of these tags yet (at least $SCHED_MIN_SAMPLES per tag are needed); placement only, no times are shown"
    else
        ui_kv "Estimates" "$SCHED_KNOWN of ${#SUITE_Q_TAG[@]} cases (from earlier runs; the rest use the average)"
    fi
    for node in $(sched_nodes); do
        parts+="${parts:+, }$node ${SCHED_SPEED[$node]:-1.0000} (${SCHED_SPEED_SRC[$node]:-default})"
    done
    [ "${DIST_ENABLED:-0}" -eq 1 ] && ui_kv "Node speed" "$parts"
    if [ "$SCHED_SMOKE" -gt 0 ] && [ "${#SUITE_Q_TAG[@]}" -gt "$SCHED_SMOKE" ]; then
        ui_kv "Smoke test" "$SCHED_SMOKE cheapest case(s) first, the rest follows when one has finished fine (or after ${SCHED_SMOKE_WAIT}s)"
    fi
    return 0
}

# --------------------------------------------------
# Registry of running cases
# --------------------------------------------------

# A case of this run ended on a node: remember how its real time compares with the
# estimate (a loaded node, shared memory bandwidth or other users make cases there
# slower than the calibration, which ran one case alone).
sched_live_learn() {
    local key=$1 state=$2 node est el lo=0.8 hi=6
    [ "$state" == "DONE" ] || return 0
    node=${SCHED_RUN_NODE[$key]:-}; est=${SCHED_RUN_EST[$key]:-0}
    [ -n "$node" ] && [ "$est" -gt 0 ] || return 0
    el=$(( $(date +%s) - ${SCHED_RUN_T0[$key]:-0} ))
    [ "$el" -ge 20 ] || return 0
    # without estimates the time scale itself is a guess: one factor for all nodes, wide limits
    if [ "$SCHED_MODE" == "model" ]; then node="*"; lo=0.05; hi=50; fi
    SCHED_LIVE_F[$node]=$(awk -v old="${SCHED_LIVE_F[$node]:-}" -v el="$el" -v est="$est" -v lo="$lo" -v hi="$hi" 'BEGIN {
        r = el / est
        if (old == "") f = r; else f = 0.5 * old + 0.5 * r
        if (f < lo) f = lo
        if (f > hi) f = hi
        printf "%.3f", f }')
}

# The factor to apply to the estimates on a node right now: what finished cases of
# this run showed, and at least what the cases that are running there already show.
sched_live_factor() {
    local node=$1 key now el est f any=0 hi=6
    now=$(date +%s)
    if [ "$SCHED_MODE" == "model" ]; then any=1; node="*"; hi=50; fi
    f=${SCHED_LIVE_F[$node]:-1}
    for key in "${!SCHED_RUN_NODE[@]}"; do
        [ "$any" -eq 1 ] || [ "${SCHED_RUN_NODE[$key]}" == "$node" ] || continue
        est=${SCHED_RUN_EST[$key]:-0}; [ "$est" -gt 0 ] || continue
        el=$((now - ${SCHED_RUN_T0[$key]}))
        f=$(awk -v f="$f" -v el="$el" -v est="$est" -v hi="$hi" 'BEGIN { r = el / est; if (r > f) f = r; if (f > hi) f = hi; printf "%.3f", f }')
    done
    printf '%s' "$f"
}

sched_registry_refresh() {
    local key tag caseName state
    for key in "${!SCHED_RUN_NODE[@]}"; do
        tag=${key%%|*}; caseName=${key#*|}
        state=$(suite_case_state "$tag" "$caseName")
        if [ "$state" != "RUNNING" ]; then
            sched_live_learn "$key" "$state"
            unset 'SCHED_RUN_NODE[$key]' 'SCHED_RUN_RANKS[$key]' 'SCHED_RUN_EST[$key]' \
                  'SCHED_RUN_T0[$key]' 'SCHED_RUN_MEM[$key]' 'SCHED_RUN_SMOKE[$key]'
        fi
    done
}

# --------------------------------------------------
# Estimates during the run
#
# Cases that finish add rows to the history and teach the study (penalty per tag, speed per node).  When
# a case of the run has finished since the last look (at most every PARAMETRIC_REFRESH_SECONDS, 30),
# the estimates of the cases that are still waiting are made again from the new history:
#   * a tag that reaches its minimum of finished cases gets estimates from then on (said once);
#   * a run that placed cases by the model alone switches to planning by estimates;
#   * cases that run already get an estimate too, so the plan knows when their node is free;
#   * the live factor starts again at the switch (it measured the placeholder time scale).
# Nothing is held back to wait for estimates.
# --------------------------------------------------

sched_refresh_estimates() {
    local f rows now gap i tag key idx caseName node ref sp hx est
    local oldMode=$SCHED_MODE oldKnown=$SCHED_KNOWN
    local -A was=() said=()

    [ "$SCHED_ACTIVE" -eq 1 ] || return 0
    [ "$SCHED_SMOKE_PHASE" -ne 1 ] || return 0
    f=$(timings_obs_file)
    [ -f "$f" ] || return 0
    rows=$(wc -l < "$f" 2>/dev/null | tr -d ' ')
    rows=${rows:-0}
    [ "$rows" -ne "$SCHED_OBS_ROWS" ] || return 0
    gap=${PARAMETRIC_REFRESH_SECONDS:-30}
    [[ "$gap" =~ ^[0-9]+$ ]] || gap=30
    now=$(date +%s)
    [ $((now - SCHED_REFRESH_AT)) -ge "$gap" ] || return 0
    SCHED_OBS_ROWS=$rows
    SCHED_REFRESH_AT=$now

    for ((i=0;i<${#SUITE_Q_TAG[@]};i++)); do
        sched_usable "$i" && was[${SUITE_Q_TAG[$i]}]=1
    done

    sched_load_speeds
    sched_load_contention
    sched_estimate_queue
    sched_resolve

    for ((i=0;i<${#SUITE_Q_TAG[@]};i++)); do
        tag=${SUITE_Q_TAG[$i]}
        if sched_usable "$i" && [ -z "${was[$tag]:-}" ] && [ -z "${said[$tag]:-}" ]; then
            said[$tag]=1
            ui_info "Estimates are available for tag $tag now ($(timings_done_count "$tag") finished cases): the rest of the plan uses them"
        fi
    done

    if [ "$oldMode" == "model" ] && [ "$SCHED_MODE" != "model" ]; then
        ui_info "Scheduling by timing history from here on (before: placement by the model of the nodes alone)"
        SCHED_LIVE_F=()
    elif [ "$oldMode" != "model" ] && [ "$SCHED_MODE" == "model" ]; then
        SCHED_MODE=$oldMode        # cannot go back: estimates only get better
    fi

    # the cases that run already: an estimate, so the plan knows when their node is free
    if [ "$SCHED_MODE" != "model" ]; then
        for key in "${!SCHED_RUN_NODE[@]}"; do
            tag=${key%%|*}; caseName=${key#*|}; node=${SCHED_RUN_NODE[$key]}
            for ((i=0;i<${#SUITE_Q_TAG[@]};i++)); do
                [ "${SUITE_Q_TAG[$i]}" == "$tag" ] && [ "${SUITE_Q_CASE[$i]}" == "$caseName" ] || continue
                sched_usable "$i" || break
                ref=${SCHED_REF[$i]}; sp=${SCHED_SPEED[$node]:-1}
                hx=$(sched_h_at "$node" "$(lt_busy_ranks "$node")")
                est=$(awk -v r="$ref" -v s="$sp" -v h="$hx" 'BEGIN { printf "%.0f", r / s * (1 + h) }')
                [ "$est" -ge 1 ] && SCHED_RUN_EST[$key]=$est
                break
            done
        done
    fi
    SCHED_PLAN_DIRTY=1
    return 0
}

sched_mark_dirty() { SCHED_PLAN_DIRTY=1; }

# Times of a case as they are SHOWN and recorded at launch: the replay of the plan (it includes what
# later cases on the node cost the earlier ones), else the plan itself.  Decisions (where, in which
# order, whether to wait) always use SCHED_PLAN_*.
sched_view_start_ms() { printf '%s' "${SCHED_SIM_START_MS[$1]:-${SCHED_PLAN_START_MS[$1]:--1}}"; }
sched_view_fin_ms()   { printf '%s' "${SCHED_SIM_FIN_MS[$1]:-${SCHED_PLAN_FIN_MS[$1]:--1}}"; }
sched_view_end()      { printf '%s' "${SCHED_SIM_END:-$SCHED_PLAN_END}"; }

# Called right after a case was started on a node
sched_note_launch() {
    local idx=$1 node=$2
    local tag=${SUITE_Q_TAG[$idx]} caseName=${SUITE_Q_CASE[$idx]} ref est sp known=0
    local key="$tag|$caseName"

    sp=${SCHED_SPEED[$node]:-1}
    if sched_usable "$idx"; then ref=${SCHED_REF[$idx]}; known=1; else ref=$SCHED_NEUTRAL_REF; fi
    local hx planDur=""
    # The plan knows which cases will share the node with this one later; a case that
    # starts first meets an empty node and would be estimated far too short otherwise.
    local vs vf
    vs=$(sched_view_start_ms "$idx"); vf=$(sched_view_fin_ms "$idx")
    if [ "${SCHED_PLAN_NODE[$idx]:-}" == "$node" ] && [ "$vs" -ge 0 ] && [ "$vf" -gt "$vs" ]; then
        # (the plan already includes the live correction of the node: take it out again, it is
        # applied separately to the running cases)
        planDur=$(awk -v f="$vf" -v s="$vs" -v lf="$(sched_live_factor "$node")" \
            'BEGIN { l = (lf > 0) ? lf : 1; printf "%.0f", (f - s) / 1000 / l }')
    fi
    if [ "$known" -eq 1 ] && [ -n "$planDur" ] && [ "$planDur" -ge 1 ]; then
        est=$planDur
    else
        hx=$(sched_h_at "$node" "$(lt_busy_ranks "$node")")
        est=$(awk -v r="$ref" -v s="$sp" -v h="$hx" 'BEGIN { printf "%.0f", r / s * (1 + h) }')
    fi
    [ "$est" -lt 1 ] && est=1

    SCHED_RUN_NODE[$key]=$node
    SCHED_RUN_RANKS[$key]=$(suite_tag_processors_of "$tag")
    SCHED_RUN_EST[$key]=$est
    SCHED_RUN_T0[$key]=$(date +%s)
    SCHED_RUN_MEM[$key]=${SCHED_MEM[$idx]:-0}
    SCHED_RUN_SMOKE[$key]=0
    [ "$SCHED_SMOKE_PHASE" -eq 1 ] && [ -n "${SCHED_SMOKE_SET[$idx]:-}" ] && SCHED_RUN_SMOKE[$key]=1

    if [ "$known" -eq 1 ]; then
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$tag" "$caseName" "$node" "$est" "$ref" "${SCHED_CONF[$idx]}" \
            "${SCHED_RHO[$tag]:-1}" "${SCHED_MULT[$node]:-1}" >> "$SUITE_ROOT/estimates.tsv"
        SCHED_EST_TEXT="$(sched_fmt "$est")"
    elif [ "$SCHED_MODE" == "model" ]; then
        SCHED_EST_TEXT=""     # nobody knows how long this case takes: no time is shown
    else
        SCHED_EST_TEXT="~$(sched_fmt "$est")"
    fi
    SCHED_PLAN_DIRTY=1
}

# --------------------------------------------------
# The plan
# --------------------------------------------------

sched_capacity_ok() {
    local node=$1 ranks=$2 key active=0 safe
    if [ "${DIST_ENABLED:-0}" -eq 1 ]; then
        distributed_node_has_capacity "$node" "$ranks"
        return $?
    fi
    safe=${SUITE_LOCAL_SAFE_RANKS:-${SUITE_AVAILABLE_CORES:-1}}
    for key in "${!SCHED_RUN_RANKS[@]}"; do active=$((active + ${SCHED_RUN_RANKS[$key]})); done
    [ "$active" -eq 0 ] && return 0
    [ $((active + ranks)) -le "$safe" ]
}

# Ranks a node can take now (result in SCHED_CAP): the safe budget, lowered when
# other users keep CPUs busy (the load guard would not start a case there anyway).
# Not run in a subshell, so that the CPU sample stays cached.
sched_node_capacity() {
    local node=$1 safe cap idle total active key
    safe=${DIST_NODE_SAFE_RANKS[$node]:-1}
    SCHED_CAP=$safe
    [ "${DIST_ENABLED:-0}" -eq 1 ] && [ "${DIST_LOAD_GUARD:-1}" -eq 1 ] || return 0
    distributed_sample_node_cpu "$node" 2>/dev/null || return 0
    idle=${DIST_NODE_CPU_IDLE[$node]:-}
    total=${DIST_NODE_CPU_TOTAL[$node]:-}
    [[ "$idle" =~ ^[0-9]+$ ]] && [[ "$total" =~ ^[0-9]+$ ]] || return 0
    cap=${DIST_NODE_EFFECTIVE[$node]:-${DIST_NODE_CORES[$node]:-$safe}}
    active=0
    for key in "${!SCHED_RUN_NODE[@]}"; do
        [ "${SCHED_RUN_NODE[$key]}" == "$node" ] && active=$((active + ${SCHED_RUN_RANKS[$key]}))
    done
    SCHED_CAP=$(awk -v c="$cap" -v i="$idle" -v t="$total" -v a="$active" -v s="$safe" -v m="${DIST_LOAD_MARGIN:-0}" 'BEGIN {
        if (t <= 0) { print s; exit }
        free = c * i / t
        ext = c - free - a          # CPUs busy with other people'"'"'s work
        if (ext < 0) ext = 0
        e = int(c - ext - m)
        if (e > s) e = s
        if (e < 1) e = 1
        print e }')
    return 0
}

sched_allowed_lists() {
    # prints "allowed<TAB>fallback" for a tag
    local tag=$1 node allowed="*" fallback="-" first="" rest=""
    if [ "${DIST_ENABLED:-0}" -eq 1 ] && [ "${SUITE_AFFINITY_ENABLED:-0}" -eq 1 ]; then
        local want=${SUITE_TAG_ALLOWED[$tag]:-__ALL__}
        if [ "$want" != "__ALL__" ]; then
            for node in $want; do first+="${first:+,}$node"; done
            allowed=$first
            if [ "${SUITE_AFFINITY_FALLBACK:-1}" -eq 1 ]; then
                for node in "${DIST_RANK_ORDER[@]}"; do
                    case " $want " in *" $node "*) ;; *) rest+="${rest:+,}$node" ;; esac
                done
                [ -n "$rest" ] && fallback=$rest
            fi
        fi
    fi
    printf '%s\t%s' "$allowed" "$fallback"
}

# Write the planner input.  $1 = name of the pending array ("pending"),
# $2 = file.  All cases with pending=1 are planned; nothing is running here
# except what the registry says.
sched_write_plan_input() {
    local -n PEND=$1
    local file=$2
    local i node k=0 key safe cores online mem rem est el now ranks allowed fallback smoke lf proj

    now=$(date +%s)
    {
        printf 'CFG\torder\t%s\n' "$SCHED_MODE"
        printf 'CFG\tneutral\t%s\n' "${SCHED_NEUTRAL_REF:-1}"
        for node in "${!SCHED_H[@]}"; do printf 'H\t%s\t%s\n' "$node" "${SCHED_H[$node]}"; done
        for node in $(sched_nodes); do
            if [ "${DIST_ENABLED:-0}" -eq 1 ]; then
                sched_node_capacity "$node"
                safe=$SCHED_CAP
                cores=${DIST_NODE_CORES[$node]:-$safe}
                online=${DIST_NODE_ONLINE[$node]:-0}
                [ "${DIST_NODE_STOPPED[$node]:-0}" -eq 1 ] && online=0
            else
                safe=${SUITE_LOCAL_SAFE_RANKS:-${SUITE_AVAILABLE_CORES:-1}}
                cores=${SUITE_AVAILABLE_CORES:-$safe}
                online=1
            fi
            mem=${SCHED_NODE_MEM[$node]:-0}
            lf=$(sched_live_factor "$node")
            printf 'N\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$node" "$safe" \
                "$(awk -v s="${SCHED_SPEED[$node]:-1}" -v f="$lf" 'BEGIN { printf "%.4f", s / f }')" "$online" "$mem" "$k" "$cores"
            k=$((k + 1))
        done
        for key in "${!SCHED_RUN_NODE[@]}"; do
            est=${SCHED_RUN_EST[$key]}
            el=$((now - ${SCHED_RUN_T0[$key]}))
            # total time expected here: the estimate times what this node has shown in
            # this run; a case that already runs longer than that is assumed to need
            # another quarter of its time (never "about to finish" for ever)
            lf=$(sched_live_factor "${SCHED_RUN_NODE[$key]}")
            rem=$(awk -v est="$est" -v el="$el" -v f="$lf" 'BEGIN {
                proj = est * f
                if (el > proj) proj = el * 1.25
                r = proj - el
                if (r < 30) r = 30
                printf "%.0f", r }')
            printf 'R\t%s\t%s\t%s\t%s\t%s\n' "${SCHED_RUN_NODE[$key]}" "${SCHED_RUN_RANKS[$key]}" "$rem" "${SCHED_RUN_MEM[$key]:-0}" "${SCHED_RUN_SMOKE[$key]:-0}"
        done
        for ((i=0;i<${#SUITE_Q_TAG[@]};i++)); do
            [ "${PEND[$i]:-0}" -eq 1 ] || continue
            ranks=$(suite_tag_processors_of "${SUITE_Q_TAG[$i]}")
            IFS=$'\t' read -r allowed fallback <<< "$(sched_allowed_lists "${SUITE_Q_TAG[$i]}")"
            smoke=0
            [ "$SCHED_SMOKE_PHASE" -eq 1 ] && [ -n "${SCHED_SMOKE_SET[$i]:-}" ] && smoke=1
            if sched_usable "$i"; then
                printf 'C\t%s\t%s\t%s\t1\t%s\t%s\t%s\t%s\n' "$i" "$ranks" "${SCHED_REF[$i]}" "$allowed" "$fallback" "$smoke" "${SCHED_MEM[$i]:-0}"
            else
                printf 'C\t%s\t%s\t0\t0\t%s\t%s\t%s\t0\n' "$i" "$ranks" "$allowed" "$fallback" "$smoke"
            fi
        done
    } > "$file"
}

sched_run_plan() {
    local pendName=$1
    local in="$SUITE_ROOT/sched.plan.in" out="$SUITE_ROOT/sched.plan.out"
    local kind a b c d e f s

    sched_registry_refresh
    sched_write_plan_input "$pendName" "$in"
    SCHED_PLAN_ORDER=()
    SCHED_PLAN_NODE=(); SCHED_PLAN_START_MS=(); SCHED_PLAN_FIN_MS=(); SCHED_PLAN_OVER=(); SCHED_PLAN_UTIL=()
    SCHED_SIM_START_MS=(); SCHED_SIM_FIN_MS=(); SCHED_SIM_END=""
    SCHED_PLAN_END=0

    if ! awk -f "$PARAMETRIC_CORE_DIR/contention.awk" -f "$PARAMETRIC_CORE_DIR/plan.awk" "$in" > "$out" 2>/dev/null; then
        rm -f "$in" "$out"
        return 1
    fi
    while IFS=$'\t' read -r kind a b c d e f; do
        case "$kind" in
            A)
                SCHED_PLAN_ORDER+=("$a")
                SCHED_PLAN_NODE[$a]=$b
                if [ "$b" != "-" ] && [[ "$c" =~ ^[0-9]+\.[0-9]+$ ]] && [[ "$d" =~ ^[0-9]+\.[0-9]+$ ]]; then
                    s=${c/./}
                    SCHED_PLAN_START_MS[$a]=$((10#$s))
                    s=${d/./}
                    SCHED_PLAN_FIN_MS[$a]=$((10#$s))
                else
                    SCHED_PLAN_START_MS[$a]=-1
                    SCHED_PLAN_FIN_MS[$a]=-1
                fi
                SCHED_PLAN_OVER[$a]=${f:-0}
                ;;
            T) s=${a/./}; SCHED_PLAN_END=$(( (10#$s + 500) / 1000 )) ;;
            S)
                if [[ "$c" =~ ^[0-9]+\.[0-9]+$ ]] && [[ "$d" =~ ^[0-9]+\.[0-9]+$ ]]; then
                    s=${c/./}; SCHED_SIM_START_MS[$a]=$((10#$s))
                    s=${d/./}; SCHED_SIM_FIN_MS[$a]=$((10#$s))
                fi
                ;;
            V) if [[ "$a" =~ ^[0-9]+\.[0-9]+$ ]]; then s=${a/./}; SCHED_SIM_END=$(( (10#$s + 500) / 1000 )); fi ;;
            U) SCHED_PLAN_UTIL[$a]="$c" ;;
        esac
    done < "$out"
    rm -f "$in" "$out"
    SCHED_PLAN_T0_MS=$(sched_now_ms)
    SCHED_PLAN_AT=$(date +%s)
    SCHED_PLAN_DIRTY=0
    return 0
}

# --------------------------------------------------
# Smoke test
# --------------------------------------------------

sched_smoke_choose() {
    local pendName=$1 quiet=${2:-0} i
    local -n PEND=$pendName
    local -a lines=() chosen=()
    local pendingN=0

    SCHED_SMOKE_SET=()
    for ((i=0;i<${#SUITE_Q_TAG[@]};i++)); do
        [ "${PEND[$i]:-0}" -eq 1 ] || continue
        pendingN=$((pendingN + 1))
        if sched_usable "$i"; then lines+=("${SCHED_REF[$i]} $i"); else lines+=("1e18 $i"); fi
    done
    if [ "$SCHED_SMOKE" -le 0 ] || [ "$pendingN" -le "$SCHED_SMOKE" ]; then
        SCHED_SMOKE_PHASE=2
        return 0
    fi
    mapfile -t chosen < <(printf '%s\n' "${lines[@]}" | LC_ALL=C sort -g -k1,1 -k2,2n | head -n "$SCHED_SMOKE" | awk '{print $2}')
    local names=""
    for i in "${chosen[@]}"; do
        SCHED_SMOKE_SET[$i]=1
        names+="${names:+, }${SUITE_Q_TAG[$i]}/${SUITE_Q_CASE[$i]}"
    done
    SCHED_SMOKE_NAMES=$names
    SCHED_SMOKE_PHASE=1
    SCHED_SMOKE_T0=$(date +%s)
    [ "$quiet" -eq 1 ] && return 0
    ui_info "Smoke test: starting $names first to check the setup; the other cases follow when one of them has finished fine (or after ${SCHED_SMOKE_WAIT}s)"
}

# 0 = keep gating, 1 = phase over (go on), 2 = every smoke case failed.
# The setup is known to work as soon as ONE smoke case has finished fine, so the
# others do not wait for a slow smoke case on a slow node.
sched_smoke_status() {
    local pendName=$1 i state ok=0 total=0 failed=0 launched=0 running=""
    local -n PEND=$pendName

    SCHED_SMOKE_FAILED_LIST=""
    for i in "${!SCHED_SMOKE_SET[@]}"; do
        total=$((total + 1))
        [ "${PEND[$i]:-0}" -eq 1 ] && continue
        launched=$((launched + 1))
        state=$(suite_case_state "${SUITE_Q_TAG[$i]}" "${SUITE_Q_CASE[$i]}")
        case "$state" in
            DONE) ok=$((ok + 1)) ;;
            FAILED) failed=$((failed + 1)); SCHED_SMOKE_FAILED_LIST+="${SCHED_SMOKE_FAILED_LIST:+, }${SUITE_Q_TAG[$i]}/${SUITE_Q_CASE[$i]}" ;;
            *) running+="${running:+, }${SUITE_Q_TAG[$i]}/${SUITE_Q_CASE[$i]}" ;;
        esac
    done

    if [ "$ok" -ge 1 ]; then
        ui_ok "Smoke test passed ($ok of $total case(s) finished fine${running:+; $running still running}); starting the remaining cases"
        return 1
    fi
    if [ "$launched" -eq "$total" ] && [ "$failed" -eq "$total" ]; then
        [ "$SCHED_SMOKE_FAILFAST" -eq 1 ] && return 2
        ui_warn "Smoke test: every smoke case failed ($SCHED_SMOKE_FAILED_LIST); smokeFailFast is off, so the remaining cases are started anyway"
        return 1
    fi
    if [ $(( $(date +%s) - SCHED_SMOKE_T0 )) -ge "$SCHED_SMOKE_WAIT" ]; then
        ui_info "Smoke test: no case has finished fine after ${SCHED_SMOKE_WAIT}s; starting the remaining cases"
        return 1
    fi
    return 0
}

# --------------------------------------------------
# Choose the next case (both schedulers)
#   returns 0: SCHED_PICK_IDX / SCHED_PICK_NODE are set
#           1: nothing can start now (SCHED_HOLDING=1 when it is deliberate)
#           2: stop, the smoke test failed
# --------------------------------------------------

sched_pick_next() {
    local pendName=$1
    local -n PEND=$pendName
    local i idx node startMs elapsedMs ranks st pendingN=0 firstPending=-1 over smokeBlocked=-1

    SCHED_PICK_IDX=-1; SCHED_PICK_NODE=""; SCHED_PICK_OVER=0; SCHED_HOLDING=0
    [ "$SCHED_ACTIVE" -eq 1 ] || return 1

    for ((i=0;i<${#SUITE_Q_TAG[@]};i++)); do
        [ "${PEND[$i]:-0}" -eq 1 ] || continue
        pendingN=$((pendingN + 1))
    done
    [ "$pendingN" -gt 0 ] || return 1

    if [ "$SCHED_SMOKE_PHASE" -eq 0 ]; then
        sched_smoke_choose "$pendName"
        SCHED_PLAN_DIRTY=1
    fi
    if [ "$SCHED_SMOKE_PHASE" -eq 1 ]; then
        sched_smoke_status "$pendName"
        st=$?
        if [ "$st" -eq 2 ]; then return 2; fi
        if [ "$st" -eq 1 ]; then SCHED_SMOKE_PHASE=2; SCHED_PLAN_DIRTY=1; fi
    fi

    sched_refresh_estimates

    if [ "$SCHED_PLAN_DIRTY" -eq 1 ] || [ $(( $(date +%s) - SCHED_PLAN_AT )) -ge 20 ]; then
        if ! sched_run_plan "$pendName"; then
            # never let the planner stop a study: carry on in queue order
            ui_warn "The scheduler could not plan (awk failed); the rest runs in queue order"
            SCHED_ACTIVE=0
            return 1
        fi
    fi

    elapsedMs=$(( $(sched_now_ms) - SCHED_PLAN_T0_MS ))
    for idx in "${SCHED_PLAN_ORDER[@]}"; do
        [ "${PEND[$idx]:-0}" -eq 1 ] || continue
        [ "$firstPending" -lt 0 ] && firstPending=$idx
        if [ "$SCHED_SMOKE_PHASE" -eq 1 ] && [ -z "${SCHED_SMOKE_SET[$idx]:-}" ]; then continue; fi
        node=${SCHED_PLAN_NODE[$idx]:--}
        [ "$node" == "-" ] && continue
        startMs=${SCHED_PLAN_START_MS[$idx]:--1}
        [ "$startMs" -ge 0 ] || continue
        [ "$startMs" -le $((elapsedMs + 500)) ] || continue
        ranks=$(suite_tag_processors_of "${SUITE_Q_TAG[$idx]}")
        if ! sched_capacity_ok "$node" "$ranks"; then
            [ "$SCHED_SMOKE_PHASE" -eq 1 ] && [ "$smokeBlocked" -lt 0 ] && smokeBlocked=$idx
            continue
        fi
        SCHED_PICK_IDX=$idx
        SCHED_PICK_NODE=$node
        SCHED_PICK_OVER=${SCHED_PLAN_OVER[$idx]:-0}
        return 0
    done

    # A smoke case whose planned node has no room (other users, fewer free CPUs): use
    # another node that has, but never the node of the other smoke case, so the test
    # does not wait for one busy node while the rest of the cluster is idle.
    if [ "$smokeBlocked" -ge 0 ]; then
        local cand allowed fallback okNode
        ranks=$(suite_tag_processors_of "${SUITE_Q_TAG[$smokeBlocked]}")
        IFS=$'\t' read -r allowed fallback <<< "$(sched_allowed_lists "${SUITE_Q_TAG[$smokeBlocked]}")"
        for cand in $(sched_nodes); do
            if [ "${DIST_ENABLED:-0}" -eq 1 ]; then
                [ "${DIST_NODE_ONLINE[$cand]:-0}" -eq 1 ] || continue
                [ "${DIST_NODE_STOPPED[$cand]:-0}" -eq 1 ] && continue
            fi
            okNode=0
            if [ "$allowed" == "*" ]; then okNode=1; else
                case ",$allowed,$fallback," in *",$cand,"*) okNode=1 ;; esac
            fi
            [ "$okNode" -eq 1 ] || continue
            local other=0 key
            for key in "${!SCHED_RUN_NODE[@]}"; do
                [ "${SCHED_RUN_SMOKE[$key]:-0}" -eq 1 ] && [ "${SCHED_RUN_NODE[$key]}" == "$cand" ] && other=1
            done
            [ "$other" -eq 0 ] || continue
            sched_capacity_ok "$cand" "$ranks" || continue
            SCHED_PICK_IDX=$smokeBlocked
            SCHED_PICK_NODE=$cand
            SCHED_PICK_OVER=0
            ui_info "Smoke test: ${SCHED_PLAN_NODE[$smokeBlocked]:--} has no room now; ${SUITE_Q_TAG[$smokeBlocked]}/${SUITE_Q_CASE[$smokeBlocked]} goes to $cand"
            return 0
        done
    fi

    # A case that no node can take (memory, ranks): say so once, the plain order handles it.
    for idx in "${SCHED_PLAN_ORDER[@]}"; do
        [ "${PEND[$idx]:-0}" -eq 1 ] || continue
        if [ "${SCHED_PLAN_NODE[$idx]:--}" == "-" ] && [ -z "${SCHED_WARNED[$idx]:-}" ]; then
            SCHED_WARNED[$idx]=1
            ui_warn "No node can take ${SUITE_Q_TAG[$idx]}/${SUITE_Q_CASE[$idx]} by the estimates (ranks or memory); it is started in plain order when a node is free"
        fi
    done

    # Deliberate wait: the best case is reserved for a node that is busy now.
    if [ "$SCHED_SMOKE_PHASE" -eq 1 ]; then
        SCHED_HOLDING=1
    elif [ "$firstPending" -ge 0 ] && [ "${#SCHED_RUN_NODE[@]}" -gt 0 ]; then
        SCHED_HOLDING=1
        # (with a single node there is nothing to choose, so nothing to explain)
        if [ "${DIST_ENABLED:-0}" -eq 1 ] && [ "${#DIST_RANK_ORDER[@]}" -gt 1 ]; then
            node=${SCHED_PLAN_NODE[$firstPending]:--}
            startMs=${SCHED_PLAN_START_MS[$firstPending]:--1}
            if [ "$node" != "-" ] && [ "$startMs" -gt 0 ]; then
                # said once for each case that is held for a node, not again while the same hold lasts
                local holdKey="$node|${SUITE_Q_TAG[$firstPending]}/${SUITE_Q_CASE[$firstPending]}"
                if [ "$holdKey" != "$SCHED_LAST_HOLD_KEY" ]; then
                    SCHED_LAST_HOLD_KEY=$holdKey
                    if [ "$SCHED_MODE" == "model" ]; then
                        ui_info "Holding ${SUITE_Q_TAG[$firstPending]}/${SUITE_Q_CASE[$firstPending]} for $node: the model of the nodes places it there; it starts when a slot is free"
                    else
                        ui_info "Holding ${SUITE_Q_TAG[$firstPending]}/${SUITE_Q_CASE[$firstPending]} for $node: it finishes earliest there (the node is free in about $(sched_fmt $((startMs / 1000))); another node would end later)"
                    fi
                fi
            fi
        fi
    fi
    return 1
}

# Mark every case that is still pending as not started (smoke test failed)
sched_fail_pending() {
    local pendName=$1 i node reason
    local -n PEND=$pendName
    reason="not started: the smoke test failed (${SCHED_SMOKE_FAILED_LIST}); fix the cause, then run  allParametric -r"
    ui_error "Smoke test failed: $SCHED_SMOKE_FAILED_LIST"
    ui_info "Nothing else was started.  See the log of the failed case(s) above, fix the cause, then run: allParametric -r"
    for ((i=0;i<${#SUITE_Q_TAG[@]};i++)); do
        [ "${PEND[$i]:-0}" -eq 1 ] || continue
        PARAMETRIC_STATUS_DIR="$CASE_DIR/tags/${SUITE_Q_TAG[$i]}/parametricStatus" \
            status_set "${SUITE_Q_CASE[$i]}" FAILED "$(date +%s)" "$(date +%s)" 0 125 "$reason" "-"
        SUITE_CASE_NODE["${SUITE_Q_TAG[$i]}|${SUITE_Q_CASE[$i]}"]="-"
        PEND[$i]=0
    done
}

# --------------------------------------------------
# Result of a planned run: node utilization and estimate accuracy
# --------------------------------------------------

sched_report() {
    [ "$SCHED_ACTIVE" -eq 1 ] || return 0
    local i tag caseName node ranks start end t0=0 t1=0 safe line
    local tmp="$SUITE_ROOT/sched.report.tmp"
    local est actual

    : > "$tmp"
    for ((i=0;i<${#SUITE_Q_TAG[@]};i++)); do
        tag=${SUITE_Q_TAG[$i]}; caseName=${SUITE_Q_CASE[$i]}
        PARAMETRIC_STATUS_DIR="$CASE_DIR/tags/$tag/parametricStatus" status_load "$caseName"
        [[ "${ST_START:-}" =~ ^[0-9]+$ ]] && [[ "${ST_END:-}" =~ ^[0-9]+$ ]] || continue
        node=${SUITE_CASE_NODE[$tag|$caseName]:-local}
        [ "${DIST_ENABLED:-0}" -eq 1 ] || node=local
        [ "$node" == "-" ] && continue
        ranks=$(suite_tag_processors_of "$tag")
        est=$(timings_estimate_of "$tag" "$caseName")
        printf 'C\t%s\t%s\t%s\t%s\t%s\t%s\n' "$node" "$ranks" "$ST_START" "$ST_END" "${est:--}" "${ST_ELAPSED:-0}" >> "$tmp"
    done
    [ -s "$tmp" ] || { rm -f "$tmp"; return 0; }

    for node in $(sched_nodes); do
        if [ "${DIST_ENABLED:-0}" -eq 1 ]; then safe=${DIST_NODE_SAFE_RANKS[$node]:-1}
        else safe=${SUITE_LOCAL_SAFE_RANKS:-${SUITE_AVAILABLE_CORES:-1}}; fi
        printf 'N\t%s\t%s\n' "$node" "$safe" >> "$tmp"
    done

    ui_section "Scheduling result"
    awk -F'\t' '
        $1 == "N" { safe[$2] = $3; order[++n] = $2; next }
        $1 == "C" {
            node = $2; ranks = $3; s = $4; e = $5
            if (t0 == 0 || s < t0) t0 = s
            if (e > t1) t1 = e
            busy[node] += ranks * (e - s); cnt[node]++
            if ($6 != "-" && $6 + 0 > 0 && $7 + 0 > 0) {
                ne++; r = $7 / $6; err[ne] = (r > 1 ? r - 1 : 1 / r - 1)
            }
        }
        END {
            span = t1 - t0
            printf "  %-16s %-6s %-14s %s\n", "Node", "Cases", "Busy rank-h", "Utilization"
            tot = 0; totsafe = 0
            for (i = 1; i <= n; i++) {
                nd = order[i]
                u = (span > 0 && safe[nd] > 0) ? 100 * busy[nd] / (safe[nd] * span) : 0
                printf "  %-16s %-6d %-14.2f %.0f%%\n", nd, cnt[nd], busy[nd] / 3600, u
                tot += busy[nd]; totsafe += safe[nd]
            }
            if (span > 0 && totsafe > 0) printf "  %-16s %-6s %-14s %.0f%%\n", "all nodes", "", "", 100 * tot / (totsafe * span)
            printf "WALL\t%d\n", span
            if (ne > 0) {
                for (i = 2; i <= ne; i++) { t = err[i]; for (j = i - 1; j >= 1 && err[j] > t; j--) err[j+1] = err[j]; err[j+1] = t }
                m = (ne % 2) ? err[(ne + 1) / 2] : (err[ne / 2] + err[ne / 2 + 1]) / 2
                printf "ACC\t%d\t%.0f\n", ne, 100 * m
            }
        }' "$tmp" > "$tmp.out"
    local a b c
    SCHED_RESULT_TEXT=""
    while IFS=$'\t' read -r a b c; do
        case "$a" in
            WALL) ui_kv "Cases ran for" "$(sched_fmt "$b")  (first start to last end)"; SCHED_RESULT_TEXT+="Cases ran for: $(sched_fmt "$b") (first start to last end)"$'\n' ;;
            ACC)  ui_kv "Estimate error" "median $c% over $b case(s)"; SCHED_RESULT_TEXT+="Estimate error: median $c% over $b case(s)"$'\n' ;;
            *)    printf '%s\n' "$a"
                  case "$a" in *"all nodes"*) SCHED_RESULT_TEXT+="Node utilization (all nodes): ${a##* }"$'\n' ;; esac ;;
        esac
    done < "$tmp.out"
    rm -f "$tmp" "$tmp.out"
    return 0
}

# Lines for the history entry of a finished run (empty when scheduling was plain)
sched_history_lines() {
    [ "$SCHED_ACTIVE" -eq 1 ] || return 0
    if [ "$SCHED_MODE" == "model" ]; then
        printf 'Scheduling: by the model of the nodes (no timing history for these cases)\n'
    else
        printf 'Scheduling: %s first (%s of %s cases estimated)\n' "$SCHED_MODE" "${SCHED_KNOWN:-0}" "${#SUITE_Q_TAG[@]}"
    fi
    [ -n "${SCHED_RESULT_TEXT:-}" ] && printf '%s' "$SCHED_RESULT_TEXT"
}
