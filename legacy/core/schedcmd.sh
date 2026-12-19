#!/bin/bash

# --------------------------------------------------
# Commands of the scheduler:  --plan   --show-timings   --forget-timings
# (--calibrate is in calibrate.sh)
# --------------------------------------------------

# FORGET_TAGS is set by the option parser (allParametric)

sched_command_setup() {
    local shown=$1
    if ! suite_is_enabled; then
        ui_error "$shown needs a tagged suite (tag true; in system/paramDict)"
        return 1
    fi
    suite_read_tags || return 1
    suite_validate_tags || return 1
    return 0
}

# Names of the nodes in nodes.conf (or "local" for a single machine), one line
# per node: name transport
sched_nodes_conf() {
    local file line name transport rest
    if ! distributed_enabled; then
        printf 'local\tlocal\n'
        return 0
    fi
    file=$(distributed_nodes_file)
    [ -f "$file" ] || return 1
    while IFS= read -r line || [ -n "$line" ]; do
        line=${line%%#*}
        read -r name transport rest <<< "$line"
        [ -n "${name:-}" ] || continue
        printf '%s\t%s\n' "$name" "${transport:-local}"
    done < "$file"
}

# --------------------------------------------------
# --plan : what a run would do, nothing is started
# --------------------------------------------------

# The number of a case is the one in its name (h0R21v17 -> 17), the number every other command shows.
# "Order" is only the place in the plan.
sched_case_no() {
    local n
    n=${SUITE_Q_CASE[$1]#"$SUITE_PREFIX"}
    if [[ "$n" =~ ^[0-9]+$ ]]; then printf '%s' "$n"; else printf '%s' "-"; fi
}

sched_numbering_note() {
    local highest
    highest=$(suite_highest_number "$SUITE_PREFIX")
    if [ "$MODE" == "--append" ]; then
        ui_info "No. is the case number: append mode (-a) continues after ${SUITE_PREFIX}${highest}"
    elif [ "${highest:-0}" -gt 0 ]; then
        ui_info "No. is the case number of a run that starts afresh (-b, -d): the numbers start at 1; for a run with -a the numbers continue after ${SUITE_PREFIX}${highest}: use  -P -a"
    fi
}

sched_plan_command() {
    local tag next number caseName values maxN i node n rc=0
    local -a pending=()
    local -a lines=()

    sched_command_setup "--plan" || return 1
    # Read only: it works while a run is going on, so its files have their own names.
    mkdir -p "$SUITE_ROOT/logs"
    SUITE_QUEUE_SUFFIX=plan

    # a normal run backs up or deletes the old results first, so its numbers start at 1;
    # only an appending run continues after the highest existing case
    if [ "$MODE" == "--append" ]; then
        next=$(( $(suite_highest_number "$SUITE_PREFIX") + 1 ))
    else
        next=1
    fi
    for tag in "${SUITE_TAGS[@]}"; do
        rm -f "$SUITE_ROOT/queue.$tag.plan"
        if ! suite_generate_tag_cases "$tag" "$next" "$SUITE_ROOT/queue.$tag.plan" dry; then
            ui_error "Case generation failed for tag $tag (see $SUITE_ROOT/logs/generate.$tag.dry.log)"
            rm -f "$SUITE_ROOT"/queue.*.plan
            return 1
        fi
        maxN=$((next - 1))
        if [ -f "$SUITE_ROOT/queue.$tag.plan" ]; then
            while IFS=$'\t' read -r caseName values; do
                number=${caseName#"$SUITE_PREFIX"}
                [[ "$number" =~ ^[0-9]+$ ]] && [ "$number" -gt "$maxN" ] && maxN=$number
            done < "$SUITE_ROOT/queue.$tag.plan"
        fi
        next=$((maxN + 1))
    done
    SUITE_BUILD_QUEUE_NOWRITE=1 suite_build_queue
    rm -f "$SUITE_ROOT"/queue.*.plan
    SUITE_QUEUE_SUFFIX=tmp

    n=${#SUITE_Q_TAG[@]}
    if [ "$n" -eq 0 ]; then
        ui_info "The paramDict files produce no cases"
        return 0
    fi

    if distributed_enabled; then
        DIST_PREFLIGHT_READONLY=1 distributed_init || return 1
        suite_load_tag_affinity || return 1
    else
        DIST_ENABLED=0
        suite_available_cores || return 1
    fi

    sched_load_config
    for i in "${SCHED_CFG_ERRORS[@]}"; do ui_warn "$i; using the default"; done
    timings_seed
    sched_load_speeds
    sched_load_contention
    sched_estimate_queue
    sched_resolve

    for ((i=0;i<n;i++)); do pending[i]=1; done

    ui_section "Schedule plan (nothing is started)"
    ui_kv "Cases" "$n"
    if [ "$SCHED_MODE_CFG" == "fifo" ]; then
        ui_kv "Scheduling" "first come, first served (scheduling fifo)"
    elif [ "$SCHED_MODE" == "fifo" ]; then
        ui_kv "Scheduling" "first come, first served (no timing history for these cases yet and no model of the nodes: --calibrate)"
    elif [ "$SCHED_MODE" == "model" ]; then
        ui_kv "Scheduling" "by the model of the nodes (speeds and slowdown under load); no timing history yet, so placement only: no times are shown"
    else
        ui_kv "Scheduling" "$SCHED_MODE estimated case first; $SCHED_KNOWN of $n estimated"
    fi

    if [ "$SCHED_MODE" == "fifo" ]; then
        printf '\n  %-5s %-6s %-10s %-14s %s\n' "No." "Order" "Tag" "Case" "Parameters"
        for ((i=0;i<n;i++)); do
            printf '  %-5s %-6s %-10s %-14s %s\n' "$(sched_case_no "$i")" "$((i + 1))" "$(ui_fit "${SUITE_Q_TAG[$i]}" 10)" "${SUITE_Q_CASE[$i]}" \
                "$(suite_case_parameters "${SUITE_Q_TAG[$i]}" "${SUITE_Q_VALUES[$i]}")"
        done
        ui_info "The cases start in this order as capacity allows; every finished case is recorded for the next plan"
        sched_numbering_note
        return 0
    fi

    SCHED_NODE_MEM=()
    for node in $(sched_nodes); do SCHED_NODE_MEM[$node]=$(sched_node_mem_mb "$node"); done
    SCHED_RUN_NODE=(); SCHED_RUN_RANKS=(); SCHED_RUN_EST=(); SCHED_RUN_T0=(); SCHED_RUN_MEM=()
    SCHED_SMOKE_PHASE=0
    SCHED_SMOKE_SET=()
    sched_smoke_choose pending 1
    if ! sched_run_plan pending; then
        ui_error "The planner failed"
        return 1
    fi

    if [ "${DIST_ENABLED:-0}" -eq 1 ]; then
        local parts=""
        for node in $(sched_nodes); do parts+="${parts:+, }$node ${SCHED_SPEED[$node]:-1.0000} (${SCHED_SPEED_SRC[$node]:-default})"; done
        ui_kv "Node speed" "$parts"
    fi
    if [ "$SCHED_SMOKE_PHASE" -eq 1 ]; then
        local names=""
        for i in "${SCHED_PLAN_ORDER[@]}"; do [ -n "${SCHED_SMOKE_SET[$i]:-}" ] && names+="${names:+, }${SUITE_Q_CASE[$i]}"; done
        ui_kv "Smoke test" "$names first (the cheapest), the rest follows when one has finished fine (or after ${SCHED_SMOKE_WAIT}s)"
    fi

    if [ "$SCHED_MODE" == "model" ]; then
        # nobody knows how long these cases take: where each one goes, no times
        printf '\n  %-5s %-6s %-10s %-14s %-24s %-10s %-16s %s\n' "No." "Order" "Tag" "Case" "Parameters" "Node" "Starts" "Note"
        local km=0 idm notem startm
        for idm in "${SCHED_PLAN_ORDER[@]}"; do
            km=$((km + 1))
            node=${SCHED_PLAN_NODE[$idm]:--}
            notem=""
            [ -n "${SCHED_SMOKE_SET[$idm]:-}" ] && notem="smoke test"
            [ "${SCHED_PLAN_OVER[$idm]:-0}" -eq 1 ] && notem="${notem:+$notem, }overflow"
            if [ "$node" == "-" ]; then
                printf '  %-5s %-6s %-10s %-14s %-24s %-10s %-16s %s\n' "$(sched_case_no "$idm")" "$km" "$(ui_fit "${SUITE_Q_TAG[$idm]}" 10)" "${SUITE_Q_CASE[$idm]}" \
                    "$(ui_fit "$(suite_case_parameters "${SUITE_Q_TAG[$idm]}" "${SUITE_Q_VALUES[$idm]}")" 24)" "-" "-" "no node can run it"
                continue
            fi
            startm="at once"
            [ "${SCHED_PLAN_START_MS[$idm]:-0}" -gt 500 ] && startm="when a slot is free"
            printf '  %-5s %-6s %-10s %-14s %-24s %-10s %-16s %s\n' "$(sched_case_no "$idm")" "$km" "$(ui_fit "${SUITE_Q_TAG[$idm]}" 10)" "${SUITE_Q_CASE[$idm]}" \
                "$(ui_fit "$(suite_case_parameters "${SUITE_Q_TAG[$idm]}" "${SUITE_Q_VALUES[$idm]}")" 24)" "$(ui_fit "$node" 10)" "$startm" "$notem"
        done
        echo
        ui_info "Placement only: how long these cases take is not known yet, so no times or predicted end are shown"
        sched_history_hint
        sched_numbering_note
        return $rc
    fi

    printf '\n  %-5s %-6s %-10s %-14s %-24s %-9s %-10s %-8s %-8s %s\n' \
        "No." "Order" "Tag" "Case" "Parameters" "Estimate" "Node" "Start" "End" "Note"
    local k=0 idx est sp note
    for idx in "${SCHED_PLAN_ORDER[@]}"; do
        k=$((k + 1))
        node=${SCHED_PLAN_NODE[$idx]:--}
        sp=${SCHED_SPEED[$node]:-1}
        if sched_usable "$idx"; then
            if [ "$node" != "-" ]; then
                # planned duration: includes the slowdown of the node under the planned load
                est=$(sched_fmt $(( ($(sched_view_fin_ms "$idx") - $(sched_view_start_ms "$idx") + 500) / 1000 )))
            else
                est=$(sched_fmt "$(awk -v r="${SCHED_REF[$idx]}" -v s="$sp" 'BEGIN { printf "%.0f", r / s }')")
            fi
        else
            est="~$(sched_fmt "$(awk -v r="$SCHED_NEUTRAL_REF" -v s="$sp" 'BEGIN { printf "%.0f", r / s }')")"
        fi
        note=""
        [ -n "${SCHED_SMOKE_SET[$idx]:-}" ] && note="smoke test"
        [ "${SCHED_PLAN_OVER[$idx]:-0}" -eq 1 ] && note="${note:+$note, }overflow"
        sched_usable "$idx" || note="${note:+$note, }no history"
        if [ "$node" == "-" ]; then
            printf '  %-5s %-6s %-10s %-14s %-24s %-9s %-10s %-8s %-8s %s\n' "$(sched_case_no "$idx")" "$k" "$(ui_fit "${SUITE_Q_TAG[$idx]}" 10)" \
                "${SUITE_Q_CASE[$idx]}" "$(ui_fit "$(suite_case_parameters "${SUITE_Q_TAG[$idx]}" "${SUITE_Q_VALUES[$idx]}")" 24)" \
                "$est" "-" "-" "-" "no node can run it"
        else
            printf '  %-5s %-6s %-10s %-14s %-24s %-9s %-10s %-8s %-8s %s\n' "$(sched_case_no "$idx")" "$k" "$(ui_fit "${SUITE_Q_TAG[$idx]}" 10)" \
                "${SUITE_Q_CASE[$idx]}" "$(ui_fit "$(suite_case_parameters "${SUITE_Q_TAG[$idx]}" "${SUITE_Q_VALUES[$idx]}")" 24)" \
                "$est" "$(ui_fit "$node" 10)" "$(sched_fmt $(( ($(sched_view_start_ms "$idx") + 500) / 1000 )))" \
                "$(sched_fmt $(( ($(sched_view_fin_ms "$idx") + 500) / 1000 )))" "$note"
        fi
    done

    echo
    ui_kv "Predicted end" "$(sched_fmt "$(sched_view_end)") after the start"
    local line="" util
    for node in $(sched_nodes); do
        util=${SCHED_PLAN_UTIL[$node]:-0}
        line+="${line:+, }$node ${util%%.*}%"
    done
    ui_kv "Predicted load" "$line"
    sched_numbering_note
    ui_info "~ = no history for that case yet (the average is used); the real run re-plans whenever a case ends"
    sched_history_hint
    return $rc
}

# which tags have enough finished cases for estimates (the estimates are made once, when a run starts)
sched_history_hint() {
    local tag n line="" short=0
    for tag in "${SUITE_TAGS[@]}"; do
        n=$(timings_done_count "$tag")
        line+="${line:+, }$tag $n"
        [ "$n" -lt "$SCHED_MIN_SAMPLES" ] && short=1
    done
    if [ "$short" -eq 1 ]; then
        ui_info "Finished cases per tag: $line  (estimates need at least $SCHED_MIN_SAMPLES per tag; they are used from the next run on)"
    fi
}

# --------------------------------------------------
# --show-timings
# --------------------------------------------------

# Node ranking and slowdown curves, with their source
sched_show_node_ranking() {
    local -a nodes=()
    local node speed src
    ui_section "Node ranking (speed 1.0 = fastest)"
    mapfile -t nodes < <(sched_nodes_conf | cut -f1)
    printf '  %-16s %-8s %-15s %s\n' "Node" "Speed" "Source" "Calibrated"
    while IFS=$'\t' read -r node speed src; do
        local when=""
        if [ -f "$(timings_speed_file)" ]; then
            when=$(awk -F, -v n="$node" '$1 == n { print $3 }' "$(timings_speed_file)")
            [ -n "$when" ] && when=$(date -d "@$when" '+%Y-%m-%d' 2>/dev/null)
        fi
        [ "$src" == "default model" ] && when="engine"
        printf '  %-16s %-8s %-15s %s\n' "$node" "$speed" "$src" "${when:--}"
    done < <(timings_node_speeds "${nodes[@]}")
    local hl hk hn hc
    hl=$(timings_contention_lines "${nodes[@]}")
    if [ -n "$hl" ]; then
        ui_section "Slowdown under load (other busy ranks on the node: time compared with alone)"
        while IFS=$'\t' read -r hk hn hc; do
            [ "$hk" == "H" ] || continue
            printf '  %-16s %s\n' "$hn" "$(printf '%s' "$hc" | awk -F, '{ for (i = 1; i <= NF; i++) { split($i, p, ":"); printf "%s%s ranks: %.2fx", (i > 1 ? "   " : ""), p[1], 1 + p[2] } }')"
        done <<< "$hl"
    fi
    echo
    ui_info "Rank the nodes yourself in system/nodeSpeed.conf (one line per node: name factor); that always wins"
    ui_info "Measure them with: allParametric --calibrate --case <cases>   (and how they slow down when busy: --calibrate --load <cases>)"
    return 0
}

sched_show_timings() {
    local dir obs model f nobs ndone nfail nterm first last tag n cnt knn ridge best status node speed src
    local -a tags=() nodes=()

    dir=$(timings_dir)
    obs=$(timings_obs_file)
    model=$(timings_model_file)

    sched_load_config
    ui_section "Timing history"
    ui_kv "Folder" "$dir"
    if [ ! -f "$obs" ]; then
        ui_info "No timings recorded yet; they are recorded after every finished case"
        ui_info "(and imported from the tag tables of earlier runs at the next run)"
        sched_show_node_ranking
        return 0
    fi

    read -r nobs ndone nfail nterm first last <<< "$(awk -F, 'NR > 1 {
        n++; if ($11 == "DONE") d++; else if ($11 == "FAILED") f++; else t++
        if (first == "" || $1 < first) first = $1; if ($1 > last) last = $1 }
        END { printf "%d %d %d %d %s %s\n", n, d, f, t, first + 0, last + 0 }' "$obs")"
    ui_kv "Finished cases" "$ndone used for estimates; $nfail failed and $nterm terminated are ignored"
    [ "${first:-0}" -gt 0 ] && ui_kv "Period" "$(date -d "@$first" '+%Y-%m-%d' 2>/dev/null) .. $(date -d "@$last" '+%Y-%m-%d' 2>/dev/null)"
    ui_kv "Scheduling" "$SCHED_MODE_CFG   (smoke test $SCHED_SMOKE case(s), at least $SCHED_MIN_SAMPLES finished cases per tag)"

    local in
    in=$(mktemp "${TMPDIR:-/tmp}/allParametric.timings.XXXXXX") || return 1
    {
        printf 'CFG\tnow\t%s\nCFG\tminsamples\t%s\nCFG\thalflife\t%s\nCFG\treport\t1\n' "$(date +%s)" "$SCHED_MIN_SAMPLES" "$SCHED_HALFLIFE"
        # the same node speeds the planner uses: a case that ran on a slow node is not an expensive case
        local allNodes spN spV spS
        allNodes=$({ sched_nodes_conf | cut -f1; awk -F, 'NR > 1 && $5 != "" { print $5 }' "$obs"; } | awk '!seen[$0]++' | tr '\n' ' ')
        while IFS=$'\t' read -r spN spV spS; do
            [ -n "$spN" ] && printf 'S\t%s\t%s\n' "$spN" "$spV"
        done < <(timings_node_speeds $allNodes)
        timings_contention_lines
        sed 1d "$obs" | sed 's/^/O\t/'
    } > "$in"
    ui_section "Estimates per tag"
    printf '  %-18s %-9s %-16s %-10s %s\n' "Tag" "Finished" "Typical error" "Penalty" "State"
    while IFS=$'\t' read -r _ tag cnt knn ridge; do
        [ -n "$tag" ] || continue
        best=$(awk -v a="$knn" -v b="$ridge" 'BEGIN { if (a < 0 && b < 0) print "-1"; else if (a < 0) print b; else if (b < 0) print a; else print (a < b ? a : b) }')
        local pen
        pen=$(awk -F, -v t="$tag" '$1 == "rho" && $2 == t { print $3 }' "$model" 2>/dev/null)
        if [ "$cnt" -lt "$SCHED_MIN_SAMPLES" ]; then
            status="needs $((SCHED_MIN_SAMPLES - cnt)) more finished case(s)"
            printf '  %-18s %-9s %-16s %-10s %s\n' "$(ui_fit "$tag" 18)" "$cnt" "-" "${pen:--}" "$status"
        else
            printf '  %-18s %-9s %-16s %-10s %s\n' "$(ui_fit "$tag" 18)" "$cnt" \
                "$(awk -v e="$best" 'BEGIN { if (e < 0) printf "-"; else printf "%.0f%%", 100 * (exp(e) - 1) }')" "${pen:-1.0000}" "ready"
        fi
    done < <(awk -f "$PARAMETRIC_CORE_DIR/contention.awk" -f "$PARAMETRIC_CORE_DIR/estimate.awk" "$in" 2>/dev/null | grep '^R' | sort -k2,2)
    rm -f "$in"

    sched_show_node_ranking
    return 0
}

# --------------------------------------------------
# helpers of --calibrate (the command itself is in calibrate.sh)
# --------------------------------------------------

sched_node_info() {
    # prints "logicalCores memMB" of a node
    local node=$1 transport=$2 out
    if [ "$transport" == "ssh" ]; then
        out=$(ssh -o BatchMode=yes -o ConnectTimeout=10 "$node" \
            "nproc; awk '/MemTotal/{print int(\$2/1024)}' /proc/meminfo" </dev/null 2>/dev/null | tr '\n' ' ')
    else
        out="$(nproc 2>/dev/null) $(awk '/MemTotal/{print int($2/1024)}' /proc/meminfo 2>/dev/null)"
    fi
    printf '%s' "${out:-0 0}"
}

# values (space separated, in the order of the tag's parameters) of an existing case:
# from the matrix of the tag, or from the merged matrix of the main tree
sched_case_values() {
    local tag=$1 caseName=$2 matrix out
    for matrix in "$CASE_DIR/tags/$tag/paramDatabase/caseMatrix.csv" "$CASE_DIR/paramDatabase/caseMatrix.csv"; do
        [ -f "$matrix" ] || continue
        out=$(awk -F, -v c="$caseName" -v t="$tag" '
            NR == 1 { hasTag = ($2 == "tag"); first = hasTag ? 3 : 2; next }
            $1 == c && (!hasTag || $2 == t) { r = ""; for (i = first; i <= NF; i++) r = r (i > first ? " " : "") $i; print r; found = 1; exit }
            END { exit !found }' "$matrix") && { printf '%s' "$out"; return 0; }
    done
    return 1
}

# values of the cheapest finished case of a tag, in parameter order
sched_cheapest_values() {
    local tag=$1 obs params
    obs=$(timings_obs_file)
    [ -f "$obs" ] || return 1
    params=$(awk -F, -v t="$tag" -v nodes="$(sched_nodes | tr '\n' ' ')" '
        BEGIN { n = split(nodes, a, " "); for (i = 1; i <= n; i++) sp[a[i]] = 1 }
        NR > 1 && $2 == t && $11 == "DONE" && $8 + 0 > 0 {
            w = $8 * $6; if (best == "" || w < best) { best = w; p = $0 }
        }
        END { if (best != "") print p }' "$obs")
    [ -n "$params" ] || return 1
    # fields 14.. hold name=value;name=value
    local ps=${params#*,*,*,*,*,*,*,*,*,*,*,*,*,}
    local -a names=() vals=()
    local pair name val out="" nm
    read -r -a names <<< "${SUITE_PARAM_LIST[$tag]:-}"
    for nm in "${names[@]}"; do
        val=""
        IFS=';' read -r -a pairs <<< "$ps"
        for pair in "${pairs[@]}"; do
            [ "${pair%%=*}" == "$nm" ] && val=${pair#*=}
        done
        [ -n "$val" ] || return 1
        out+="${out:+ }$val"
    done
    printf '%s' "$out"
}
