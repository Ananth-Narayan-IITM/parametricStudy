#!/bin/bash

# --------------------------------------------------
# Timing history of finished cases (the "memory" of the scheduler)
#
#   paramTimings/observations.csv   one row per finished case, append only
#   paramTimings/model.csv          learned corrections (penalty per tag,
#                                   speed multiplier per node)
#   paramTimings/nodeSpeed.csv      speed of every node from --calibrate
#   paramTimings/contention.csv     slowdown of a node under load from --calibrate --load
#   paramTimings/calibration.csv    the raw calibration measurements
#   system/nodeSpeed.conf           the user's own ranking; it always wins
#
# The folder lives in the case directory and is NOT removed by -d, -t or -x;
# only --forget-timings clears it.  Everything here is optional: without the
# folder the engine schedules exactly as before.
# --------------------------------------------------

TIMINGS_OBS_HEADER="epoch,tag,case,solver,node,ranks,cells,wall,peakKB,load,status,est,engine,params"

timings_dir() {
    printf '%s' "${PARAMETRIC_TIMINGS_DIR:-$CASE_DIR/paramTimings}"
}

timings_obs_file()   { printf '%s/observations.csv' "$(timings_dir)"; }
timings_model_file() { printf '%s/model.csv' "$(timings_dir)"; }
timings_speed_file() { printf '%s/nodeSpeed.csv' "$(timings_dir)"; }
timings_calib_file() { printf '%s/calibration.csv' "$(timings_dir)"; }
timings_contention_file() { printf '%s/contention.csv' "$(timings_dir)"; }
# The default model: what was measured on THIS PC (allParametric --calibrate ... --default), kept in
# core/model/ of its engine.  The engine ships without data; the files are ignored by git and by
# copyToNodes.  A study's own measurement (paramTimings/) wins over it, row by row (per node).
# (PARAMETRIC_MODEL_DIR points somewhere else: tests, or your own default model)
timings_default_dir()             { printf '%s' "${PARAMETRIC_MODEL_DIR:-$PARAMETRIC_CORE_DIR/model}"; }
timings_default_speed_file()      { printf '%s/nodeSpeed.csv' "$(timings_default_dir)"; }
timings_default_contention_file() { printf '%s/contention.csv' "$(timings_default_dir)"; }

# Name of this master machine (also inside the container: the host's name), lower case,
# without domain: a default-model row with a host applies only here
timings_my_host() {
    local label host
    label=$(parametric_node_label 2>/dev/null)
    host=${label##*@}
    host=${host%%.*}
    printf '%s' "${host,,}"
}

# The stored raw speed of a node (the study's own calibration, else the default model); empty when none
timings_calibrated_speed_of() {
    local node=$1 f v myhost
    f=$(timings_speed_file)
    if [ -f "$f" ]; then
        v=$(awk -F, -v n="$node" '$1 == n && $2 ~ /^[0-9.]+$/ { print $2; exit }' "$f")
        [ -n "$v" ] && { printf '%s' "$v"; return 0; }
    fi
    f=$(timings_default_speed_file)
    if [ -f "$f" ]; then
        myhost=$(timings_my_host)
        v=$(awk -F, -v n="$node" -v h="$myhost" '$1 == n && $2 ~ /^[0-9.]+$/ && ($3 == "" || tolower($3) == h) { print $2; exit }' "$f")
        [ -n "$v" ] && printf '%s' "$v"
    fi
    return 0
}

timings_override_file() { printf '%s/system/nodeSpeed.conf' "$CASE_DIR"; }

# Run a command while holding the store lock (several engines on one case
# directory cannot happen, but a crash can leave a half written line behind).
timings_locked() {
    local dir lfd rc
    dir=$(timings_dir)
    mkdir -p "$dir" 2>/dev/null || return 1
    exec {lfd}>"$dir/.lock" || return 1
    flock "$lfd" 2>/dev/null
    "$@"
    rc=$?
    exec {lfd}>&-
    return $rc
}

# nCells of a mesh, from the header note of constant/polyMesh/owner
timings_cells() {
    local dir=$1 f out=""
    for f in "$dir/constant/polyMesh/owner" "$dir/constant/polyMesh/owner.gz"; do
        [ -f "$f" ] || continue
        if [[ "$f" == *.gz ]]; then
            out=$(gzip -dc "$f" 2>/dev/null | head -c 4000 | grep -o 'nCells: *[0-9]*' | grep -o '[0-9]*' | head -1)
        else
            out=$(head -c 4000 "$f" 2>/dev/null | grep -o 'nCells: *[0-9]*' | grep -o '[0-9]*' | head -1)
        fi
        [ -n "$out" ] && break
    done
    printf '%s' "$out"
}

# "name=value;name=value" of a case (commas and semicolons in values dropped)
timings_params_string() {
    local tag=$1 values=$2 i out="" v
    local -a names=() vals=()

    read -r -a names <<< "${SUITE_PARAM_LIST[$tag]:-}"
    read -r -a vals <<< "$values"
    for ((i=0;i<${#names[@]};i++)); do
        v=${vals[$i]:-}
        v=${v//,/_}; v=${v//;/_}
        out+="${out:+;}${names[$i]}=$v"
    done
    printf '%s' "$out"
}

timings_values_of() {
    local tag=$1 caseName=$2 i
    for ((i=0;i<${#SUITE_Q_TAG[@]};i++)); do
        if [ "${SUITE_Q_TAG[$i]}" == "$tag" ] && [ "${SUITE_Q_CASE[$i]}" == "$caseName" ]; then
            printf '%s' "${SUITE_Q_VALUES[$i]}"
            return 0
        fi
    done
    return 1
}

timings_solver_of() {
    local tag=$1
    if [ -z "${TIMINGS_SOLVER[$tag]+x}" ]; then
        declare -gA TIMINGS_SOLVER
        TIMINGS_SOLVER[$tag]=$(suite_tag_value "$tag" solver | tr -d '[:space:]')
    fi
    printf '%s' "${TIMINGS_SOLVER[$tag]}"
}

timings_ensure_obs() {
    local f
    f=$(timings_obs_file)
    mkdir -p "$(timings_dir)" 2>/dev/null || return 1
    [ -f "$f" ] || printf '%s\n' "$TIMINGS_OBS_HEADER" > "$f"
}

# --------------------------------------------------
# Seeding from the tables of earlier runs
# --------------------------------------------------

timings_seed_rows() {
    local tag=$1 table=$2 ranks=$3 solver=$4
    local endText endEpoch now

    now=$(date +%s)
    # table columns are found by name; the parameters are the columns after
    # exitCode (their names come from the header of the same table)
    awk -F, -v tag="$tag" -v ranks="$ranks" -v solver="$solver" -v eng="${PARAMETRIC_VERSION:-}" '
        NR == 1 {
            for (i = 1; i <= NF; i++) {
                h = $i
                if (h == "caseName") cc = i
                else if (h == "nodeAlias") na = i
                else if (h == "node") nd = i
                else if (h == "endTime") et = i
                else if (h == "elapsedTime (s)") el = i
                else if (h == "status") st = i
                else if (h == "reason") rs = i
                else if (h == "exitCode") ex = i
            }
            for (i = 1; i <= NF; i++) hdr[i] = $i
            nf = NF
            next
        }
        cc && el && st && ($st == "DONE") {
            if (rs && $rs ~ /^terminated manually/) next
            if ($el !~ /^[0-9]+$/ || $el + 0 <= 0) next
            node = (na && $na != "") ? $na : (nd ? $nd : "local")
            ps = ""
            for (i = ex + 1; i <= nf; i++) {
                v = $i; gsub(/;/, "_", v)
                ps = ps (ps == "" ? "" : ";") hdr[i] "=" v
            }
            printf "%s\t%s\t%s\t%s\t%s\n", $(et ? et : 1), $cc, node, $el, ps
        }' "$table" 2>/dev/null | while IFS=$'\t' read -r endText caseName node wall params; do
            endEpoch=$(date -d "$endText" +%s 2>/dev/null) || endEpoch=$now
            printf '%s,%s,%s,%s,%s,%s,%s,%s,,,DONE,,seed,%s\n' \
                "$endEpoch" "$tag" "$caseName" "$solver" "$node" "$ranks" \
                "$(timings_cells "$CASE_DIR/tags/$tag/parametricStudy/$caseName")" \
                "$wall" "$params"
        done
}

# One-time import of what the tag tables already know.  Safe to call often.
timings_seed() {
    local dir tagDir tag table ranks solver
    dir=$(timings_dir)
    [ -f "$dir/.seeded" ] && return 0
    [ -d "$CASE_DIR/tags" ] || return 0

    timings_ensure_obs || return 0
    for tagDir in "$CASE_DIR"/tags/*/; do
        [ -d "$tagDir" ] || continue
        tag=$(basename "$tagDir")
        table="$tagDir/paramDatabase/paramTable.csv"
        [ -f "$table" ] || continue
        ranks=$(suite_tag_value "$tag" processors | tr -d '[:space:]')
        [[ "$ranks" =~ ^[0-9]+$ ]] || ranks=$(suite_main_value processors | tr -d '[:space:]')
        [[ "$ranks" =~ ^[0-9]+$ ]] || ranks=1
        solver=$(suite_tag_value "$tag" solver | tr -d '[:space:]')
        timings_seed_rows "$tag" "$table" "$ranks" "$solver" >> "$(timings_obs_file)"
    done
    : > "$dir/.seeded"
    return 0
}

# --------------------------------------------------
# Recording a finished case
# --------------------------------------------------

timings_have_row() {
    local epoch=$1 tag=$2 caseName=$3 f
    f=$(timings_obs_file)
    [ -f "$f" ] || return 1
    awk -F, -v e="$epoch" -v t="$tag" -v c="$caseName" \
        '$1 == e && $2 == t && $3 == c { found = 1; exit } END { exit !found }' "$f"
}

# The estimate that was made when the case was launched (seconds on its node)
timings_estimate_of() {
    local tag=$1 caseName=$2 f="$SUITE_ROOT/estimates.tsv"
    [ -f "$f" ] || return 0
    awk -F'\t' -v t="$tag" -v c="$caseName" '$1 == t && $2 == c { e = $4 } END { if (e != "") print e }' "$f"
}

# "rho mult" in force when the estimate of a case was made
timings_estimate_context() {
    local tag=$1 caseName=$2 f="$SUITE_ROOT/estimates.tsv"
    [ -f "$f" ] || { printf '1 1'; return 0; }
    awk -F'\t' -v t="$tag" -v c="$caseName" '$1 == t && $2 == c { r = $7; m = $8 } END { printf "%s %s", (r == "" ? 1 : r), (m == "" ? 1 : m) }' "$f"
}

# Needs ST_* loaded by the caller (status_load of the case).
timings_record_case() {
    local tag=$1 caseName=$2
    local node ranks cells peak est params solver

    if [ "${DIST_ENABLED:-0}" -eq 1 ]; then
        node=${SUITE_CASE_NODE[$tag|$caseName]:-${ST_NODE:-}}
    else
        node=local
    fi
    ranks=$(suite_tag_processors_of "$tag")
    peak=${SCHED_PEAK_KB[$tag|$caseName]:-}
    params=$(timings_params_string "$tag" "$(timings_values_of "$tag" "$caseName")")
    timings_store_row "$tag" "$caseName" "$node" "$ranks" "$peak" "$params"
}

# The case of a rerun (-R) ran in its own engine: the numbers come from its
# status file and the case matrix instead of the queue of a suite run.
timings_record_rerun() {
    local tag=$1 caseName=$2 matrix table params ranks node endText row
    matrix="$CASE_DIR/tags/$tag/paramDatabase/caseMatrix.csv"
    table="$CASE_DIR/tags/$tag/paramDatabase/paramTable.csv"
    [ -f "$matrix" ] && [ -f "$table" ] || return 0

    # the single-study engine removes its status files; the table row has the result
    row=$(awk -F, -v c="$caseName" '
        NR == 1 { for (i = 1; i <= NF; i++) { if ($i == "status") st = i; else if ($i == "elapsedTime (s)") el = i
                  else if ($i == "endTime") et = i; else if ($i == "reason") rs = i } next }
        $1 == c { printf "%s\t%s\t%s\t%s\n", $st, $el, $et, (rs ? $rs : ""); exit }' "$table")
    [ -n "$row" ] || return 0
    local state wall reason
    IFS=$'\t' read -r state wall endText reason <<< "$row"
    ST_STATE=$state; ST_ELAPSED=$wall; ST_REASON=$reason
    ST_END=$(date -d "$endText" +%s 2>/dev/null) || ST_END=$(date +%s)

    params=$(awk -F, -v c="$caseName" '
        NR == 1 { hasTag = ($2 == "tag"); first = hasTag ? 3 : 2; for (i = first; i <= NF; i++) nm[i] = $i; next }
        $1 == c { out = ""; for (i = first; i <= NF; i++) { v = $i; gsub(/[,;]/, "_", v); out = out (out == "" ? "" : ";") nm[i] "=" v }; print out; exit }' "$matrix")
    ranks=$(suite_tag_value "$tag" processors | tr -d '[:space:]')
    [[ "$ranks" =~ ^[0-9]+$ ]] || ranks=$(suite_main_value processors | tr -d '[:space:]')
    [[ "$ranks" =~ ^[0-9]+$ ]] || ranks=1
    node=$(sched_nodes_conf 2>/dev/null | awk -F'\t' '$2 == "local" { print $1; exit }')
    timings_store_row "$tag" "$caseName" "${node:-local}" "$ranks" "" "$params"
}

# Common end: one row for the finished case in ST_*, and the learning step.
timings_store_row() {
    local tag=$1 caseName=$2 node=$3 ranks=$4 peak=$5 params=$6
    local status wall cells est solver end

    case "${ST_STATE:-}" in
        DONE)
            status=DONE
            case "${ST_REASON:-}" in "terminated manually"*) status=TERMINATED ;; esac
            ;;
        FAILED) status=FAILED ;;
        *) return 0 ;;
    esac

    wall=${ST_ELAPSED:-}
    [[ "$wall" =~ ^[0-9]+$ ]] || return 0
    end=${ST_END:-$(date +%s)}
    [[ "$end" =~ ^[0-9]+$ ]] || end=$(date +%s)
    [ -n "$node" ] || return 0

    timings_seed
    timings_have_row "$end" "$tag" "$caseName" && return 0

    cells=$(timings_cells "$CASE_DIR/tags/$tag/parametricStudy/$caseName")
    est=$(timings_estimate_of "$tag" "$caseName")
    solver=$(timings_solver_of "$tag")

    timings_ensure_obs || return 0
    timings_locked timings_append_row "$end,$tag,$caseName,$solver,$node,$ranks,$cells,$wall,$peak,${LT_X[$tag|$caseName]:-},$status,$est,${PARAMETRIC_VERSION:-},$params"

    if [ "$status" == "DONE" ] && [ -n "$est" ] && [ "$wall" -gt 0 ]; then
        local rhoEst multEst
        read -r rhoEst multEst <<< "$(timings_estimate_context "$tag" "$caseName")"
        timings_locked timings_learn "$tag" "$node" "$est" "$wall" "$rhoEst" "$multEst"
    fi
    return 0
}

timings_append_row() {
    printf '%s\n' "$1" >> "$(timings_obs_file)"
}

# Update the learned corrections after one finished case:
#   penalty (rho) of the tag, running bias of the tag, speed multiplier of the
#   node (only for nodes that the user did not pin in nodeSpeed.conf).
timings_learn() {
    local tag=$1 node=$2 est=$3 actual=$4 rhoEst=${5:-1} multEst=${6:-1}
    local f tmp pinned=0 calibrated=0

    f=$(timings_model_file)
    tmp="$f.tmp.$$"

    if [ -f "$(timings_override_file)" ] && \
       awk -v n="$node" '{ sub(/#.*/, "") } $1 == n { found = 1 } END { exit !found }' "$(timings_override_file)"; then
        pinned=1
    fi
    if [ -n "$(timings_calibrated_speed_of "$node")" ]; then
        calibrated=1
    fi

    awk -F, -v OFS=, -v tag="$tag" -v node="$node" -v est="$est" -v act="$actual" \
        -v pinned="$pinned" -v cal="$calibrated" -v rhoEst="$rhoEst" -v multEst="$multEst" '
        function clip(x, lo, hi) { return x < lo ? lo : (x > hi ? hi : x) }
        $1 == "rho"  && $2 == tag  { rho = $3 + 0; sr = 1; next }
        $1 == "bias" && $2 == tag  { bias = $3 + 0; sb = 1; next }
        $1 == "speed" && $2 == node { mult = $3 + 0; ss = 1; next }
        $1 == "kind" { next }
        NF { other[++no] = $0 }
        END {
            if (!sr) rho = 1
            if (!sb) bias = 0
            if (!ss) mult = 1
            # the estimate as it would read now: the corrections learned since it was made
            # (several cases of one run are estimated before the first one ends)
            adj = est
            if (rhoEst + 0 > 0) adj = adj * rho / rhoEst
            if (multEst + 0 > 0 && mult > 0) adj = adj * multEst / mult
            if (adj + 0 <= 0 || act + 0 <= 0) { e = 0 } else e = log(act / adj)
            e = clip(e, -1, 1)
            dev = e - bias
            rho = clip(rho * exp(0.2 * e), 0.6, 1.6)
            bias = 0.7 * bias + 0.3 * e
            if (!pinned) mult = cal ? clip(mult * exp(-0.2 * dev), 0.7, 1.4) : clip(mult * exp(-0.2 * dev), 0.25, 4)
            print "kind", "name", "value"
            for (i = 1; i <= no; i++) print other[i]
            printf "rho,%s,%.4f\n", tag, rho
            printf "bias,%s,%.4f\n", tag, bias
            if (!pinned) printf "speed,%s,%.4f\n", node, mult
        }' "$( [ -f "$f" ] && printf '%s' "$f" || printf '/dev/null' )" > "$tmp" && mv "$tmp" "$f"
    rm -f "$tmp" 2>/dev/null
    return 0
}

# --------------------------------------------------
# Effective node speeds:  override > calibration (x learned multiplier) > learned
# --------------------------------------------------

# "node speed source" lines for the given node names (all names when none)
timings_node_speeds() {
    local ov cal mod
    ov=$(timings_override_file); [ -f "$ov" ] || ov=/dev/null
    cal=$(timings_speed_file);   [ -f "$cal" ] || cal=/dev/null
    mod=$(timings_model_file);   [ -f "$mod" ] || mod=/dev/null
    local base myhost
    base=$(timings_default_speed_file); [ -f "$base" ] || base=/dev/null
    myhost=$(timings_my_host)

    awk -v nodes="$*" -v OVF="$ov" -v CALF="$cal" -v MODF="$mod" -v BASEF="$base" -v myhost="$myhost" '
        function clip(x, lo, hi) { return x < lo ? lo : (x > hi ? hi : x) }
        BEGIN {
            n = split(nodes, want, " ")
            while ((getline line < OVF) > 0) {
                sub(/#.*/, "", line)
                m = split(line, f, " ")
                # a plain number between 0.001 and 1000 (anything else is ignored; -k reports it)
                if (m == 2 && f[2] ~ /^([0-9]+\.?[0-9]*|\.[0-9]+)$/ && f[2] + 0 >= 0.001 && f[2] + 0 <= 1000) ovr[f[1]] = f[2] + 0
            }
            close(OVF)
            while ((getline line < CALF) > 0) {
                m = split(line, f, ",")
                if (m >= 2 && f[1] != "node" && f[1] != "" && f[2] ~ /^[0-9.]+$/ && f[2] + 0 >= 0.001 && f[2] + 0 <= 1000) cal[f[1]] = f[2] + 0
            }
            close(CALF)
            while ((getline line < BASEF) > 0) {
                if (line ~ /^#/) continue
                m = split(line, f, ",")
                if (m >= 2 && f[1] != "node" && f[1] != "" && f[2] ~ /^[0-9.]+$/ && f[2] + 0 >= 0.001 && f[2] + 0 <= 1000 && (f[3] == "" || tolower(f[3]) == myhost)) base[f[1]] = f[2] + 0
            }
            close(BASEF)
            while ((getline line < MODF) > 0) {
                m = split(line, f, ",")
                if (m >= 3 && f[1] == "speed" && f[3] ~ /^[0-9.]+$/ && f[3] + 0 > 0) mult[f[2]] = f[3] + 0
            }
            close(MODF)
            for (i = 1; i <= n; i++) {
                nd = want[i]
                if (nd in ovr) { printf "%s\t%.4f\tyou\n", nd, ovr[nd]; continue }
                mu = (nd in mult && mult[nd] > 0) ? mult[nd] : 1
                if (nd in cal) printf "%s\t%.4f\tcalibration\n", nd, cal[nd] * clip(mu, 0.7, 1.4)
                else if (nd in base) printf "%s\t%.4f\tdefault model\n", nd, base[nd] * clip(mu, 0.7, 1.4)
                else if (nd in mult) printf "%s\t%.4f\thistory\n", nd, clip(mu, 0.25, 4)
                else printf "%s\t1.0000\tdefault\n", nd
            }
        }'
}

# --------------------------------------------------
# --forget-timings
# --------------------------------------------------

timings_forget() {
    local tag=${1:-} dir f tmp n

    dir=$(timings_dir)
    if [ ! -d "$dir" ]; then
        ui_info "No timing history in $dir; nothing to forget"
        return 0
    fi

    if [ -n "$tag" ]; then
        n=$(awk -F, -v t="$tag" 'NR > 1 && $2 == t { c++ } END { print c + 0 }' "$(timings_obs_file)" 2>/dev/null)
        n=${n:-0}
        ui_section "Forget timings"
        ui_kv "Tag" "$tag"
        ui_kv "Observations" "$n"
        if [ "${DRY_RUN:-0}" -eq 1 ]; then ui_info "Dry run; nothing was changed"; return 0; fi
        confirm_delete "Forget the timing history of tag $tag?" "$tag" || return 1
        f=$(timings_obs_file); tmp="$f.tmp.$$"
        if [ -f "$f" ]; then
            awk -F, -v t="$tag" 'NR == 1 || $2 != t' "$f" > "$tmp" && mv "$tmp" "$f"
        fi
        f=$(timings_model_file)
        if [ -f "$f" ]; then
            tmp="$f.tmp.$$"
            awk -F, -v t="$tag" '!(($1 == "rho" || $1 == "bias") && $2 == t)' "$f" > "$tmp" && mv "$tmp" "$f"
        fi
        history_log "Timing history forgotten" "Tag: $tag" "Observations removed: $n"
        ui_ok "Forgot the timing history of tag $tag ($n observation(s))"
        return 0
    fi

    n=$(awk 'NR > 1 { c++ } END { print c + 0 }' "$(timings_obs_file)" 2>/dev/null)
    n=${n:-0}
    ui_section "Forget timings"
    ui_kv "Folder" "$dir"
    ui_kv "Observations" "$n"
    ui_kv "Also removed" "learned corrections, node calibration"
    ui_info "Your own system/nodeSpeed.conf is not touched"
    if [ "${DRY_RUN:-0}" -eq 1 ]; then ui_info "Dry run; nothing was changed"; return 0; fi
    confirm_delete "Forget ALL timing history and the node calibration?" "$(basename "$CASE_DIR")" || return 1
    rm -rf "$dir"
    # the marker stops the next run from importing the old tag tables again
    mkdir -p "$dir" && : > "$dir/.seeded"
    history_log "Timing history forgotten" "Scope: everything" "Observations removed: $n"
    ui_ok "Forgot all timing history"
    return 0
}

# --------------------------------------------------
# Slowdown of a node under load (from --calibrate --load)
#
#   contention.csv: epoch,node,benchmark,ranks,x,slowdown,wall,runs,spread
#     x         mean ranks of other cases on the node while the case ran
#     slowdown  wall / wall of the same case alone on the node
# --------------------------------------------------

TIMINGS_CONT_HEADER="epoch,node,benchmark,ranks,x,slowdown,wall,runs,spread"

# "H<TAB>node<TAB>x:h,x:h" for the given nodes (every node with data when none).
# The curve is the median slowdown per load, never falling when the load grows.
timings_contention_lines() {
    local f base myhost
    f=$(timings_contention_file); [ -f "$f" ] || f=/dev/null
    base=$(timings_default_contention_file); [ -f "$base" ] || base=/dev/null
    [ "$f" == /dev/null ] && [ "$base" == /dev/null ] && return 0
    myhost=$(timings_my_host)
    awk -F, -v nodes="$*" -v myhost="$myhost" -v base="$base" '
        BEGIN { n = split(nodes, w, " "); for (i = 1; i <= n; i++) want[w[i]] = 1 }
        /^#/ { next }
        $2 == "node" { next }
        # file 1: the study; file 2: the default model, for the nodes the study has no rows for
        $2 != "" && $5 ~ /^[0-9.]+$/ && $6 ~ /^[0-9.]+$/ && $6 + 0 > 0 && (n == 0 || ($2 in want)) {
            nd = $2
            if (FILENAME == base) {
                if ((nd in own) || ($11 != "" && tolower($11) != myhost)) next
            } else own[nd] = 1
            if (!(nd in seen)) { seen[nd] = 1; order[++no] = nd }
            k = ++cnt[nd]; X[nd, k] = $5 + 0; S[nd, k] = $6 + 0
        }
        END {
            for (q = 1; q <= no; q++) {
                nd = order[q]; m = cnt[nd]
                # sort the points by load
                for (i = 1; i <= m; i++) { xs[i] = X[nd, i]; ss[i] = S[nd, i] }
                for (i = 2; i <= m; i++) { tx = xs[i]; ts = ss[i]; for (j = i - 1; j >= 1 && xs[j] > tx; j--) { xs[j + 1] = xs[j]; ss[j + 1] = ss[j] } xs[j + 1] = tx; ss[j + 1] = ts }
                # merge points closer than half a rank (mean of the slowdowns)
                u = 0
                for (i = 1; i <= m; i++) {
                    if (u > 0 && xs[i] - ux[u] < 0.5) { us[u] = (us[u] * uc[u] + ss[i]) / (uc[u] + 1); ux[u] = (ux[u] * uc[u] + xs[i]) / (uc[u] + 1); uc[u]++ }
                    else { u++; ux[u] = xs[i]; us[u] = ss[i]; uc[u] = 1 }
                }
                out = ""; prev = 0
                for (i = 1; i <= u; i++) {
                    if (ux[i] <= 0.05) continue
                    h = us[i] - 1; if (h < 0) h = 0
                    if (h < prev) h = prev
                    prev = h
                    out = out (out == "" ? "" : ",") sprintf("%.2f:%.4f", ux[i], h)
                }
                if (out != "") printf "H\t%s\t%s\n", nd, out
            }
        }' "$f" "$base"
}

# --------------------------------------------------
# Writing and clearing the default model
# --------------------------------------------------

timings_default_prepare() {
    local d
    d=$(timings_default_dir)
    mkdir -p "$d" 2>/dev/null
    if [ -d "$d" ] && [ -w "$d" ]; then return 0; fi
    ui_error "The default model cannot be written: $d"
    ui_info "Fix the permissions of the engine folder, or give a folder you may write to with PARAMETRIC_MODEL_DIR"
    return 1
}

# Host name stored with the rows of the node that is the master itself
timings_default_host_of() {
    local transport=$1
    if [ "$transport" == "local" ]; then timings_my_host; fi
}

# timings_default_put_speed <node> <speed> <host> <wall> <benchmark>   (replaces the row of the node)
timings_default_put_speed() {
    local f tmp
    timings_default_prepare || return 1
    f=$(timings_default_speed_file); tmp="$f.tmp.$$"
    {
        echo "node,speed,host,wall,benchmark"
        [ -f "$f" ] && awk -F, -v n="$1" '/^#/ || $1 == "node" || $1 == "" { next } $1 != n { print }' "$f"
        printf '%s,%s,%s,%s,%s\n' "$1" "$2" "$3" "$4" "$5"
    } > "$tmp" && mv "$tmp" "$f"
}

# Remove rows of nodes from a csv: <file> <column of the node> <node>...   (a file left with its header only is removed)
timings_drop_node_rows() {
    local f=$1 col=$2 tmp
    shift 2
    [ -f "$f" ] || return 0
    tmp="$f.tmp.$$"
    awk -F, -v col="$col" -v nodes="$*" 'BEGIN { n = split(nodes, a, " "); for (i = 1; i <= n; i++) drop[a[i]] = 1 }
        /^#/ || NR == 1 { print; next } !($col in drop) { print }' "$f" > "$tmp" && mv "$tmp" "$f"
    # nothing but comments and the header left: remove the file
    if ! awk -F, '/^#/ { next } !hdr { hdr = 1; next } NF { found = 1 } END { exit !found }' "$f"; then rm -f "$f"; fi
    return 0
}

# --forget-timings --default [--node N...]: the default model of this PC
timings_forget_default() {
    local d f1 f2 n1 n2 label="all nodes"
    d=$(timings_default_dir)
    f1=$(timings_default_speed_file); f2=$(timings_default_contention_file)
    n1=$([ -f "$f1" ] && awk -F, '/^#/ { next } !hdr { hdr = 1; next } NF { c++ } END { print c + 0 }' "$f1" || echo 0)
    n2=$([ -f "$f2" ] && awk -F, '/^#/ { next } !hdr { hdr = 1; next } NF { c++ } END { print c + 0 }' "$f2" || echo 0)
    [ $# -gt 0 ] && label="$*"
    ui_section "Forget the default model"
    ui_kv "Folder" "$d"
    ui_kv "Nodes" "$label"
    ui_kv "Rows" "$n1 speed row(s), $n2 slowdown row(s) in the whole model"
    ui_info "Studies keep their own measurements (paramTimings/); only what this PC stores for all studies is removed"
    if [ "$n1" -eq 0 ] && [ "$n2" -eq 0 ]; then ui_info "The default model is empty; nothing to forget"; return 0; fi
    if [ "${DRY_RUN:-0}" -eq 1 ]; then ui_info "Dry run; nothing was changed"; return 0; fi
    timings_default_prepare || return 1
    confirm_delete "Forget the default model of this PC ($label)?" "default-model" || return 1
    if [ $# -eq 0 ]; then
        rm -f "$f1" "$f2"
    else
        timings_drop_node_rows "$f1" 1 "$@"
        timings_drop_node_rows "$f2" 2 "$@"
    fi
    timings_default_log "Default model forgotten" "Nodes: $label"
    ui_ok "Forgot the default model ($label)"
    return 0
}

# --forget-timings --node N...: what THIS study measured or learned about the nodes
timings_forget_study_nodes() {
    local dir
    dir=$(timings_dir)
    ui_section "Forget the node data of the study"
    ui_kv "Folder" "$dir"
    ui_kv "Nodes" "$*"
    ui_kv "Removed" "calibrated speed, slowdown curve, learned speed correction (the history of cases stays)"
    if [ ! -d "$dir" ]; then ui_info "No timing data in $dir; nothing to forget"; return 0; fi
    if [ "${DRY_RUN:-0}" -eq 1 ]; then ui_info "Dry run; nothing was changed"; return 0; fi
    confirm_delete "Forget what this study knows about the nodes $*?" "$(basename "$CASE_DIR")" || return 1
    timings_drop_node_rows "$(timings_speed_file)" 1 "$@"
    timings_drop_node_rows "$(timings_contention_file)" 2 "$@"
    timings_drop_node_rows "$(timings_calib_file)" 2 "$@"
    if [ -f "$(timings_model_file)" ]; then
        local tmp
        tmp="$(timings_model_file).tmp.$$"
        awk -F, -v nodes="$*" 'BEGIN { n = split(nodes, a, " "); for (i = 1; i <= n; i++) drop[a[i]] = 1 }
            !($1 == "speed" && ($2 in drop))' "$(timings_model_file)" > "$tmp" && mv "$tmp" "$(timings_model_file)"
    fi
    history_log "Node data forgotten" "Nodes: $*"
    ui_ok "Forgot the node data of $*"
    return 0
}

# -x --model [--default]: after the results, the model.  With -T only the history of those tags.
timings_clean_model_step() {
    local t
    [ "${CLEAN_MODEL:-0}" -eq 1 ] || return 0
    if [ ${#TAG_FILTER[@]} -gt 0 ]; then
        for t in "${TAG_FILTER[@]}"; do timings_forget "$t" || return 1; done
    else
        timings_forget || return 1
    fi
    if [ "${CAL_DEFAULT:-0}" -eq 1 ]; then timings_forget_default || return 1; fi
    return 0
}

# Seconds that a benchmark case takes on a node of speed 1.0: the median of wall x speed over the
# nodes that were calibrated (the study's own measurement first, then the default model of this PC).
# It is the time scale of a case that nobody has measured yet.  Empty when nothing is stored.
timings_prior_ref() {
    local own def myhost
    own=$(timings_speed_file); [ -f "$own" ] || own=/dev/null
    def=$(timings_default_speed_file); [ -f "$def" ] || def=/dev/null
    myhost=$(timings_my_host)
    awk -F, -v own="$own" -v myhost="$myhost" '
        function sortn(a, n,    i, j, t) { for (i = 2; i <= n; i++) { t = a[i]; for (j = i - 1; j >= 1 && a[j] > t; j--) a[j + 1] = a[j]; a[j + 1] = t } }
        /^#/ || $1 == "node" || $1 == "" { next }
        {
            if (FILENAME == own) { sp = $2 + 0; w = $6 + 0; seen[$1] = 1 }
            else { if (($1 in seen) || ($3 != "" && tolower($3) != myhost)) next; sp = $2 + 0; w = $4 + 0 }
            if (sp > 0 && w > 0) v[++n] = sp * w
        }
        END { if (n > 0) { sortn(v, n); printf "%.0f", (n % 2) ? v[(n + 1) / 2] : (v[n / 2] + v[n / 2 + 1]) / 2 } }' "$own" "$def"
}

# What was done to the default model (the study's history is for the study, not for this PC)
timings_default_log() {
    local title=$1 line
    shift
    timings_default_prepare >/dev/null 2>&1 || return 0
    {
        printf '%s  %s@%s  %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "${USER:-user}" "$(timings_my_host)" "$title"
        for line in "$@"; do [ -n "$line" ] && printf '    %s\n' "$line"; done
    } >> "$(timings_default_dir)/model.log" 2>/dev/null
    return 0
}

# finished (DONE) cases of a tag in the history
timings_done_count() {
    local tag=$1 f
    f=$(timings_obs_file)
    [ -f "$f" ] || { printf '0'; return 0; }
    awk -F, -v t="$tag" 'NR > 1 && $2 == t && $11 == "DONE" { n++ } END { print n + 0 }' "$f"
}
