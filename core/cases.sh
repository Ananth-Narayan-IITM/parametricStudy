#!/bin/bash

# --------------------------------------------------
# Case generation
#
# This module only builds the case matrix.  The cases
# are executed later by the parallel scheduler.
# --------------------------------------------------

declare -A CASE_SEEN=()

register_case() {

    local -a current_values=("$@")
    local details=""
    local key
    local i

    if [ "${#current_values[@]}" -ne "${#paramNames[@]}" ]; then
        ui_error "Parameter count mismatch: got ${#current_values[@]}, expected ${#paramNames[@]}"
        exit 1
    fi

    # Hysteresis paths legitimately revisit the same parameter values,
    # so duplicate detection is disabled in chained mode (and for the copies
    # of a load calibration).
    if [ -z "${PARAMETRIC_CALIB_COPY:-}" ] && ! is_true "$continueFromPrevious"; then
        key="${current_values[*]}"
        if [ -n "${CASE_SEEN[$key]+x}" ]; then
            ui_warn "Skipping duplicate case: $key"
            return
        fi
        CASE_SEEN[$key]=1
    fi

    # PARAMETRIC_ONLY_VALUES: register just this combination (calibration runs)
    if [ -z "${PARAMETRIC_CALIB_COPY:-}" ] && [ -n "${PARAMETRIC_ONLY_VALUES:-}" ] && [ "${current_values[*]}" != "$PARAMETRIC_ONLY_VALUES" ]; then
        return
    fi

    # Combinations the user chose to skip (repeats of existing cases) get no
    # number, so the remaining cases are numbered without gaps.
    if [ -n "${PARAMETRIC_SKIP_FILE:-}" ] && [ -f "$PARAMETRIC_SKIP_FILE" ] && \
       grep -qxF -- "${current_values[*]}" "$PARAMETRIC_SKIP_FILE"; then
        ui_info "Skipping (repeat of an existing case, decided by the user): ${current_values[*]}"
        return
    fi

    ((caseCounter++))
    caseName="${prefix}${caseCounter}"

    for ((i=0;i<${#paramNames[@]};i++)); do
        details+="${paramNames[$i]}=${current_values[$i]}  "
    done

    ui_case "$caseName" "$details"

    CASE_NAMES+=("$caseName")
    CASE_VALUES+=("${current_values[*]}")
}

generate_cases() {

    CASE_NAMES=()
    CASE_VALUES=()
    CASE_SEEN=()

    # PARAMETRIC_CALIB_PLAN ("tag:copies*values|tag:copies*values"): a load calibration
    # runs several copies of the same case at once
    if [ -n "${PARAMETRIC_CALIB_PLAN:-}" ]; then
        local entry rest copies vals c
        local -a entries=() va=()
        IFS='|' read -r -a entries <<< "$PARAMETRIC_CALIB_PLAN"
        for entry in "${entries[@]}"; do
            [ "${entry%%:*}" == "${PARAMETRIC_TAG:-}" ] || continue
            rest=${entry#*:}
            copies=${rest%%\**}
            vals=${rest#*\*}
            read -r -a va <<< "$vals"
            for ((c=0;c<copies;c++)); do
                PARAMETRIC_CALIB_COPY=1 register_case "${va[@]}"
            done
        done
        if [ -z "${PARAMETRIC_GEN_DRY:-}" ]; then
            write_case_matrix || {
                ui_error "Failed to write paramDatabase/caseMatrix.csv"
                exit 1
            }
        fi
        return 0
    fi

    if foamDictionary "$PARAM_DICT" -entry sets >/dev/null 2>&1; then

        ui_info "Mode: user-defined sets"

        comboRaw=$(foamDictionary "$PARAM_DICT" -entry sets -value)
        mapfile -t combos < <(echo "$comboRaw" | grep -oE '\([^)]*\)')

        for combo in "${combos[@]}"; do

            values=$(echo "$combo" | tr -d '()')
            read -r -a valArray <<< "$values"

            register_case "${valArray[@]}"
        done

    else

        ui_info "Mode: full Cartesian combinations"

        declare -A paramValues

        for p in "${paramNames[@]}"; do
            raw=$(foamDictionary system/paramDict -entry "$p" -value)
            clean=$(echo "$raw" | tr -d '();')
            paramValues[$p]="$clean"
        done

        generate_cartesian 0
    fi

    # PARAMETRIC_GEN_DRY: only list the cases (used to look for repeats first)
    if [ -z "${PARAMETRIC_GEN_DRY:-}" ]; then
        write_case_matrix || {
            ui_error "Failed to write paramDatabase/caseMatrix.csv"
            exit 1
        }
    fi
}

generate_cartesian() {

    local depth=$1
    shift
    local current_values=("$@")

    if [ "$depth" -eq "${#paramNames[@]}" ]; then

        register_case "${current_values[@]}"
        return
    fi

    local param="${paramNames[$depth]}"
    local val

    for val in ${paramValues[$param]}; do
        generate_cartesian $((depth+1)) "${current_values[@]}" "$val"
    done
}
