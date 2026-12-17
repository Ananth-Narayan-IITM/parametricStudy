#!/bin/bash

# --------------------------------------------------
# --calibrate : the two measurements that the scheduler builds on
#
#   --calibrate --case <cases>   how fast is each node?  (paramTimings/nodeSpeed.csv)
#       One copy of each benchmark case on every node at the same time, repeated;
#       the nodes are ranked by wall time (fastest = 1.0).  Several cases are
#       combined (geometric mean of the relative speeds).
#   --calibrate --load <cases>   how much slower is a case when the node is busy?
#       (paramTimings/contention.csv)  1, 2, 3 ... copies of each benchmark at the
#       same time on every node, never more than its safe ranks (no
#       oversubscription), compared with the same case alone.  The measured load
#       is the mean ranks of the other copies (core/loadtrack.sh); the scheduler
#       interpolates between the points (core/contention.awk) and removes the
#       effect from the timing history.
#   --node N...   limit either one to these nodes (a new node); --repeat N runs per level.
#
# Both keep what they measured in paramTimings/ of the study, or - with --default - in the
# default model of this PC (core/model/; the engine ships without data).  Every level is a
# private run of the engine on the node, in a private copy of the study, so the results of
# the study are never touched.
#
# Set by the option parser: CAL_DO_CASE CAL_DO_LOAD CAL_CASES CAL_LOADS CAL_NODES CAL_REPEAT CAL_DEFAULT
# --------------------------------------------------

# every node of nodes.conf, and the nodes that take part
declare -ga AN_NAME=() AN_TRANS=() AN_LINE=()
declare -ga CN_NAME=() CN_TRANS=() CN_LINE=()
# benchmark b: CL_TAG CL_VALUES CL_RANKS CL_NAME CL_KEY
declare -ga CL_TAG=() CL_VALUES=() CL_RANKS=() CL_NAME=() CL_KEY=()

calibrate_read_nodes() {
    local file line raw nodeName transport rest i w found
    AN_NAME=(); AN_TRANS=(); AN_LINE=(); CN_NAME=(); CN_TRANS=(); CN_LINE=()
    file=$(distributed_nodes_file)
    [ -f "$file" ] || { ui_error "nodes file not found: $file"; return 1; }
    while IFS= read -r line || [ -n "$line" ]; do
        raw=${line%%#*}
        read -r nodeName transport rest <<< "$raw"
        [ -n "${nodeName:-}" ] || continue
        AN_NAME+=("$nodeName"); AN_TRANS+=("$transport"); AN_LINE+=("$raw")
    done < "$file"
    [ ${#AN_NAME[@]} -gt 0 ] || { ui_error "no nodes in $file"; return 1; }

    if [ ${#CAL_NODES[@]} -eq 0 ]; then
        CN_NAME=("${AN_NAME[@]}"); CN_TRANS=("${AN_TRANS[@]}"); CN_LINE=("${AN_LINE[@]}")
        return 0
    fi
    for w in "${CAL_NODES[@]}"; do
        found=0
        for ((i=0;i<${#AN_NAME[@]};i++)); do
            if [ "${AN_NAME[$i]}" == "$w" ]; then
                case " ${CN_NAME[*]:-} " in *" $w "*) ;; *) CN_NAME+=("$w"); CN_TRANS+=("${AN_TRANS[$i]}"); CN_LINE+=("${AN_LINE[$i]}") ;; esac
                found=1
            fi
        done
        if [ "$found" -eq 0 ]; then
            ui_error "Unknown node '$w'"
            ui_info "Nodes in $file: ${AN_NAME[*]}"
            return 1
        fi
    done
    return 0
}

# Cases as a normal run would number them: the tags in order, the numbering running on from tag
# to tag (what --plan shows).  CAL_GEN["tag|case"] = values
declare -gA CAL_GEN=()
CAL_GEN_DONE=0
calibrate_generate_all() {
    local tag next=1 maxN number caseName values file
    CAL_GEN=(); CAL_GEN_DONE=1
    mkdir -p "$SUITE_ROOT/logs"
    for tag in "${SUITE_TAGS[@]}"; do
        file="$SUITE_ROOT/queue.$tag.cal"
        rm -f "$file"
        suite_generate_tag_cases "$tag" "$next" "$file" dry >/dev/null 2>&1 || { rm -f "$file"; continue; }
        maxN=$((next - 1))
        while IFS=$'\t' read -r caseName values; do
            [ -n "$caseName" ] || continue
            CAL_GEN["$tag|$caseName"]=$values
            number=${caseName#"$SUITE_PREFIX"}
            [[ "$number" =~ ^[0-9]+$ ]] && [ "$number" -gt "$maxN" ] && maxN=$number
        done < "$file"
        next=$((maxN + 1))
        rm -f "$file"
    done
}

# values of a case as a normal run would name it
calibrate_generated_values() {
    local tag=$1 name=$2
    [ "$CAL_GEN_DONE" -eq 1 ] || calibrate_generate_all
    [ -n "${CAL_GEN[$tag|$name]:-}" ] || return 1
    printf '%s' "${CAL_GEN[$tag|$name]}"
}

# Resolve the named benchmark cases (tag/case or case: from the case matrix of an
# earlier run, else as the current paramDict would name them); without names the
# cheapest finished case of every tag.
calibrate_resolve_benchmarks() {
    local spec tag t values src found
    CL_TAG=(); CL_VALUES=(); CL_RANKS=(); CL_NAME=(); CL_KEY=()

    mkdir -p "$SUITE_ROOT/logs"
    if [ $# -gt 0 ]; then
        for spec in "$@"; do
            found=0; tag=""
            if [[ "$spec" == */* ]]; then
                tag=${spec%%/*}; spec=${spec#*/}
                if values=$(sched_case_values "$tag" "$spec") || values=$(calibrate_generated_values "$tag" "$spec"); then found=1; fi
            else
                for t in "${SUITE_TAGS[@]}"; do
                    if values=$(sched_case_values "$t" "$spec"); then tag=$t; found=1; break; fi
                done
                if [ "$found" -eq 0 ]; then
                    for t in "${SUITE_TAGS[@]}"; do
                        if values=$(calibrate_generated_values "$t" "$spec"); then tag=$t; found=1; break; fi
                    done
                fi
            fi
            if [ "$found" -eq 0 ]; then
                ui_error "Case '$spec' was not found in the tags (case matrix of an earlier run, or the parameter lists of the paramDict)"
                ui_info "Name cases as  tag/case  or  case  (e.g. h0R21v5); without names the cheapest finished case of every tag is used"
                return 1
            fi
            calibrate_add_benchmark "$tag" "$values" "$spec" || return 1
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
            # the cheapest finished case must still be one of the current parameter lists
            local genFile="$SUITE_ROOT/queue.$tag.cal" generated
            rm -f "$genFile"
            suite_generate_tag_cases "$tag" 1 "$genFile" dry >/dev/null 2>&1
            generated=$(cut -f2 "$genFile" 2>/dev/null)
            rm -f "$genFile"
            if ! printf '%s\n' "$generated" | grep -qxF -- "$values"; then
                ui_warn "The cheapest finished case of tag $tag ($(suite_case_parameters "$tag" "$values")) is not in the current parameter lists; the first case of the tag is used"
                values=$(printf '%s\n' "$generated" | head -1)
                src="first"
                [ -n "$values" ] || continue
            fi
            calibrate_add_benchmark "$tag" "$values" "${src:-$tag}" || return 1
        done
    fi
    if [ ${#CL_TAG[@]} -eq 0 ]; then
        ui_error "No benchmark case could be determined"
        ui_info "Name cases:  allParametric --calibrate --case h0R21v5 h0R21v14"
        return 1
    fi
    return 0
}

# the current paramDict must still produce the case
calibrate_add_benchmark() {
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

# the sequence a node works through: repeat 1 ascending, repeat 2 descending, ...
#   $1 levels file  $2 sequence file  $3 repeats
calibrate_make_seq() {
    local levels=$1 seq=$2 repeats=$3 repeat
    : > "$seq"
    for ((repeat=1;repeat<=repeats;repeat++)); do
        if [ $((repeat % 2)) -eq 1 ]; then
            awk -F'\t' -v r="$repeat" '{ printf "%s\t%s\t%s\t%s\t%s\n", r, $1, $2, $3, $4 }' "$levels" >> "$seq"
        else
            awk -F'\t' -v r="$repeat" '{ l[NR] = sprintf("%s\t%s\t%s\t%s\t%s", r, $1, $2, $3, $4) } END { for (i = NR; i >= 1; i--) print l[i] }' "$levels" >> "$seq"
        fi
    done
}

# one private copy of the study per node of CN_* (in $1/<node>), for the tags $2
calibrate_prepare_private() {
    local calDir=$1 tagList=$2 i node tg pd
    for ((i=0;i<${#CN_NAME[@]};i++)); do
        node=${CN_NAME[$i]}
        mkdir -p "$calDir/$node"
        if ! tar -C "$CASE_DIR" \
                --exclude='paramTimings' --exclude='parametricSuite' --exclude='parametricStudy' \
                --exclude='paramDatabase' --exclude='parametricWork' --exclude='parametricLogs' \
                --exclude='parametricStatus' --exclude='parametricRecovered' --exclude='coreScalingLogs' \
                --exclude='parametricHistory.txt' --exclude='[[]backup*[]]*' --exclude='processor*' \
                --exclude='log.*' --exclude='dynamicCode' --exclude='modelBackup' \
                -cf - . | tar -C "$calDir/$node" -xf - 2>/dev/null; then
            ui_error "Could not copy the case for node $node"
            return 1
        fi
        printf '%s\n' "${CN_LINE[$i]}" > "$calDir/$node/system/nodes.conf"
        : > "$calDir/$node/system/tagNodes.conf"
        for tg in $tagList; do printf 'all\n' >> "$calDir/$node/system/tagNodes.conf"; done
        pd="$calDir/$node/system/paramDict"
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
    return 0
}

# the nodes work in parallel through their sequences; 130 when interrupted
#   $1 calDir  $2 total number of runs  $3 label
calibrate_run_workers() {
    local calDir=$1 total=$2 label=$3 i node pid interrupted=0 waiting=1 doneRuns last=0 now
    local -a pids=()
    trap 'interrupted=1; for pid in "${pids[@]}"; do kill -TERM "$pid" 2>/dev/null; done' INT TERM
    ui_info "$label started on ${#CN_NAME[@]} node(s) ..."
    for ((i=0;i<${#CN_NAME[@]};i++)); do
        node=${CN_NAME[$i]}
        [ -s "$calDir/seq/$node.seq" ] || continue
        ( loadcal_node_worker "$node" "$calDir/$node" "$calDir/seq/$node.seq" "$calDir/$node/results.tsv" ) &
        pids+=("$!")
    done
    while [ "$waiting" -eq 1 ] && [ "$interrupted" -eq 0 ]; do
        waiting=0
        for pid in "${pids[@]}"; do kill -0 "$pid" 2>/dev/null && waiting=1; done
        [ "$waiting" -eq 1 ] || break
        sleep 5 9>&-
        now=$(date +%s)
        if [ $((now - last)) -ge 120 ]; then
            last=$now
            doneRuns=$(cat "$calDir"/*/results.tsv 2>/dev/null | awk -F'\t' '{ n[$1 FS $2 FS $3] = 1 } END { c = 0; for (k in n) c++; print c }')
            ui_info "$label: $doneRuns of $total runs finished"
        fi
    done
    for pid in "${pids[@]}"; do wait "$pid" 2>/dev/null; done
    wait 2>/dev/null
    trap - INT TERM
    [ "$interrupted" -eq 1 ] && return 130
    return 0
}

# --------------------------------------------------
# --calibrate
# --------------------------------------------------

sched_calibrate_command() {
    local rc=0
    sched_command_setup "--calibrate" || return 1
    if ! distributed_enabled; then
        ui_error "--calibrate compares nodes, but this study runs on one machine"
        ui_info "Set  distributed true;  and list the nodes in system/nodes.conf first"
        return 1
    fi
    calibrate_read_nodes || return 1
    # safe ranks and cores of every node (read only)
    if ! DIST_PREFLIGHT_READONLY=1 distributed_init; then
        ui_warn "Some nodes did not pass the check (see above); a node that cannot run its benchmark is reported as failed"
    fi
    sched_load_config

    if [ "${CAL_DO_CASE:-0}" -eq 1 ]; then
        calibrate_speed_run || rc=$?
        [ "$rc" -eq 0 ] || return "$rc"
    fi
    if [ "${CAL_DO_LOAD:-0}" -eq 1 ]; then
        calibrate_load_run || rc=$?
    fi
    return "$rc"
}

# levels of the speed calibration: one copy of every benchmark that fits the cores of the node
calibrate_alone_levels() {
    local node=$1 cores=$2 out=$3 b
    : > "$out"
    for ((b=0;b<${#CL_TAG[@]};b++)); do
        [ "${CL_RANKS[$b]}" -le "$cores" ] || continue
        printf 'b%dx1\t%s:1*%s\t%d\t1\n' "$b" "${CL_TAG[$b]}" "${CL_VALUES[$b]}" "${CL_RANKS[$b]}" >> "$out"
    done
}

calibrate_speed_run() {
    local repeats=${CAL_REPEAT:-2} calDir i b node ref="" refRaw="" total_runs=0 tagList="" tg
    local -a runNames=() runTrans=() runLines=()

    calibrate_resolve_benchmarks "${CAL_CASES[@]}" || return 1

    # a node list: the others keep the ranking they have; the new nodes are measured against a reference node
    if [ ${#CAL_NODES[@]} -gt 0 ] && [ ${#CN_NAME[@]} -lt ${#AN_NAME[@]} ]; then
        local bestRaw="" cand raw
        for ((i=0;i<${#AN_NAME[@]};i++)); do
            cand=${AN_NAME[$i]}
            case " ${CN_NAME[*]} " in *" $cand "*) continue ;; esac
            raw=$(timings_calibrated_speed_of "$cand")
            [ -n "$raw" ] || continue
            if [ -z "$bestRaw" ] || awk -v a="$raw" -v b="$bestRaw" 'BEGIN { exit !(a > b) }'; then bestRaw=$raw; ref=$cand; refRaw=$raw; fi
        done
        if [ -z "$ref" ]; then
            ui_error "No ranking to compare the new node(s) with: none of the other nodes has a stored speed"
            ui_info "Run  allParametric --calibrate --case <cases>  without --node once (all nodes), or add the default model"
            return 1
        fi
    fi

    runNames=("${CN_NAME[@]}"); runTrans=("${CN_TRANS[@]}"); runLines=("${CN_LINE[@]}")
    local refAdded=0
    if [ -n "$ref" ]; then
        for ((i=0;i<${#AN_NAME[@]};i++)); do
            if [ "${AN_NAME[$i]}" == "$ref" ]; then
                runNames+=("$ref"); runTrans+=("${AN_TRANS[$i]}"); runLines+=("${AN_LINE[$i]}"); refAdded=1
            fi
        done
    fi
    # the run set replaces CN_* for the helpers (restored at the end)
    local -a keepName=("${CN_NAME[@]}") keepTrans=("${CN_TRANS[@]}") keepLine=("${CN_LINE[@]}")
    CN_NAME=("${runNames[@]}"); CN_TRANS=("${runTrans[@]}"); CN_LINE=("${runLines[@]}")

    ui_section "Speed calibration"
    for ((b=0;b<${#CL_TAG[@]};b++)); do
        ui_kv "Benchmark $((b + 1))" "${CL_NAME[$b]}  ($(suite_case_parameters "${CL_TAG[$b]}" "${CL_VALUES[$b]}"), ${CL_RANKS[$b]} ranks)"
    done
    ui_kv "Nodes" "${keepName[*]}${ref:+  (reference: $ref, its stored speed $refRaw)}"
    ui_kv "Runs" "$repeats per benchmark and node, all nodes at the same time; no limit on the run time"

    calDir="$(timings_dir)/calibration.run"
    mkdir -p "$(timings_dir)" || { CN_NAME=("${keepName[@]}"); CN_TRANS=("${keepTrans[@]}"); CN_LINE=("${keepLine[@]}"); return 1; }
    rm -rf "$calDir" "$(timings_dir)/calibration.logs"
    mkdir -p "$calDir/seq" || return 1
    for ((i=0;i<${#CN_NAME[@]};i++)); do
        node=${CN_NAME[$i]}
        calibrate_alone_levels "$node" "${DIST_NODE_CORES[$node]:-1000}" "$calDir/seq/$node.levels"
        calibrate_make_seq "$calDir/seq/$node.levels" "$calDir/seq/$node.seq" "$repeats"
        total_runs=$((total_runs + $(wc -l < "$calDir/seq/$node.seq")))
        [ -s "$calDir/seq/$node.levels" ] || ui_warn "No benchmark fits the cores of node $node; it is not ranked"
    done
    ui_kv "Engine runs" "$total_runs in total"

    if [ "${DRY_RUN:-0}" -eq 1 ]; then
        rm -rf "$calDir"
        CN_NAME=("${keepName[@]}"); CN_TRANS=("${keepTrans[@]}"); CN_LINE=("${keepLine[@]}")
        ui_info "Dry run; nothing was started"
        return 0
    fi

    suite_lock || { rm -rf "$calDir"; CN_NAME=("${keepName[@]}"); CN_TRANS=("${keepTrans[@]}"); CN_LINE=("${keepLine[@]}"); return 1; }
    for tg in "${CL_TAG[@]}"; do case " $tagList " in *" $tg "*) ;; *) tagList+="${tagList:+ }$tg" ;; esac; done
    if ! calibrate_prepare_private "$calDir" "$tagList"; then
        rm -rf "$calDir"; suite_unlock
        CN_NAME=("${keepName[@]}"); CN_TRANS=("${keepTrans[@]}"); CN_LINE=("${keepLine[@]}")
        return 1
    fi

    calibrate_run_workers "$calDir" "$total_runs" "Speed calibration"
    local rc=$?
    if [ "$rc" -ne 0 ]; then
        ui_warn "Calibration interrupted; the ranking was not changed"
        loadcal_keep_logs "$calDir"
        rm -rf "$calDir" 2>/dev/null
        suite_unlock
        CN_NAME=("${keepName[@]}"); CN_TRANS=("${keepTrans[@]}"); CN_LINE=("${keepLine[@]}")
        return "$rc"
    fi

    calibrate_speed_aggregate "$calDir" "$ref" "$refRaw"
    rc=$?
    loadcal_keep_logs "$calDir"
    rm -rf "$calDir" 2>/dev/null
    [ -d "$calDir" ] && ui_warn "Could not remove $calDir; delete it by hand"
    suite_unlock
    CN_NAME=("${keepName[@]}"); CN_TRANS=("${keepTrans[@]}"); CN_LINE=("${keepLine[@]}")
    return "$rc"
}

# results of the nodes -> nodeSpeed.csv and calibration.csv
#   $1 calDir  $2 reference node ("" = rank against the fastest)  $3 its stored speed
calibrate_speed_aggregate() {
    local calDir=$1 ref=$2 refRaw=$3 all line kind node speed walls peak i b
    all="$calDir/all.tsv"
    cat "$calDir"/*/results.tsv > "$all" 2>/dev/null

    local out
    out=$(awk -F'\t' -v ref="$ref" -v refraw="$refRaw" '
        function sortn(a, n,    i, j, t) { for (i = 2; i <= n; i++) { t = a[i]; for (j = i - 1; j >= 1 && a[j] > t; j--) a[j + 1] = a[j]; a[j + 1] = t } }
        $8 == "DONE" && $4 ~ /^[0-9]+$/ && $3 ~ /^b[0-9]+x1$/ && $6 + 0 > 0 {
            b = $4 + 0; key = $1 SUBSEP b
            n[key]++; w[key, n[key]] = $6 + 0
            if ($9 + 0 > pk[$1]) pk[$1] = $9 + 0
            if (!($1 in seen)) { seen[$1] = 1; order[++no] = $1 }
            if (!(key in kseen)) { kseen[key] = 1; bl[$1] = bl[$1] " " b }
            if (!(b in bs)) { bs[b] = 1; nb++; bidx[nb] = b }
        }
        END {
            for (q = 1; q <= no; q++) {
                nd = order[q]; m = split(bl[nd], bb, " ")
                for (j = 1; j <= m; j++) {
                    b = bb[j]; key = nd SUBSEP b
                    for (i = 1; i <= n[key]; i++) t[i] = w[key, i]
                    sortn(t, n[key])
                    med[nd, b] = (n[key] % 2) ? t[(n[key] + 1) / 2] : (t[n[key] / 2] + t[n[key] / 2 + 1]) / 2
                    if (!(b in best) || med[nd, b] < best[b]) best[b] = med[nd, b]
                }
            }
            maxg = 0
            for (q = 1; q <= no; q++) {
                nd = order[q]; m = split(bl[nd], bb, " "); s = 0; c = 0
                for (j = 1; j <= m; j++) { b = bb[j]; s += log(best[b] / med[nd, b]); c++ }
                g[nd] = (c > 0) ? exp(s / c) : 0
                if (g[nd] > maxg) maxg = g[nd]
            }
            factor = (maxg > 0) ? 1 / maxg : 1
            if (ref != "" && (ref in g) && g[ref] > 0) factor = refraw / g[ref]
            for (q = 1; q <= no; q++) {
                nd = order[q]; m = split(bl[nd], bb, " "); ws = ""
                for (j = 1; j <= m; j++) ws = ws (j > 1 ? ";" : "") bb[j] ":" med[nd, bb[j]]
                printf "S\t%s\t%.4f\t%s\t%d\t%.4f\n", nd, g[nd] * factor, ws, pk[nd], best[bidx[1]]
            }
        }' "$all")

    if [ -z "$out" ]; then
        ui_error "No node finished the benchmark; the ranking was not changed"
        ui_info "Look at the logs (kept for you); run  allParametric -k  to check the nodes"
        return 1
    fi

    local speedFile calFile tmp now
    now=$(date +%s)
    speedFile=$(timings_speed_file); calFile=$(timings_calib_file)
    [ -f "$calFile" ] || echo "epoch,node,repeat,wall,peakKB,status,tag,values" > "$calFile"

    # raw runs (kept with the study; the default model keeps only the result)
    if [ "${CAL_DEFAULT:-0}" -ne 1 ]; then
        while IFS=$'\t' read -r node repeat id b ranks wall load st peak; do
            [ "$st" == "DONE" ] && [[ "$b" =~ ^[0-9]+$ ]] || continue
            [[ "$id" =~ ^b[0-9]+x1$ ]] || continue
            printf '%s,%s,%s,%s,%s,ok,%s,%s\n' "$now" "$node" "$repeat" "$wall" "${peak:-0}" "${CL_TAG[$b]}" "${CL_VALUES[$b]// /_}" >> "$calFile"
        done < "$all"
    fi

    local -A spd=() wl=() pk=()
    local fastest="" firstBest=""
    while IFS=$'\t' read -r kind node speed walls peak firstBest; do
        [ "$kind" == "S" ] || continue
        [ "$node" == "$ref" ] && continue
        spd[$node]=$speed; wl[$node]=$walls; pk[$node]=$peak
    done <<< "$out"
    if [ ${#spd[@]} -eq 0 ]; then
        ui_error "None of the new nodes finished the benchmark; the ranking was not changed"
        return 1
    fi

    # shortest alone time of the first benchmark (a run below 20 s is too short for a ranking)
    local short
    short=$(printf '%s\n' "$out" | awk -F'\t' '$1 == "S" { split($4, a, ";"); split(a[1], p, ":"); if (min == "" || p[2] + 0 < min) min = p[2] + 0 } END { print min }')
    if awk -v b="${short:-0}" 'BEGIN { exit !(b > 0 && b < 20) }'; then
        ui_warn "The fastest run took only ${short}s: too short for a reliable ranking."
        ui_info "Use longer benchmark cases (any finished case that takes minutes)"
    fi

    local nodeInfo cores mem trans target="$speedFile"
    if [ "${CAL_DEFAULT:-0}" -eq 1 ]; then
        # the default model of this PC: the row of each measured node is replaced or added
        target=$(timings_default_speed_file)
        for ((i=0;i<${#CN_NAME[@]};i++)); do
            node=${CN_NAME[$i]}
            [ -n "${spd[$node]:-}" ] || continue
            local w0=${wl[$node]%%;*}; w0=${w0#*:}
            timings_default_put_speed "$node" "${spd[$node]}" "$(timings_default_host_of "${CN_TRANS[$i]}")" "$w0" "${CL_TAG[0]}/${CL_VALUES[0]// /_}" || return 1
        done
    else
    tmp="$speedFile.tmp.$$"
    {
        echo "node,speed,epoch,cores,memMB,wall,peakKB,tag,values"
        [ -f "$speedFile" ] && awk -F, 'NR > 1' "$speedFile" | while IFS=, read -r n rest; do
            [ -n "${spd[$n]:-}" ] || printf '%s,%s\n' "$n" "$rest"
        done
        for ((i=0;i<${#CN_NAME[@]};i++)); do
            node=${CN_NAME[$i]}
            [ -n "${spd[$node]:-}" ] || continue
            nodeInfo=$(sched_node_info "$node" "${CN_TRANS[$i]}")
            read -r cores mem <<< "$nodeInfo"
            local w1=${wl[$node]%%;*}; w1=${w1#*:}
            printf '%s,%s,%s,%s,%s,%s,%s,%s,%s\n' "$node" "${spd[$node]}" "$now" "${cores:-0}" "${mem:-0}" "$w1" "${pk[$node]:-0}" "${CL_TAG[0]}" "${CL_VALUES[0]// /_}"
        done
    } > "$tmp" && mv "$tmp" "$speedFile"
    fi

    # the new measurement is the baseline: drop what was learned on top of the old one
    if [ -f "$(timings_model_file)" ]; then
        tmp="$(timings_model_file).tmp.$$"
        awk -F, -v nodes="${!spd[*]}" 'BEGIN { n = split(nodes, a, " "); for (i = 1; i <= n; i++) drop[a[i]] = 1 }
            !($1 == "speed" && ($2 in drop))' "$(timings_model_file)" > "$tmp" && mv "$tmp" "$(timings_model_file)"
    fi

    history_log "Node calibration" "Benchmarks: ${CL_NAME[*]}" \
        "Stored in: $([ "${CAL_DEFAULT:-0}" -eq 1 ] && echo "the default model ($(timings_default_dir))" || echo "the study (paramTimings)")" \
        "Ranking: $(for node in "${CN_NAME[@]}"; do [ -n "${spd[$node]:-}" ] && printf '%s %s; ' "$node" "${spd[$node]}"; done)" \
        "${ref:+Reference node: $ref (stored speed $refRaw)}"

    ui_section "Node ranking"
    printf '  %-16s %-9s %-30s %s\n' "Node" "Speed" "Wall per benchmark" "Peak memory"
    for node in "${CN_NAME[@]}"; do
        if [ -n "${spd[$node]:-}" ]; then
            local ws="" pair
            IFS=';' read -r -a pairs <<< "${wl[$node]}"
            for pair in "${pairs[@]}"; do ws+="${ws:+, }$(sched_fmt "${pair#*:}")"; done
            printf '  %-16s %-9s %-30s %s\n' "$node" "${spd[$node]}" "$ws" \
                "$(awk -v p="${pk[$node]:-0}" 'BEGIN { if (p > 0) printf "%.0f MB", p / 1024; else printf "-" }')"
        elif [ "$node" != "$ref" ]; then
            printf '  %-16s %-9s %-30s %s\n' "$node" "-" "failed" "(not ranked)"
            ui_error "Node $node failed: no benchmark run finished (logs: $(timings_dir)/calibration.logs/$node.level.*.log)"
        fi
    done
    if [ "${CAL_DEFAULT:-0}" -eq 1 ]; then
        ui_ok "Saved in the default model of this PC: $target"
        ui_info "Every study on this PC starts from it; a study's own measurement and system/nodeSpeed.conf win"
    else
        ui_ok "Saved: $speedFile"
        ui_info "Future runs use this ranking; override a node in system/nodeSpeed.conf (name factor)"
    fi
    return 0
}


# --------------------------------------------------
# --calibrate --load
# --------------------------------------------------

calibrate_load_run() {
    local repeats=${CAL_REPEAT:-2} calDir i b node total_runs=0 tagList="" tg id plan total copies nl desc rc
    local safe cores

    calibrate_resolve_benchmarks "${CAL_LOADS[@]}" || return 1

    ui_section "Load calibration"
    for ((b=0;b<${#CL_TAG[@]};b++)); do
        ui_kv "Benchmark $((b + 1))" "${CL_NAME[$b]}  ($(suite_case_parameters "${CL_TAG[$b]}" "${CL_VALUES[$b]}"), ${CL_RANKS[$b]} ranks)"
    done
    ui_kv "Repeats" "$repeats per level"
    ui_kv "Nodes" "${CN_NAME[*]}"
    ui_kv "Levels" "1, 2, 3 ... copies of a benchmark at the same time, up to the safe rank budget of the node (never more)"
    ui_kv "Order" "all nodes at the same time; no limit on the run time; a level waits (at most ${CALLOAD_WAIT:-900}s) for free CPUs"

    calDir="$(timings_dir)/calibration.load.run"
    mkdir -p "$(timings_dir)" || return 1
    rm -rf "$calDir"
    mkdir -p "$calDir/seq" || return 1

    printf '\n  %-14s %-6s %-6s %s\n' "Node" "Cores" "Safe" "Levels (copies of each benchmark)"
    for ((i=0;i<${#CN_NAME[@]};i++)); do
        node=${CN_NAME[$i]}
        safe=${DIST_NODE_SAFE_RANKS[$node]:-1}; cores=${DIST_NODE_CORES[$node]:-1}
        loadcal_levels "$node" "$safe" "$cores" "$calDir/seq/$node.levels"
        nl=$(wc -l < "$calDir/seq/$node.levels")
        total_runs=$((total_runs + nl * repeats))
        desc=""
        while IFS=$'\t' read -r id plan total copies; do desc+="${desc:+ }$id"; done < "$calDir/seq/$node.levels"
        [ "$nl" -eq 0 ] && desc="(no benchmark fits this node)"
        printf '  %-14s %-6s %-6s %s\n' "$node" "$cores" "$safe" "$(ui_fit "$desc" 70)"
        calibrate_make_seq "$calDir/seq/$node.levels" "$calDir/seq/$node.seq" "$repeats"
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
    for tg in "${CL_TAG[@]}"; do case " $tagList " in *" $tg "*) ;; *) tagList+="${tagList:+ }$tg" ;; esac; done
    if ! calibrate_prepare_private "$calDir" "$tagList"; then
        rm -rf "$calDir"; suite_unlock; return 1
    fi

    calibrate_run_workers "$calDir" "$total_runs" "Load calibration"
    rc=$?
    if [ "$rc" -ne 0 ]; then
        ui_warn "Load calibration interrupted; the stored curves were not changed"
        loadcal_keep_logs "$calDir"
        rm -rf "$calDir" 2>/dev/null
        suite_unlock
        return "$rc"
    fi

    loadcal_aggregate "$calDir" "${CN_NAME[@]}"
    rc=$?
    loadcal_keep_logs "$calDir"
    rm -rf "$calDir" 2>/dev/null
    [ -d "$calDir" ] && ui_warn "Could not remove $calDir; delete it by hand"
    suite_unlock
    return $rc
}


# --------------------------------------------------
# Helpers of the load calibration
# --------------------------------------------------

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
    [ "${DIST_ENABLED:-0}" -eq 1 ] && [ "${DIST_LOAD_GUARD:-1}" -eq 1 ] || return 0
    # a node that did not pass the check cannot be sampled: its run reports the failure
    [ "${DIST_NODE_ONLINE[$node]:-0}" -eq 1 ] || return 0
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
            printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$node" "$repeat" "$id" "$b" "$ranks" "$wall" "${load:-0}" "$st" "${peak:-0}" >> "$res"
        done <<< "$rows"
        [ "$rc" -ne 0 ] && printf '%s\t%s\t%s\t-\t-\t-\t-\tengine-exit-%s\n' "$node" "$repeat" "$id" "$rc" >> "$res"
        sleep 3 9>&-
    done < "$seq"
    return 0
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
    local rows="$tmp.rows"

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
        }' "$all" > "$rows"

    if [ ! -s "$rows" ]; then
        rm -f "$rows" "$tmp"
        ui_error "No level finished: nothing was stored (see the logs above)"
        return 1
    fi
    # replace the rows of the nodes measured now, keep the others
    if [ "${CAL_DEFAULT:-0}" -eq 1 ]; then
        timings_default_prepare || { rm -f "$rows" "$tmp"; return 1; }
        file=$(timings_default_contention_file)
        tmp="$file.new.$$"
        local localNodes="" ln
        for ((ln=0;ln<${#CN_NAME[@]};ln++)); do [ "${CN_TRANS[$ln]}" == "local" ] && localNodes+="${localNodes:+ }${CN_NAME[$ln]}"; done
        {
            printf '%s,copies,host\n' "$TIMINGS_CONT_HEADER"
            if [ -f "$file" ]; then
                awk -F, -v nodes="$(cut -d, -f2 "$rows" | sort -u | tr '\n' ' ')" '
                    BEGIN { n = split(nodes, w, " "); for (i = 1; i <= n; i++) drop[w[i]] = 1 }
                    /^#/ || NR == 1 || $2 == "node" { next }
                    !($2 in drop) { if (NF == 10) print $0 ","; else print $0 }' "$file"
            fi
            awk -F, -v OFS=, -v lnodes="$localNodes" -v myhost="$(timings_my_host)" '
                BEGIN { n = split(lnodes, a, " "); for (i = 1; i <= n; i++) isl[a[i]] = 1 }
                { print $0, ($2 in isl) ? myhost : "" }' "$rows"
        } > "$tmp"
    else
        {
            printf '%s,copies\n' "$TIMINGS_CONT_HEADER"
            if [ -f "$file" ]; then
                awk -F, -v nodes="$(cut -d, -f2 "$rows" | sort -u | tr '\n' ' ')" '
                    BEGIN { n = split(nodes, w, " "); for (i = 1; i <= n; i++) drop[w[i]] = 1 }
                    NR > 1 && !($2 in drop) { if (NF == 9) print $0 ","; else print $0 }' "$file"
            fi
            cat "$rows"
        } > "$tmp"
    fi
    mv "$tmp" "$file"
    rm -f "$rows"

    loadcal_report "$file" "${nodes[@]}"
    history_log "Load calibration" \
        "Benchmarks: ${CL_NAME[*]}" \
        "Nodes: ${nodes[*]}" \
        "Stored in: $([ "${CAL_DEFAULT:-0}" -eq 1 ] && echo "the default model ($(timings_default_dir))" || echo "the study (paramTimings)")" \
        "Repeats: ${CAL_REPEAT:-2}"
    if [ "${CAL_DEFAULT:-0}" -eq 1 ]; then
        ui_ok "Saved in the default model of this PC: $file"
    else
        ui_ok "Saved: $file"
    fi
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
