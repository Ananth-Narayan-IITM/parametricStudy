#!/bin/bash

# --------------------------------------------------
# CPU capacity detection
#
# Physical cores are what matter for memory-bound solvers.  The probe is
# deliberately dependency-free and is also sent to SSH nodes, so the same
# parser is used for the local node and for remote workers.
# --------------------------------------------------
parametric_cores_script() {
    cat <<'EOS'
LANG=C; LC_ALL=C; export LANG LC_ALL
if command -v lscpu >/dev/null 2>&1; then
    if lscpu -p=CPU,CORE,SOCKET,ONLINE >/dev/null 2>&1; then
        lscpu -p=CPU,CORE,SOCKET,ONLINE 2>/dev/null | sed 's/^/LSCPU /'
    else
        lscpu -p 2>/dev/null | awk -F, '!/^#/{print $1","$2","$3",Y"}' | sed 's/^/LSCPU /'
    fi
fi
awk '/^Cpus_allowed_list:/{print "AFFINITY "$2}' /proc/self/status 2>/dev/null
n=$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 1)
echo "LOGICAL $n"
if [ -r /sys/fs/cgroup/cpu.max ]; then
    echo "CGROUP2 $(cat /sys/fs/cgroup/cpu.max 2>/dev/null)"
fi
if [ -r /sys/fs/cgroup/cpu/cpu.cfs_quota_us ]; then
    echo "CGROUP1 $(cat /sys/fs/cgroup/cpu/cpu.cfs_quota_us 2>/dev/null) $(cat /sys/fs/cgroup/cpu/cpu.cfs_period_us 2>/dev/null)"
fi
EOS
}

# Parse the probe output.  Prints: effective physical sockets cores_per_socket logical
parametric_parse_cores() {
    local out=$1
    local lscpu_data affinity logical quota cores period
    local physical="" sockets="" cores_per_socket=1
    local quota_cores="" effective

    lscpu_data=$(printf '%s
' "$out" | sed -n 's/^LSCPU //p')
    affinity=$(printf '%s
' "$out" | sed -n 's/^AFFINITY //p' | head -1)
    logical=$(printf '%s
' "$out" | sed -n 's/^LOGICAL //p' | head -1)
    [[ "$logical" =~ ^[0-9]+$ ]] && [ "$logical" -ge 1 ] || logical=1

    if [ -n "$lscpu_data" ]; then
        read -r physical sockets < <(
            printf '%s
' "$lscpu_data" | awk -F, -v allow="$affinity" '
                BEGIN {
                    if (allow != "") {
                        n = split(allow, a, ",")
                        for (i = 1; i <= n; i++) {
                            if (a[i] ~ /-/) {
                                split(a[i], r, "-")
                                for (c = r[1] + 0; c <= r[2] + 0; c++) ok[c] = 1
                            } else {
                                ok[a[i]] = 1
                            }
                        }
                    }
                }
                !/^#/ && $4 == "Y" && (allow == "" || ($1 in ok)) {
                    key = $3 ":" $2
                    if (!(key in seen)) { seen[key] = 1; phys++ }
                    if (!($3 in sock)) { sock[$3] = 1 }
                }
                END { print phys + 0, length(sock) + 0 }
            '
        )
    fi

    if ! [[ "$physical" =~ ^[0-9]+$ ]] || [ "$physical" -lt 1 ]; then
        physical=$(awk -F: '
            /^physical id/ { gsub(/[ 	]/, "", $2); pid = $2 }
            /^core id/     { gsub(/[ 	]/, "", $2); print pid ":" $2 }
        ' /proc/cpuinfo 2>/dev/null | sort -u | wc -l | tr -d ' ')
        sockets=$(awk -F: '
            /^physical id/ { gsub(/[ 	]/, "", $2); print $2 }
        ' /proc/cpuinfo 2>/dev/null | sort -u | wc -l | tr -d ' ')
    fi
    [[ "$physical" =~ ^[0-9]+$ ]] && [ "$physical" -ge 1 ] || physical=$logical
    [[ "$sockets" =~ ^[0-9]+$ ]] && [ "$sockets" -ge 1 ] || sockets=1
    cores_per_socket=$((physical / sockets))
    [ "$cores_per_socket" -ge 1 ] || cores_per_socket=1

    # Container quota
    quota=$(printf '%s
' "$out" | sed -n 's/^CGROUP2 //p' | head -1)
    if [ -n "$quota" ]; then
        read -r cores period <<< "$quota"
        if [[ "$cores" =~ ^[0-9]+$ ]] && [[ "$period" =~ ^[0-9]+$ ]] && [ "$period" -gt 0 ]; then
            quota_cores=$((cores / period))
        fi
    else
        quota=$(printf '%s
' "$out" | sed -n 's/^CGROUP1 //p' | head -1)
        if [ -n "$quota" ]; then
            read -r cores period <<< "$quota"
            if [[ "$cores" =~ ^[0-9]+$ ]] && [ "$cores" -gt 0 ] &&                [[ "$period" =~ ^[0-9]+$ ]] && [ "$period" -gt 0 ]; then
                quota_cores=$((cores / period))
            fi
        fi
    fi

    effective=$physical
    if [ -n "$quota_cores" ] && [ "$quota_cores" -gt 0 ] && [ "$quota_cores" -lt "$effective" ]; then
        effective=$quota_cores
    fi

    printf '%s %s %s %s %s\n' "$effective" "$physical" "$sockets" "$cores_per_socket" "$logical"
}

parametric_detect_cores() {
    local out
    out=$(parametric_cores_script | sh -s 2>/dev/null)
    parametric_parse_cores "$out"
}

# Read utilizationTarget from the main paramDict (0 < value <= 1).
parametric_read_utilization() {
    local value
    value=$(foamDictionary "$CASE_DIR/system/paramDict" -entry utilizationTarget -value 2>/dev/null | tr -d '"[:space:]')
    if [ -z "$value" ]; then
        printf '0.9'
        return 0
    fi
    if awk -v v="$value" 'BEGIN{ exit !(v > 0 && v <= 1) }'; then
        printf '%s' "$value"
    else
        printf '0.9'
    fi
}

parametric_safe_ranks() {
    local cores=$1
    local target=$2
    awk -v c="$cores" -v t="$target" 'BEGIN {
        s = int(c * t)
        if (s < 1) s = 1
        print s
    }'
}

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

history_file() {
    printf '%s/parametricHistory.txt' "${PARAMETRIC_HISTORY_ROOT:-$CASE_DIR}"
}

history_header() {
    printf 'Parametric Study History\n'
    printf 'Case directory: %s\n' "${PARAMETRIC_HISTORY_ROOT:-$CASE_DIR}"
    printf '======================================================================\n'
}

history_md_entries() {
    local old=$1
    local line title stamp action entry=""
    local -a entries=()

    [ -f "$old" ] || return 0

    while IFS= read -r line; do
        case "$line" in
            '## '*)
                if [ -n "$entry" ]; then
                    entries+=("$entry")
                fi
                title=${line#'## '}
                if [[ "$title" == *' — '* ]]; then
                    stamp=${title%% — *}
                    action=${title#* — }
                else
                    stamp=""
                    action=$title
                fi
                entry=""
                [ -n "$stamp" ] && entry+="$stamp"$'\n'
                entry+="$action"$'\n'
                ;;
            '- '*)
                [ -n "$entry" ] && entry+="  ${line#'- '}"$'\n'
                ;;
        esac
    done < "$old"
    [ -n "$entry" ] && entries+=("$entry")

    local i
    for ((i=${#entries[@]}-1;i>=0;i--)); do
        printf '%s' "${entries[$i]}"
        printf '%s\n' '----------------------------------------------------------------------'
    done
}

history_init() {
    local file old tmp
    file=$(history_file)
    old="${file%.txt}.md"

    if [ -s "$old" ]; then
        tmp="${file}.migrate.$$"
        if [ -s "$file" ]; then
            {
                cat "$file"
                printf '\n'
                history_md_entries "$old"
            } > "$tmp" 2>/dev/null || { rm -f "$tmp"; return 1; }
        else
            {
                history_header
                printf '\n'
                history_md_entries "$old"
            } > "$tmp" 2>/dev/null || { rm -f "$tmp"; return 1; }
        fi
        mv "$tmp" "$file" 2>/dev/null || { rm -f "$tmp"; return 1; }
        rm -f "$old"
    fi

    [ -s "$file" ] && return 0

    mkdir -p "$(dirname "$file")" 2>/dev/null || return 1
    history_header > "$file" 2>/dev/null || return 1
    return 0
}

history_actor() {
    local user host

    user=${PARAMETRIC_HOST_USER:-$(id -un 2>/dev/null || printf '%s' "${USER:-unknown}")}
    host=${PARAMETRIC_HOST_NODE:-$(hostname 2>/dev/null || printf 'local')}
    printf '%s@%s' "$user" "$host"
}

# Write one entry at the top of parametricHistory.txt.
#
#   history_log "Title" "Key: value" "Key: value" ...
#
# Every entry also records who ran it and the command line as typed, unless
# the caller sets HISTORY_NO_CONTEXT=1 (used for worker processes).
history_log() {
    local title=$1
    shift
    local file stamp item tz tmp line

    file=$(history_file)
    history_init || {
        if [ "${HISTORY_WARNED:-0}" -eq 0 ]; then
            ui_warn "Could not create history file: $file"
            HISTORY_WARNED=1
        fi
        return 0
    }

    tz="${LOG_TIMEZONE:-}"
    if [ -z "$tz" ]; then
        tz=$(foamDictionary "${PARAMETRIC_HISTORY_ROOT:-$CASE_DIR}/system/paramDict" \
            -entry logTimeZone -value 2>/dev/null | tr -d '"[:space:]')
        tz="${tz:-${TZ:-Asia/Kolkata}}"
    fi

    stamp=$(TZ="$tz" date '+%Y-%m-%d %H:%M:%S %Z' 2>/dev/null)
    [ -n "$stamp" ] || stamp=$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)

    tmp="${file}.tmp.$$"
    {
        history_header
        printf '\n%s\n%s\n' "$stamp" "$title"
        if [ "${HISTORY_NO_CONTEXT:-0}" -ne 1 ]; then
            printf '  By: %s\n' "$(history_actor)"
            [ -n "${PARAMETRIC_CMDLINE:-}" ] && printf '  Command: %s\n' "$PARAMETRIC_CMDLINE"
        fi
        for item in "$@"; do
            [ -n "$item" ] || continue
            # Multi-line items (lists of cases) keep one indent per line.
            while IFS= read -r line; do
                printf '  %s\n' "$line"
            done <<< "$item"
        done
        printf '%s\n' '----------------------------------------------------------------------'
        if [ -s "$file" ]; then
            tail -n +4 "$file"
        fi
    } > "$tmp" 2>/dev/null && mv "$tmp" "$file" 2>/dev/null || {
        rm -f "$tmp"
        if [ "${HISTORY_WARNED:-0}" -eq 0 ]; then
            ui_warn "Could not write history file: $file"
            HISTORY_WARNED=1
        fi
        return 1
    }

    return 0
}

# Show the newest N entries (-H / --history).
history_show() {
    local count=${1:-10}
    local file total

    file=$(history_file)
    if [ ! -s "$file" ]; then
        ui_info "No history yet: $file"
        return 0
    fi

    total=$(grep -c '^----------------------------------------------------------------------$' "$file")

    awk -v n="$count" '
        { print }
        /^----------------------------------------------------------------------$/ { c++; if (c >= n) exit }
    ' "$file"

    if [ "$total" -gt "$count" ]; then
        ui_info "Showing the newest $count of $total entries; full file: $file"
    fi
}

history_metadata_bullets() {
    local dict tag comment note

    dict="${PARAMETRIC_HISTORY_ROOT:-$CASE_DIR}/system/paramDict"
    [ -f "$dict" ] || dict="$CASE_DIR/system/paramDict"
    [ -f "$dict" ] || return 0

    tag=$(foamDictionary "$dict" -entry runTag -value 2>/dev/null | tr -d '"')
    comment=$(foamDictionary "$dict" -entry runComment -value 2>/dev/null | tr -d '"')
    note=$(foamDictionary "$dict" -entry authorNote -value 2>/dev/null | tr -d '"')

    [ -n "$tag" ] && printf 'Run tag: %s\n' "$tag"
    [ -n "$comment" ] && printf 'Comment: %s\n' "$comment"
    [ -n "$note" ] && printf 'Note: %s\n' "$note"
}

delete_backup_dirs() {
    local dir=$1

    if ! ls -d "$dir"/\[backup*\]* >/dev/null 2>&1; then
        return 0
    fi

    # The caller has already confirmed the delete operation.  Keeping the
    # backup prompt here would ask twice for the same --delete run.
    rm -rf "$dir"/\[backup*\]*
    ui_info "Removed backup folders"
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
            if ! confirm_delete "Delete previous results (parametricStudy, paramDatabase, coreScalingLogs, backups, and temporary work/log/status folders)?" "$(basename "$CASE_DIR")"; then
                ui_info "Aborted"
                return 1
            fi
            ui_info "Deleting previous results"
            rm -rf "$dbDir" "$studyDir" "$coreScaleDir"
            delete_backup_dirs "$CASE_DIR"
            mapfile -t histMeta < <(history_metadata_bullets)
            history_log "Previous results deleted" \
                "Mode: --delete" \
                "Removed: parametricStudy, paramDatabase, coreScalingLogs, backups" \
                "${histMeta[@]}"
            ;;

        --append)
            ui_info "Appending to existing data"
            mapfile -t histMeta < <(history_metadata_bullets)
            history_log "Appending to existing results" \
                "Mode: --append" \
                "${histMeta[@]}"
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

            mapfile -t histMeta < <(history_metadata_bullets)
            history_log "Previous results backed up" \
                "Mode: --backup" \
                "Backups: [backupN]parametricStudy, [backupN]paramDatabase" \
                "${histMeta[@]}"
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

# Size of a folder as "29 MB" (KB below 1 MB, GB with one decimal from 1 GB).
fmt_dir_size() {
    local kb
    kb=$(du -sk "$1" 2>/dev/null | awk '{print $1}')
    [[ "$kb" =~ ^[0-9]+$ ]] || { printf '?'; return 0; }
    awk -v k="$kb" 'BEGIN {
        if (k < 1024) printf "%d KB", k
        else if (k < 1048576) printf "%d MB", k / 1024 + 0.5
        else printf "%.1f GB", k / 1048576
    }'
}
