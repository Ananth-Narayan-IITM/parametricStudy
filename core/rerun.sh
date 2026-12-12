#!/bin/bash

# --------------------------------------------------
# Rerun selected cases
#
# Uses paramDatabase/caseMatrix.csv as the source of
# original parameter values.  Rerun always starts from
# the base case and replaces the archived result.
# --------------------------------------------------

prepare_rerun_cases() {

    local -a requested=("$@")
    local caseName
    local i

    if [ ${#requested[@]} -eq 0 ]; then
        ui_error "No case names supplied for rerun"
        return 1
    fi

    if ! ensure_case_matrix; then
        ui_error "Cannot build caseMatrix.csv (no matrix or compatible paramTable.csv)"
        return 1
    fi

    if ! load_case_matrix; then
        ui_error "Cannot read paramDatabase/caseMatrix.csv"
        return 1
    fi

    if [ ${#MATRIX_PARAM_NAMES[@]} -ne ${#paramNames[@]} ]; then
        ui_error "caseMatrix.csv parameter count does not match paramDict"
        return 1
    fi

    for ((i=0;i<${#paramNames[@]};i++)); do
        if [ "${MATRIX_PARAM_NAMES[$i]}" != "${paramNames[$i]}" ]; then
            ui_error "caseMatrix.csv parameter '${MATRIX_PARAM_NAMES[$i]}' does not match '${paramNames[$i]}'"
            return 1
        fi
    done

    CASE_NAMES=()
    CASE_VALUES=()

    for caseName in "${requested[@]}"; do

        if [ -z "${MATRIX_VALUES[$caseName]+x}" ]; then
            ui_error "Case not found in caseMatrix.csv: $caseName"
            return 1
        fi

        if [ -n "$prefix" ] && [[ "$caseName" != "$prefix"* ]]; then
            ui_error "Case name does not match prefix '$prefix': $caseName"
            return 1
        fi

        CASE_NAMES+=("$caseName")
        CASE_VALUES+=("${MATRIX_VALUES[$caseName]}")
    done

    return 0
}

run_rerun() {

    local caseName
    local i

    if ! prepare_rerun_cases "$@"; then
        return 1
    fi

    if is_true "$continueFromPrevious"; then
        ui_warn "Rerun always starts from the base case; continueFromPrevious is ignored"
        continueFromPrevious=false
    fi

    if is_true "$coreScreening"; then
        ui_error "rerun cannot be combined with coreScreening"
        return 1
    fi

    mapfile -t histMeta < <(history_metadata_bullets)
    history_log "Rerun requested" \
        "Tag: ${PARAMETRIC_TAG:-main}" \
        "Cases: ${CASE_NAMES[*]}" \
        "${histMeta[@]}"

    # Replace the old archived results and old transport-property dumps.
    for caseName in "${CASE_NAMES[@]}"; do
        rm -rf "$PARAMETRIC_STUDY_DIR/$caseName"
        rm -f "paramDatabase/${caseName}.txt"
        rm -f "${caseName}.txt"
    done

    ui_section "Rerun plan"
    ui_kv "Cases" "${#CASE_NAMES[@]}"
    ui_kv "Case names" "${CASE_NAMES[*]}"
    ui_kv "Source" "paramDatabase/caseMatrix.csv"
    ui_kv "Start from" "base case"
    ui_kv "Cores / case" "$processors"
    ui_kv "Concurrent cases" "$maxConcurrentCases"

    for ((i=0;i<${#CASE_NAMES[@]};i++)); do
        ui_kv "${CASE_NAMES[$i]}" "${CASE_VALUES[$i]}"
    done

    if ! run_all_cases; then
        history_log "Rerun failed" \
            "Tag: ${PARAMETRIC_TAG:-main}" \
            "Cases: ${CASE_NAMES[*]}"
        return 1
    fi

    history_log "Rerun completed" \
        "Tag: ${PARAMETRIC_TAG:-main}" \
        "Cases: ${CASE_NAMES[*]}"

    return 0
}

# --------------------------------------------------
# Resume an interrupted or partly failed single (untagged) study
#
# A case is finished when its archive exists and paramTable.csv marks it DONE.
# A case that finished and was archived but never reached the table only needs
# the database to be written.  Everything else is rerun from the base case.
# --------------------------------------------------

resume_single_study() {

    local caseName state archive status rowState
    local -a unfinished=() finalizeOnly=() allCases=()
    local table="paramDatabase/paramTable.csv"

    if ! ensure_case_matrix || ! load_case_matrix; then
        ui_error "No paramDatabase/caseMatrix.csv: nothing to resume (start with a normal run)"
        return 1
    fi

    allCases=("${MATRIX_CASES[@]}")

    ui_section "Unfinished cases"
    printf '  %-16s %-9s %-8s %-6s %s\n' "Case" "State" "Archive" "Row" "Action"

    for caseName in "${allCases[@]}"; do
        archive=no
        [ -d "$PARAMETRIC_STUDY_DIR/$caseName" ] && archive=yes

        rowState=""
        if [ -f "$table" ]; then
            rowState=$(awk -F, -v c="$caseName" '
                NR==1 { for (i=1;i<=NF;i++) if ($i=="status") s=i; next }
                $1==c { print $s; exit }' "$table")
        fi

        status_load "$caseName" 2>/dev/null
        state=${ST_STATE:-${rowState:-QUEUED}}

        if [ "$rowState" == "DONE" ] && [ "$archive" == "yes" ]; then
            continue
        fi

        if [ "$state" == "DONE" ] && [ "$archive" == "yes" ]; then
            finalizeOnly+=("$caseName")
            printf '  %-16s %-9s %-8s %-6s %s\n' "$caseName" "$state" "$archive" "${rowState:-no}" "finalize"
        else
            unfinished+=("$caseName")
            printf '  %-16s %-9s %-8s %-6s %s\n' "$caseName" "$state" "$archive" "${rowState:-no}" "rerun"
        fi
    done

    if [ ${#unfinished[@]} -eq 0 ] && [ ${#finalizeOnly[@]} -eq 0 ]; then
        ui_ok "Nothing to resume: every case is DONE with an archive and a table row"
        return 0
    fi

    echo
    ui_kv "To rerun" "${#unfinished[@]}"
    ui_kv "Finalize only" "${#finalizeOnly[@]}"

    if [ "${DRY_RUN:-0}" -eq 1 ]; then
        ui_info "Dry run; no cases were rerun"
        return 0
    fi

    if [ "${CLEAN_YES:-0}" -ne 1 ]; then
        if [ ! -t 0 ]; then
            ui_error "Resume needs confirmation; run interactively or use --yes (-y)"
            return 1
        fi
        local answer
        read -r -p "Rerun ${#unfinished[@]} case(s) and finalize ${#finalizeOnly[@]}? [y/N] " answer
        case "$answer" in
            [yY]*) ;;
            *) ui_info "Cancelled"; return 1 ;;
        esac
    fi

    history_log "Resume started" \
        "Cases to rerun (${#unfinished[@]}): ${unfinished[*]:-none}" \
        "Finalize only (${#finalizeOnly[@]}): ${finalizeOnly[*]:-none}"

    validate_core_budget || return 1
    if ! is_true "$coreScreening"; then
        set_core_count "$processors"
    fi

    if [ ${#unfinished[@]} -gt 0 ]; then
        if ! run_rerun "${unfinished[@]}"; then
            history_log "Resume failed" "Cases: ${unfinished[*]}"
            handle_failed_run
            return 1
        fi
    fi

    ui_section "Database"
    finalize_database
    rm -f "$SCRIPT_BACKUP"

    history_log "Resume completed" \
        "Cases rerun: ${unfinished[*]:-none}" \
        "Finalized only: ${finalizeOnly[*]:-none}"
    ui_ok "Resume complete"
    return 0
}
