#!/bin/bash

# --------------------------------------------------
# Commands of the scheduler:  --plan   --show-timings   --calibrate
#                             --forget-timings
# --------------------------------------------------

# CALIBRATE_CASE, CALLOAD_CASES and FORGET_TAGS are set by the option parser (allParametric)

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
        ui_kv "Scheduling" "first come, first served (no timing history for these cases yet)"
    else
        ui_kv "Scheduling" "$SCHED_MODE estimated case first; $SCHED_KNOWN of $n estimated"
    fi

    if [ "$SCHED_MODE" == "fifo" ]; then
        printf '\n  %-4s %-10s %-14s %s\n' "No." "Tag" "Case" "Parameters"
        for ((i=0;i<n;i++)); do
            printf '  %-4s %-10s %-14s %s\n' "$((i + 1))" "$(ui_fit "${SUITE_Q_TAG[$i]}" 10)" "${SUITE_Q_CASE[$i]}" \
                "$(suite_case_parameters "${SUITE_Q_TAG[$i]}" "${SUITE_Q_VALUES[$i]}")"
        done
        ui_info "The cases start in this order as capacity allows; every finished case is recorded for the next plan"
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

    printf '\n  %-4s %-10s %-14s %-24s %-9s %-10s %-8s %-8s %s\n' \
        "No." "Tag" "Case" "Parameters" "Estimate" "Node" "Start" "End" "Note"
    local k=0 idx est sp note
    for idx in "${SCHED_PLAN_ORDER[@]}"; do
        k=$((k + 1))
        node=${SCHED_PLAN_NODE[$idx]:--}
        sp=${SCHED_SPEED[$node]:-1}
        if sched_usable "$idx"; then
            if [ "$node" != "-" ]; then
                # planned duration: includes the slowdown of the node under the planned load
                est=$(sched_fmt $(( (${SCHED_PLAN_FIN_MS[$idx]} - ${SCHED_PLAN_START_MS[$idx]} + 500) / 1000 )))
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
            printf '  %-4s %-10s %-14s %-24s %-9s %-10s %-8s %-8s %s\n' "$k" "$(ui_fit "${SUITE_Q_TAG[$idx]}" 10)" \
                "${SUITE_Q_CASE[$idx]}" "$(ui_fit "$(suite_case_parameters "${SUITE_Q_TAG[$idx]}" "${SUITE_Q_VALUES[$idx]}")" 24)" \
                "$est" "-" "-" "-" "no node can run it"
        else
            printf '  %-4s %-10s %-14s %-24s %-9s %-10s %-8s %-8s %s\n' "$k" "$(ui_fit "${SUITE_Q_TAG[$idx]}" 10)" \
                "${SUITE_Q_CASE[$idx]}" "$(ui_fit "$(suite_case_parameters "${SUITE_Q_TAG[$idx]}" "${SUITE_Q_VALUES[$idx]}")" 24)" \
                "$est" "$(ui_fit "$node" 10)" "$(sched_fmt $(( (${SCHED_PLAN_START_MS[$idx]} + 500) / 1000 )))" \
                "$(sched_fmt $(( (${SCHED_PLAN_FIN_MS[$idx]} + 500) / 1000 )))" "$note"
        fi
    done

    echo
    ui_kv "Predicted end" "$(sched_fmt "$SCHED_PLAN_END") after the start"
    local line="" util
    for node in $(sched_nodes); do
        util=${SCHED_PLAN_UTIL[$node]:-0}
        line+="${line:+, }$node ${util%%.*}%"
    done
    ui_kv "Predicted load" "$line"
    ui_info "Case names are those of a normal run: the old results are backed up first, so the numbering starts at 1"
    ui_info "~ = no history for that case yet (the average is used); the real run re-plans whenever a case ends"
    return $rc
}

# --------------------------------------------------
# --show-timings
# --------------------------------------------------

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

    ui_section "Node ranking (speed 1.0 = fastest)"
    mapfile -t nodes < <(sched_nodes_conf | cut -f1)
    printf '  %-16s %-8s %-13s %s\n' "Node" "Speed" "Source" "Calibrated"
    while IFS=$'\t' read -r node speed src; do
        local when=""
        if [ -f "$(timings_speed_file)" ]; then
            when=$(awk -F, -v n="$node" '$1 == n { print $3 }' "$(timings_speed_file)")
            [ -n "$when" ] && when=$(date -d "@$when" '+%Y-%m-%d' 2>/dev/null)
        fi
        printf '  %-16s %-8s %-13s %s\n' "$node" "$speed" "$src" "${when:--}"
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
    ui_info "Measure them with: allParametric --calibrate   (and how they slow down when busy: --calibrate-load)"
    return 0
}

# --------------------------------------------------
# --calibrate : the same case on every node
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

sched_calibrate_command() {
    local tag="" values="" src="" caseSel nodeName transport line node
    local calDir repeat pid nodeCount=0 i ok
    local -a cnodes=() ctrans=() clines=() pids=()
    local -A cwall=() cpeak=() cstat=() cwalls=()

    sched_command_setup "--calibrate" || return 1
    if ! distributed_enabled; then
        ui_error "--calibrate compares nodes, but this study runs on one machine"
        ui_info "Set  distributed true;  and list the nodes in system/nodes.conf first"
        return 1
    fi
    local file
    file=$(distributed_nodes_file)
    [ -f "$file" ] || { ui_error "nodes file not found: $file"; return 1; }
    while IFS= read -r line || [ -n "$line" ]; do
        local raw=${line%%#*}
        read -r nodeName transport _ <<< "$raw"
        [ -n "${nodeName:-}" ] || continue
        cnodes+=("$nodeName"); ctrans+=("$transport"); clines+=("$raw")
    done < "$file"
    [ ${#cnodes[@]} -gt 0 ] || { ui_error "no nodes in $file"; return 1; }

    # ---- which case to run ----
    local genFile="" generated=""
    tag=${SUITE_TAGS[0]}
    if [ -n "$CALIBRATE_CASE" ]; then
        caseSel=${CALIBRATE_CASE}
        local found=0 t
        if [[ "$caseSel" == */* ]]; then
            tag=${caseSel%%/*}; caseSel=${caseSel#*/}
            values=$(sched_case_values "$tag" "$caseSel") && found=1
        else
            for t in "${SUITE_TAGS[@]}"; do
                if values=$(sched_case_values "$t" "$caseSel"); then tag=$t; found=1; break; fi
            done
        fi
        if [ "$found" -eq 0 ]; then
            ui_error "Case '$CALIBRATE_CASE' was not found in the case matrix of the tags"
            ui_info "Name an existing case (tag/case); without --calibrate-case the cheapest finished case is used"
            return 1
        fi
        src="the case you named"
    elif values=$(sched_cheapest_values "$tag"); then
        src="the cheapest finished case of tag $tag"
    fi

    # the benchmark must be a case that the current paramDict still generates
    mkdir -p "$SUITE_ROOT/logs"
    genFile="$SUITE_ROOT/queue.$tag.cal"
    rm -f "$genFile"
    suite_generate_tag_cases "$tag" 1 "$genFile" dry >/dev/null 2>&1
    generated=$(cut -f2 "$genFile" 2>/dev/null)
    rm -f "$genFile"
    if [ -z "$generated" ]; then
        ui_error "Tag $tag generates no cases; check its paramDict (allParametric -k)"
        return 1
    fi
    if [ -n "$values" ] && ! printf '%s\n' "$generated" | grep -qxF -- "$values"; then
        if [ -n "$CALIBRATE_CASE" ]; then
            ui_error "The values of $CALIBRATE_CASE ($(suite_case_parameters "$tag" "$values")) are not produced by the current paramDict of tag $tag"
            ui_info "Add them to the parameter lists, or name another case"
            return 1
        fi
        ui_warn "The cheapest finished case ($(suite_case_parameters "$tag" "$values")) is not in the current parameter lists"
        values=""
    fi
    if [ -z "$values" ]; then
        values=$(printf '%s\n' "$generated" | head -1)
        src="the first case of tag $tag (no finished case matches; choose another with --calibrate-case)"
    fi
    if [ -z "$values" ]; then
        ui_error "No benchmark case could be determined for tag $tag"
        return 1
    fi

    ui_section "Calibration"
    ui_kv "Benchmark" "tag $tag, $(suite_case_parameters "$tag" "$values")"
    ui_kv "Chosen as" "$src"
    ui_kv "Ranks" "$(suite_tag_processors_of "$tag") per case"
    ui_kv "Nodes" "${cnodes[*]}"
    ui_kv "Runs" "2 per node, all nodes at the same time; no limit on the run time"

    if [ "${DRY_RUN:-0}" -eq 1 ]; then
        ui_info "Dry run; nothing was started"
        return 0
    fi

    suite_lock || return 1
    calDir="$(timings_dir)/calibration.run"
    rm -rf "$calDir" "$(timings_dir)/calibration.logs"
    mkdir -p "$calDir" || { suite_unlock; return 1; }

    # ---- one private copy of the case per node ----
    for ((i=0;i<${#cnodes[@]};i++)); do
        node=${cnodes[$i]}
        mkdir -p "$calDir/$node"
        if ! tar -C "$CASE_DIR" \
                --exclude='paramTimings' --exclude='parametricSuite' --exclude='parametricStudy' \
                --exclude='paramDatabase' --exclude='parametricWork' --exclude='parametricLogs' \
                --exclude='parametricStatus' --exclude='parametricRecovered' --exclude='coreScalingLogs' \
                --exclude='parametricHistory.txt' --exclude='[[]backup*[]]*' --exclude='processor*' \
                --exclude='log.*' --exclude='dynamicCode' \
                -cf - . | tar -C "$calDir/$node" -xf - 2>/dev/null; then
            ui_error "Could not copy the case for node $node"
            rm -rf "$calDir"; suite_unlock; return 1
        fi
        printf '%s\n' "${clines[$i]}" > "$calDir/$node/system/nodes.conf"
        printf 'all\n' > "$calDir/$node/system/tagNodes.conf"
        local pd="$calDir/$node/system/paramDict"
        foamDictionary "$pd" -entry tagCases -set "($tag)" >/dev/null 2>&1
        foamDictionary "$pd" -entry tagMerge -set false >/dev/null 2>&1
        foamDictionary "$pd" -entry distributed -set true >/dev/null 2>&1
        foamDictionary "$pd" -entry nodesFile -set system/nodes.conf >/dev/null 2>&1
        foamDictionary "$pd" -entry tagNodesFile -set system/tagNodes.conf >/dev/null 2>&1
        foamDictionary "$pd" -entry scheduling -set fifo >/dev/null 2>&1
        foamDictionary "$pd" -entry smokeCases -set 0 >/dev/null 2>&1
        foamDictionary "$pd" -entry nodeLoadGuard -set false >/dev/null 2>&1
    done

    # ---- run: repeat 1 and 2 ----
    # Ctrl-C stops the private runs too (they ignore SIGINT as background jobs, so TERM)
    local interrupted=0
    trap 'interrupted=1; for pid in "${pids[@]}"; do kill -TERM "$pid" 2>/dev/null; done' INT TERM
    for repeat in 1 2; do
        [ "$interrupted" -eq 1 ] && break
        ui_info "Calibration run $repeat of 2 on ${#cnodes[@]} node(s) ..."
        pids=()
        for ((i=0;i<${#cnodes[@]};i++)); do
            node=${cnodes[$i]}
            if [ "$repeat" -eq 2 ]; then
                # The local source stays compiled on this machine, so it is built once.
                # A remote worker compiles inside its own container, which is gone after run 1:
                # containerAllmake stays as the study has it, or run 2 would start without the solver.
                foamDictionary "$calDir/$node/system/paramDict" -entry containerAllmakeLocal -set false >/dev/null 2>&1
            fi
            (
                cd "$calDir/$node" || exit 1
                env -u SUITE_ID -u PARAMETRIC_TAG -u PARAMETRIC_SUITE_ID -u PARAMETRIC_JOB_ID \
                    PARAMETRIC_HISTORY_ROOT="$calDir/$node" \
                    PARAMETRIC_TIMINGS_DIR="$calDir/$node/paramTimings" \
                    PARAMETRIC_ONLY_VALUES="$values" \
                    PARAMETRIC_CMDLINE="allParametric (calibration run $repeat)" \
                    "$(suite_engine)" "$calDir/$node" -d -y </dev/null > "$calDir/$node/calibrate.$repeat.log" 2>&1
            ) &
            pids+=("$!")
        done
        for pid in "${pids[@]}"; do wait "$pid" 2>/dev/null; done
        wait 2>/dev/null
        if [ "$interrupted" -eq 1 ]; then
            ui_warn "Calibration interrupted; the ranking was not changed"
            rm -rf "$calDir" 2>/dev/null
            trap - INT TERM
            suite_unlock
            return 130
        fi
        for ((i=0;i<${#cnodes[@]};i++)); do
            node=${cnodes[$i]}
            local table="$calDir/$node/tags/$tag/paramDatabase/paramTable.csv" wall="" st=""
            if [ -f "$table" ]; then
                read -r wall st <<< "$(awk -F, 'NR == 1 { for (i = 1; i <= NF; i++) { if ($i == "elapsedTime (s)") e = i; if ($i == "status") s = i } next }
                    e && s { print $e, $s; exit }' "$table")"
            fi
            if [ "$st" == "DONE" ] && [[ "$wall" =~ ^[0-9]+$ ]]; then
                ui_ok "Run $repeat on $node: ${wall}s"
                cwalls[$node]="${cwalls[$node]:-} $wall"
                cstat[$node]=ok
                cpeak[$node]=$(awk -F, 'NR > 1 && $11 == "DONE" { p = $9 } END { print p + 0 }' "$calDir/$node/paramTimings/observations.csv" 2>/dev/null)
            else
                # the private folder is removed at the end: keep the log of a failed run
                mkdir -p "$(timings_dir)/calibration.logs" 2>/dev/null
                cp "$calDir/$node/calibrate.$repeat.log" "$(timings_dir)/calibration.logs/$node.$repeat.log" 2>/dev/null
                ui_error "Run $repeat on $node failed (log: $(timings_dir)/calibration.logs/$node.$repeat.log)"
                [ -z "${cstat[$node]:-}" ] && cstat[$node]=failed
            fi
        done
    done

    trap - INT TERM

    # ---- speeds ----
    local speedFile calFile tmp now nodeInfo cores mem best="" w med
    now=$(date +%s)
    speedFile=$(timings_speed_file); calFile=$(timings_calib_file)
    mkdir -p "$(timings_dir)"
    [ -f "$calFile" ] || echo "epoch,node,repeat,wall,peakKB,status,tag,values" > "$calFile"

    local -A med_of=()
    for node in "${cnodes[@]}"; do
        [ "${cstat[$node]:-failed}" == "ok" ] || continue
        med=$(printf '%s\n' ${cwalls[$node]} | sort -n | awk '{ a[NR] = $1 } END { if (NR % 2) print a[(NR + 1) / 2]; else print (a[NR / 2] + a[NR / 2 + 1]) / 2 }')
        med_of[$node]=$med
        if [ -z "$best" ] || awk -v a="$med" -v b="$best" 'BEGIN { exit !(a < b) }'; then best=$med; fi
        local r=0
        for w in ${cwalls[$node]}; do
            r=$((r + 1))
            printf '%s,%s,%s,%s,%s,ok,%s,%s\n' "$now" "$node" "$r" "$w" "${cpeak[$node]:-0}" "$tag" "${values// /_}" >> "$calFile"
        done
    done

    if [ -z "$best" ]; then
        ui_error "No node finished the benchmark; the ranking was not changed"
        ui_info "Look at the logs below $calDir (kept for you); run  allParametric -k  to check the nodes"
        suite_unlock
        return 1
    fi
    if awk -v b="$best" 'BEGIN { exit !(b < 20) }'; then
        ui_warn "The fastest run took only ${best}s: too short for a reliable ranking."
        ui_info "Use a longer benchmark with --calibrate-case <tag/case> (any finished case that takes minutes)"
    fi

    tmp="$speedFile.tmp.$$"
    {
        echo "node,speed,epoch,cores,memMB,wall,peakKB,tag,values"
        [ -f "$speedFile" ] && awk -F, 'NR > 1' "$speedFile" | while IFS=, read -r n rest; do
            [ -n "${med_of[$n]:-}" ] || printf '%s,%s\n' "$n" "$rest"
        done
        for ((i=0;i<${#cnodes[@]};i++)); do
            node=${cnodes[$i]}
            [ -n "${med_of[$node]:-}" ] || continue
            nodeInfo=$(sched_node_info "$node" "${ctrans[$i]}")
            read -r cores mem <<< "$nodeInfo"
            printf '%s,%s,%s,%s,%s,%s,%s,%s,%s\n' "$node" \
                "$(awk -v b="$best" -v m="${med_of[$node]}" 'BEGIN { printf "%.4f", b / m }')" \
                "$now" "${cores:-0}" "${mem:-0}" "${med_of[$node]}" "${cpeak[$node]:-0}" "$tag" "${values// /_}"
        done
    } > "$tmp" && mv "$tmp" "$speedFile"

    # the new measurement is the baseline: drop what was learned on top of the old one
    if [ -f "$(timings_model_file)" ]; then
        tmp="$(timings_model_file).tmp.$$"
        awk -F, -v nodes="${!med_of[*]}" 'BEGIN { n = split(nodes, a, " "); for (i = 1; i <= n; i++) drop[a[i]] = 1 }
            !($1 == "speed" && ($2 in drop))' "$(timings_model_file)" > "$tmp" && mv "$tmp" "$(timings_model_file)"
    fi

    history_log "Node calibration" "Benchmark: tag $tag, $(suite_case_parameters "$tag" "$values")" \
        "Ranking: $(for node in "${cnodes[@]}"; do [ -n "${med_of[$node]:-}" ] && printf '%s %ss; ' "$node" "${med_of[$node]}"; done)"

    ui_section "Node ranking"
    printf '  %-16s %-9s %-10s %s\n' "Node" "Speed" "Wall" "Peak memory"
    for node in "${cnodes[@]}"; do
        if [ -n "${med_of[$node]:-}" ]; then
            printf '  %-16s %-9s %-10s %s\n' "$node" \
                "$(awk -v b="$best" -v m="${med_of[$node]}" 'BEGIN { printf "%.2f", b / m }')" \
                "$(sched_fmt "${med_of[$node]}")" \
                "$(awk -v p="${cpeak[$node]:-0}" 'BEGIN { if (p > 0) printf "%.0f MB", p / 1024; else printf "-" }')"
        else
            printf '  %-16s %-9s %-10s %s\n' "$node" "-" "failed" "(not ranked)"
        fi
    done
    ui_ok "Saved: $speedFile"
    ui_info "Future runs use this ranking; override a node in system/nodeSpeed.conf (name factor)"

    rm -rf "$calDir" 2>/dev/null
    [ -d "$calDir" ] && ui_warn "Could not remove $calDir; delete it by hand"
    suite_unlock
    return 0
}
