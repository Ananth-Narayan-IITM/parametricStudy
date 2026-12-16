#!/bin/bash

# --------------------------------------------------
# --calibrate-load : how much slower is a case when the node is busy?
#
# For every node several copies of a benchmark case run at the same time
# (1, 2, 3 ... up to what the node's safe rank budget allows; never more, the
# node is not oversubscribed).  The wall time of each copy, compared with the
# same case alone on the node, gives the slowdown for the load it really had
# (the mean ranks of the other copies, from core/loadtrack.sh).  The points go
# into paramTimings/contention.csv; the scheduler interpolates between them
# (core/contention.awk) when it plans, and removes the effect from the
# timing history.
#
# The nodes work in parallel, each one through its own list of levels; every
# level is a private run of the engine on that node (like --calibrate).
# CALLOAD_CASES / CALLOAD_REPEATS come from the option parser.
# --------------------------------------------------

# benchmark b: CL_TAG CL_VALUES CL_RANKS CL_NAME CL_KEY
declare -ga CL_TAG=() CL_VALUES=() CL_RANKS=() CL_NAME=() CL_KEY=()

# Resolve the named benchmark cases (tag/case or case); without names the
# cheapest finished case of every tag.
loadcal_resolve_benchmarks() {
    local spec tag t values src found generated
    CL_TAG=(); CL_VALUES=(); CL_RANKS=(); CL_NAME=(); CL_KEY=()

    mkdir -p "$SUITE_ROOT/logs"
    if [ ${#CALLOAD_CASES[@]} -gt 0 ]; then
        for spec in "${CALLOAD_CASES[@]}"; do
            found=0; tag=""
            if [[ "$spec" == */* ]]; then
                tag=${spec%%/*}; spec=${spec#*/}
                values=$(sched_case_values "$tag" "$spec") && found=1
            else
                for t in "${SUITE_TAGS[@]}"; do
                    if values=$(sched_case_values "$t" "$spec"); then tag=$t; found=1; break; fi
                done
            fi
            if [ "$found" -eq 0 ]; then
                ui_error "Case '$spec' was not found in the case matrix of the tags"
                ui_info "Name existing cases (tag/case); without names the cheapest finished case of every tag is used"
                return 1
            fi
            loadcal_add_benchmark "$tag" "$values" "$spec" || return 1
        done
    else
        for tag in "${SUITE_TAGS[@]}"; do
            if values=$(sched_cheapest_values "$tag"); then
                src=$(sched_cheapest_name "$tag")
            else
                values=""; src=""
            fi
            if [ -z "$values" ]; then
                ui_warn "Tag $tag has no finished case yet; it is left out (name a case to include it)"
                continue
            fi
            loadcal_add_benchmark "$tag" "$values" "${src:-$tag}" || return 1
        done
    fi
    if [ ${#CL_TAG[@]} -eq 0 ]; then
        ui_error "No benchmark case could be determined"
        ui_info "Name finished cases:  allParametric --calibrate-load h0R21v2 h0R21v10"
        return 1
    fi
    return 0
}

# the current paramDict must still produce the case
loadcal_add_benchmark() {
    local tag=$1 values=$2 name=$3 genFile generated r
    genFile="$SUITE_ROOT/queue.$tag.cal"
    rm -f "$genFile"
    suite_generate_tag_cases "$tag" 1 "$genFile" dry >/dev/null 2>&1
    generated=$(cut -f2 "$genFile" 2>/dev/null)
    rm -f "$genFile"
    if ! printf '%s\n' "$generated" | grep -qxF -- "$values"; then
        ui_error "The values of $tag/$name ($(suite_case_parameters "$tag" "$values")) are not produced by the current paramDict of tag $tag"
        ui_info "Add them to the parameter lists, or name another case"
        return 1
    fi
    r=$(suite_tag_processors_of "$tag")
    CL_TAG+=("$tag"); CL_VALUES+=("$values"); CL_RANKS+=("$r"); CL_NAME+=("$tag/$name")
    CL_KEY+=("$tag|$(timings_params_string "$tag" "$values")")
    return 0
}

# case name of the cheapest finished case of a tag (for the report); the tag when unknown
sched_cheapest_name() {
    local tag=$1 obs
    obs=$(timings_obs_file)
    awk -F, -v t="$tag" 'NR > 1 && $2 == t && $11 == "DONE" && $8 + 0 > 0 { w = $8 * $6; if (best == "" || w < best) { best = w; n = $3 } } END { print n }' "$obs" 2>/dev/null
}

# ranks counts k to try for kmax copies: all up to 6, then every even one and the last
loadcal_klist() {
    local kmax=$1 k out=""
    for ((k=1;k<=kmax;k++)); do
        if [ "$k" -le 4 ] || [ $((k % 2)) -eq 0 ] || [ "$k" -eq "$kmax" ]; then out+="${out:+ }$k"; fi
    done
    printf '%s' "$out"
}

# Levels of a node.  Writes one line per level to $3:
#   id <TAB> plan <TAB> totalRanks <TAB> copies
# plan = "tag:copies*values|tag:copies*values" (PARAMETRIC_CALIB_PLAN)
loadcal_levels() {
    local node=$1 safe=$2 cores=$3 out=$4 b r kmax k list total
    local -a kmaxs=() mixc=()
    : > "$out"
    for ((b=0;b<${#CL_TAG[@]};b++)); do
        r=${CL_RANKS[$b]}
        if [ "$r" -gt "$cores" ]; then kmax=0
        else
            kmax=$((safe / r)); [ "$kmax" -lt 1 ] && kmax=1
        fi
        kmaxs[$b]=$kmax
        [ "$kmax" -ge 1 ] || continue
        list=$(loadcal_klist "$kmax")
        for k in $list; do
            printf 'b%dx%d\t%s:%d*%s\t%d\t%d\n' "$b" "$k" "${CL_TAG[$b]}" "$k" "${CL_VALUES[$b]}" "$((k * r))" "$k" >> "$out"
        done
    done
    # a mix of the benchmarks (half of each ladder), only when there are several
    local nb=0 plan="" ntot=0 c
    for ((b=0;b<${#CL_TAG[@]};b++)); do [ "${kmaxs[$b]:-0}" -ge 1 ] && nb=$((nb + 1)); done
    if [ "$nb" -ge 2 ]; then
        for ((b=0;b<${#CL_TAG[@]};b++)); do
            [ "${kmaxs[$b]:-0}" -ge 1 ] || continue
            c=$(( (${kmaxs[$b]} + 1) / 2 )); mixc[$b]=$c
        done
        total=0
        for ((b=0;b<${#CL_TAG[@]};b++)); do [ "${kmaxs[$b]:-0}" -ge 1 ] && total=$((total + ${mixc[$b]} * ${CL_RANKS[$b]})); done
        # reduce until it fits the node (never oversubscribe)
        while [ "$total" -gt "$safe" ]; do
            local red=0
            for ((b=0;b<${#CL_TAG[@]};b++)); do
                if [ "${mixc[$b]:-0}" -gt 1 ] && [ "$total" -gt "$safe" ]; then
                    mixc[$b]=$(( ${mixc[$b]} - 1 )); total=$((total - ${CL_RANKS[$b]})); red=1
                fi
            done
            [ "$red" -eq 1 ] || break
        done
        if [ "$total" -le "$safe" ] || [ "$total" -le "$cores" ]; then
            ntot=0; plan=""
            for ((b=0;b<${#CL_TAG[@]};b++)); do
                [ "${mixc[$b]:-0}" -ge 1 ] || continue
                plan+="${plan:+|}${CL_TAG[$b]}:${mixc[$b]}*${CL_VALUES[$b]}"
                ntot=$((ntot + ${mixc[$b]}))
            done
            printf 'mix\t%s\t%d\t%d\n' "$plan" "$total" "$ntot" >> "$out"
        fi
    fi
}

# wait until the node has the CPUs free that a level needs (the load guard);
# returns 1 after the limit (seconds)
loadcal_wait_free() {
    local node=$1 need=$2 limit=${3:-900} waited=0
    [ "${DIST_LOAD_GUARD:-1}" -eq 1 ] || return 0
    while :; do
        DIST_NODE_CPU_TS[$node]=""
        SCHED_RUN_NODE=()
        sched_node_capacity "$node"
        [ "${SCHED_CAP:-0}" -ge "$need" ] && return 0
        [ "$waited" -ge "$limit" ] && return 1
        sleep 20 9>&-
        waited=$((waited + 20))
    done
}

# One node, all its levels in turn.  Runs in a background subshell.
#   $1 node  $2 private dir  $3 sequence file (repeat id plan total copies)  $4 result file
loadcal_node_worker() {
    local node=$1 dir=$2 seq=$3 res=$4
    local need repeat id plan total copies n0 n1 rows epoch tag cs solver nd ranks cells wall peak load st est eng params key b epid rc
    local -A bidx=()
    for ((b=0;b<${#CL_KEY[@]};b++)); do bidx["${CL_KEY[$b]}"]=$b; done

    local epid=""
    trap '[ -n "$epid" ] && { kill -TERM "$epid" 2>/dev/null; wait "$epid" 2>/dev/null; }; exit 130' TERM INT
    while IFS=$'\t' read -r repeat id plan total copies; do
        [ -n "$id" ] || continue
        need=$total; [ "$need" -gt "${DIST_NODE_SAFE_RANKS[$node]:-$total}" ] && need=${DIST_NODE_SAFE_RANKS[$node]:-$total}
        if ! loadcal_wait_free "$node" "$need" "${CALLOAD_WAIT:-900}"; then
            printf '%s\t%s\t%s\t-\t-\t-\t-\tskipped\n' "$node" "$repeat" "$id" >> "$res"
            continue
        fi
        n0=0
        [ -f "$dir/paramTimings/observations.csv" ] && n0=$(wc -l < "$dir/paramTimings/observations.csv")
        env -u SUITE_ID -u PARAMETRIC_TAG -u PARAMETRIC_SUITE_ID -u PARAMETRIC_JOB_ID \
            PARAMETRIC_HISTORY_ROOT="$dir" PARAMETRIC_TIMINGS_DIR="$dir/paramTimings" \
            PARAMETRIC_CALIB_PLAN="$plan" \
            PARAMETRIC_CMDLINE="allParametric (calibration level $id, repeat $repeat)" \
            "$(suite_engine)" "$dir" -d -y </dev/null > "$dir/level.$id.$repeat.log" 2>&1 &
        epid=$!
        wait "$epid"
        rc=$?
        n1=0
        [ -f "$dir/paramTimings/observations.csv" ] && n1=$(wc -l < "$dir/paramTimings/observations.csv")
        if [ "$n1" -le "$n0" ]; then
            printf '%s\t%s\t%s\t-\t-\t-\t-\tfailed\n' "$node" "$repeat" "$id" >> "$res"
            continue
        fi
        rows=$(tail -n +$((n0 + 1)) "$dir/paramTimings/observations.csv")
        while IFS=, read -r epoch tag cs solver nd ranks cells wall peak load st est eng params; do
            [ -n "$tag" ] && [ "$epoch" != "epoch" ] || continue
            key="$tag|$params"
            b=${bidx[$key]:--1}
            printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$node" "$repeat" "$id" "$b" "$ranks" "$wall" "${load:-0}" "$st" >> "$res"
        done <<< "$rows"
        [ "$rc" -ne 0 ] && printf '%s\t%s\t%s\t-\t-\t-\t-\tengine-exit-%s\n' "$node" "$repeat" "$id" "$rc" >> "$res"
        sleep 3 9>&-
    done < "$seq"
    return 0
}

sched_calibrate_load_command() {
    local nodeName transport line node i b k r repeat
    local calDir total_runs=0
    local -a cnodes=() ctrans=() clines=() pids=()

    sched_command_setup "--calibrate-load" || return 1
    if ! distributed_enabled; then
        ui_error "--calibrate-load measures nodes, but this study runs on one machine"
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

    loadcal_resolve_benchmarks || return 1
    local repeats=${CALLOAD_REPEATS:-2}

    # safe ranks and cores of every node (read only)
    DIST_PREFLIGHT_READONLY=1 distributed_init || return 1
    sched_load_config

    ui_section "Load calibration"
    for ((b=0;b<${#CL_TAG[@]};b++)); do
        ui_kv "Benchmark $((b + 1))" "${CL_NAME[$b]}  ($(suite_case_parameters "${CL_TAG[$b]}" "${CL_VALUES[$b]}"), ${CL_RANKS[$b]} ranks)"
    done
    ui_kv "Repeats" "$repeats per level"
    ui_kv "Nodes" "${cnodes[*]}"
    ui_kv "Levels" "1, 2, 3 ... copies of a benchmark at the same time, up to the safe rank budget of the node (never more)"
    ui_kv "Order" "all nodes at the same time; no limit on the run time; a level waits (at most ${CALLOAD_WAIT:-900}s) for free CPUs"

    calDir="$(timings_dir)/calibration.load.run"
    mkdir -p "$(timings_dir)" || return 1
    rm -rf "$calDir"
    mkdir -p "$calDir/seq" || return 1

    printf '\n  %-14s %-6s %-6s %s\n' "Node" "Cores" "Safe" "Levels (copies of each benchmark)"
    for ((i=0;i<${#cnodes[@]};i++)); do
        node=${cnodes[$i]}
        local safe=${DIST_NODE_SAFE_RANKS[$node]:-1} cores=${DIST_NODE_CORES[$node]:-1}
        loadcal_levels "$node" "$safe" "$cores" "$calDir/seq/$node.levels"
        local nl desc=""
        nl=$(wc -l < "$calDir/seq/$node.levels")
        total_runs=$((total_runs + nl * repeats))
        while IFS=$'\t' read -r id plan total copies; do desc+="${desc:+ }$id"; done < "$calDir/seq/$node.levels"
        [ "$nl" -eq 0 ] && desc="(no benchmark fits this node)"
        printf '  %-14s %-6s %-6s %s\n' "$node" "$cores" "$safe" "$(ui_fit "$desc" 70)"
        # sequence: repeat 1 ascending, repeat 2 descending, ...
        : > "$calDir/seq/$node.seq"
        for ((repeat=1;repeat<=repeats;repeat++)); do
            if [ $((repeat % 2)) -eq 1 ]; then
                awk -F'\t' -v r="$repeat" '{ printf "%s\t%s\t%s\t%s\t%s\n", r, $1, $2, $3, $4 }' "$calDir/seq/$node.levels" >> "$calDir/seq/$node.seq"
            else
                awk -F'\t' -v r="$repeat" '{ l[NR] = sprintf("%s\t%s\t%s\t%s\t%s", r, $1, $2, $3, $4) } END { for (i = NR; i >= 1; i--) print l[i] }' "$calDir/seq/$node.levels" >> "$calDir/seq/$node.seq"
            fi
        done
    done
    echo
    ui_kv "Engine runs" "$total_runs in total (each starts its own containers and may compile first)"

    if [ "${DRY_RUN:-0}" -eq 1 ]; then
        rm -rf "$calDir"
        ui_info "Dry run; nothing was started"
        return 0
    fi
    if [ "${CLEAN_YES:-0}" -ne 1 ] && [ -t 0 ]; then
        local ans
        read -r -p "  Start the load calibration? [y/N] " ans
        case "${ans,,}" in y|yes) ;; *) ui_info "Cancelled; nothing was started"; rm -rf "$calDir"; return 1 ;; esac
    fi

    suite_lock || { rm -rf "$calDir"; return 1; }

    # ---- one private copy of the study per node ----
    local tagList="" tg tn
    for tg in "${CL_TAG[@]}"; do case " $tagList " in *" $tg "*) ;; *) tagList+="${tagList:+ }$tg" ;; esac; done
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
        : > "$calDir/$node/system/tagNodes.conf"
        for tg in $tagList; do printf 'all\n' >> "$calDir/$node/system/tagNodes.conf"; done
        local pd="$calDir/$node/system/paramDict"
        foamDictionary "$pd" -entry tagCases -set "($tagList)" >/dev/null 2>&1
        foamDictionary "$pd" -entry tagMerge -set false >/dev/null 2>&1
        foamDictionary "$pd" -entry distributed -set true >/dev/null 2>&1
        foamDictionary "$pd" -entry nodesFile -set system/nodes.conf >/dev/null 2>&1
        foamDictionary "$pd" -entry tagNodesFile -set system/tagNodes.conf >/dev/null 2>&1
        foamDictionary "$pd" -entry scheduling -set fifo >/dev/null 2>&1
        foamDictionary "$pd" -entry smokeCases -set 0 >/dev/null 2>&1
        foamDictionary "$pd" -entry nodeLoadGuard -set false >/dev/null 2>&1
        : > "$calDir/$node/results.tsv"
    done

    local interrupted=0
    trap 'interrupted=1; for pid in "${pids[@]}"; do kill -TERM "$pid" 2>/dev/null; done' INT TERM
    ui_info "Load calibration started on ${#cnodes[@]} node(s) ..."
    pids=()
    for ((i=0;i<${#cnodes[@]};i++)); do
        node=${cnodes[$i]}
        [ -s "$calDir/seq/$node.seq" ] || continue
        ( loadcal_node_worker "$node" "$calDir/$node" "$calDir/seq/$node.seq" "$calDir/$node/results.tsv" ) &
        pids+=("$!")
    done
    # progress: one line every minute with the finished runs
    local waiting=1 doneRuns last=0 now
    while [ "$waiting" -eq 1 ] && [ "$interrupted" -eq 0 ]; do
        waiting=0
        for pid in "${pids[@]}"; do kill -0 "$pid" 2>/dev/null && waiting=1; done
        [ "$waiting" -eq 1 ] || break
        sleep 5 9>&-
        now=$(date +%s)
        if [ $((now - last)) -ge 120 ]; then
            last=$now
            doneRuns=$(cat "$calDir"/*/results.tsv 2>/dev/null | awk -F'\t' '$4 == "-" || $4 + 0 >= 0 { n[$1 FS $2 FS $3] = 1 } END { c = 0; for (k in n) c++; print c }')
            ui_info "Load calibration: $doneRuns of $total_runs level runs finished"
        fi
    done
    for pid in "${pids[@]}"; do wait "$pid" 2>/dev/null; done
    wait 2>/dev/null
    trap - INT TERM
    if [ "$interrupted" -eq 1 ]; then
        ui_warn "Load calibration interrupted; the stored curves were not changed"
        loadcal_keep_logs "$calDir"
        rm -rf "$calDir" 2>/dev/null
        suite_unlock
        return 130
    fi

    loadcal_aggregate "$calDir" "${cnodes[@]}"
    local rc=$?
    loadcal_keep_logs "$calDir"
    rm -rf "$calDir" 2>/dev/null
    [ -d "$calDir" ] && ui_warn "Could not remove $calDir; delete it by hand"
    suite_unlock
    return $rc
}

# keep the logs of levels that went wrong
loadcal_keep_logs() {
    local calDir=$1 d f any=0 dest
    dest="$(timings_dir)/calibration.logs"
    for d in "$calDir"/*/; do
        [ -f "$d/results.tsv" ] || continue
        if awk -F'\t' '$8 != "DONE" { f = 1 } END { exit !f }' "$d/results.tsv" 2>/dev/null; then
            mkdir -p "$dest"
            for f in "$d"/level.*.log; do [ -f "$f" ] && { cp "$f" "$dest/$(basename "$d").$(basename "$f")" 2>/dev/null; any=1; }; done
        fi
    done
    [ "$any" -eq 1 ] && ui_info "Logs of the levels that went wrong: $dest"
    return 0
}

# results of all nodes -> contention.csv + report
loadcal_aggregate() {
    local calDir=$1; shift
    local nodes=("$@") all rows file tmp bn nameList="" b
    all="$calDir/all.tsv"
    cat "$calDir"/*/results.tsv > "$all" 2>/dev/null
    file=$(timings_contention_file)
    tmp="$file.new.$$"

    for ((b=0;b<${#CL_NAME[@]};b++)); do nameList+="${nameList:+;}${CL_NAME[$b]}"; done
    local ranksList=""
    for ((b=0;b<${#CL_RANKS[@]};b++)); do ranksList+="${ranksList:+;}${CL_RANKS[$b]}"; done

    awk -F'\t' -v OFS=, -v names="$nameList" -v rks="$ranksList" -v now="$(date +%s)" '
        function sortn(a, n,    i, j, t) { for (i = 2; i <= n; i++) { t = a[i]; for (j = i - 1; j >= 1 && a[j] > t; j--) a[j + 1] = a[j]; a[j + 1] = t } }
        function med(a, n,    t, i) { for (i = 1; i <= n; i++) t[i] = a[i]; sortn(t, n); return (n % 2) ? t[(n + 1) / 2] : (t[n / 2] + t[n / 2 + 1]) / 2 }
        BEGIN { nb = split(names, bname, ";"); split(rks, brank, ";") }
        $8 == "DONE" && $4 ~ /^[0-9]+$/ && $6 + 0 > 0 {
            nd = $1; id = $3; b = $4 + 1
            key = nd SUBSEP id SUBSEP b
            if (!(key in seen)) { seen[key] = 1; order[++no] = key; knode[key] = nd; kid[key] = id; kb[key] = b }
            kn[key]++; kw[key, kn[key]] = $6 + 0; kx[key, kn[key]] = $7 + 0
            # copies of this benchmark in the level: from the id (b<i>x<k>) or counted per run in a mix
            kc = ++kcnt[key, $2]; if (kc > kmaxc[key]) kmaxc[key] = kc
        }
        END {
            # alone time of every benchmark on every node: level b<i>x1
            for (q = 1; q <= no; q++) {
                key = order[q]
                if (kid[key] == "b" (kb[key] - 1) "x1") {
                    m = 0
                    for (i = 1; i <= kn[key]; i++) a[++m] = kw[key, i]
                    t1[knode[key], kb[key]] = med(a, m); delete a
                }
            }
            for (q = 1; q <= no; q++) {
                key = order[q]; nd = knode[key]; b = kb[key]
                if (!((nd, b) in t1) || t1[nd, b] <= 0) continue
                m = 0; mx = 0; sx = 0; lo = 1e18; hi = 0
                for (i = 1; i <= kn[key]; i++) {
                    s = kw[key, i] / t1[nd, b]; a[++m] = s; sx += kx[key, i]
                    if (s < lo) lo = s; if (s > hi) hi = s
                }
                sl = med(a, m); delete a
                for (i = 1; i <= kn[key]; i++) a[i] = kw[key, i]
                wl = med(a, kn[key]); delete a
                # copies: runs per repeat
                cp = kmaxc[key] + 0
                printf "%s,%s,%s,%s,%.2f,%.4f,%.0f,%d,%.3f,%d\n", now, nd, bname[b], brank[b], sx / kn[key], sl, wl, kn[key], (sl > 0 ? (hi - lo) / sl : 0), cp
            }
        }' "$all" > "$tmp.rows"

    if [ ! -s "$tmp.rows" ]; then
        rm -f "$tmp.rows" "$tmp"
        ui_error "No level finished: nothing was stored (see the logs above)"
        return 1
    fi
    # replace the rows of the nodes measured now, keep the others
    {
        printf '%s,copies\n' "$TIMINGS_CONT_HEADER"
        if [ -f "$file" ]; then
            awk -F, -v nodes="$(cut -d, -f2 "$tmp.rows" | sort -u | tr '\n' ' ')" '
                BEGIN { n = split(nodes, w, " "); for (i = 1; i <= n; i++) drop[w[i]] = 1 }
                NR > 1 && !($2 in drop) { if (NF == 9) print $0 ","; else print $0 }' "$file"
        fi
        cat "$tmp.rows"
    } > "$tmp"
    mv "$tmp" "$file"
    rm -f "$tmp.rows"

    loadcal_report "$file" "${nodes[@]}"
    history_log "Load calibration" \
        "Benchmarks: ${CL_NAME[*]}" \
        "Nodes: ${nodes[*]}" \
        "Repeats: ${CALLOAD_REPEATS:-2}"
    ui_ok "Saved: $file"
    ui_info "The scheduler uses these curves for its estimates from the next run on (see: allParametric --show-timings)"
    return 0
}

# slowdown table of the nodes
loadcal_report() {
    local file=$1; shift
    local node
    for node in "$@"; do
        awk -F, -v n="$node" '
            NR > 1 && $2 == n { c++ }
            END { exit !c }' "$file" || { printf '\n  %s: no measurements\n' "$node"; continue; }
        ui_section "Slowdown under load: $node"
        printf '  %-22s %-6s %-8s %-9s %-10s %-11s %-7s %s\n' "Benchmark" "Ranks" "Copies" "Load x" "Slowdown" "Throughput" "Spread" "Runs"
        awk -F, -v n="$node" '
            NR > 1 && $2 == n {
                cp = ($10 == "" ? 0 : $10)
                tp = ($6 > 0 && cp > 0) ? cp / $6 : 0
                printf "  %-22s %-6s %-8s %-9s %-10s %-11s %-7s %s\n", substr($3, 1, 22), $4, cp, sprintf("%.1f", $5), sprintf("%.2fx", $6), sprintf("%.2f", tp), sprintf("%.0f%%", 100 * $9), $8
            }' "$file" | sort -k1,1 -k3,3n
        # recommendation: the fewest copies that reach 97% of the best throughput, per benchmark
        awk -F, -v n="$node" '
            NR > 1 && $2 == n && $10 + 0 > 0 && $6 + 0 > 0 {
                b = $3; tp = $10 / $6
                if (!(b in best) || tp > best[b]) best[b] = tp
                cnt[b]++; cc[b, cnt[b]] = $10 + 0; tt[b, cnt[b]] = tp
                if (!(b in order)) { order[b] = ++no; nm[no] = b }
            }
            END {
                for (q = 1; q <= no; q++) {
                    b = nm[q]; pick = 0
                    for (i = 1; i <= cnt[b]; i++) if (tt[b, i] >= 0.97 * best[b] && (pick == 0 || cc[b, i] < pick)) pick = cc[b, i]
                    printf "  -> %s: about %d copy(ies) at once give the best throughput (%.2f cases per alone-time)\n", b, pick, best[b]
                }
            }' "$file"
    done
}
