#!/bin/bash

# --------------------------------------------------
# Parallel case scheduler
#
# Every case runs in its own isolated working copy.
# A case starts as soon as a slot is free, so no case
# waits for an entire batch to finish.
# --------------------------------------------------

declare -A CASE_REPORTED=()

list_cases_in_state() {

    local wanted=$1
    local caseName
    local list=""

    for caseName in "${CASE_NAMES[@]}"; do
        status_load "$caseName"
        if [ "$ST_STATE" = "$wanted" ]; then
            list+="${list:+, }$caseName"
        fi
    done

    printf '%s' "$list"
}

report_case_result() {

    local caseName=$1
    local endTime
    local running
    local queued
    local logLine

    status_load "$caseName"

    endTime=$(fmt_wallclock "$ST_END")
    running=$(list_cases_in_state RUNNING)
    queued=$(list_cases_in_state QUEUED)

    case "$ST_STATE" in
        DONE)
            ui_ok "Completed $caseName at $endTime  ($(fmt_duration "$ST_ELAPSED"))"
            logLine="[ OK ] Completed $caseName at $endTime  ($(fmt_duration "$ST_ELAPSED"))"
            ;;
        FAILED)
            ui_error "Failed $caseName at $endTime after $(fmt_duration "$ST_ELAPSED") (exit $ST_RC: $(rc_description "$ST_RC"); reason: ${ST_REASON:-unknown})"
            logLine="[FAIL] Failed $caseName at $endTime after $(fmt_duration "$ST_ELAPSED") (exit $ST_RC: $(rc_description "$ST_RC"); reason: ${ST_REASON:-unknown})"
            ;;
        *)
            return 0
            ;;
    esac

    ui_kv "Running" "${running:-none}"
    ui_kv "Queue" "${queued:-none}"

    {
        printf '%s\n' "$logLine"
        printf '  Running: %s\n' "${running:-none}"
        printf '  Queue  : %s\n' "${queued:-none}"
        printf '%s\n' "----------------------------------------------------------------"
    } >> "$PARAMETRIC_LOG_DIR/run.log"

    CASE_REPORTED[$caseName]=1
}

report_finished_cases() {

    local caseName

    for caseName in "${CASE_NAMES[@]}"; do

        [ -n "${CASE_REPORTED[$caseName]+x}" ] && continue

        status_load "$caseName"

        case "$ST_STATE" in
            DONE|FAILED)
                report_case_result "$caseName"
                ;;
        esac
    done
}

prepare_parallel_workspace() {

    # Stale working copies, logs and status files must never
    # influence a new run.
    rm -rf "$PARAMETRIC_WORK_DIR"
    rm -rf "$PARAMETRIC_LOG_DIR"
    rm -rf "$PARAMETRIC_STATUS_DIR"

    mkdir -p "$PARAMETRIC_WORK_DIR" "$PARAMETRIC_LOG_DIR" "$PARAMETRIC_STATUS_DIR" || return 1
}

validate_core_budget() {

    if [ -z "$availableCores" ] || \
       ! [[ "$availableCores" =~ ^[0-9]+$ ]] || \
       [ "$availableCores" -le 0 ]; then
        ui_error "availableCores must be a positive integer in $PARAM_DICT"
        return 1
    fi

    if is_true "$continueFromPrevious"; then

        if is_true "$coreScreening"; then
            ui_error "continueFromPrevious cannot be combined with coreScreening"
            return 1
        fi

        if [ ${#geoParamNames[@]} -gt 0 ]; then
            ui_error "continueFromPrevious is not supported with geoParameters (the mesh changes between cases)"
            return 1
        fi

        if [ -z "$processors" ] || \
           ! [[ "$processors" =~ ^[0-9]+$ ]] || \
           [ "$processors" -le 0 ]; then
            ui_error "processors must be a positive integer in $PARAM_DICT"
            return 1
        fi

        if [ "$processors" -gt "$availableCores" ]; then
            ui_error "processors ($processors) exceeds availableCores ($availableCores)"
            return 1
        fi

        return 0
    fi

    if is_true "$coreScreening"; then

        if [ ${#coreList[@]} -eq 0 ]; then
            ui_error "coreList is empty"
            return 1
        fi

        local core
        for core in "${coreList[@]}"; do
            if ! [[ "$core" =~ ^[0-9]+$ ]] || [ "$core" -le 0 ]; then
                ui_error "Invalid core count in coreList: $core"
                return 1
            fi
            if [ "$core" -gt "$availableCores" ]; then
                ui_error "coreList entry $core exceeds availableCores ($availableCores)"
                return 1
            fi
        done

        if [ "${coreList[0]}" -ne 1 ]; then
            ui_error "coreList must start with 1 (serial baseline for speedup)"
            return 1
        fi

    else

        if [ -z "$processors" ] || \
           ! [[ "$processors" =~ ^[0-9]+$ ]] || \
           [ "$processors" -le 0 ]; then
            ui_error "processors must be a positive integer in $PARAM_DICT"
            return 1
        fi

        if [ "$processors" -gt "$availableCores" ]; then
            ui_error "processors ($processors) exceeds availableCores ($availableCores)"
            return 1
        fi

        if [ "$maxConcurrentCases" != "auto" ]; then
            if ! [[ "$maxConcurrentCases" =~ ^[0-9]+$ ]] || \
               [ "$maxConcurrentCases" -le 0 ]; then
                ui_error "maxConcurrentCases must be 'auto' or a positive integer"
                return 1
            fi

            if [ $(( maxConcurrentCases * processors )) -gt "$availableCores" ]; then
                ui_error "maxConcurrentCases ($maxConcurrentCases) x processors ($processors) exceeds availableCores ($availableCores)"
                return 1
            fi
        fi
    fi
}

compute_max_parallel() {

    local total=$1
    local budget=${availableCoresSafe:-$availableCores}
    local computed
    local requested="$maxConcurrentCases"

    [ "$budget" -lt "$processors" ] && budget=$processors
    computed=$(( budget / processors ))

    if [ "$computed" -lt 1 ]; then
        ui_error "availableCores ($availableCores) < processors ($processors)"
        return 1
    fi

    if [ "$requested" != "auto" ]; then
        if ! [[ "$requested" =~ ^[0-9]+$ ]] || [ "$requested" -lt 1 ]; then
            ui_error "maxConcurrentCases must be 'auto' or a positive integer (got: $requested)"
            return 1
        fi

        if [ $(( requested * processors )) -gt "$availableCores" ]; then
            ui_error "maxConcurrentCases ($requested) x processors ($processors) exceeds availableCores ($availableCores)"
            return 1
        fi

        computed=$requested
    fi

    if [ "$computed" -gt "$total" ]; then
        computed=$total
    fi

    printf '%s\n' "$computed"
}

prepare_case_workspace() {

    local workDir=$1
    local sourceDir=${2:-$CASE_DIR}
    local keepMesh=${3:-0}
    local entry
    local base

    rm -rf "$workDir"
    mkdir -p "$workDir" || return 1

    shopt -s nullglob dotglob

    for entry in "$sourceDir"/*; do

        base=$(basename "$entry")

        case "$base" in
            parametricStudy|paramDatabase|parametricLogs|parametricWork|parametricStatus|coreScalingLogs|postProcessing|dynamicCode|.git)
                continue
                ;;
            processor*|log.*)
                continue
                ;;
            \[backup*\]*)
                continue
                ;;
            0|0.orig)
                ;;
            [0-9]*)
                continue
                ;;
            "$prefix"[0-9]*.txt)
                continue
                ;;
            constant)
                # polyMesh is rebuilt from Mesh/ anyway, so copying it
                # only wastes I/O and disk space.
                mkdir -p "$workDir/constant"
                for sub in "$entry"/*; do
                    if [ "$(basename "$sub")" == "polyMesh" ] && [ "$keepMesh" -eq 0 ]; then
                        continue
                    fi
                    if ! copy_item "$sub" "$workDir/constant/"; then
                        shopt -u nullglob dotglob
                        ui_error "Failed to copy '$sub' into $workDir/constant"
                        return 1
                    fi
                done
                continue
                ;;
            Mesh)
                # The .msh file is regenerated by gmsh from the .geo source.
                mkdir -p "$workDir/Mesh"
                for sub in "$entry"/*; do
                    case "$(basename "$sub")" in
                        *.msh) continue ;;
                    esac
                    if ! copy_item "$sub" "$workDir/Mesh/"; then
                        shopt -u nullglob dotglob
                        ui_error "Failed to copy '$sub' into $workDir/Mesh"
                        return 1
                    fi
                done
                continue
                ;;
        esac

        if ! copy_item "$entry" "$workDir/"; then
            shopt -u nullglob dotglob
            ui_error "Failed to copy '$entry' into $workDir"
            return 1
        fi
    done

    shopt -u nullglob dotglob

    # Normal runs rebuild the mesh from the case's own mesh source.
    # Chained runs keep the previous mesh because the mesh is unchanged
    # throughout the study.
    if [ "$keepMesh" -eq 0 ]; then
        rm -rf "$workDir/constant/polyMesh"
    fi

    return 0
}

latest_time_dir() {

    local caseDir=$1

    find "$caseDir" -maxdepth 1 -type d -regextype posix-extended \
        -regex '.*/[0-9]+([.][0-9]*)?([eE][+-]?[0-9]+)?' \
        -printf '%f\n' 2>/dev/null | sort -g | tail -1
}

prepare_chained_workspace() {

    local workDir=$1
    local previousDir=$2
    local latest
    local base

    if [ ! -d "$previousDir" ]; then
        ui_error "Previous case not found: $previousDir"
        return 1
    fi

    latest=$(latest_time_dir "$previousDir")

    if [ -z "$latest" ] || [ "$latest" == "0" ]; then
        ui_error "Previous case has no completed time directory: $previousDir"
        return 1
    fi

    if ! prepare_case_workspace "$workDir" "$previousDir" 1; then
        return 1
    fi

    # Older archived cases may not contain the run scripts.
    for entry in Allrun AllrunSimple Allclean preProcessing updateRunScript postProcess collectLocalNu; do
        if [ ! -f "$workDir/$entry" ] && [ -f "$CASE_DIR/$entry" ]; then
            copy_item "$CASE_DIR/$entry" "$workDir/"
        fi
    done

    for entry in "$CASE_DIR"/runScript*.py; do
        [ -f "$entry" ] || continue
        base=$(basename "$entry")
        if [ ! -f "$workDir/$base" ]; then
            copy_item "$entry" "$workDir/"
        fi
    done

    if [ -d "$CASE_DIR/0.orig" ] && [ ! -d "$workDir/0.orig" ]; then
        copy_item "$CASE_DIR/0.orig" "$workDir/"
    fi

    # Make the previous latest time the new 0.  controlDict
    # therefore keeps its existing startTime/endTime values.
    rm -rf "$workDir/0"
    if ! copy_item "$previousDir/$latest" "$workDir/0"; then
        ui_error "Failed to seed $workDir/0 from $previousDir/$latest"
        return 1
    fi

    rm -rf "$workDir/0/uniform"

    # preProcessing normally runs Allclean + restore0Dir.  Replace
    # 0.orig with the seeded 0 so restore0Dir restores the previous
    # solution instead of the original initial condition.
    rm -rf "$workDir/0.orig"
    if ! copy_item "$workDir/0" "$workDir/0.orig"; then
        ui_error "Failed to seed $workDir/0.orig"
        return 1
    fi

    return 0
}

run_case() {

    local caseName=$1
    local values=$2
    local previousCase=${3:-}
    local workDir="$PARAMETRIC_WORK_DIR/$caseName"
    local rc=0
    local runNodeAlias runTransport runSuiteId runJobId

    runNodeAlias=$(parametric_node_label)
    runTransport=${PARAMETRIC_TRANSPORT:-local}
    runSuiteId=${PARAMETRIC_SUITE_ID:-}
    runJobId=${PARAMETRIC_JOB_ID:-}

    ui_info "[START] $caseName"
    mark_case_running "$caseName"

    if [ -n "$previousCase" ]; then
        if ! prepare_chained_workspace "$workDir" "$PARAMETRIC_STUDY_DIR/$previousCase"; then
            mark_case_finished "$caseName" 1 "chained workspace setup"
            ui_error "[FAIL] $caseName (chained workspace setup failed)"
            return 1
        fi
    elif ! prepare_case_workspace "$workDir"; then
        mark_case_finished "$caseName" 1 "workspace setup"
        ui_error "[FAIL] $caseName (workspace setup failed)"
        return 1
    fi

    (
        cd "$workDir" || exit 1

        export SCRIPT_FILE="calculationScript"
        export SCRIPT_BACKUP="${SCRIPT_FILE}.backup"

        cp "$SCRIPT_FILE" "$SCRIPT_BACKUP" || exit 1

        # Preserve the execution identity in the archived case metadata
        # so result tables can show where each case actually ran.
        set_dict_entry system/paramDict node "$node" || true
        set_dict_entry system/paramDict nodeAlias "$runNodeAlias" || true
        set_dict_entry system/paramDict runUser "$runUser" || true
        set_dict_entry system/paramDict nodeIp "$nodeIp" || true
        set_dict_entry system/paramDict sshIp "$sshIp" || true
        set_dict_entry system/paramDict identitySource "$identitySource" || true
        set_dict_entry system/paramDict transport "$runTransport" || true
        set_dict_entry system/paramDict suiteId "$runSuiteId" || true
        set_dict_entry system/paramDict jobId "$runJobId" || true
        set_dict_entry system/paramDict studyType "$studyType" || true

        local -a valArray
        read -r -a valArray <<< "$values"

        if [ "${#valArray[@]}" -ne "${#paramNames[@]}" ]; then
            ui_error "Parameter count mismatch for $caseName"
            exit 1
        fi

        local i

        # calculationScript parameters are replaced there; geoParameters are
        # changed with sed in the mesh (.geo) file of this workspace.
        local meshValues=""
        for ((i=0;i<${#paramNames[@]};i++)); do
            if is_geo_param "${paramNames[$i]}"; then
                update_gmsh_parameter "${paramNames[$i]}" "${valArray[$i]}" || exit 1
                meshValues+="${meshValues:+ }${paramNames[$i]}=${valArray[$i]}"
            else
                replace_param "${paramNames[$i]}" "${valArray[$i]}" || exit 1
            fi
        done

        if [ -n "$meshValues" ]; then
            mkdir -p "$CASE_DIR/paramDatabase" || exit 1
            printf '%s\n' "$meshValues" > "$CASE_DIR/paramDatabase/${caseName}_mesh.txt" || exit 1
        fi

        export NP="$processors"
        export OMP_NUM_THREADS=1

        set_core_count "$processors" || exit 1

        local simRc=0
        local archiveRc=0

        run_simulation "$caseName" || simRc=$?

        # storeAllTime yes: the case scripts normally reconstruct only the
        # latest time.  Reconstruct every processor time before archiving so
        # the transient history is kept under parametricStudy/<case>/.
        if is_true "${storeAllTime:-false}" && compgen -G "processor*" >/dev/null 2>&1; then
            if command -v reconstructPar >/dev/null 2>&1; then
                ui_info "storeAllTime: reconstructing all time directories"
                reconstructPar -time '0:' -noZero -newTimes \
                    >> "${RUN_LOG_FILE:-parametricLogs/full.${caseName}.log}" 2>&1 || \
                    ui_warn "storeAllTime: reconstructPar failed; archiving available times"
            else
                ui_warn "storeAllTime: reconstructPar is not available; archiving available times"
            fi
        fi

        # Cache resolved calculationScript values for the result table.
        if foamDictionary calculationScript \
            > "$PARAMETRIC_LOG_DIR/${caseName}_calc.txt" 2>/dev/null; then
            :
        else
            rm -f "$PARAMETRIC_LOG_DIR/${caseName}_calc.txt"
        fi

        # Preserve timing metadata in the base case before the
        # isolated workspace is removed.
        if [ -f "parametricLogs/${caseName}_time.txt" ]; then
            cp "parametricLogs/${caseName}_time.txt" \
                "$PARAMETRIC_LOG_DIR/${caseName}_time.txt" 2>/dev/null
        fi

        archive_case "$caseName" || archiveRc=$?

        if [ "$simRc" -ne 0 ] && [ ! -f runFailure ]; then
            printf 'simulation failed with exit code %s\n' "$simRc" > runFailure
        fi

        if [ "$archiveRc" -ne 0 ] && [ "$simRc" -eq 0 ]; then
            printf 'archiving failed with exit code %s\n' "$archiveRc" > runFailure
        fi

        if [ "$simRc" -ne 0 ] || [ "$archiveRc" -ne 0 ]; then
            exit 1
        fi

        exit 0
    )
    rc=$?

    if [ "$rc" -eq 0 ]; then
        doneReason=""
        [ -f "$workDir/.terminated" ] && doneReason=$(cat "$workDir/.terminated")
        rm -rf "$workDir"
        mark_case_finished "$caseName" 0 "$doneReason"
        ui_ok "[DONE] $caseName${doneReason:+ ($doneReason)}"
    else
        reason=""
        if [ -f "$workDir/runFailure" ]; then
            reason=$(cat "$workDir/runFailure")
        fi
        # taken away with --stop-node --terminate: the note says who and why
        if [ -f "${PARAMETRIC_STATUS_DIR:-parametricStatus}/${caseName}.nodestop" ]; then
            reason=$(head -n1 "${PARAMETRIC_STATUS_DIR:-parametricStatus}/${caseName}.nodestop")
            rm -f "${PARAMETRIC_STATUS_DIR:-parametricStatus}/${caseName}.nodestop"
        fi
        [ -z "$reason" ] && reason="unknown failure (exit $rc)"
        mark_case_finished "$caseName" "$rc" "$reason"
        ui_error "[FAIL] $caseName (workspace kept: $workDir)"
    fi

    return "$rc"
}

report_case_status() {

    local failures=0
    local caseName
    local state
    local rc

    for caseName in "${CASE_NAMES[@]}"; do

        status_load "$caseName"
        state=$ST_STATE
        rc=$ST_RC

        if [ "$state" == "SKIPPED" ]; then
            continue
        fi

        if [ -z "$state" ] || [ -z "$rc" ]; then
            ui_error "No status recorded for $caseName (worker may have been killed)"
            status_set "$caseName" FAILED "" "" "" "" \
                "no status recorded (worker may have been killed)"
            mkdir -p "$PARAMETRIC_STUDY_DIR/$caseName"
            cp "$PARAMETRIC_LOG_DIR/worker.${caseName}.log" \
                "$PARAMETRIC_STUDY_DIR/$caseName/" 2>/dev/null
            failures=$((failures + 1))
            continue
        fi

        if [ "$state" != "DONE" ]; then
            if [ -z "${CASE_REPORTED[$caseName]+x}" ]; then
                ui_error "Case failed: $caseName (state: $state, exit $rc: $(rc_description "$rc"), reason: ${ST_REASON:-unknown})"
            fi
            mkdir -p "$PARAMETRIC_STUDY_DIR/$caseName"
            cp "$PARAMETRIC_LOG_DIR/worker.${caseName}.log" \
                "$PARAMETRIC_STUDY_DIR/$caseName/" 2>/dev/null
            failures=$((failures + 1))
        fi
    done

    if [ "$failures" -gt 0 ]; then
        ui_error "$failures of ${#CASE_NAMES[@]} case(s) failed"
        return 1
    fi

    return 0
}

run_chained_cases() {

    local total=${#CASE_NAMES[@]}
    local i j
    local caseName
    local previous
    local rc=0

    prepare_parallel_workspace || return 1
    validate_core_budget || return 1

    STATUS_START=$(date +%s)
    init_case_statuses
    CASE_REPORTED=()

    ui_section "Execution plan"
    ui_kv "Mode" "chained (serial)"
    ui_kv "Script start" "$(fmt_wallclock "$STATUS_START")"
    ui_kv "Continue from previous" "yes"
    ui_kv "Current" "0 running"
    ui_kv "Staged" "$total queued"
    ui_kv "Ran" "0 completed"
    ui_kv "Cores per case" "$processors"
    ui_kv "Concurrent cases" "1"
    ui_kv "Case logs" "$PARAMETRIC_LOG_DIR/"

    if is_true "$coreScreening"; then
        ui_error "continueFromPrevious cannot be combined with coreScreening"
        return 1
    fi

    if [ "$maxConcurrentCases" != "auto" ]; then
        ui_warn "maxConcurrentCases is ignored when continueFromPrevious is true"
    fi

    for ((i=0;i<total;i++)); do

        caseName=${CASE_NAMES[$i]}
        previous=""

        if [ "$i" -gt 0 ]; then
            previous=${CASE_NAMES[$((i-1))]}
        fi

        ui_info "Launching $caseName${previous:+ from $previous}"

        run_case "$caseName" "${CASE_VALUES[$i]}" "$previous" \
            > "$PARAMETRIC_LOG_DIR/worker.${caseName}.log" 2>&1
        rc=$?

        report_case_result "$caseName"

        if [ "$rc" -ne 0 ]; then
            for ((j=i+1;j<total;j++)); do
                mark_case_skipped "${CASE_NAMES[$j]}"
            done
            break
        fi
    done

    render_status_dashboard
    print_sweep_summary

    report_case_status || rc=1

    if [ "$rc" -eq 0 ]; then
        rm -rf "$PARAMETRIC_WORK_DIR"
    fi

    return "$rc"
}

run_all_cases() {

    local total=${#CASE_NAMES[@]}
    local maxParallel
    local i
    local reportRc=0

    if [ "$total" -le 0 ]; then
        ui_error "No cases were generated"
        return 1
    fi

    if is_true "$continueFromPrevious"; then
        run_chained_cases
        return $?
    fi

    prepare_parallel_workspace || return 1
    validate_core_budget || return 1

    maxParallel=$(compute_max_parallel "$total") || return 1

    STATUS_START=$(date +%s)
    init_case_statuses
    CASE_REPORTED=()

    # With concurrent cases, let the OS distribute MPI ranks over all
    # available cores. This is an OpenMPI MCA setting and is ignored
    # by other MPI implementations.
    if [ "$maxParallel" -gt 1 ]; then
        export OMPI_MCA_hwloc_base_binding_policy="${OMPI_MCA_hwloc_base_binding_policy:-none}"
    fi

    ui_section "Execution plan"
    ui_kv "Script start" "$(fmt_wallclock "$STATUS_START")"
    ui_kv "Current" "0 running"
    ui_kv "Staged" "$total queued"
    ui_kv "Ran" "0 completed"
    ui_kv "Cores per case" "$processors"
    ui_kv "Available cores" "$availableCores"
    ui_kv "Concurrent cases" "$maxParallel"
    ui_kv "Core budget" "$(( maxParallel * processors )) / $availableCores"
    ui_kv "Case logs" "$PARAMETRIC_LOG_DIR/"

    for ((i=0;i<total;i++)); do

        while [ "$(jobs -rp | wc -l)" -ge "$maxParallel" ]; do
            wait -n || true
            report_finished_cases
        done

        ui_info "Launching ${CASE_NAMES[$i]}"
        run_case "${CASE_NAMES[$i]}" "${CASE_VALUES[$i]}" \
            > "$PARAMETRIC_LOG_DIR/worker.${CASE_NAMES[$i]}.log" 2>&1 &
    done

    # Keep reporting completions for the final batch as each job ends.
    while [ "$(jobs -rp | wc -l)" -gt 0 ]; do
        wait -n || true
        report_finished_cases
    done

    report_finished_cases

    render_status_dashboard
    print_sweep_summary

    report_case_status || reportRc=$?

    if [ "$reportRc" -eq 0 ]; then
        rm -rf "$PARAMETRIC_WORK_DIR"
    fi

    return "$reportRc"
}
