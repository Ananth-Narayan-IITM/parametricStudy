#!/bin/bash

# Return a TZ value that works even when the zoneinfo database is missing
# (common in slim containers).  Zone names are preferred; known zones fall
# back to a fixed POSIX offset.
parametric_resolve_timezone() {
    local tz=${1:-Asia/Kolkata}

    [ -n "$tz" ] || tz=Asia/Kolkata

    if [ -e "/usr/share/zoneinfo/$tz" ]; then
        printf '%s' "$tz"
        return 0
    fi

    case "$tz" in
        Asia/Kolkata|Asia/Calcutta) printf 'IST-5:30' ;;
        Asia/Dubai)                 printf '<+04>-4' ;;
        UTC|Etc/UTC|GMT|Etc/GMT)    printf 'UTC0' ;;
        [+-][0-9][0-9]:[0-9][0-9])
            if [ "${tz:0:1}" == "+" ]; then
                printf 'UTC-%s:%s' "${tz:1:2}" "${tz:4:2}"
            else
                printf 'UTC+%s:%s' "${tz:1:2}" "${tz:4:2}"
            fi
            ;;
        *) printf '%s' "$tz" ;;
    esac
}

is_true() {
    case "${1,,}" in
        true|1|yes|on)
            return 0
            ;;
    esac
    return 1
}

# Reflink copies are copy-on-write: fast and space-efficient on
# filesystems that support them, with a normal copy as fallback.
if cp --help 2>&1 | grep -q -- '--reflink'; then
    COPY_REFLINK=1
else
    COPY_REFLINK=0
fi

copy_item() {
    if [ "$COPY_REFLINK" -eq 1 ]; then
        cp -a --reflink=auto "$1" "$2"
    else
        cp -a "$1" "$2"
    fi
}

# Human-readable scheduler node name.  Inside a container, hostname is a
# random container ID, so prefer the host identity passed by the wrapper.
kill_process_tree() {
    local pid=$1
    local sig=${2:-TERM}
    local child

    [ -n "$pid" ] || return 0

    for child in $(pgrep -P "$pid" 2>/dev/null); do
        kill_process_tree "$child" "$sig"
    done
    kill -"$sig" "$pid" 2>/dev/null || true
}

parametric_node_label() {
    local label=${PARAMETRIC_NODE_ALIAS:-${SUITE_LOCAL_NODE:-${PARAMETRIC_HOST_NODE:-${PARAMETRIC_NODE:-}}}}

    if [ -z "$label" ]; then
        if [ -n "${PARAMETRIC_HOST_USER:-}" ] && \
           { [ -f /.dockerenv ] || [ -n "${container:-}" ]; }; then
            label=$PARAMETRIC_HOST_USER
        else
            label=$(hostname 2>/dev/null || printf 'local')
        fi
    fi

    printf '%s' "$label"
}

delete_backup_dirs() {
    local dir=$1
    local answer=y

    if ! ls -d "$dir"/\[backup*\]* >/dev/null 2>&1; then
        return 0
    fi

    if [ -t 0 ]; then
        read -r -p "Delete backup folders under $dir? [Y/n]: " answer
    fi

    case "$answer" in
        n|N|no|NO)
            ui_info "Kept backup folders"
            ;;
        *)
            rm -rf "$dir"/\[backup*\]*
            ui_info "Removed backup folders"
            ;;
    esac
}

handle_existing_data() {

    dbDir="$CASE_DIR/paramDatabase"
    studyDir="$CASE_DIR/parametricStudy"
    coreScaleDir="$CASE_DIR/coreScalingLogs"

    if [ ! -d "$dbDir" ] && [ ! -d "$studyDir" ] && [ ! -d "$coreScaleDir" ]; then
        return
    fi

    ui_info "Existing parametric folders detected"

    case "$MODE" in
        --delete)
            ui_info "Deleting previous results"
            rm -rf "$dbDir" "$studyDir" "$coreScaleDir"
            delete_backup_dirs "$CASE_DIR"
            ;;

        --append)
            ui_info "Appending to existing data"
            ;;

        --backup)
            ui_info "Creating automatic backup"

            backup_folder() {

                folder=$1
                [ ! -d "$folder" ] && return

                n=1
                while true; do
                    backupName="$CASE_DIR/[backup${n}]$(basename "$folder")"
                    if [ ! -d "$backupName" ]; then
                        mv "$folder" "$backupName"
                        ui_info "$(basename "$folder") -> $(basename "$backupName")"
                        break
                    fi
                    ((n++))
                done
            }

            backup_folder "$dbDir"
            backup_folder "$studyDir"
            ;;

        *)
            ui_error "Unknown mode: $MODE"
            echo "Valid modes:" >&2
            echo "  --delete" >&2
            echo "  --append" >&2
            echo "  --backup" >&2
            exit 1
            ;;
    esac

}

detect_append_index() {

    startIndex=1

    # Suite mode supplies one global start index across all tags.
    if [ -n "${PARAMETRIC_START_INDEX:-}" ]; then
        if ! [[ "$PARAMETRIC_START_INDEX" =~ ^[0-9]+$ ]]; then
            ui_error "Invalid PARAMETRIC_START_INDEX: $PARAMETRIC_START_INDEX"
            return 1
        fi
        startIndex=$PARAMETRIC_START_INDEX
        caseCounter=$((startIndex - 1))
        ui_info "Using global start index: $startIndex"
        return 0
    fi

    if [ "$MODE" == "--append" ]; then

        studyDir="parametricStudy"

        ui_debug "Checking existing cases in: $studyDir"
        ui_debug "Using prefix: $prefix"

        if [ -d "$studyDir" ]; then

            maxIndex=$(ls "$studyDir" 2>/dev/null | \
                grep -E "^${prefix}[0-9]+$" | \
                sed "s/^${prefix}//" | \
                sort -n | tail -1)

            ui_debug "maxIndex found: ${maxIndex:-none}"

            if [ -n "$maxIndex" ]; then
                startIndex=$((maxIndex + 1))
                ui_info "Append mode: continuing from case $startIndex"
            else
                ui_info "No previous cases found for prefix"
            fi
        fi
    fi

    caseCounter=$((startIndex - 1))
}

set_core_count() {

    core=$1

    if [ -z "$core" ]; then
        ui_error "set_core_count called with empty value"
        exit 1
    fi

    if ! [[ "$core" =~ ^[0-9]+$ ]]; then
        ui_error "Invalid core count: $core"
        exit 1
    fi

    if [ "$core" -eq 1 ]; then
        ui_info "Running in SERIAL mode"
        export RUN_PARALLEL=0
        export NP=1
    else
        ui_info "Running in PARALLEL with $core cores"
        export RUN_PARALLEL=1
        export NP="$core"
    fi
}
