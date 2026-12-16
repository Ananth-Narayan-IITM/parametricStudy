#!/bin/bash

# --------------------------------------------------
# Tagged studies / suite controller
#
# Results stay inside tags/<tag>/ unless tagMerge is enabled
# or --merge-tags is used.  Cases from all selected tags share
# one global queue and one global case-number sequence.
# --------------------------------------------------

SUITE_ROOT="$CASE_DIR/parametricSuite"

suite_root() {
    printf '%s' "$SUITE_ROOT"
}

suite_is_enabled() {
    local value
    value=$(foamDictionary "$CASE_DIR/system/paramDict" -entry tag -value 2>/dev/null | tr -d '"[:space:]')
    case "${value,,}" in
        true|1|yes|on) return 0 ;;
        *)             return 1 ;;
    esac
}

suite_engine() {
    printf '%s/../allParametric' "$PARAMETRIC_CORE_DIR"
}

suite_tag_value() {
    local tag=$1
    local key=$2
    foamDictionary "$CASE_DIR/tags/$tag/system/paramDict" -entry "$key" -value 2>/dev/null | tr -d '"'
}

suite_tag_metadata_bullets() {
    local tag=$1
    local tagRunTag tagComment tagNote

    tagRunTag=$(suite_tag_value "$tag" runTag)
    tagComment=$(suite_tag_value "$tag" runComment)
    tagNote=$(suite_tag_value "$tag" authorNote)

    [ -n "$tagRunTag" ] && printf 'Run tag: %s\n' "$tagRunTag"
    [ -n "$tagComment" ] && printf 'Comment: %s\n' "$tagComment"
    [ -n "$tagNote" ] && printf 'Note: %s\n' "$tagNote"
}

suite_main_value() {
    local key=$1
    foamDictionary "$CASE_DIR/system/paramDict" -entry "$key" -value 2>/dev/null | tr -d '"'
}

suite_tag_metadata_value() {
    local tag=$1
    local key=$2
    local value

    value=$(suite_tag_value "$tag" "$key" | tr -d '"')
    [ -n "$value" ] || value=$(suite_main_value "$key")
    suite_clean_value "$value"
}

suite_case_metadata_value() {
    local tag=$1
    local caseName=$2
    local key=$3
    local dict value

    dict="$CASE_DIR/tags/$tag/parametricStudy/$caseName/system/paramDict"
    [ -f "$dict" ] || dict="$CASE_DIR/parametricStudy/$caseName/system/paramDict"

    value=""
    [ -f "$dict" ] && value=$(foamDictionary "$dict" -entry "$key" -value 2>/dev/null | tr -d '"')
    [ -n "$value" ] || value=$(suite_tag_metadata_value "$tag" "$key")
    printf '%s' "$value"
}

suite_clean_value() {
    local value=$1

    value=$(printf '%s' "$value" | sed 's/[[:space:]]*\/[[:space:]]*/\//g')
    if [[ "$value" == \(*\) ]]; then
        value=$(printf '%s' "$value" | sed -E 's/^\([[:space:]]*/(/; s/[[:space:]]*\)$/)/; s/[[:space:]]+/ /g')
    fi
    printf '%s' "$value"
}

suite_dict_value() {
    local dict=$1
    local key=$2
    local value

    value=$(foamDictionary "$dict" -entry "$key" -value 2>/dev/null | tr -d '"')
    suite_clean_value "$value"
}

suite_print_dict_details() {
    local dict=$1
    local key value
    local -A labels=(
        [solver]="Solver"
        [studyType]="Study type"
        [prefix]="Prefix"
        [processors]="Processors"
        [parameters]="Parameters"
        [meshParameters]="Mesh params"
        [geoParameters]="Geo params"
        [runTag]="Run tag"
        [runComment]="Comment"
        [authorNote]="Note"
        [tag]="Tagged suite"
        [tagCases]="Tag cases"
        [tagMerge]="Tag merge"
        [distributed]="Distributed"
        [nodesFile]="Nodes file"
        [tagNodesFile]="Tag nodes file"
        [tagAffinityFallback]="Affinity fallback"
        [availableCores]="Available cores"
        [maxConcurrentCases]="Concurrent cases"
        [utilizationTarget]="Utilization"
        [continueFromPrevious]="Continue previous"
        [storeAllTime]="Store all time"
        [logTimeZone]="Log time zone"
        [coreScreening]="Core screening"
        [coreList]="Core list"
        [coreEffMin]="Core efficiency"
        [optimalCore]="Optimal core"
        [nodeLoadGuard]="Load guard"
        [nodeLoadMargin]="Load margin"
        [nodeLoadInterval]="Load interval"
        [capacityWaitReport]="Capacity report"
        [workerRuntime]="Worker runtime"
        [containerImage]="Container image"
        [containerUser]="Container user"
        [containerSource]="Container source"
        [containerMount]="Container mount"
        [containerEnvScript]="Container env"
        [containerGroup]="Container group"
        [containerShmSize]="Container shm"
        [containerAllmake]="Allmake"
        [containerAllmakeLocal]="Allmake local"
        [containerAllmakeTimeout]="Allmake timeout"
        [containerKeepOnFailure]="Keep on failure"
        [meshFile]="Mesh file"
        [meshOut]="Mesh output"
        [runUser]="Run user"
        [nodeIp]="Node IP"
        [sshIp]="SSH IP"
        [identitySource]="Identity source"
        [node]="Node"
    )
    local -a order=(
        solver studyType prefix processors parameters geoParameters meshParameters
        runTag runComment authorNote
        tag tagCases tagMerge
        distributed nodesFile tagNodesFile tagAffinityFallback
        availableCores maxConcurrentCases utilizationTarget
        continueFromPrevious storeAllTime logTimeZone
        coreScreening coreList coreEffMin optimalCore
        nodeLoadGuard nodeLoadMargin nodeLoadInterval capacityWaitReport
        workerRuntime containerImage containerUser containerSource
        containerMount containerEnvScript containerGroup containerShmSize
        containerAllmake containerAllmakeLocal containerAllmakeTimeout
        containerKeepOnFailure
        meshFile meshOut
        runUser nodeIp sshIp identitySource node
    )

    for key in "${order[@]}"; do
        value=$(suite_dict_value "$dict" "$key")
        [ -z "$value" ] && continue
        printf '%s\t%s\n' "${labels[$key]:-$key}" "$value"
    done | ui_columns2
}

suite_all_tag_dirs() {
    local dir

    shopt -s nullglob
    for dir in "$CASE_DIR"/tags/*; do
        [ -d "$dir" ] || continue
        printf '%s\n' "${dir##*/}"
    done
    shopt -u nullglob
}

suite_all_tags_for_metadata() {
    local tag
    local -A seen=()

    for tag in "${SUITE_TAGS[@]}"; do
        [ -n "${seen[$tag]:-}" ] && continue
        seen[$tag]=1
        printf '%s\n' "$tag"
    done

    while IFS= read -r tag; do
        [ -n "${seen[$tag]:-}" ] && continue
        seen[$tag]=1
        printf '%s\n' "$tag"
    done < <(suite_all_tag_dirs | sort)
}

suite_print_tag_table() {
    local tag inList cases done failed state runTag comment note
    local key value dict
    local -a metadataTags=()

    mapfile -t metadataTags < <(suite_all_tags_for_metadata)

    ui_section "All tags"
    {
        printf 'Tag\tListed\tCases\tDone\tFail\tStatus\tRun tag\tComment\tNote\n'

        for tag in "${metadataTags[@]}"; do
            inList="no"
            suite_tag_in_list "$tag" "${SUITE_TAGS[@]}" && inList="yes"

            cases="-"
            done="-"
            failed="-"
            state="-"

            if [ -f "$SUITE_ROOT/tags/$tag.status" ]; then
                while IFS='=' read -r key value; do
                    case "$key" in
                        cases) cases=$value ;;
                        done) done=$value ;;
                        failed) failed=$value ;;
                        state) state=$value ;;
                    esac
                done < "$SUITE_ROOT/tags/$tag.status"
            elif [ -f "$CASE_DIR/tags/$tag/paramDatabase/paramTable.csv" ]; then
                cases=$(( $(wc -l < "$CASE_DIR/tags/$tag/paramDatabase/paramTable.csv") - 1 ))
                done=$(awk -F, '
                    NR==1 { for (i=1;i<=NF;i++) if ($i=="status") s=i; next }
                    s && $s=="DONE" { n++ }
                    END { print n+0 }
                ' "$CASE_DIR/tags/$tag/paramDatabase/paramTable.csv")
                failed=$(awk -F, '
                    NR==1 { for (i=1;i<=NF;i++) if ($i=="status") s=i; next }
                    s && $s=="FAILED" { n++ }
                    END { print n+0 }
                ' "$CASE_DIR/tags/$tag/paramDatabase/paramTable.csv")
                if [ "$cases" -eq 0 ]; then
                    state="EMPTY"
                elif [ "$failed" -gt 0 ] && [ "$done" -eq 0 ]; then
                    state="FAILED"
                elif [ "$failed" -gt 0 ]; then
                    state="PARTIAL"
                elif [ "$done" -eq "$cases" ]; then
                    state="DONE"
                else
                    state="INCOMPLETE"
                fi
            fi

            dict="$CASE_DIR/tags/$tag/system/paramDict"
            if [ ! -f "$dict" ]; then
                runTag="-"
                comment="Missing: tags/$tag/system/paramDict"
                note="-"
            else
                runTag=$(suite_dict_simple "$dict" runTag)
                comment=$(suite_dict_simple "$dict" runComment)
                note=$(suite_dict_simple "$dict" authorNote)
            fi

            printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
                "$tag" "$inList" "$cases" "$done" "$failed" "$state" \
                "$runTag" "$comment" "$note"
        done
    } | ui_table "12,6,5,4,4,10,14,22,0" | ui_paint
}
suite_print_run_metadata() {
    ui_section "Main metadata"
    ui_kv "Case directory" "$CASE_DIR"
    ui_kv "ParamDict" "$CASE_DIR/system/paramDict"
    ui_kv "History" "$(history_file)"
    suite_print_dict_details "$CASE_DIR/system/paramDict"

    if [ -f "$SUITE_ROOT/summary.csv" ]; then
        ui_section "Suite summary"
        suite_print_summary_rows
    fi

    suite_print_tag_table
    suite_print_case_groups
}

suite_metadata_command() {
    # Read-only: metadata comes from the paramDict files, so no suite lock or
    # parametricSuite folder is needed.  Do not validate tag directories here:
    # the report should still show missing or unlisted tags.
    suite_read_tag_cases_all
    suite_resolve_prefix || SUITE_PREFIX=$(suite_main_value prefix)
    suite_print_run_metadata
    return 0
}

show_run_metadata_main() {
    local total done failed

    ui_section "Main metadata"
    ui_kv "Case directory" "$CASE_DIR"
    ui_kv "ParamDict" "$CASE_DIR/system/paramDict"
    ui_kv "History" "$(history_file)"
    suite_print_dict_details "$CASE_DIR/system/paramDict"

    if [ -f "$CASE_DIR/paramDatabase/paramTable.csv" ]; then
        total=$(( $(wc -l < "$CASE_DIR/paramDatabase/paramTable.csv") - 1 ))
        done=$(awk -F, '
            NR==1 { for (i=1;i<=NF;i++) if ($i=="status") s=i; next }
            s && $s=="DONE" { n++ }
            END { print n+0 }
        ' "$CASE_DIR/paramDatabase/paramTable.csv")
        failed=$(awk -F, '
            NR==1 { for (i=1;i<=NF;i++) if ($i=="status") s=i; next }
            s && $s=="FAILED" { n++ }
            END { print n+0 }
        ' "$CASE_DIR/paramDatabase/paramTable.csv")
        ui_section "Case summary"
        ui_kv "Cases" "$total"
        ui_kv "Done" "$done"
        ui_kv "Failed" "$failed"
    fi
}

suite_tag_prefix() {
    suite_tag_value "$1" prefix
}

suite_tag_processors() {
    suite_tag_value "$1" processors
}

suite_tag_true() {
    local value
    value=$(suite_tag_value "$1" "$2" | tr -d '[:space:]')
    case "${value,,}" in
        true|1|yes|on) return 0 ;;
        *)             return 1 ;;
    esac
}

suite_lock() {
    mkdir -p "$SUITE_ROOT" || return 1

    if ! command -v flock >/dev/null 2>&1; then
        ui_error "flock is required for suite locking"
        return 1
    fi

    exec 9>"$SUITE_ROOT/suite.lock" || return 1

    # A master that was just killed may leave a short-lived child (a poll
    # sleep, an ssh call) that still holds the lock for a moment.
    local try
    for try in 1 2 3; do
        flock -n 9 && break
        [ "$try" -lt 3 ] && sleep 1 9>&-
    done
    if ! flock -n 9; then
        ui_error "Another suite operation is running"
        ui_kv "Lock" "$SUITE_ROOT/suite.lock"
        return 1
    fi

    suite_recover_renumber_journal
    return 0
}

suite_unlock() {
    flock -u 9 2>/dev/null || true
    exec 9>&- 2>/dev/null || true
}

suite_merge_enabled() {
    local value
    value=$(foamDictionary "$CASE_DIR/system/paramDict" -entry tagMerge -value 2>/dev/null | tr -d '"[:space:]')
    case "${value,,}" in
        true|1|yes|on) return 0 ;;
        *)             return 1 ;;
    esac
}

suite_read_tag_cases_all() {
    local raw tag

    SUITE_TAGS=()

    raw=$(foamDictionary "$CASE_DIR/system/paramDict" -entry tagCases -value 2>/dev/null)
    if [[ "$raw" == *"("* ]]; then
        raw=$(printf '%s' "$raw" | grep -oE '\([^)]*\)' | tr -d '();')
    else
        raw=$(printf '%s' "$raw" | tr -d '();')
    fi

    for tag in $raw; do
        [ -z "$tag" ] && continue
        SUITE_TAGS+=("$tag")
    done
}

suite_read_tags() {
    local tag

    suite_read_tag_cases_all

    if [ ${#SUITE_TAGS[@]} -eq 0 ]; then
        ui_error "tag is enabled but tagCases is empty"
        ui_info "List the tags to run in system/paramDict, e.g.  tagCases (coarse fine);"
        ui_info "Existing tag directories: $(suite_all_tag_dirs | tr '\n' ' ')"
        return 1
    fi

    if [ ${#TAG_FILTER[@]} -gt 0 ]; then
        local -a filtered=()
        for tag in "${SUITE_TAGS[@]}"; do
            local wanted=0
            local f
            for f in "${TAG_FILTER[@]}"; do
                [ "$tag" == "$f" ] && wanted=1
            done
            [ "$wanted" -eq 1 ] && filtered+=("$tag")
        done
        if [ ${#filtered[@]} -eq 0 ]; then
            ui_error "None of the requested tags are present in tagCases"
            return 1
        fi
        SUITE_TAGS=("${filtered[@]}")
    fi

    return 0
}

suite_all_tag_names() {
    local raw tag

    raw=$(foamDictionary "$CASE_DIR/system/paramDict" -entry tagCases -value 2>/dev/null)
    if [[ "$raw" == *"("* ]]; then
        raw=$(printf '%s' "$raw" | grep -oE '\([^)]*\)' | tr -d '();')
    else
        raw=$(printf '%s' "$raw" | tr -d '();')
    fi

    for tag in $raw; do
        [ -n "$tag" ] && printf '%s\n' "$tag"
    done
}

# Positional tag -> node affinity.  Line N corresponds to the Nth tag in
# tagCases; the tag names are never repeated in the file.
suite_load_tag_affinity() {
    local rel file value line tag node i n
    local -a tags=() lines=()
    local -a known=()

    declare -gA SUITE_TAG_ALLOWED=()
    SUITE_AFFINITY_ENABLED=0
    SUITE_AFFINITY_FALLBACK=1

    [ "${DIST_ENABLED:-0}" -eq 1 ] || return 0

    rel=$(foamDictionary "$CASE_DIR/system/paramDict" -entry tagNodesFile -value 2>/dev/null | tr -d '"[:space:]')
    [ -z "$rel" ] && rel=system/tagNodes.conf

    if [ -f "$CASE_DIR/$rel" ]; then
        file="$CASE_DIR/$rel"
    elif [ -f "$rel" ]; then
        file="$rel"
    else
        return 0
    fi

    mapfile -t tags < <(suite_all_tag_names)
    mapfile -t lines < <(sed 's/#.*//' "$file" | sed 's/[[:space:]]*$//' | sed '/^[[:space:]]*$/d')

    if [ ${#lines[@]} -gt ${#tags[@]} ]; then
        ui_error "tagNodesFile $rel has ${#lines[@]} entries but tagCases has ${#tags[@]} tags"
        ui_error "Each non-comment line must match one tag, in tagCases order:"
        for ((i=0;i<${#tags[@]};i++)); do
            printf '  line %-3s -> %s\n' "$((i+1))" "${tags[$i]}" >&2
        done
        return 1
    fi

    known=("${DIST_NODES[@]}")

    for ((i=0;i<${#tags[@]};i++)); do
        tag=${tags[$i]}
        if [ "$i" -lt "${#lines[@]}" ]; then
            line=${lines[$i]}
        else
            line="all"
            ui_warn "tagNodesFile $rel: no entry for tag '$tag'; using all nodes"
        fi

        if [ "$line" == "all" ] || [ "$line" == "*" ]; then
            SUITE_TAG_ALLOWED[$tag]="__ALL__"
            continue
        fi

        for node in $line; do
            if ! printf '%s\n' "${known[@]}" | grep -qx -- "$node"; then
                ui_error "tagNodesFile $rel line $((i+1)) (tag '$tag'): unknown node '$node'"
                return 1
            fi
        done
        SUITE_TAG_ALLOWED[$tag]="$line"
    done

    value=$(foamDictionary "$CASE_DIR/system/paramDict" -entry tagAffinityFallback -value 2>/dev/null | tr -d '"[:space:]')
    if [ -n "$value" ] && ! is_true "$value"; then
        SUITE_AFFINITY_FALLBACK=0
    fi

    SUITE_AFFINITY_ENABLED=1
    return 0
}

suite_validate_tags() {
    local tag
    local firstPrefix=""
    local prefix processors

    declare -A SUITE_SEEN=()
    declare -gA SUITE_PARAM_LIST=()
    declare -gA SUITE_TAG_PROCESSORS=()

    SUITE_MIN_PROCESSORS=0
    SUITE_MAX_PROCESSORS=0

    for tag in "${SUITE_TAGS[@]}"; do

        case "$tag" in
            ""|.*|*/*)
                ui_error "Invalid tag name: '$tag'"
                return 1
                ;;
        esac

        if [ -n "${SUITE_SEEN[$tag]+x}" ]; then
            ui_error "Duplicate tag in tagCases: $tag"
            return 1
        fi
        SUITE_SEEN[$tag]=1

        if [ ! -d "$CASE_DIR/tags/$tag" ]; then
            ui_error "Tag directory not found: tags/$tag"
            return 1
        fi

        if [ ! -f "$CASE_DIR/tags/$tag/system/paramDict" ]; then
            ui_error "Tag paramDict not found: tags/$tag/system/paramDict"
            return 1
        fi

        if [ ! -f "$CASE_DIR/tags/$tag/calculationScript" ]; then
            ui_error "Tag calculationScript not found: tags/$tag/calculationScript"
            return 1
        fi

        if suite_tag_true "$tag" tag; then
            ui_error "Tag '$tag' contains tag=true; tags must not enable tagging"
            return 1
        fi

        if suite_tag_true "$tag" continueFromPrevious; then
            ui_error "Tag '$tag': continueFromPrevious is not supported in suite mode"
            return 1
        fi

        if suite_tag_true "$tag" coreScreening; then
            ui_error "Tag '$tag': coreScreening is not supported in suite mode"
            return 1
        fi

        prefix=$(suite_tag_prefix "$tag")
        processors=$(suite_tag_processors "$tag")

        if [ -z "$prefix" ]; then
            ui_error "Tag '$tag' has no prefix"
            return 1
        fi

        param_load_dict "$CASE_DIR/tags/$tag/system/paramDict"
        SUITE_PARAM_LIST[$tag]="${PD_NAMES[*]}"

        if ! [[ "$processors" =~ ^[0-9]+$ ]] || [ "$processors" -lt 1 ]; then
            ui_error "Tag '$tag' has invalid processors: '$processors'"
            return 1
        fi

        if [ -z "$firstPrefix" ]; then
            firstPrefix=$prefix
        elif [ "$prefix" != "$firstPrefix" ]; then
            ui_error "All tags must use the same prefix (expected '$firstPrefix', got '$prefix' in '$tag')"
            return 1
        fi

        SUITE_TAG_PROCESSORS[$tag]=$processors
        [ "$processors" -gt "$SUITE_MAX_PROCESSORS" ] && SUITE_MAX_PROCESSORS=$processors
        if [ "$SUITE_MIN_PROCESSORS" -eq 0 ] || [ "$processors" -lt "$SUITE_MIN_PROCESSORS" ]; then
            SUITE_MIN_PROCESSORS=$processors
        fi
    done

    SUITE_PREFIX=$firstPrefix
    SUITE_PROCESSORS=$SUITE_MAX_PROCESSORS

    return 0
}

suite_tag_processors_of() {
    local tag=$1
    printf '%s' "${SUITE_TAG_PROCESSORS[$tag]:-${SUITE_PROCESSORS:-1}}"
}

suite_highest_number() {
    local prefix=$1
    local dir base number max=0 table caseName

    shopt -s nullglob
    for dir in "$CASE_DIR"/tags/*/parametricStudy/"${prefix}"[0-9]* \
               "$CASE_DIR"/parametricStudy/"${prefix}"[0-9]*; do
        [ -d "$dir" ] || continue
        base=${dir##*/}
        number=${base#"$prefix"}
        [[ "$number" =~ ^[0-9]+$ ]] || continue
        [ "$number" -gt "$max" ] && max=$number
    done
    shopt -u nullglob

    for table in "$CASE_DIR"/tags/*/paramDatabase/paramTable.csv \
                 "$CASE_DIR"/paramDatabase/paramTable.csv; do
        [ -f "$table" ] || continue
        while IFS=, read -r caseName rest; do
            [ "$caseName" == "caseName" ] && continue
            number=${caseName#"$prefix"}
            [[ "$number" =~ ^[0-9]+$ ]] || continue
            [ "$number" -gt "$max" ] && max=$number
        done < <(tail -n +2 "$table")
    done

    printf '%s' "$max"
}

suite_highest_number_main() {
    local prefix=$1
    local dir base number max=0 table caseName

    shopt -s nullglob
    for dir in "$CASE_DIR"/parametricStudy/"${prefix}"[0-9]*; do
        [ -d "$dir" ] || continue
        base=${dir##*/}
        number=${base#"$prefix"}
        [[ "$number" =~ ^[0-9]+$ ]] || continue
        [ "$number" -gt "$max" ] && max=$number
    done
    shopt -u nullglob

    table="$CASE_DIR/paramDatabase/paramTable.csv"
    if [ -f "$table" ]; then
        while IFS=, read -r caseName rest; do
            [ "$caseName" == "caseName" ] && continue
            number=${caseName#"$prefix"}
            [[ "$number" =~ ^[0-9]+$ ]] || continue
            [ "$number" -gt "$max" ] && max=$number
        done < <(tail -n +2 "$table")
    fi

    printf '%s' "$max"
}

suite_backup_dir() {
    local dir=$1
    local name=$2
    local n=1

    [ -d "$dir/$name" ] || return 0

    while [ -e "$dir/[backup$n]$name" ]; do
        n=$((n + 1))
    done

    mv "$dir/$name" "$dir/[backup$n]$name"
}

suite_prepare_tag() {
    local tag=$1
    local tagDir="$CASE_DIR/tags/$tag"

    case "$MODE" in
        --delete)
            rm -rf "$tagDir/parametricStudy" "$tagDir/paramDatabase" "$tagDir/coreScalingLogs"
            delete_backup_dirs "$tagDir"
            mapfile -t tagMeta < <(suite_tag_metadata_bullets "$tag")
            history_log "Tag results deleted" \
                "Tag: $tag" \
                "Removed: parametricStudy, paramDatabase, coreScalingLogs, backups" \
                "${tagMeta[@]}"
            ;;
        --backup)
            suite_backup_dir "$tagDir" parametricStudy
            suite_backup_dir "$tagDir" paramDatabase
            suite_backup_dir "$tagDir" coreScalingLogs
            mapfile -t tagMeta < <(suite_tag_metadata_bullets "$tag")
            history_log "Tag results backed up" "Tag: $tag" "${tagMeta[@]}"
            ;;
        --append)
            ;;
        *)
            ;;
    esac

    rm -rf "$tagDir/parametricWork" "$tagDir/parametricLogs" "$tagDir/parametricStatus"
    mkdir -p "$tagDir/parametricWork" "$tagDir/parametricLogs" "$tagDir/parametricStatus" || return 1
}

suite_has_existing_results() {
    local tag

    [ -d "$CASE_DIR/parametricStudy" ] && return 0
    [ -d "$CASE_DIR/paramDatabase" ] && return 0
    [ -d "$CASE_DIR/coreScalingLogs" ] && return 0
    ls -d "$CASE_DIR"/\[backup*\]* >/dev/null 2>&1 && return 0

    for tag in "${SUITE_TAGS[@]}"; do
        [ -d "$CASE_DIR/tags/$tag/parametricStudy" ] && return 0
        [ -d "$CASE_DIR/tags/$tag/paramDatabase" ] && return 0
        [ -d "$CASE_DIR/tags/$tag/coreScalingLogs" ] && return 0
        ls -d "$CASE_DIR/tags/$tag"/\[backup*\]* >/dev/null 2>&1 && return 0
    done

    return 1
}

suite_prepare_main_results() {
    local hadData=0

    [ -d "$CASE_DIR/parametricStudy" ] && hadData=1
    [ -d "$CASE_DIR/paramDatabase" ] && hadData=1
    [ -d "$CASE_DIR/coreScalingLogs" ] && hadData=1
    [ "$hadData" -eq 0 ] && return 0

    # With a tag filter only the selected tags may be touched.  The merged main
    # tree also holds the other tags' results; wiping or moving it would
    # silently destroy them.
    if [ ${#TAG_FILTER[@]} -gt 0 ]; then
        if [ "$MODE" == "--delete" ]; then
            suite_clean_main_tags "${SUITE_TAGS[@]}" || true
            history_log "Main results of selected tags deleted" \
                "Tags: ${SUITE_TAGS[*]}" \
                "Other tags' merged results were kept"
        fi
        return 0
    fi

    case "$MODE" in
        --delete)
            rm -rf "$CASE_DIR/parametricStudy" "$CASE_DIR/paramDatabase" \
                   "$CASE_DIR/coreScalingLogs"
            delete_backup_dirs "$CASE_DIR"
            history_log "Main results deleted" \
                "Removed: parametricStudy, paramDatabase, coreScalingLogs, backups"
            ;;
        --backup)
            suite_backup_dir "$CASE_DIR" parametricStudy
            suite_backup_dir "$CASE_DIR" paramDatabase
            suite_backup_dir "$CASE_DIR" coreScalingLogs
            history_log "Main results backed up"
            ;;
    esac
}

suite_prepare_tags() {
    local tag
    for tag in "${SUITE_TAGS[@]}"; do
        suite_prepare_tag "$tag" || return 1
    done
}

suite_generate_tag_cases() {
    local tag=$1
    local start=$2
    local queueFile=$3
    local dry=${4:-}
    local tagDir="$CASE_DIR/tags/$tag"
    local genLog="$SUITE_ROOT/logs/generate.$tag.log"
    [ -n "$dry" ] && genLog="$SUITE_ROOT/logs/generate.$tag.dry.log"

    mkdir -p "$SUITE_ROOT/logs"

    mkdir -p "$tagDir/parametricLogs" "$tagDir/parametricStatus" "$tagDir/parametricWork" 2>/dev/null || true

    (
        cd "$tagDir" || exit 1

        CASE_DIR="$tagDir"
        PARAMETRIC_STUDY_DIR="$tagDir/parametricStudy"
        PARAMETRIC_WORK_DIR="$tagDir/parametricWork"
        PARAMETRIC_LOG_DIR="$tagDir/parametricLogs"
        PARAMETRIC_STATUS_DIR="$tagDir/parametricStatus"
        export PARAMETRIC_START_INDEX="$start"
        export PARAMETRIC_TAGGED_CHILD=1
        export PARAMETRIC_TAG="$tag"
        if [ -n "$dry" ]; then
            export PARAMETRIC_GEN_DRY=1
        elif [ -f "$SUITE_ROOT/skip.$tag" ]; then
            export PARAMETRIC_SKIP_FILE="$SUITE_ROOT/skip.$tag"
        fi

        load_config >"$genLog" 2>&1 || exit 1
        detect_append_index "$MODE" >>"$genLog" 2>&1 || exit 1
        generate_cases >>"$genLog" 2>&1 || exit 1

        : > "$queueFile"
        local i
        for ((i=0;i<${#CASE_NAMES[@]};i++)); do
            printf '%s\t%s\n' "${CASE_NAMES[$i]}" "${CASE_VALUES[$i]}" >> "$queueFile"
        done
    )

    return $?
}

suite_build_queue() {
    local tag
    local line caseName values
    local count maxCount=0
    local i key

    declare -gA SUITE_COUNTS=()
    declare -A SUITE_LINES=()
    SUITE_Q_TAG=()
    SUITE_Q_CASE=()
    SUITE_Q_VALUES=()

    for tag in "${SUITE_TAGS[@]}"; do
        count=0
        if [ -f "$SUITE_ROOT/queue.$tag.${SUITE_QUEUE_SUFFIX:-tmp}" ]; then
            while IFS=$'\t' read -r caseName values; do
                [ -z "$caseName" ] && continue
                key="$tag|$count"
                SUITE_LINES["$key"]="$caseName"$'\t'"$values"
                count=$((count + 1))
            done < "$SUITE_ROOT/queue.$tag.${SUITE_QUEUE_SUFFIX:-tmp}"
        fi
        SUITE_COUNTS[$tag]=$count
        [ "$count" -gt "$maxCount" ] && maxCount=$count
    done

    for ((i=0;i<maxCount;i++)); do
        for tag in "${SUITE_TAGS[@]}"; do
            [ "$i" -ge "${SUITE_COUNTS[$tag]:-0}" ] && continue
            key="$tag|$i"
            line="${SUITE_LINES[$key]:-}"
            [ -z "$line" ] && continue
            IFS=$'\t' read -r caseName values <<< "$line"
            SUITE_Q_TAG+=("$tag")
            SUITE_Q_CASE+=("$caseName")
            SUITE_Q_VALUES+=("$values")
        done
    done

    [ "${SUITE_BUILD_QUEUE_NOWRITE:-0}" -eq 1 ] && return 0

    {
        printf 'tag,caseName,state\n'
        for ((i=0;i<${#SUITE_Q_TAG[@]};i++)); do
            printf '%s,%s,QUEUED\n' "${SUITE_Q_TAG[$i]}" "${SUITE_Q_CASE[$i]}"
        done
    } > "$SUITE_ROOT/queue.csv"
}

suite_case_number() {
    local caseName=$1
    local number
    number=${caseName#"$SUITE_PREFIX"}
    [[ "$number" =~ ^[0-9]+$ ]] && printf '%s' "$number"
}

suite_rebuild_case_index() {
    local tmp="$SUITE_ROOT/caseIndex.csv.tmp"

    mkdir -p "$SUITE_ROOT"
    suite_emit_case_index > "$tmp" && mv "$tmp" "$SUITE_ROOT/caseIndex.csv"
}

suite_available_cores() {
    local cores maxCases detected target

    cores=$(foamDictionary "$CASE_DIR/system/paramDict" -entry availableCores -value 2>/dev/null | tr -d '[:space:]')
    maxCases=$(foamDictionary "$CASE_DIR/system/paramDict" -entry maxConcurrentCases -value 2>/dev/null | tr -d '[:space:]')

    if [ "$cores" == "auto" ] || [ -z "$cores" ]; then
        detected=$(parametric_detect_cores)
        cores=${detected%% *}
    fi

    if ! [[ "$cores" =~ ^[0-9]+$ ]] || [ "$cores" -lt 1 ]; then
        ui_error "Tagged mode requires a valid availableCores (integer or auto)"
        return 1
    fi

    if [ "$cores" -lt "$SUITE_MAX_PROCESSORS" ]; then
        ui_error "availableCores ($cores) is less than the largest tag processors ($SUITE_MAX_PROCESSORS)"
        return 1
    fi

    target=$(parametric_read_utilization)
    SUITE_LOCAL_SAFE_RANKS=$(parametric_safe_ranks "$cores" "$target")
    [ "$SUITE_LOCAL_SAFE_RANKS" -lt "$SUITE_MAX_PROCESSORS" ] && \
        SUITE_LOCAL_SAFE_RANKS=$SUITE_MAX_PROCESSORS
    [ "$SUITE_LOCAL_SAFE_RANKS" -gt "$cores" ] && SUITE_LOCAL_SAFE_RANKS=$cores
    SUITE_AVAILABLE_CORES=$cores

    # Rank accounting enforces capacity, so auto is simply "no case cap".
    SUITE_MAX_PARALLEL=${#SUITE_Q_TAG[@]}
    [ "$SUITE_MAX_PARALLEL" -lt 1 ] && SUITE_MAX_PARALLEL=1

    if [ "$maxCases" != "auto" ] && [ -n "$maxCases" ]; then
        if ! [[ "$maxCases" =~ ^[0-9]+$ ]] || [ "$maxCases" -lt 1 ]; then
            ui_error "Invalid maxConcurrentCases: $maxCases"
            return 1
        fi
        [ "$maxCases" -lt "$SUITE_MAX_PARALLEL" ] && SUITE_MAX_PARALLEL=$maxCases
    fi

    return 0
}

suite_init_tag_statuses() {
    local i tag caseName

    for ((i=0;i<${#SUITE_Q_TAG[@]};i++)); do
        tag=${SUITE_Q_TAG[$i]}
        caseName=${SUITE_Q_CASE[$i]}
        PARAMETRIC_STATUS_DIR="$CASE_DIR/tags/$tag/parametricStatus" \
            status_set "$caseName" QUEUED
    done
}

suite_update_tag_status() {
    local tag=$1
    local i done=0 failed=0 running=0 queued=0
    local caseName state file

    for ((i=0;i<${#SUITE_Q_TAG[@]};i++)); do
        [ "${SUITE_Q_TAG[$i]}" == "$tag" ] || continue
        caseName=${SUITE_Q_CASE[$i]}
        PARAMETRIC_STATUS_DIR="$CASE_DIR/tags/$tag/parametricStatus" \
            status_load "$caseName"

        case "$ST_STATE" in
            DONE)    done=$((done + 1)) ;;
            FAILED)  failed=$((failed + 1)) ;;
            RUNNING) running=$((running + 1)) ;;
            *)       queued=$((queued + 1)) ;;
        esac
    done

    SUITE_TAG_DONE[$tag]=$done
    SUITE_TAG_FAILED[$tag]=$failed

    file="$SUITE_ROOT/tags/$tag.status"
    mkdir -p "$SUITE_ROOT/tags"
    {
        printf 'tag=%s\n' "$tag"
        printf 'cases=%s\n' "${SUITE_COUNTS[$tag]:-0}"
        printf 'done=%s\n' "$done"
        printf 'failed=%s\n' "$failed"
        printf 'running=%s\n' "$running"
        printf 'queued=%s\n' "$queued"
        printf 'state=%s\n' "$([ "$failed" -gt 0 ] && echo FAILED || echo RUNNING)"
        printf 'firstCase=%s\n' "$(suite_first_last_case "$tag" first)"
        printf 'lastCase=%s\n' "$(suite_first_last_case "$tag" last)"
    } > "$file"
}

suite_write_tag_final_status() {
    local tag=$1
    local total=${SUITE_COUNTS[$tag]:-0}
    local done=${SUITE_TAG_DONE[$tag]:-0}
    local failed=${SUITE_TAG_FAILED[$tag]:-0}
    local state=INCOMPLETE

    if [ "$failed" -gt 0 ] && [ "$done" -eq 0 ]; then
        state=FAILED
    elif [ "$failed" -gt 0 ]; then
        state=PARTIAL
    elif [ "$done" -eq "$total" ]; then
        state=DONE
    fi

    mkdir -p "$SUITE_ROOT/tags"
    {
        printf 'tag=%s\n' "$tag"
        printf 'cases=%s\n' "$total"
        printf 'done=%s\n' "$done"
        printf 'failed=%s\n' "$failed"
        printf 'running=0\n'
        printf 'queued=0\n'
        printf 'state=%s\n' "$state"
        printf 'firstCase=%s\n' "$(suite_first_last_case "$tag" first)"
        printf 'lastCase=%s\n' "$(suite_first_last_case "$tag" last)"
    } > "$SUITE_ROOT/tags/$tag.status"
}

suite_first_last_case() {
    local wantedTag=$1
    local which=$2
    local i caseName first="" last=""

    for ((i=0;i<${#SUITE_Q_TAG[@]};i++)); do
        [ "${SUITE_Q_TAG[$i]}" == "$wantedTag" ] || continue
        caseName=${SUITE_Q_CASE[$i]}
        [ -z "$first" ] && first=$caseName
        last=$caseName
    done

    if [ "$which" == "first" ]; then
        printf '%s' "$first"
    else
        printf '%s' "$last"
    fi
}

suite_launch_case() {
    local tag=$1
    local caseName=$2
    local values=$3
    local tagDir="$CASE_DIR/tags/$tag"
    local nodeName
    nodeName=$(suite_local_node_label)

    (
        cd "$tagDir" || exit 1

        CASE_DIR="$tagDir"
        PARAMETRIC_STUDY_DIR="$tagDir/parametricStudy"
        PARAMETRIC_WORK_DIR="$tagDir/parametricWork"
        PARAMETRIC_LOG_DIR="$tagDir/parametricLogs"
        PARAMETRIC_STATUS_DIR="$tagDir/parametricStatus"
        export PARAMETRIC_TAGGED_CHILD=1
        export PARAMETRIC_TAG="$tag"
        export PARAMETRIC_NODE_ALIAS="$nodeName"
        export PARAMETRIC_TRANSPORT="local"
        export PARAMETRIC_SUITE_ID="$SUITE_ID"
        export PARAMETRIC_JOB_ID="${SUITE_ID}-${caseName}"

        load_config >/dev/null 2>&1 || exit 1
        run_case "$caseName" "$values"
    ) > "$tagDir/parametricLogs/worker.${caseName}.log" 2>&1 9>&- &
    SUITE_LAST_PID=$!
}

suite_run_queue() {
    local total=${#SUITE_Q_TAG[@]}
    local i idx reportAt=0
    local tag caseName node details key p state
    local pendingCount activeCount activeRanks launched
    local localSafe=${SUITE_LOCAL_SAFE_RANKS:-${SUITE_AVAILABLE_CORES:-1}}
    local -a pending=()
    local -a started=()

    SUITE_LOCAL_PIDS=()
    for ((i=0;i<total;i++)); do
        pending[i]=1
        started[i]=0
    done
    pendingCount=$total

    local useLegacy pick legacyTried=0 emptyRounds=0
    sched_begin

    if [ "$SUITE_MAX_PARALLEL" -gt 1 ]; then
        export OMPI_MCA_hwloc_base_binding_policy="${OMPI_MCA_hwloc_base_binding_policy:-none}"
    fi

    activeCount=0
    activeRanks=0

    while [ "$pendingCount" -gt 0 ] || [ "$activeCount" -gt 0 ]; do
        if [ "${SUITE_INTERRUPTED:-0}" -eq 1 ]; then
            break
        fi

        launched=0
        legacyTried=0

        while [ "$activeCount" -lt "$SUITE_MAX_PARALLEL" ] && [ "$pendingCount" -gt 0 ] && \
              [ "${SUITE_INTERRUPTED:-0}" -eq 0 ]; do
            idx=-1
            useLegacy=1
            if [ "$SCHED_ACTIVE" -eq 1 ]; then
                useLegacy=0
                sched_pick_next pending
                pick=$?
                if [ "$pick" -eq 2 ]; then
                    sched_fail_pending pending
                    pendingCount=0
                    break
                elif [ "$pick" -eq 0 ]; then
                    idx=$SCHED_PICK_IDX
                elif [ "$activeCount" -eq 0 ] && [ "${SCHED_HOLDING:-0}" -eq 0 ]; then
                    # nothing running and nothing chosen: never stall, use the plain order
                    useLegacy=1
                fi
            fi
            if [ "$useLegacy" -eq 1 ]; then
                legacyTried=1
                for ((i=0;i<total;i++)); do
                    [ "${pending[$i]:-0}" -eq 1 ] || continue
                    p=$(suite_tag_processors_of "${SUITE_Q_TAG[$i]}")
                    if [ $((activeRanks + p)) -le "$localSafe" ] || [ "$activeCount" -eq 0 ]; then
                        idx=$i
                        break
                    fi
                done
            fi
            [ "$idx" -lt 0 ] && break

            tag=${SUITE_Q_TAG[$idx]}
            caseName=${SUITE_Q_CASE[$idx]}
            p=$(suite_tag_processors_of "$tag")
            node=$(suite_local_node_label)
            key="$tag|$caseName"
            SUITE_CASE_NODE[$key]=$node
            details=$(suite_case_parameters "$tag" "${SUITE_Q_VALUES[$idx]}")

            PARAMETRIC_STATUS_DIR="$CASE_DIR/tags/$tag/parametricStatus" \
                status_set "$caseName" RUNNING "$(date +%s)" "" "" "" "" "$node"

            read -r runCount queueCount <<< "$(suite_state_counts)"
            SCHED_EST_TEXT=""
            [ "$SCHED_ACTIVE" -eq 1 ] && sched_note_launch "$idx" local
            lt_launch "$tag" "$caseName" local "$p"
            ui_info "Launching $tag/$caseName on $node${details:+  ($details)}  ($p ranks)  [running $runCount, queued $queueCount]${SCHED_EST_TEXT:+  est $SCHED_EST_TEXT}"

            suite_launch_case "$tag" "$caseName" "${SUITE_Q_VALUES[$idx]}"
            SUITE_LOCAL_PIDS+=("$SUITE_LAST_PID")

            pending[$idx]=0
            started[$idx]=1
            pendingCount=$((pendingCount - 1))
            activeCount=$((activeCount + 1))
            activeRanks=$((activeRanks + p))
            launched=1
        done

        if [ "$activeCount" -gt 0 ]; then
            if [ "$SCHED_ACTIVE" -eq 1 ] && [ "${SCHED_HOLDING:-0}" -eq 1 ]; then
                # a deliberate wait (smoke test, reserved slot): look again soon
                sleep 1 9>&-
            else
                wait -n || true
            fi
        fi
        sched_mark_dirty

        suite_report_finished_cases

        # Recompute from the authoritative status files; wait -n does not say
        # which child finished.
        activeCount=0
        activeRanks=0
        for ((i=0;i<total;i++)); do
            [ "${started[$i]:-0}" -eq 1 ] || continue
            tag=${SUITE_Q_TAG[$i]}
            caseName=${SUITE_Q_CASE[$i]}
            state=$(suite_case_state "$tag" "$caseName")
            if [ "$state" == "RUNNING" ]; then
                p=$(suite_tag_processors_of "$tag")
                activeCount=$((activeCount + 1))
                activeRanks=$((activeRanks + p))
            fi
        done

        # Nothing started and nothing running while cases are left.  The cases may
        # only have been blocked by the case that just ended (a 4-rank case running,
        # an 8-rank case waiting), so give it one more round before giving up.  A
        # planned scheduler that was waiting (smoke test, reserved slot) looks again
        # as well; it gives up only after the plain order found nothing either.
        if [ "$launched" -eq 0 ] && [ "$activeCount" -eq 0 ] && [ "$pendingCount" -gt 0 ] && \
           { [ "$SCHED_ACTIVE" -ne 1 ] || [ "$legacyTried" -eq 1 ]; }; then
            emptyRounds=$((emptyRounds + 1))
        else
            emptyRounds=0
        fi
        if [ "$emptyRounds" -ge 2 ]; then
            ui_error "No local capacity for the remaining cases (safe ranks: $localSafe)"
            for ((i=0;i<total;i++)); do
                [ "${pending[$i]:-0}" -eq 1 ] || continue
                PARAMETRIC_STATUS_DIR="$CASE_DIR/tags/${SUITE_Q_TAG[$i]}/parametricStatus" \
                    status_set "${SUITE_Q_CASE[$i]}" FAILED "$(date +%s)" "$(date +%s)" 0 125 \
                    "not started: no local capacity (safe ranks: $localSafe)" "-"
                pending[$i]=0
            done
            pendingCount=0
            break
        fi

        reportAt=$((reportAt + 1))
        if [ "$reportAt" -ge 5 ]; then
            for tag in "${SUITE_TAGS[@]}"; do
                suite_update_tag_status "$tag"
            done
            reportAt=0
        fi
    done

    suite_report_finished_cases

    for tag in "${SUITE_TAGS[@]}"; do
        suite_update_tag_status "$tag"
    done
}

suite_tag_failed_count() {
    local tag=$1
    local i caseName failed=0

    for ((i=0;i<${#SUITE_Q_TAG[@]};i++)); do
        [ "${SUITE_Q_TAG[$i]}" == "$tag" ] || continue
        caseName=${SUITE_Q_CASE[$i]}
        PARAMETRIC_STATUS_DIR="$CASE_DIR/tags/$tag/parametricStatus" \
            status_load "$caseName"
        [ "$ST_STATE" == "FAILED" ] && failed=$((failed + 1))
    done

    printf '%s' "$failed"
}

suite_finalize_tag() {
    local tag=$1
    local tagDir="$CASE_DIR/tags/$tag"
    local failed

    [ "${SUITE_COUNTS[$tag]:-0}" -eq 0 ] && return 0

    failed=$(suite_tag_failed_count "$tag")


    (
        cd "$tagDir" || exit 1
        CASE_DIR="$tagDir"
        PARAMETRIC_STUDY_DIR="$tagDir/parametricStudy"
        PARAMETRIC_WORK_DIR="$tagDir/parametricWork"
        PARAMETRIC_LOG_DIR="$tagDir/parametricLogs"
        PARAMETRIC_STATUS_DIR="$tagDir/parametricStatus"
        export PARAMETRIC_TAGGED_CHILD=1
        export PARAMETRIC_TAG="$tag"

        load_config >"$SUITE_ROOT/logs/finalize.$tag.log" 2>&1 || exit 1

        # Build the per-tag status dashboard before finalize copies it.
        CASE_NAMES=()
        CASE_VALUES=()
        if load_case_matrix 2>/dev/null; then
            local c
            for c in "${MATRIX_CASES[@]}"; do
                CASE_NAMES+=("$c")
                CASE_VALUES+=("${MATRIX_VALUES[$c]}")
            done
        fi

        # Cases finalized in an earlier run have no parametricStatus files.
        # Recreate their state from the old result table before rendering.
        if [ -f paramDatabase/paramTable.csv ]; then
            while IFS=$'\x1f' read -r c cstate creason cexit; do
                [ -z "$c" ] && continue
                [ -f "$PARAMETRIC_STATUS_DIR/${c}.status" ] && continue
                [ -z "$cstate" ] && continue
                status_set "$c" "$cstate" "" "" "" "$cexit" "$creason"
            done < <(
                awk -F, '
                    NR==1 {
                        for (i=1; i<=NF; i++) {
                            if ($i=="status") s=i
                            if ($i=="reason") r=i
                            if ($i=="exitCode") e=i
                        }
                    }
                    NR>1 { print $1 "\037" $s "\037" $r "\037" $e }
                ' paramDatabase/paramTable.csv
            )
        fi

        render_status_dashboard >>"$SUITE_ROOT/logs/finalize.$tag.log" 2>&1 || true

        finalize_database >>"$SUITE_ROOT/logs/finalize.$tag.log" 2>&1 || exit 1
    )

    if [ $? -eq 0 ]; then
        rm -rf "$tagDir/parametricWork"
        ui_ok "Finalized tag $tag"
        local failedCount
        failedCount=$(suite_tag_failed_count "$tag")
        mapfile -t tagMeta < <(suite_tag_metadata_bullets "$tag")
        history_log "Tag finalized" \
            "Tag: $tag" \
            "Cases: ${SUITE_COUNTS[$tag]:-0}" \
            "Failed: $failedCount" \
            "${tagMeta[@]}"
    else
        ui_error "Failed to finalize tag $tag"
        mapfile -t tagMeta < <(suite_tag_metadata_bullets "$tag")
        history_log "Tag finalization failed" "Tag: $tag" "${tagMeta[@]}"
        return 1
    fi
}

suite_tag_counts_from_table() {
    local tag=$1
    local tagTable="$CASE_DIR/tags/$tag/paramDatabase/paramTable.csv"
    local mainTable="$CASE_DIR/paramDatabase/paramTable.csv"
    local done=0 failed=0
    local -a tables=()

    [ -f "$mainTable" ] && tables+=("$mainTable")
    [ -f "$tagTable" ] && tables+=("$tagTable")

    if [ ${#tables[@]} -gt 0 ]; then
        read -r done failed < <(
            awk -F, -v t="$tag" '
                $1=="caseName" {
                    s=0
                    g=0
                    for (i=1; i<=NF; i++) {
                        if ($i=="status") s=i
                        if ($i=="tag") g=i
                    }
                    next
                }
                {
                    if (g && $g != t) next
                    seen[$1]=$s
                }
                END {
                    for (k in seen) {
                        if (seen[k]=="DONE") d++
                        else if (seen[k]=="FAILED") f++
                    }
                    print d+0, f+0
                }
            ' "${tables[@]}"
        )
        printf '%s %s\n' "$done" "$failed"
        return 0
    fi

    if [ -f "$SUITE_ROOT/tags/$tag.status" ]; then
        done=0
        failed=0
        while IFS='=' read -r key value; do
            case "$key" in
                done) done=$value ;;
                failed) failed=$value ;;
            esac
        done < "$SUITE_ROOT/tags/$tag.status"
        printf '%s %s\n' "$done" "$failed"
        return 0
    fi

    printf '0 0\n'
}

suite_write_summary_all() {
    local summary="$SUITE_ROOT/summary.csv"
    local index="$SUITE_ROOT/caseIndex.csv"
    local tag caseName number state
    local -A total=() done=() failed=() first=() last=() caseList=()

    if [ ! -f "$index" ]; then
        suite_rebuild_case_index
    fi

    while IFS=, read -r tag caseName number; do
        [ "$tag" == "tag" ] && continue
        [ -z "$tag" ] && continue
        total[$tag]=$(( ${total[$tag]:-0} + 1 ))
        [ -z "${first[$tag]:-}" ] && first[$tag]=$caseName
        last[$tag]=$caseName
        caseList[$tag]+="${caseList[$tag]:+;}${caseName}"
    done < "$index"

    for tag in "${!total[@]}"; do
        read -r tdone tfailed < <(suite_tag_counts_from_table "$tag")
        done[$tag]=$tdone
        failed[$tag]=$tfailed

        if [ -f "$SUITE_ROOT/tags/$tag.status" ]; then
            local sdone=0 sfailed=0 skey svalue
            while IFS='=' read -r skey svalue; do
                case "$skey" in
                    done) sdone=$svalue ;;
                    failed) sfailed=$svalue ;;
                esac
            done < "$SUITE_ROOT/tags/$tag.status"
            if [ "${sfailed:-0}" -gt 0 ]; then
                done[$tag]=$sdone
                failed[$tag]=$sfailed
            fi
        fi

        if [ "${failed[$tag]}" -gt 0 ] && [ "${done[$tag]}" -eq 0 ]; then
            state=FAILED
        elif [ "${failed[$tag]}" -gt 0 ]; then
            state=PARTIAL
        elif [ "${done[$tag]}" -eq "${total[$tag]}" ]; then
            state=DONE
        else
            state=INCOMPLETE
        fi

        mkdir -p "$SUITE_ROOT/tags"
        {
            printf 'tag=%s\n' "$tag"
            printf 'cases=%s\n' "${total[$tag]}"
            printf 'done=%s\n' "${done[$tag]}"
            printf 'failed=%s\n' "${failed[$tag]}"
            printf 'running=0\n'
            printf 'queued=0\n'
            printf 'state=%s\n' "$state"
            printf 'firstCase=%s\n' "${first[$tag]}"
            printf 'lastCase=%s\n' "${last[$tag]}"
        } > "$SUITE_ROOT/tags/$tag.status"

        printf '%s,%s,%s,%s,%s,%s,%s,%s\n' \
            "$tag" "${total[$tag]}" "${done[$tag]}" "${failed[$tag]}" \
            "$state" "${first[$tag]}" "${last[$tag]}" "${caseList[$tag]}"
    done | sort > "$summary.tmp"

    {
        printf 'tag,cases,done,failed,status,firstCase,lastCase,caseList\n'
        cat "$summary.tmp"
    } > "$summary"
    rm -f "$summary.tmp"
}

suite_print_summary_rows() {
    local summary="$SUITE_ROOT/summary.csv"
    local tag cases done failed state first last list
    local maxTag=3 maxList=10
    local -a tags=() caseCounts=() doneCounts=() failedCounts=()
    local -a states=() lists=()
    local i fixed listWidth

    if [ ! -f "$summary" ]; then
        ui_warn "Suite summary not available: $summary"
        return 0
    fi

    while IFS=, read -r tag cases done failed state first last list; do
        [ "$tag" == "tag" ] && continue
        [ -z "$tag" ] && continue
        list=${list//;/ }
        [ -z "$list" ] && list="${first:-} .. ${last:-}"

        tags+=("$tag")
        caseCounts+=("$cases")
        doneCounts+=("$done")
        failedCounts+=("$failed")
        states+=("$state")
        lists+=("$list")

        [ "${#tag}" -gt "$maxTag" ] && maxTag=${#tag}
        [ "${#list}" -gt "$maxList" ] && maxList=${#list}
    done < "$summary"

    [ "$maxTag" -gt 24 ] && maxTag=24

    # 2 indent + tag + Cases(5) + Done(4) + Failed(6) + Status(6) + list
    fixed=$((2 + maxTag + 1 + 5 + 1 + 4 + 1 + 6 + 1 + 6 + 1))
    listWidth=$((UI_WIDTH - fixed))
    while [ "$listWidth" -lt 10 ] && [ "$maxTag" -gt 8 ]; do
        maxTag=$((maxTag - 1))
        fixed=$((2 + maxTag + 1 + 5 + 1 + 4 + 1 + 6 + 1 + 6 + 1))
        listWidth=$((UI_WIDTH - fixed))
    done
    [ "$listWidth" -lt 5 ] && listWidth=5
    [ "$listWidth" -gt "$maxList" ] && listWidth=$maxList

    {
    printf '  %-*s %-5s %-4s %-6s %-6s %s\n' \
        "$maxTag" "Tag" "Cases" "Done" "Failed" "Status" "Cases"

    for ((i=0;i<${#tags[@]};i++)); do
        printf '  %-*s %-5s %-4s %-6s %-6s %s\n' \
            "$maxTag" "$(ui_fit "${tags[$i]}" "$maxTag")" \
            "${caseCounts[$i]}" "${doneCounts[$i]}" \
            "${failedCounts[$i]}" "${states[$i]}" \
            "$(ui_fit "${lists[$i]}" "$listWidth")"
    done
    } | ui_paint
}

suite_case_parameters() {
    local tag=$1
    local values=$2
    local i details=""
    local -a names=()
    local -a vals=()

    read -r -a names <<< "${SUITE_PARAM_LIST[$tag]:-}"
    read -r -a vals <<< "$values"

    for ((i=0;i<${#names[@]};i++)); do
        [ -n "$details" ] && details+=" "
        details+="${names[$i]}=${vals[$i]:-}"
    done

    printf '%s' "$details"
}

suite_local_node_label() {
    printf '%s' "${SUITE_LOCAL_NODE:-$(parametric_node_label)}"
}

suite_cancel_active() {
    local pid

    for pid in "${SUITE_LOCAL_PIDS[@]:-}"; do
        [ -n "$pid" ] && kill_process_tree "$pid" TERM
    done

    # Distributed jobs: stop them, bring back whatever they produced, then
    # remove the remote work areas.
    if [ "${DIST_ENABLED:-0}" -eq 1 ]; then
        distributed_cancel_jobs
    fi

    for pid in "${SUITE_LOCAL_PIDS[@]:-}"; do
        [ -n "$pid" ] && kill_process_tree "$pid" KILL
    done
}

suite_on_exit() {
    if [ "${SUITE_INTERRUPTED:-0}" -eq 1 ]; then
        suite_cancel_active
    fi
    # --stop-node only lasts for the run that was going on
    rm -f "$SUITE_ROOT/stopped.nodes" 2>/dev/null
    suite_unlock
}

suite_case_node() {
    local tag=$1
    local caseName=$2
    local key="$tag|$caseName"
    local state table

    state=$(suite_case_state "$tag" "$caseName")

    # The in-memory map is only authoritative while a case is running.
    if [ "$state" == "RUNNING" ] && [ -n "${SUITE_CASE_NODE[$key]:-}" ]; then
        printf '%s' "${SUITE_CASE_NODE[$key]}"
        return 0
    fi

    local statusFile="$CASE_DIR/tags/$tag/parametricStatus/${caseName}.status"
    if [ -f "$statusFile" ]; then
        local statusNode
        statusNode=$(sed -n 's/^node=//p' "$statusFile" | tail -n 1)
        if [ -n "$statusNode" ]; then
            printf '%s' "$statusNode"
            return 0
        fi
    fi

    for table in "$CASE_DIR/tags/$tag/paramDatabase/paramTable.csv" \
                 "$CASE_DIR/paramDatabase/paramTable.csv"; do
        [ -f "$table" ] || continue
        local nodeValue
        nodeValue=$(awk -F, -v c="$caseName" -v t="$tag" '
            $1=="caseName" {
                a=0
                n=0
                g=0
                for (i=1; i<=NF; i++) {
                    if ($i=="nodeAlias") a=i
                    if ($i=="node") n=i
                    if ($i=="tag") g=i
                }
                next
            }
            $1==c && (!g || $g==t) {
                if (a && $a != "") { print $a; exit }
                if (n && $n != "") { print $n; exit }
            }
        ' "$table")
        if [ -n "$nodeValue" ]; then
            printf '%s' "$nodeValue"
            return 0
        fi
    done

    if [ -n "${SUITE_CASE_NODE[$key]:-}" ]; then
        printf '%s' "${SUITE_CASE_NODE[$key]}"
        return 0
    fi

    printf '%s' "-"
}

suite_list_cases_in_state() {
    local wanted=$1
    local i tag caseName list="" ref

    for ((i=0;i<${#SUITE_Q_TAG[@]};i++)); do
        tag=${SUITE_Q_TAG[$i]}
        caseName=${SUITE_Q_CASE[$i]}
        PARAMETRIC_STATUS_DIR="$CASE_DIR/tags/$tag/parametricStatus" \
            status_load "$caseName"
        if [ "$ST_STATE" == "$wanted" ]; then
            ref="$tag/$caseName"
            if [ "$wanted" == "RUNNING" ] && [ -n "${ST_NODE:-}" ]; then
                ref+="@$ST_NODE"
            fi
            list+="${list:+, }$ref"
        fi
    done

    printf '%s' "$list"
}

suite_state_counts() {
    local i tag caseName state r=0 q=0

    for ((i=0;i<${#SUITE_Q_TAG[@]};i++)); do
        tag=${SUITE_Q_TAG[$i]}
        caseName=${SUITE_Q_CASE[$i]}
        state=$(suite_case_state "$tag" "$caseName")
        case "$state" in
            RUNNING) r=$((r + 1)) ;;
            QUEUED)  q=$((q + 1)) ;;
        esac
    done

    printf '%d %d' "$r" "$q"
}

suite_report_case_result() {
    local tag=$1
    local caseName=$2
    local key="$tag|$caseName"
    local node endTime elapsed running queued runCount queueCount logLine logFile

    [ -n "${SUITE_REPORTED[$key]+x}" ] && return 0

    PARAMETRIC_STATUS_DIR="$CASE_DIR/tags/$tag/parametricStatus" \
        status_load "$caseName"

    case "$ST_STATE" in
        DONE|FAILED) ;;
        *) return 0 ;;
    esac

    # how busy the node was while it ran, then what it took goes into the timing history (never fatal)
    lt_finish "$tag" "$caseName"
    timings_record_case "$tag" "$caseName" 2>/dev/null || true
    PARAMETRIC_STATUS_DIR="$CASE_DIR/tags/$tag/parametricStatus" \
        status_load "$caseName"

    running=$(suite_list_cases_in_state RUNNING)
    queued=$(suite_list_cases_in_state QUEUED)
    read -r runCount queueCount <<< "$(suite_state_counts)"

    case "$ST_STATE" in
        DONE)
            node=${ST_NODE:-$(suite_case_node "$tag" "$caseName")}
            endTime=$(fmt_wallclock "$ST_END")
            elapsed=$(fmt_duration "$ST_ELAPSED")
            local termNote=""
            case "${ST_REASON:-}" in "terminated manually"*) termNote=" -- ${ST_REASON}" ;; esac
            ui_ok "Completed $tag/$caseName at $endTime on $node  ($elapsed)${termNote}  [running $runCount, queued $queueCount]"
            logLine="[ OK ] Completed $tag/$caseName at $endTime on $node  ($elapsed)${termNote}"
            ;;
        FAILED)
            node=${ST_NODE:-$(suite_case_node "$tag" "$caseName")}
            endTime=$(fmt_wallclock "$ST_END")
            elapsed=$(fmt_duration "$ST_ELAPSED")
            ui_error "Failed $tag/$caseName at $endTime on $node after $elapsed (exit $ST_RC: $(rc_description "$ST_RC"); reason: ${ST_REASON:-unknown})  [running $runCount, queued $queueCount]"
            logLine="[FAIL] Failed $tag/$caseName at $endTime on $node after $elapsed (exit $ST_RC: $(rc_description "$ST_RC"); reason: ${ST_REASON:-unknown})"
            ;;
    esac

    ui_kv "Running [$runCount]" "${running:-none}"
    ui_kv "Queue [$queueCount]" "${queued:-none}"

    logFile="$CASE_DIR/tags/$tag/parametricLogs/run.log"
    mkdir -p "$(dirname "$logFile")" 2>/dev/null || true
    {
        printf '%s  [running %s, queued %s]\n' "$logLine" "$runCount" "$queueCount"
        printf '  Running [%s]: %s\n' "$runCount" "${running:-none}"
        printf '  Queue   [%s]: %s\n' "$queueCount" "${queued:-none}"
        printf '%s\n' "----------------------------------------------------------------"
    } >> "$logFile"

    SUITE_REPORTED[$key]=1
}

suite_report_finished_cases() {
    local i tag caseName key

    for ((i=0;i<${#SUITE_Q_TAG[@]};i++)); do
        tag=${SUITE_Q_TAG[$i]}
        caseName=${SUITE_Q_CASE[$i]}
        key="$tag|$caseName"
        [ -n "${SUITE_REPORTED[$key]+x}" ] && continue

        PARAMETRIC_STATUS_DIR="$CASE_DIR/tags/$tag/parametricStatus" \
            status_load "$caseName"

        case "$ST_STATE" in
            DONE|FAILED)
                suite_report_case_result "$tag" "$caseName"
                ;;
        esac
    done
}

suite_case_state() {
    local tag=$1
    local caseName=$2
    local statusFile="$CASE_DIR/tags/$tag/parametricStatus/${caseName}.status"
    local table="$CASE_DIR/tags/$tag/paramDatabase/paramTable.csv"

    if [ -f "$statusFile" ]; then
        PARAMETRIC_STATUS_DIR="$CASE_DIR/tags/$tag/parametricStatus" \
            status_load "$caseName"
        printf '%s' "${ST_STATE:-QUEUED}"
        return 0
    fi

    if [ -f "$table" ]; then
        awk -F, -v c="$caseName" '
            NR==1 { for (i=1; i<=NF; i++) if ($i=="status") s=i }
            NR>1 && $1==c { print $s; exit }
        ' "$table"
        return 0
    fi

    table="$CASE_DIR/paramDatabase/paramTable.csv"
    if [ -f "$table" ]; then
        awk -F, -v c="$caseName" -v t="$tag" '
            NR==1 {
                for (i=1; i<=NF; i++) {
                    if ($i=="status") s=i
                    if ($i=="tag") g=i
                }
            }
            NR>1 && $1==c && (!g || $g==t) { print $s; exit }
        ' "$table"
        return 0
    fi

    printf 'QUEUED'
}

suite_merge_table_by_name() {
    local src=$1
    local dst=$2
    local tag=$3
    local tmp="${dst}.merge.$$"
    local line caseName key col
    local -a fields=()
    local -a srcCols=() dstCols=() unionCols=() order=()
    local -A data=()
    local -A seen=()
    local -A srcIndex=() dstIndex=()
    local srcTagIndex=-1 dstTagIndex=-1
    local i

    [ -f "$src" ] || return 1

    IFS= read -r line < "$src" || return 1
    IFS=, read -r -a fields <<< "$line"
    [ "${fields[0]:-}" == "caseName" ] || return 1
    for ((i=1;i<${#fields[@]};i++)); do
        if [ "${fields[$i]}" == "tag" ]; then
            srcTagIndex=$i
        else
            srcCols+=("${fields[$i]}")
            srcIndex["${fields[$i]}"]=$i
        fi
    done

    if [ -f "$dst" ]; then
        IFS= read -r line < "$dst" || return 1
        IFS=, read -r -a fields <<< "$line"
        [ "${fields[0]:-}" == "caseName" ] || return 1
        for ((i=1;i<${#fields[@]};i++)); do
            if [ "${fields[$i]}" == "tag" ]; then
                dstTagIndex=$i
            else
                dstCols+=("${fields[$i]}")
                dstIndex["${fields[$i]}"]=$i
            fi
        done
    else
        dstCols=("${srcCols[@]}")
        for col in "${srcCols[@]}"; do
            dstIndex["$col"]=${srcIndex["$col"]}
        done
    fi

    unionCols=("${dstCols[@]}")
    for col in "${srcCols[@]}"; do
        case " ${unionCols[*]} " in
            *" $col "*) ;;
            *) unionCols+=("$col") ;;
        esac
    done

    if [ -f "$dst" ]; then
        while IFS= read -r line; do
            [ -z "$line" ] && continue
            IFS=, read -r -a fields <<< "$line"
            caseName=${fields[0]:-}
            [ -z "$caseName" ] && continue
            [ "$caseName" == "caseName" ] && continue
            if [ -z "${seen[$caseName]:-}" ]; then order+=("$caseName"); seen[$caseName]=1; fi
            for col in "${dstCols[@]}"; do
                key="$caseName"$'\x1f'"$col"
                data["$key"]=${fields[${dstIndex[$col]}]:-}
            done
            key="$caseName"$'\x1f'"tag"
            if [ "$dstTagIndex" -ge 0 ]; then
                data["$key"]=${fields[$dstTagIndex]:-}
            else
                data["$key"]=""
            fi
        done < <(tail -n +2 "$dst")
    fi

    while IFS= read -r line; do
        [ -z "$line" ] && continue
        IFS=, read -r -a fields <<< "$line"
        caseName=${fields[0]:-}
        [ -z "$caseName" ] && continue
        [ "$caseName" == "caseName" ] && continue
        if [ -z "${seen[$caseName]:-}" ]; then order+=("$caseName"); seen[$caseName]=1; fi
        for col in "${srcCols[@]}"; do
            key="$caseName"$'\x1f'"$col"
            data["$key"]=${fields[${srcIndex[$col]}]:-}
        done
        key="$caseName"$'\x1f'"tag"
        if [ "$srcTagIndex" -ge 0 ] && [ -n "${fields[$srcTagIndex]:-}" ]; then
            data["$key"]=${fields[$srcTagIndex]}
        else
            data["$key"]=$tag
        fi
    done < <(tail -n +2 "$src")

    {
        local -a headerRow=("caseName" "tag")
        local -a row=()
        headerRow+=("${unionCols[@]}")
        ( IFS=,; printf '%s\n' "${headerRow[*]}" )
        for caseName in "${order[@]}"; do
            row=("$caseName" "${data["$caseName"$'\x1f'"tag"]:-}")
            for col in "${unionCols[@]}"; do
                row+=("${data["$caseName"$'\x1f'"$col"]:-}")
            done
            ( IFS=,; printf '%s\n' "${row[*]}" )
        done
    } > "$tmp" || return 1

    mv "$tmp" "$dst"
}

suite_merge_tags() {
    local tag tagDir src dst base
    local tmpDst
    local mergedCases=0 mainCases=0
    local matrix="$CASE_DIR/paramDatabase/caseMatrix.csv"
    local table="$CASE_DIR/paramDatabase/paramTable.csv"
    local -a tagWithData=()

    # Validate tag databases first.  Tags whose output was already merged
    # are allowed to have no result folders.
    for tag in "${SUITE_TAGS[@]}"; do
        tagDir="$CASE_DIR/tags/$tag"

        if [ -d "$tagDir/parametricStatus" ] && \
           [ -n "$(find "$tagDir/parametricStatus" -mindepth 1 -maxdepth 1 -name '*.status' -print -quit 2>/dev/null)" ]; then
            ui_error "Tag $tag has unfinished or failed cases; cannot merge"
            return 1
        fi

        # A tag with FAILED rows is written to its database but not merged: the
        # failed cases must be rerun (-r) first.
        if [ -f "$tagDir/paramDatabase/paramTable.csv" ]; then
            local failedRows
            failedRows=$(awk -F, 'NR==1 { for (i=1;i<=NF;i++) if ($i=="status") s=i; next } s && $s=="FAILED" { n++ } END { print n+0 }' "$tagDir/paramDatabase/paramTable.csv")
            if [ "${failedRows:-0}" -gt 0 ]; then
                ui_error "Tag $tag has $failedRows failed case(s); rerun them with  allParametric -r -T $tag  before merging"
                return 1
            fi
        fi

        if [ ! -f "$tagDir/paramDatabase/caseMatrix.csv" ] || \
           [ ! -f "$tagDir/paramDatabase/paramTable.csv" ]; then
            if { [ -d "$tagDir/parametricStudy" ] && \
                 [ -n "$(find "$tagDir/parametricStudy" -mindepth 1 -maxdepth 1 -type d -print -quit 2>/dev/null)" ]; } || \
               { [ -d "$tagDir/parametricWork" ] && \
                 [ -n "$(find "$tagDir/parametricWork" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]; }; then
                ui_error "Tag $tag has unfinished or failed cases; cannot merge"
                return 1
            fi
            ui_info "Tag $tag has no new results to merge"
            continue
        fi

        tagWithData+=("$tag")
    done

    if [ ${#tagWithData[@]} -eq 0 ]; then
        ui_info "No tag results to merge"
        return 0
    fi

    mkdir -p "$CASE_DIR/parametricStudy" "$CASE_DIR/paramDatabase" \
             "$CASE_DIR/parametricLogs" || return 1

    # The main matrix/table are expanded by column name during the merge, so
    # a second batch of tags may add new parameters or calculationScript keys.

    # Copy archives, replacing an older copy of the same case if it exists.
    for tag in "${tagWithData[@]}"; do
        tagDir="$CASE_DIR/tags/$tag"
        for src in "$tagDir"/parametricStudy/"$SUITE_PREFIX"[0-9]*; do
            [ -d "$src" ] || continue
            base=${src##*/}
            dst="$CASE_DIR/parametricStudy/$base"
            tmpDst="$CASE_DIR/parametricStudy/.merge.$$.$base"

            rm -rf "$tmpDst"
            cp -a "$src" "$tmpDst" || {
                rm -rf "$tmpDst"
                ui_error "Failed to copy $src"
                return 1
            }
            rm -rf "$dst"
            mv "$tmpDst" "$dst" || return 1
        done
    done

    # Merge matrices and result tables.  Existing rows are replaced so that
    # a rerun copied from a tag overwrites the older main result.
    for tag in "${tagWithData[@]}"; do
        tagDir="$CASE_DIR/tags/$tag"

        if [ -f "$tagDir/paramDatabase/paramTable.csv" ]; then
            mergedCases=$((mergedCases + $(wc -l < "$tagDir/paramDatabase/paramTable.csv") - 1))
        fi

        suite_merge_table_by_name "$tagDir/paramDatabase/caseMatrix.csv" "$matrix" "$tag" || {
            ui_error "Failed to merge caseMatrix for tag $tag"
            return 1
        }
        suite_merge_table_by_name "$tagDir/paramDatabase/paramTable.csv" "$table" "$tag" || {
            ui_error "Failed to merge paramTable for tag $tag"
            return 1
        }

        if [ -d "$tagDir/parametricLogs" ]; then
            cp -a "$tagDir/parametricLogs/." "$CASE_DIR/parametricLogs/" 2>/dev/null || true
        fi
        if [ -d "$tagDir/coreScalingLogs" ]; then
            cp -a "$tagDir/coreScalingLogs" "$CASE_DIR/" 2>/dev/null || true
        fi
    done

    # All copies and merges succeeded; remove the per-tag result output.
    for tag in "${SUITE_TAGS[@]}"; do
        tagDir="$CASE_DIR/tags/$tag"
        rm -rf "$tagDir/parametricStudy" "$tagDir/paramDatabase"
        rm -rf "$tagDir/parametricWork" "$tagDir/parametricLogs" "$tagDir/parametricStatus"
        rm -rf "$tagDir/coreScalingLogs"
        rm -f "$SUITE_ROOT/tags/$tag.status"
    done

    # Drop empty generated folders left behind by the merge.
    local emptyDir
    for emptyDir in parametricStudy parametricWork parametricLogs parametricStatus coreScalingLogs; do
        if [ -d "$CASE_DIR/$emptyDir" ] && \
           [ -z "$(find "$CASE_DIR/$emptyDir" -mindepth 1 -print -quit 2>/dev/null)" ]; then
            rmdir "$CASE_DIR/$emptyDir" 2>/dev/null || true
        fi
    done

    suite_rebuild_case_index
    suite_write_summary_all
    suite_write_cases_csv

    [ -f "$table" ] && mainCases=$(( $(wc -l < "$table") - 1 ))

    history_log "Tags merged" \
        "Tags: ${tagWithData[*]}" \
        "Merged cases: $mergedCases" \
        "Main cases: $mainCases"

    ui_ok "Merged tagged results into main parametricStudy/ and paramDatabase/"
}

suite_print_case_table() {
    local i j tag caseName details state node
    local -a names=()
    local -a vals=()
    local -a rowTags=() rowCases=() rowStates=() rowNodes=() rowParams=()
    local maxTag=3 maxCase=4 maxState=7 maxNode=4 maxParams=10
    local fixed paramWidth paramHeader

    for ((i=0;i<${#SUITE_Q_TAG[@]};i++)); do
        tag=${SUITE_Q_TAG[$i]}
        caseName=${SUITE_Q_CASE[$i]}
        read -r -a names <<< "${SUITE_PARAM_LIST[$tag]:-}"
        read -r -a vals <<< "${SUITE_Q_VALUES[$i]}"
        details=""
        for ((j=0;j<${#names[@]};j++)); do
            [ -n "$details" ] && details+=" "
            details+="${names[$j]}=${vals[$j]:-}"
        done
        state=$(suite_case_state "$tag" "$caseName")
        node=$(suite_case_node "$tag" "$caseName")

        rowTags+=("$tag")
        rowCases+=("$caseName")
        rowStates+=("$state")
        rowNodes+=("$node")
        rowParams+=("$details")

        [ "${#tag}" -gt "$maxTag" ] && maxTag=${#tag}
        [ "${#caseName}" -gt "$maxCase" ] && maxCase=${#caseName}
        [ "${#state}" -gt "$maxState" ] && maxState=${#state}
        [ "${#node}" -gt "$maxNode" ] && maxNode=${#node}
        [ "${#details}" -gt "$maxParams" ] && maxParams=${#details}
    done

    [ "$maxTag" -gt 24 ] && maxTag=24
    [ "$maxCase" -gt 16 ] && maxCase=16
    [ "$maxState" -gt 9 ] && maxState=9
    [ "$maxNode" -gt 16 ] && maxNode=16

    # 2 indent + Tag + Case + State + Node + four separating spaces.
    fixed=$((2 + maxTag + 1 + maxCase + 1 + maxState + 1 + maxNode + 1))
    paramWidth=$((UI_WIDTH - fixed))
    while [ "$paramWidth" -lt 10 ] && \
          { [ "$maxTag" -gt 8 ] || [ "$maxCase" -gt 8 ] || [ "$maxNode" -gt 8 ]; }; do
        if [ "$maxTag" -gt 8 ]; then
            maxTag=$((maxTag - 1))
        elif [ "$maxCase" -gt 8 ]; then
            maxCase=$((maxCase - 1))
        elif [ "$maxNode" -gt 8 ]; then
            maxNode=$((maxNode - 1))
        fi
        fixed=$((2 + maxTag + 1 + maxCase + 1 + maxState + 1 + maxNode + 1))
        paramWidth=$((UI_WIDTH - fixed))
    done
    [ "$paramWidth" -lt 5 ] && paramWidth=5
    [ "$paramWidth" -gt "$maxParams" ] && paramWidth=$maxParams

    paramHeader="Parameters"
    [ "$paramWidth" -lt 10 ] && paramHeader="Params"

    ui_section "Suite cases"
    {
    printf '  %-*s %-*s %-*s %-*s %s\n' \
        "$maxTag" "Tag" "$maxCase" "Case" "$maxState" "State" \
        "$maxNode" "Node" "$paramHeader"

    for ((i=0;i<${#rowTags[@]};i++)); do
        printf '  %-*s %-*s %-*s %-*s %s\n' \
            "$maxTag" "$(ui_fit "${rowTags[$i]}" "$maxTag")" \
            "$maxCase" "$(ui_fit "${rowCases[$i]}" "$maxCase")" \
            "$maxState" "$(ui_fit "${rowStates[$i]}" "$maxState")" \
            "$maxNode" "$(ui_fit "${rowNodes[$i]}" "$maxNode")" \
            "$(ui_fit "${rowParams[$i]}" "$paramWidth")"
    done
    } | ui_paint
}

suite_write_cases_csv() {
    local index="$SUITE_ROOT/caseIndex.csv"
    local out="$SUITE_ROOT/cases.csv"
    local tag caseName number state node reason statusFile

    {
        printf 'tag,caseName,number,status,node,reason\n'
        if [ -f "$index" ]; then
            while IFS=, read -r tag caseName number; do
                [ "$tag" == "tag" ] && continue
                [ -z "$tag" ] && continue
                state=$(suite_case_state "$tag" "$caseName")
                node=$(suite_case_node "$tag" "$caseName")
                reason=""
                statusFile="$CASE_DIR/tags/$tag/parametricStatus/${caseName}.status"
                if [ -f "$statusFile" ]; then
                    PARAMETRIC_STATUS_DIR="$CASE_DIR/tags/$tag/parametricStatus" \
                        status_load "$caseName"
                    reason=${ST_REASON:-}
                fi
                reason=${reason//$'\n'/ }
                reason=${reason//$'\r'/ }
                reason=${reason//,/;}
                printf '%s,%s,%s,%s,%s,%s\n' \
                    "$tag" "$caseName" "$number" "$state" "$node" "$reason"
            done < "$index"
        fi
    } > "$out"
}

suite_load_timezone() {
    local tz

    tz=$(foamDictionary "$CASE_DIR/system/paramDict" -entry logTimeZone -value 2>/dev/null | tr -d '"[:space:]')
    LOG_TIMEZONE=$(parametric_resolve_timezone "${tz:-${LOG_TIMEZONE:-Asia/Kolkata}}")
    TZ="$LOG_TIMEZONE"
    export LOG_TIMEZONE TZ
}

# Start, end and duration of this run as history lines (end = now)
suite_time_lines() {
    local now
    now=$(date +%s)
    printf 'Started: %s\n' "$(fmt_wallclock "${SUITE_START_EPOCH:-$now}")"
    printf 'Finished: %s\n' "$(fmt_wallclock "$now")"
    printf 'Elapsed: %s\n' "$(fmt_duration $(( now - ${SUITE_START_EPOCH:-$now} )))"
}

suite_run() {
    local tag
    local start next maxInTag
    local tagQueue
    local suiteRc=0
    SCHED_RESUME=0
    SUITE_INTERRUPTED=0
    SUITE_LOCAL_PIDS=()

    suite_load_timezone

    suite_lock || return 1
    trap 'suite_on_exit' EXIT
    trap 'SUITE_INTERRUPTED=1' INT TERM

    if ! suite_read_tags; then
        suite_unlock
        return 1
    fi

    if ! suite_validate_tags; then
        suite_unlock
        return 1
    fi

    check_warn_unknown_keys
    if ! param_check_suite; then
        suite_unlock
        return 1
    fi

    # import what earlier runs took, before they are backed up or deleted
    timings_seed 2>/dev/null || true

    SUITE_START_EPOCH=$(date +%s)
    mapfile -t histMeta < <(history_metadata_bullets)
    history_log "Suite run started" \
        "Mode: $MODE" \
        "Tags: ${SUITE_TAGS[*]}" \
        "Tag details:" \
        "$(for tag in "${SUITE_TAGS[@]}"; do printf '  %s: %s rank(s) per case, prefix %s; Run tag: %s; Comment: %s; Note: %s\n' \
            "$tag" "${SUITE_TAG_PROCESSORS[$tag]:-?}" "$(suite_tag_prefix "$tag")" \
            "$(suite_dict_simple "$CASE_DIR/tags/$tag/system/paramDict" runTag)" \
            "$(suite_dict_simple "$CASE_DIR/tags/$tag/system/paramDict" runComment)" \
            "$(suite_dict_simple "$CASE_DIR/tags/$tag/system/paramDict" authorNote)"; done)" \
        "${histMeta[@]}"

    mkdir -p "$SUITE_ROOT/logs" "$SUITE_ROOT/tags"
    if [ "$MODE" == "--delete" ]; then
        suite_adopt_orphans discard
    else
        suite_adopt_orphans
    fi
    rm -rf "$SUITE_ROOT/running"
    declare -gA SUITE_COUNTS=()
    declare -gA SUITE_CASE_NODE=()
    declare -gA SUITE_REPORTED=()
    SUITE_Q_TAG=()
    SUITE_Q_CASE=()
    SUITE_Q_VALUES=()

    SUITE_ID="${SUITE_ID:-$(date +%Y%m%dT%H%M%S)-$$-$RANDOM}"
    export SUITE_ID
    SUITE_LOCAL_NODE="${SUITE_LOCAL_NODE:-$(parametric_node_label)}"
    export SUITE_LOCAL_NODE

    if [ "$MODE" == "--delete" ] && suite_has_existing_results; then
        if ! confirm_delete "Delete previous tag and main results, backups, and temporary work/log/status folders for this suite?" "$(basename "$CASE_DIR")"; then
            ui_info "Aborted"
            suite_unlock
            return 1
        fi
    fi

    # Look for cases whose parameter values already exist, and let the user
    # decide, before anything is backed up, deleted or numbered.
    suite_resolve_repeats
    case $? in
        0) ;;
        *) suite_unlock; return 1 ;;
    esac

    suite_prepare_main_results

    if ! suite_prepare_tags; then
        suite_unlock
        return 1
    fi

    start=$(suite_highest_number "$SUITE_PREFIX")
    next=$((start + 1))

    for tag in "${SUITE_TAGS[@]}"; do
        tagQueue="$SUITE_ROOT/queue.$tag.tmp"
        rm -f "$tagQueue"
        if ! suite_generate_tag_cases "$tag" "$next" "$tagQueue"; then
            ui_error "Case generation failed for tag $tag"
            suite_unlock
            return 1
        fi
        maxInTag=$start
        if [ -f "$tagQueue" ]; then
            local caseName values number
            while IFS=$'\t' read -r caseName values; do
                number=${caseName#"$SUITE_PREFIX"}
                [[ "$number" =~ ^[0-9]+$ ]] || continue
                [ "$number" -gt "$maxInTag" ] && maxInTag=$number
            done < "$tagQueue"
        fi
        next=$((maxInTag + 1))
    done

    suite_build_queue
    rm -f "$SUITE_ROOT"/skip.*

    if [ ${#SUITE_Q_CASE[@]} -eq 0 ]; then
        ui_info "Every new case was skipped as a repeat; nothing to run"
        history_log "Suite run: nothing to run" \
            "Tags: ${SUITE_TAGS[*]}" \
            "Every new case repeated existing parameter values and was skipped"
        suite_unlock
        trap - EXIT INT TERM
        return 0
    fi

    history_log "Suite execution" \
        "Tags: ${SUITE_TAGS[*]}" \
        "Cases: ${#SUITE_Q_CASE[@]}" \
        "Execution: $(distributed_enabled && echo "distributed (nodes file: $(distributed_nodes_file))" || echo local)" \
        "Cases per tag:" \
        "$(for tag in "${SUITE_TAGS[@]}"; do
            names=$(for ((qi=0;qi<${#SUITE_Q_TAG[@]};qi++)); do [ "${SUITE_Q_TAG[$qi]}" == "$tag" ] && printf '%s\n' "${SUITE_Q_CASE[$qi]}"; done)
            printf '  %s: %s case(s) %s\n' "$tag" "$(printf '%s' "$names" | grep -c . || true)" \
                "$(printf '%s\n' "$names" | suite_format_case_ranges)"
        done)" \
        "Suite ID: $SUITE_ID"

    if distributed_enabled; then
        distributed_init || {
            suite_unlock
            return 1
        }
        suite_load_tag_affinity || {
            suite_unlock
            return 1
        }
    else
        DIST_ENABLED=0
        if ! suite_available_cores; then
            suite_unlock
            return 1
        fi
    fi

    suite_init_tag_statuses
    suite_rebuild_case_index

    if [ "$DIST_ENABLED" -eq 0 ]; then
        local q
        for ((q=0;q<${#SUITE_Q_TAG[@]};q++)); do
            SUITE_CASE_NODE["${SUITE_Q_TAG[$q]}|${SUITE_Q_CASE[$q]}"]=$(suite_local_node_label)
        done
    fi

    ui_section "Parameter summary"
    for tag in "${SUITE_TAGS[@]}"; do
        param_print_summary "$CASE_DIR/tags/$tag" "tag $tag"
    done

    ui_section "Suite plan"
    ui_kv "Tags" "${SUITE_TAGS[*]}"
    ui_kv "Suite ID" "$SUITE_ID"
    ui_kv "Start time" "$(fmt_wallclock "${SUITE_START_EPOCH:-$(date +%s)}")"
    ui_kv "Cases" "${#SUITE_Q_TAG[@]}"
    if [ "$SUITE_MIN_PROCESSORS" -eq "$SUITE_MAX_PROCESSORS" ]; then
        ui_kv "Processors / case" "$SUITE_MAX_PROCESSORS"
    else
        ui_kv "Processors / case" "$SUITE_MIN_PROCESSORS..$SUITE_MAX_PROCESSORS (per tag)"
    fi
    local storeTags=""
    for tag in "${SUITE_TAGS[@]}"; do
        if is_true "$(suite_tag_value "$tag" storeAllTime | tr -d '[:space:]')"; then
            storeTags+="${storeTags:+, }$tag"
        fi
    done
    ui_kv "Store all time" "${storeTags:-no}"
    ui_kv "Concurrent cases" "$SUITE_MAX_PARALLEL"
    ui_kv "Execution" "$([ "$DIST_ENABLED" -eq 1 ] && printf 'distributed' || printf 'local')"
    if [ "$DIST_ENABLED" -eq 0 ]; then
        ui_kv "Available cores" "${SUITE_AVAILABLE_CORES:-?}"
        ui_kv "Safe ranks" "${SUITE_LOCAL_SAFE_RANKS:-?}"
    fi
    if [ "$DIST_ENABLED" -eq 1 ]; then
        ui_kv "Worker runtime" "$DIST_RUNTIME"
        if [ "$DIST_RUNTIME" == "container" ]; then
            ui_kv "Container image" "$DIST_CONTAINER_IMAGE"
            ui_kv "Container mount" "$DIST_CONTAINER_MOUNT"
            ui_kv "Allmake" "$([ "$DIST_CONTAINER_ALLMAKE" -eq 1 ] && printf 'yes' || printf 'no')"
        fi
    fi
    distributed_print_plan
    if [ "$SUITE_MIN_PROCESSORS" -ne "$SUITE_MAX_PROCESSORS" ]; then
        ui_section "Tag processors"
        for tag in "${SUITE_TAGS[@]}"; do
            printf '  %-24s %s\n' "$tag" "${SUITE_TAG_PROCESSORS[$tag]:-?}"
        done
    fi
    if [ "${SUITE_AFFINITY_ENABLED:-0}" -eq 1 ]; then
        ui_section "Tag affinity"
        for tag in "${SUITE_TAGS[@]}"; do
            value=${SUITE_TAG_ALLOWED[$tag]:-}
            [ -z "$value" ] && value="all nodes"
            [ "$value" == "__ALL__" ] && value="all nodes"
            printf '  %-24s %s\n' "$tag" "$value"
        done
        ui_kv "Affinity fallback" "$([ "${SUITE_AFFINITY_FALLBACK:-1}" -eq 1 ] && echo yes || echo 'no (strict)')"
    fi
    if [ ${#SUITE_Q_CASE[@]} -gt 0 ]; then
        ui_kv "First case" "${SUITE_Q_CASE[0]}"
        ui_kv "Last case" "${SUITE_Q_CASE[$((${#SUITE_Q_CASE[@]} - 1))]}"
    else
        ui_kv "Cases" "none"
    fi

    # A tag with failed cases is still written; the failed cases are marked FAILED.
    SUITE_SAVE_FAILED_TAGS=1

    declare -gA SUITE_TAG_DONE=()
    declare -gA SUITE_TAG_FAILED=()

    suite_print_case_table

    if [ "$DIST_ENABLED" -eq 1 ]; then
        if ! distributed_run_queue && [ "${SUITE_INTERRUPTED:-0}" -ne 1 ]; then
            ui_error "Distributed execution failed"
            suiteRc=1
        fi
    else
        suite_run_queue
    fi

    if [ "${SUITE_INTERRUPTED:-0}" -eq 1 ]; then
        suite_handle_interrupt "Suite run"
        suite_unlock
        trap - EXIT INT TERM
        return 130
    fi

    sched_report

    for tag in "${SUITE_TAGS[@]}"; do
        suite_update_tag_status "$tag"
    done

    local -a failedLines=()
    suite_collect_failures failedLines

    for tag in "${SUITE_TAGS[@]}"; do
        suite_finalize_tag "$tag" || true
        suite_write_tag_final_status "$tag"
    done

    suite_rebuild_case_index
    suite_write_summary_all
    suite_write_cases_csv
    suite_print_case_table

    if suite_merge_enabled; then
        if ! suite_merge_tags; then
            ui_error "Tag merge failed; tag outputs were kept"
            suiteRc=1
        fi
    fi

    local highest
    highest=$(suite_highest_number "$SUITE_PREFIX")

    {
        printf 'prefix=%s\n' "$SUITE_PREFIX"
        printf 'lastCase=%s\n' "$highest"
        printf 'nextCase=%s\n' "$((highest + 1))"
    } > "$SUITE_ROOT/sequence"

    local endEpoch
    endEpoch=$(date +%s)
    ui_section "Suite summary"
    ui_kv "Tags" "${SUITE_TAGS[*]}"
    ui_kv "Start time" "$(fmt_wallclock "${SUITE_START_EPOCH:-$endEpoch}")"
    ui_kv "End time" "$(fmt_wallclock "$endEpoch")"
    ui_kv "Duration" "$(fmt_duration $(( endEpoch - ${SUITE_START_EPOCH:-$endEpoch} )))"
    ui_kv "Highest case" "${SUITE_PREFIX}${highest}"
    ui_kv "Next case" "${SUITE_PREFIX}$((highest + 1))"
    ui_kv "Summary" "$SUITE_ROOT/summary.csv"
    ui_kv "Case index" "$SUITE_ROOT/cases.csv"
    suite_print_summary_rows
    suite_print_run_metadata

    for tag in "${SUITE_TAGS[@]}"; do
        [ "${SUITE_TAG_FAILED[$tag]:-0}" -gt 0 ] && suiteRc=1
    done

    local histStatus="completed"
    [ "$suiteRc" -ne 0 ] && histStatus="completed with failures"
    history_log "Suite run $histStatus" \
        "Tags: ${SUITE_TAGS[*]}" \
        "Cases: ${#SUITE_Q_CASE[@]}" \
        "$(suite_time_lines)" \
        "Highest case: ${SUITE_PREFIX}${highest}" \
        "$(sched_history_lines)" \
        "$(suite_result_history_lines)" \
        "$([ ${#failedLines[@]} -gt 0 ] && printf 'Failed cases:\n')" \
        "$([ ${#failedLines[@]} -gt 0 ] && printf '  %s\n' "${failedLines[@]}")"

    suite_unlock
    trap - EXIT
    return "$suiteRc"
}

suite_resolve_case() {
    local query=$1
    local tag=""
    local caseName=""

    if [[ "$query" == */* ]]; then
        tag=${query%%/*}
        caseName=${query#*/}
        if [ -d "$CASE_DIR/tags/$tag/parametricStudy/$caseName" ]; then
            printf '%s\t%s\n' "$tag" "$caseName"
            return 0
        fi
        # A merged case lives in the main tree; it must belong to that tag.
        if [ -d "$CASE_DIR/parametricStudy/$caseName" ] && \
           [ "$(suite_main_case_tag "$caseName")" == "$tag" ]; then
            printf '%s\t%s\n' "$tag" "$caseName"
            return 0
        fi
        return 1
    fi

    local matches=0
    local d
    shopt -s nullglob
    for d in "$CASE_DIR"/tags/*/parametricStudy/"$query"; do
        [ -d "$d" ] || continue
        tag=$(basename "$(dirname "$(dirname "$d")")")
        caseName=$(basename "$d")
        matches=$((matches + 1))
    done
    shopt -u nullglob

    if [ "$matches" -eq 1 ]; then
        printf '%s\t%s\n' "$tag" "$caseName"
        return 0
    fi

    if [ -f "$SUITE_ROOT/caseIndex.csv" ]; then
        local indexPathTag indexPathCase
        while IFS=, read -r indexPathTag indexPathCase number; do
            [ "$indexPathTag" == "tag" ] && continue
            if [ "$indexPathCase" == "$query" ]; then
                matches=$((matches + 1))
                tag=$indexPathTag
                caseName=$indexPathCase
            fi
        done < "$SUITE_ROOT/caseIndex.csv"
    fi

    if [ "$matches" -ne 1 ]; then
        return 1
    fi

    printf '%s\t%s\n' "$tag" "$caseName"
}

suite_remove_table_row() {
    local table=$1
    local caseName=$2
    local tag=$3
    local tmp="${table}.tmp"

    [ -f "$table" ] || return 0

    if [ -n "$tag" ] && [ "$(head -n 1 "$table" | cut -d, -f2)" == "tag" ]; then
        awk -F, -v c="$caseName" -v t="$tag" \
            'NR==1 || !($1==c && $2==t)' "$table" > "$tmp" && mv "$tmp" "$table"
    else
        awk -F, -v c="$caseName" 'NR==1 || $1 != c' "$table" > "$tmp" && mv "$tmp" "$table"
    fi
}

suite_delete_case_from_tag() {
    local tag=$1
    local caseName=$2
    local tagDir="$CASE_DIR/tags/$tag"
    local matrix="$tagDir/paramDatabase/caseMatrix.csv"

    if [ -z "$tag" ] || [ -z "$caseName" ]; then
        ui_error "Cannot delete a case without a tag and case name"
        return 1
    fi

    if [[ "$caseName" == */* ]] || [[ "$caseName" == *..* ]]; then
        ui_error "Unsafe case name: $caseName"
        return 1
    fi

    # Merged results live only in the main result tree.
    if [ ! -d "$tagDir/parametricStudy/$caseName" ] && \
       [ -d "$CASE_DIR/parametricStudy/$caseName" ]; then
        rm -rf "$CASE_DIR/parametricStudy/$caseName"
        rm -f "$CASE_DIR/parametricStatus/${caseName}.status"
        rm -f "$CASE_DIR"/parametricLogs/*"${caseName}"* 2>/dev/null || true

        # Remove the rows directly.  Rebuilding the table from the main
        # paramDict can fail when later tag batches added parameters that the
        # main paramDict does not list.
        suite_remove_table_row "$CASE_DIR/paramDatabase/caseMatrix.csv" "$caseName" "$tag"
        suite_remove_table_row "$CASE_DIR/paramDatabase/paramTable.csv" "$caseName" "$tag"

        return 0
    fi

    rm -rf "$tagDir/parametricStudy/$caseName"
    rm -f "$tagDir/parametricStatus/${caseName}.status"
    rm -f "$tagDir"/parametricLogs/*"${caseName}"* 2>/dev/null || true

    suite_remove_table_row "$matrix" "$caseName" ""
    suite_remove_table_row "$tagDir/paramDatabase/paramTable.csv" "$caseName" "$tag"

    if [ -f "$SUITE_ROOT/queue.csv" ]; then
        awk -F, -v t="$tag" -v c="$caseName" \
            'NR==1 || !($1==t && $2==c)' \
            "$SUITE_ROOT/queue.csv" > "$SUITE_ROOT/queue.csv.tmp" && \
            mv "$SUITE_ROOT/queue.csv.tmp" "$SUITE_ROOT/queue.csv"
    fi

    mkdir -p "$SUITE_ROOT"
    if [ ! -f "$SUITE_ROOT/deletedCases.csv" ]; then
        printf 'caseName,tag,deletedAt,reason\n' > "$SUITE_ROOT/deletedCases.csv"
    fi
    printf '%s,%s,%s,%s\n' \
        "$caseName" "$tag" "$(fmt_wallclock "$(date +%s)")" "user request" \
        >> "$SUITE_ROOT/deletedCases.csv"

    return 0
}

suite_delete_cases_main() {
    local query caseName matrix
    local -a queries=("$@")

    suite_lock || return 1
    trap 'suite_unlock' EXIT

    local -A seenMain=()
    local -a uniqueQueries=()
    for query in "${queries[@]}"; do
        [ -n "${seenMain[$query]:-}" ] && continue
        seenMain[$query]=1
        uniqueQueries+=("$query")
    done
    queries=("${uniqueQueries[@]}")

    for query in "${queries[@]}"; do
        caseName=$query
        if [[ "$caseName" == */* ]] || [[ "$caseName" == *..* ]]; then
            ui_error "Unsafe case name: $caseName"
            suite_unlock
            return 1
        fi
        if [ ! -d "$CASE_DIR/parametricStudy/$caseName" ]; then
            ui_error "Case not found: $caseName"
            suite_unlock
            return 1
        fi
    done

    ui_section "Delete cases"
    printf '  %-14s %-20s %-24s %s\n' "Case" "Run tag" "Comment" "Note"
    for query in "${queries[@]}"; do
        printf '  %-14s %-20s %-24s %s\n' \
            "$query" \
            "$(suite_case_metadata_value "" "$query" runTag)" \
            "$(suite_case_metadata_value "" "$query" runComment)" \
            "$(suite_case_metadata_value "" "$query" authorNote)"
    done

    if [ "${DRY_RUN:-0}" -eq 1 ]; then
        ui_info "Dry run; nothing was changed"
        suite_unlock
        trap - EXIT
        return 0
    fi

    if ! confirm_delete "Delete these cases and their logs, and update the databases (no backup)?" "${#queries[@]} case(s)"; then
        suite_unlock
        return 1
    fi

    matrix="$CASE_DIR/paramDatabase/caseMatrix.csv"
    local -a histLines=()

    for query in "${queries[@]}"; do
        caseName=$query
        histLines+=("$caseName; Run tag: $(suite_case_metadata_value "" "$caseName" runTag); Comment: $(suite_case_metadata_value "" "$caseName" runComment); Note: $(suite_case_metadata_value "" "$caseName" authorNote)")
        rm -rf "$CASE_DIR/parametricStudy/$caseName"
        rm -f "$CASE_DIR/parametricStatus/${caseName}.status"
        rm -f "$CASE_DIR"/parametricLogs/*"${caseName}"* 2>/dev/null || true

        suite_remove_table_row "$matrix" "$caseName" ""
        suite_remove_table_row "$CASE_DIR/paramDatabase/paramTable.csv" "$caseName" ""
        ui_ok "Deleted $caseName"
    done

    history_log "Cases deleted" \
        "Cases: ${#queries[@]}" \
        "Reason: user request" \
        "Backup: none" \
        "Deleted:" \
        "$(printf '  %s\n' "${histLines[@]}")"

    suite_unlock
    trap - EXIT
    return 0
}

suite_print_delete_cases() {
    local i tag caseName

    ui_section "Delete cases"
    printf '  %-14s %-12s %-20s %-24s %s\n' \
        "Case" "Tag" "Run tag" "Comment" "Note"

    for ((i=0;i<${#resolvedCases[@]};i++)); do
        caseName=${resolvedCases[$i]}
        tag=${resolvedTags[$i]}
        printf '  %-14s %-12s %-20s %-24s %s\n' \
            "$caseName" "$tag" \
            "$(suite_case_metadata_value "$tag" "$caseName" runTag)" \
            "$(suite_case_metadata_value "$tag" "$caseName" runComment)" \
            "$(suite_case_metadata_value "$tag" "$caseName" authorNote)"
    done
}

suite_delete_cases() {
    local query
    local -a queries=("$@")
    local -a resolvedTags=()
    local -a resolvedCases=()
    local tag caseName line

    [ ${#queries[@]} -eq 0 ] && {
        ui_error "No cases supplied to --delete-cases"
        return 1
    }

    if ! suite_is_enabled; then
        suite_delete_cases_main "${queries[@]}"
        return $?
    fi

    suite_lock || return 1
    trap 'suite_unlock' EXIT

    if ! suite_read_tags; then
        suite_unlock
        return 1
    fi
    if ! suite_validate_tags; then
        suite_unlock
        return 1
    fi

    local -A seenQuery=()
    local -a histLines=()
    local i
    for query in "${queries[@]}"; do
        line=$(suite_resolve_case "$query") || {
            ui_error "Case not found or ambiguous: $query"
            suite_unlock
            return 1
        }
        IFS=$'\t' read -r tag caseName <<< "$line"
        [ -n "${seenQuery[$tag|$caseName]:-}" ] && continue
        seenQuery[$tag|$caseName]=1
        resolvedTags+=("$tag")
        resolvedCases+=("$caseName")
    done

    suite_print_delete_cases

    if [ "${DRY_RUN:-0}" -eq 1 ]; then
        ui_info "Dry run; nothing was changed"
        suite_unlock
        trap - EXIT
        return 0
    fi

    if ! confirm_delete "Delete these cases and their logs, and update the databases (no backup)?" "${#resolvedCases[@]} case(s)"; then
        suite_unlock
        return 1
    fi

    for ((i=0;i<${#resolvedCases[@]};i++)); do
        histLines+=("${resolvedTags[$i]}/${resolvedCases[$i]}; Run tag: $(suite_case_metadata_value "${resolvedTags[$i]}" "${resolvedCases[$i]}" runTag); Comment: $(suite_case_metadata_value "${resolvedTags[$i]}" "${resolvedCases[$i]}" runComment); Note: $(suite_case_metadata_value "${resolvedTags[$i]}" "${resolvedCases[$i]}" authorNote)")
        if ! suite_delete_case_from_tag "${resolvedTags[$i]}" "${resolvedCases[$i]}"; then
            ui_error "Failed to delete ${resolvedCases[$i]} from ${resolvedTags[$i]}"
            history_log "Case deletion failed" \
                "Tag: ${resolvedTags[$i]}" \
                "Case: ${resolvedCases[$i]}"
            suite_unlock
            return 1
        fi
        ui_ok "Deleted ${resolvedCases[$i]} from ${resolvedTags[$i]}"
    done

    history_log "Cases deleted" \
        "Cases: ${#resolvedCases[@]}" \
        "Reason: user request" \
        "Backup: none" \
        "Deleted (tag/case):" \
        "$(printf '  %s\n' "${histLines[@]}")"

    suite_rebuild_case_index
    suite_write_summary_all
    suite_write_cases_csv

    if [ -n "${SUITE_PREFIX:-}" ]; then
        local highest
        highest=$(suite_highest_number "$SUITE_PREFIX")
        {
            printf 'prefix=%s\n' "$SUITE_PREFIX"
            printf 'lastCase=%s\n' "$highest"
            printf 'nextCase=%s\n' "$((highest + 1))"
        } > "$SUITE_ROOT/sequence"
    fi

    suite_unlock
    trap - EXIT
    return 0
}

# Rewrite tagCases in the main paramDict.  Comments elsewhere in the file are
# kept.  The list may be empty.  Handles "tagCases (a b);" on one line and a
# list spread over several lines.
suite_set_tag_cases() {
    local -a tags=("$@")
    local dict="$CASE_DIR/system/paramDict"
    local tmp="${dict}.tagCases.$$"
    local list="(${tags[*]})"

    [ ${#tags[@]} -eq 0 ] && list="()"

    if ! grep -qE '^[[:space:]]*tagCases([[:space:]]|\(|;|$)' "$dict"; then
        return 1
    fi

    awk -v new="$list" '
        function emit(last,    c) {
            c = ""
            if (match(last, /;[[:space:]]*\/\/.*$/)) {
                c = substr(last, RSTART + 1)
                sub(/^[[:space:]]+/, "", c)
            }
            printf "tagCases %s;%s\n", new, (c == "" ? "" : " " c)
        }
        BEGIN { state = 0; done = 0 }
        state == 0 && !done && /^[[:space:]]*tagCases([[:space:]]|\(|;|$)/ {
            if ($0 ~ /;/) { emit($0); done = 1; next }
            state = 1
            next
        }
        state == 1 {
            if ($0 ~ /;/) { emit($0); state = 0; done = 1 }
            next
        }
        { print }
    ' "$dict" > "$tmp" && mv "$tmp" "$dict"
}

suite_renumber_table() {
    local table=$1
    local old=$2
    local new=$3
    local tmp="${table}.renumber.$$"

    [ -f "$table" ] || return 0

    awk -F, -v OFS=, -v old="$old" -v new="$new" '
        NR==1 {
            c=0; j=0
            for (i=1; i<=NF; i++) {
                if ($i=="caseName") c=i
                if ($i=="jobId") j=i
            }
            print
            next
        }
        {
            if (c && $c==old) $c=new
            if (j && $j ~ ("-" old "$")) sub("-" old "$", "-" new, $j)
            print
        }
    ' "$table" > "$tmp" && mv "$tmp" "$table"
}

suite_renumber_logs() {
    local dir=$1
    local old=$2
    local new=$3
    local pair from to

    [ -d "$dir" ] || return 0

    for pair in \
        "log.Allrun.$old|log.Allrun.$new" \
        "full.$old.log|full.$new.log" \
        "worker.$old.log|worker.$new.log" \
        "${old}_time.txt|${new}_time.txt" \
        "${old}_calc.txt|${new}_calc.txt"; do
        from=${pair%%|*}
        to=${pair#*|}
        [ -f "$dir/$from" ] || continue
        [ -e "$dir/$to" ] && return 1
        mv "$dir/$from" "$dir/$to" || return 1
    done
    return 0
}

suite_renumber_status() {
    local dir=$1
    local old=$2
    local new=$3

    [ -d "$dir" ] || return 0
    [ -f "$dir/$old.status" ] || return 0
    [ -e "$dir/$new.status" ] && return 1
    mv "$dir/$old.status" "$dir/$new.status"
}

suite_renumber_dir() {
    local dir=$1
    local old=$2
    local new=$3

    [ -d "$dir" ] || return 0
    [ -d "$dir/$old" ] || return 0
    [ -e "$dir/$new" ] && return 1
    mv "$dir/$old" "$dir/$new"
}

suite_tag_in_list() {
    local needle=$1
    shift
    local t

    for t in "$@"; do
        [ "$needle" == "$t" ] && return 0
    done
    return 1
}

suite_main_case_tag() {
    local caseName=$1
    local table="$CASE_DIR/paramDatabase/paramTable.csv"

    [ -f "$table" ] || return 1

    awk -F, -v c="$caseName" '
        $1=="caseName" {
            g=0
            for (i=1; i<=NF; i++) if ($i=="tag") g=i
            next
        }
        $1==c { print $g; exit }
    ' "$table"
}

suite_renumber_check_collision() {
    local tag=$1
    local old=$2
    local new=$3
    shift 3
    local -a ignoreTags=("$@")
    local tagDir="$CASE_DIR/tags/$tag"
    local f target mainTag

    [ "$old" == "$new" ] && return 1

    [ -e "$tagDir/parametricStudy/$new" ] && return 0
    [ -e "$tagDir/parametricStatus/$new.status" ] && return 0
    [ -e "$tagDir/parametricWork/$new" ] && return 0

    if [ -e "$CASE_DIR/parametricStudy/$new" ]; then
        mainTag=$(suite_main_case_tag "$new")
        if [ -z "$mainTag" ] || ! suite_tag_in_list "$mainTag" "${ignoreTags[@]}"; then
            return 0
        fi
    fi
    if [ -e "$CASE_DIR/parametricStatus/$new.status" ]; then
        mainTag=$(suite_main_case_tag "$new")
        if [ -z "$mainTag" ] || ! suite_tag_in_list "$mainTag" "${ignoreTags[@]}"; then
            return 0
        fi
    fi
    if [ -e "$CASE_DIR/parametricWork/$new" ]; then
        mainTag=$(suite_main_case_tag "$new")
        if [ -z "$mainTag" ] || ! suite_tag_in_list "$mainTag" "${ignoreTags[@]}"; then
            return 0
        fi
    fi

    for f in "log.Allrun.$old" "full.$old.log" "worker.$old.log" "${old}_time.txt" "${old}_calc.txt"; do
        target=${f/$old/$new}
        [ -e "$tagDir/parametricLogs/$target" ] && return 0
        if [ -e "$CASE_DIR/parametricLogs/$target" ]; then
            mainTag=$(suite_main_case_tag "$new")
            if [ -z "$mainTag" ] || ! suite_tag_in_list "$mainTag" "${ignoreTags[@]}"; then
                return 0
            fi
        fi
    done

    return 1
}

suite_renumber_case_files() {
    local tag=$1
    local old=$2
    local new=$3
    local tagDir="$CASE_DIR/tags/$tag"
    local meshOld meshNew dir

    suite_renumber_dir "$tagDir/parametricStudy" "$old" "$new" || return 1
    suite_renumber_dir "$CASE_DIR/parametricStudy" "$old" "$new" || return 1
    suite_renumber_status "$tagDir/parametricStatus" "$old" "$new" || return 1
    suite_renumber_status "$CASE_DIR/parametricStatus" "$old" "$new" || return 1
    suite_renumber_dir "$tagDir/parametricWork" "$old" "$new" || return 1
    suite_renumber_dir "$CASE_DIR/parametricWork" "$old" "$new" || return 1
    suite_renumber_logs "$tagDir/parametricLogs" "$old" "$new" || return 1
    suite_renumber_logs "$CASE_DIR/parametricLogs" "$old" "$new" || return 1

    # gridIndependence studies keep the mesh parameters per case.
    for dir in "$tagDir/paramDatabase" "$CASE_DIR/paramDatabase"; do
        meshOld="$dir/${old}_mesh.txt"
        meshNew="$dir/${new}_mesh.txt"
        if [ -f "$meshOld" ]; then
            [ -e "$meshNew" ] && return 1
            mv "$meshOld" "$meshNew" || return 1
        fi
    done

    suite_renumber_table "$tagDir/paramDatabase/caseMatrix.csv" "$old" "$new" || return 1
    suite_renumber_table "$tagDir/paramDatabase/paramTable.csv" "$old" "$new" || return 1
    suite_renumber_table "$CASE_DIR/paramDatabase/caseMatrix.csv" "$old" "$new" || return 1
    suite_renumber_table "$CASE_DIR/paramDatabase/paramTable.csv" "$old" "$new" || return 1
}

suite_case_job_id() {
    local tag=$1
    local caseName=$2
    local table value

    for table in "$CASE_DIR/tags/$tag/paramDatabase/paramTable.csv" \
                 "$CASE_DIR/paramDatabase/paramTable.csv"; do
        [ -f "$table" ] || continue
        value=$(awk -F, -v c="$caseName" -v t="$tag" '
            $1=="caseName" {
                j=0; g=0
                for (i=1; i<=NF; i++) {
                    if ($i=="jobId") j=i
                    if ($i=="tag") g=i
                }
                next
            }
            $1==c && (!g || $g==t) { print $j; exit }
        ' "$table")
        if [ -n "$value" ]; then
            printf '%s' "$value"
            return 0
        fi
    done
}


suite_delete_tags_internal() {
    local -a tags=("$@")
    local tag tagDir caseName stamp i
    local -a remaining=() allTags=() dropPositions=() deletedTags=() deletedCases=()
    local -A seenDeleted=()
    local idxTag number

    SUITE_DELETED_LINES=()
    SUITE_DELETED_CASE_COUNT=0
    SUITE_TAGNODES_NOTE=""

    mapfile -t allTags < <(suite_all_tag_names)
    for ((i=0;i<${#allTags[@]};i++)); do
        if suite_tag_in_list "${allTags[$i]}" "${tags[@]}"; then
            dropPositions+=("$i")
        else
            remaining+=("${allTags[$i]}")
        fi
    done

    # Describe and count while the data still exists.
    for tag in "${tags[@]}"; do
        SUITE_DELETED_LINES+=("$(suite_tag_summary_line "$tag")")
        if [ -f "$SUITE_ROOT/caseIndex.csv" ]; then
            while IFS=, read -r idxTag caseName number; do
                [ "$idxTag" == "tag" ] && continue
                [ "$idxTag" == "$tag" ] || continue
                [ -n "${seenDeleted[$tag|$caseName]:-}" ] && continue
                seenDeleted["$tag|$caseName"]=1
                deletedTags+=("$tag")
                deletedCases+=("$caseName")
            done < "$SUITE_ROOT/caseIndex.csv"
        fi
    done
    SUITE_DELETED_CASE_COUNT=${#deletedCases[@]}

    if [ ${#dropPositions[@]} -gt 0 ] && [ "${UNLIST_TAGS:-0}" -eq 1 ]; then
        if ! suite_set_tag_cases "${remaining[@]}"; then
            ui_error "Could not edit tagCases in system/paramDict (expected a line starting with 'tagCases')"
            return 1
        fi
        suite_drop_tag_node_lines "${dropPositions[*]}" "(${remaining[*]})" || \
            ui_warn "Could not update the tag nodes file; check it by hand (it is positional)"
    fi

    for tag in "${tags[@]}"; do
        tagDir="$CASE_DIR/tags/$tag"

        suite_clean_main_tags "$tag" || true

        rm -rf "$tagDir/parametricStudy" "$tagDir/paramDatabase" \
               "$tagDir/parametricWork" "$tagDir/parametricLogs" \
               "$tagDir/parametricStatus" "$tagDir/coreScalingLogs" \
               "$tagDir/parametricRecovered"
        rm -f "$tagDir/calculationScript.backup"
        rm -f "$SUITE_ROOT/tags/$tag.status"

        if [ "${REMOVE_TAG_DIRS:-0}" -eq 1 ]; then
            rm -rf "$tagDir"
        fi
    done

    distributed_cleanup_remote tags "${tags[@]}" >/dev/null 2>&1 || true

    if [ ${#deletedCases[@]} -gt 0 ]; then
        mkdir -p "$SUITE_ROOT"
        if [ ! -f "$SUITE_ROOT/deletedCases.csv" ]; then
            printf 'caseName,tag,deletedAt,reason\n' > "$SUITE_ROOT/deletedCases.csv"
        fi
        stamp=$(fmt_wallclock "$(date +%s)")
        for ((i=0;i<${#deletedCases[@]};i++)); do
            printf '%s,%s,%s,%s\n' \
                "${deletedCases[$i]}" "${deletedTags[$i]}" "$stamp" "tag deleted" \
                >> "$SUITE_ROOT/deletedCases.csv"
        done
    fi

    suite_refresh_after_edit
    return 0
}

suite_delete_tags() {
    local -a requested=("$@")
    local -a valid=() remaining=() known=()
    local tag unlist=${UNLIST_TAGS:-0}

    [ ${#requested[@]} -eq 0 ] && {
        ui_error "No tags supplied to --delete-tags"
        return 1
    }

    suite_load_timezone
    suite_lock || return 1
    trap 'suite_unlock' EXIT

    suite_read_tag_cases_all
    mapfile -t known < <(suite_all_tags_for_metadata)

    if ! suite_resolve_prefix; then
        ui_error "Cannot determine the case prefix (no tag has a prefix and the main paramDict has none)"
        suite_unlock
        return 1
    fi

    for tag in "${requested[@]}"; do
        case "$tag" in
            ""|.*|*/*)
                ui_error "Invalid tag name: '$tag'"
                suite_unlock
                return 1
                ;;
        esac
        if ! suite_tag_in_list "$tag" "${known[@]}"; then
            ui_error "Tag not found: $tag"
            ui_info "Known tags: ${known[*]:-none}"
            suite_unlock
            return 1
        fi
        suite_tag_in_list "$tag" "${valid[@]}" && continue
        valid+=("$tag")
    done

    for tag in "${SUITE_TAGS[@]}"; do
        suite_tag_in_list "$tag" "${valid[@]}" || remaining+=("$tag")
    done

    suite_rebuild_case_index

    ui_section "Delete the results of tags"
    suite_print_tag_details "${valid[@]}"
    echo
    if [ "$unlist" -eq 1 ]; then
        ui_kv "Tags" "removed from tagCases and tagNodes.conf (--unlist)"
        ui_kv "Tags to keep" "${remaining[*]:-none}"
    else
        ui_kv "Tags" "stay configured in tagCases: they can be run again at once"
    fi
    ui_kv "Tag directories" "$([ "${REMOVE_TAG_DIRS:-0}" -eq 1 ] && echo 'remove (--purge)' || echo 'keep')"
    ui_kv "Backup" "none (deleted data cannot be restored)"
    if [ "$unlist" -eq 1 ] && [ ${#remaining[@]} -eq 0 ]; then
        ui_warn "Every tag is being removed; tagCases becomes empty and the suite has no tags left"
    fi

    if [ "${DRY_RUN:-0}" -eq 1 ]; then
        ui_info "Dry run; nothing was changed"
        suite_unlock
        trap - EXIT
        return 0
    fi

    if ! confirm_delete "Delete the results of these tags (no backup is made)?" "${valid[*]}"; then
        suite_unlock
        return 1
    fi

    if ! suite_delete_tags_internal "${valid[@]}"; then
        ui_error "Tag deletion failed"
        history_log "Tag deletion failed" "Tags: ${valid[*]}"
        suite_unlock
        return 1
    fi

    history_log "Tag results deleted" \
        "Tags: ${valid[*]}" \
        "Cases deleted: ${SUITE_DELETED_CASE_COUNT}" \
        "Tags stay in tagCases: $([ "$unlist" -eq 1 ] && echo 'no (unlisted)' || echo yes)" \
        "Remaining tags: ${remaining[*]:-none}" \
        "Tag directories: $([ "${REMOVE_TAG_DIRS:-0}" -eq 1 ] && echo removed || echo kept)" \
        "Backup: none" \
        "${SUITE_TAGNODES_NOTE}" \
        "Details:" \
        "${SUITE_DELETED_LINES[@]/#/  }"

    ui_ok "Deleted the results of: ${valid[*]}"
    [ "$unlist" -eq 0 ] && ui_info "The tags are still in tagCases; run them with  allParametric -d -T <tag>  or  -a -T <tag>"
    [ -n "$SUITE_TAGNODES_NOTE" ] && ui_info "$SUITE_TAGNODES_NOTE"
    [ "$unlist" -eq 1 ] && [ ${#remaining[@]} -eq 0 ] && ui_info "tagCases is now empty; add tags to tagCases before the next run"
    suite_unlock
    trap - EXIT
    return 0
}

suite_renumber_start() {
    local start=${RENUMBER_START:-}

    if [ -z "$start" ]; then
        start=1
    fi

    if ! [[ "$start" =~ ^[0-9]+$ ]] || [ "$start" -lt 1 ]; then
        ui_error "Start number must be a positive integer"
        return 1
    fi

    printf '%s' "$start"
}

suite_tag_case_list() {
    local tag=$1
    local -A seen=()
    local caseName number table dir base

    table="$CASE_DIR/tags/$tag/paramDatabase/paramTable.csv"
    if [ -f "$table" ]; then
        while IFS=, read -r caseName rest; do
            [ "$caseName" == "caseName" ] && continue
            [ -z "$caseName" ] && continue
            number=${caseName#"$SUITE_PREFIX"}
            [[ "$number" =~ ^[0-9]+$ ]] || continue
            [ -n "${seen[$caseName]:-}" ] && continue
            seen[$caseName]=1
            printf '%s\t%s\n' "$number" "$caseName"
        done < <(tail -n +2 "$table")
    fi

    table="$CASE_DIR/tags/$tag/paramDatabase/caseMatrix.csv"
    if [ -f "$table" ]; then
        while IFS=, read -r caseName rest; do
            [ "$caseName" == "caseName" ] && continue
            [ -z "$caseName" ] && continue
            number=${caseName#"$SUITE_PREFIX"}
            [[ "$number" =~ ^[0-9]+$ ]] || continue
            [ -n "${seen[$caseName]:-}" ] && continue
            seen[$caseName]=1
            printf '%s\t%s\n' "$number" "$caseName"
        done < <(tail -n +2 "$table")
    fi

    shopt -s nullglob
    for dir in "$CASE_DIR/tags/$tag/parametricStudy/${SUITE_PREFIX}"[0-9]*; do
        [ -d "$dir" ] || continue
        base=${dir##*/}
        number=${base#"$SUITE_PREFIX"}
        [[ "$number" =~ ^[0-9]+$ ]] || continue
        [ -n "${seen[$base]:-}" ] && continue
        seen[$base]=1
        printf '%s\t%s\n' "$number" "$base"
    done
    shopt -u nullglob

    shopt -s nullglob
    for dir in "$CASE_DIR/tags/$tag/parametricStatus/${SUITE_PREFIX}"[0-9]*.status; do
        [ -f "$dir" ] || continue
        base=${dir##*/}
        base=${base%.status}
        number=${base#"$SUITE_PREFIX"}
        [[ "$number" =~ ^[0-9]+$ ]] || continue
        [ -n "${seen[$base]:-}" ] && continue
        seen[$base]=1
        printf '%s\t%s\n' "$number" "$base"
    done
    shopt -u nullglob

    table="$CASE_DIR/paramDatabase/paramTable.csv"
    if [ -f "$table" ]; then
        while IFS=, read -r caseName rowTag rest; do
            [ "$caseName" == "caseName" ] && continue
            [ "$rowTag" == "$tag" ] || continue
            [ -z "$caseName" ] && continue
            number=${caseName#"$SUITE_PREFIX"}
            [[ "$number" =~ ^[0-9]+$ ]] || continue
            [ -n "${seen[$caseName]:-}" ] && continue
            seen[$caseName]=1
            printf '%s\t%s\n' "$number" "$caseName"
        done < <(tail -n +2 "$table")
    fi
}

suite_renumber_tags() {
    local -a tags=("$@")
    local tag start tagPrefix
    local -a cases=()
    local counter i line number caseName state newName
    local -A seenNew=()
    local -a known=()

    [ ${#tags[@]} -eq 0 ] && {
        ui_error "No tags supplied to --renumber-tags"
        return 1
    }

    start=$(suite_renumber_start) || return 1

    suite_load_timezone
    suite_lock || return 1
    trap 'suite_unlock' EXIT

    suite_read_tag_cases_all
    mapfile -t known < <(suite_all_tags_for_metadata)

    SUITE_PREFIX=""
    for tag in "${tags[@]}"; do
        case "$tag" in
            ""|.*|*/*)
                ui_error "Invalid tag name: '$tag'"
                suite_unlock
                return 1
                ;;
        esac
        if ! suite_tag_in_list "$tag" "${known[@]}"; then
            ui_error "Tag not found: $tag"
            ui_info "Known tags: ${known[*]:-none}"
            suite_unlock
            return 1
        fi
        if [ ! -d "$CASE_DIR/tags/$tag" ]; then
            ui_error "Tag directory not found: tags/$tag"
            suite_unlock
            return 1
        fi
        if [ ! -f "$CASE_DIR/tags/$tag/system/paramDict" ]; then
            ui_error "Tag paramDict not found: tags/$tag/system/paramDict"
            suite_unlock
            return 1
        fi
        tagPrefix=$(suite_tag_prefix "$tag")
        if [ -z "$tagPrefix" ]; then
            ui_error "Tag $tag has no prefix"
            suite_unlock
            return 1
        fi
        if [ -z "$SUITE_PREFIX" ]; then
            SUITE_PREFIX=$tagPrefix
        elif [ "$tagPrefix" != "$SUITE_PREFIX" ]; then
            ui_error "All tags must use the same prefix (expected '$SUITE_PREFIX', got '$tagPrefix' in '$tag')"
            suite_unlock
            return 1
        fi
    done

    # A tag named twice would be numbered twice.
    local -a uniqueTags=()
    for tag in "${tags[@]}"; do
        suite_tag_in_list "$tag" "${uniqueTags[@]}" || uniqueTags+=("$tag")
    done
    tags=("${uniqueTags[@]}")

    RN_TAG=() RN_OLD=() RN_NEW=() RN_IGNORE_TAGS=()
    counter=$start
    for tag in "${tags[@]}"; do
        mapfile -t cases < <(suite_tag_case_list "$tag" | sort -t$'\t' -k1,1n)
        if [ ${#cases[@]} -eq 0 ]; then
            ui_warn "Tag $tag has no cases to renumber"
            continue
        fi
        for line in "${cases[@]}"; do
            IFS=$'\t' read -r number caseName <<< "$line"
            RN_TAG+=("$tag")
            RN_OLD+=("$caseName")
            RN_NEW+=("${SUITE_PREFIX}${counter}")
            counter=$((counter + 1))
        done
    done

    if [ ${#RN_OLD[@]} -eq 0 ]; then
        ui_error "No cases found for the selected tags"
        suite_unlock
        return 1
    fi

    for ((i=0;i<${#RN_OLD[@]};i++)); do
        newName=${RN_NEW[$i]}
        if [ -n "${seenNew[$newName]:-}" ]; then
            ui_error "Renumbering would create duplicate case name: $newName"
            suite_unlock
            return 1
        fi
        seenNew[$newName]=1
        state=$(suite_case_state "${RN_TAG[$i]}" "${RN_OLD[$i]}")
        case "$state" in
            RUNNING|QUEUED)
                ui_error "Case ${RN_OLD[$i]} in tag ${RN_TAG[$i]} is $state; stop the suite before renumbering"
                suite_unlock
                return 1
                ;;
        esac
    done

    suite_check_rename_targets || { suite_unlock; return 1; }

    ui_section "Renumber tags"
    ui_kv "Tags" "${tags[*]}"
    ui_kv "Start" "$start"
    ui_kv "Backup" "none (the old -> new names are written to parametricHistory.txt)"
    suite_print_renumber_plan RN_TAG RN_OLD RN_NEW

    if [ "$RN_CHANGED" -eq 0 ]; then
        echo
        ui_ok "Nothing to do: the cases are already numbered from $start"
        suite_unlock
        trap - EXIT
        return 0
    fi

    if [ "${DRY_RUN:-0}" -eq 1 ]; then
        ui_info "Dry run; nothing was changed"
        suite_unlock
        trap - EXIT
        return 0
    fi

    if ! confirm_delete "Renumber these cases?"; then
        suite_unlock
        return 1
    fi

    if ! suite_apply_renames; then
        ui_error "Renumbering failed; earlier renames were undone"
        history_log "Case renumbering failed" "Tags: ${tags[*]}" "Start: $start" "Result: rolled back"
        suite_unlock
        return 1
    fi

    suite_refresh_after_edit

    history_log "Cases renumbered" \
        "Tags: ${tags[*]}" \
        "Start: $start" \
        "Cases renamed: $RN_CHANGED (unchanged: $RN_SAME)" \
        "Next case: ${SUITE_PREFIX}$(( start + ${#RN_OLD[@]} ))" \
        "Backup: none" \
        "Renamed (tag: old -> new):" \
        "$(suite_renumber_history_lines)"

    ui_ok "Renumbered $RN_CHANGED case(s)"
    suite_unlock
    trap - EXIT
    return 0
}


suite_merge_command() {
    local highest
    local tag
    local hasResults=0

    suite_lock || return 1
    trap 'suite_unlock' EXIT

    if ! suite_read_tags; then
        suite_unlock
        return 1
    fi
    if ! suite_validate_tags; then
        suite_unlock
        return 1
    fi

    for tag in "${SUITE_TAGS[@]}"; do
        if [ -d "$CASE_DIR/tags/$tag/paramDatabase" ] || \
           [ -d "$CASE_DIR/tags/$tag/parametricStudy" ]; then
            hasResults=1
            break
        fi
    done

    if [ "$hasResults" -eq 1 ]; then
        if ! confirm_delete "Merge tag results into main and remove tag result folders?"; then
            ui_info "Aborted"
            suite_unlock
            return 1
        fi
    fi

    if ! suite_merge_tags; then
        suite_unlock
        return 1
    fi

    highest=$(suite_highest_number "$SUITE_PREFIX")
    mkdir -p "$SUITE_ROOT"
    {
        printf 'prefix=%s\n' "$SUITE_PREFIX"
        printf 'lastCase=%s\n' "$highest"
        printf 'nextCase=%s\n' "$((highest + 1))"
    } > "$SUITE_ROOT/sequence"

    ui_section "Suite summary"
    ui_kv "Tags" "${SUITE_TAGS[*]}"
    ui_kv "Highest case" "${SUITE_PREFIX}${highest}"
    ui_kv "Next case" "${SUITE_PREFIX}$((highest + 1))"
    ui_kv "Summary" "$SUITE_ROOT/summary.csv"
    suite_print_summary_rows

    suite_unlock
    trap - EXIT
    return 0
}

# Live status table (read-only; safe while a suite is running).
suite_status() {
    local tag caseName number state
    local highest nextNumber unfinished=0
    local -A cases=() doneN=() failedN=() runN=() queuedN=() otherN=() firstC=() lastC=() termN=()
    local -a tags=()

    if ! suite_is_enabled; then
        single_study_status
        return $?
    fi

    suite_read_tag_cases_all
    if ! suite_resolve_prefix; then
        ui_error "Cannot determine the case prefix (no tag has a prefix and the main paramDict has none)"
        return 1
    fi
    [ -f "$SUITE_ROOT/renumber.journal" ] && \
        ui_warn "A renumbering was interrupted; the next editing command or -r repairs it automatically"

    while IFS=, read -r tag caseName number; do
        [ "$tag" == "tag" ] && continue
        [ -z "$tag" ] && continue
        state=$(suite_case_state "$tag" "$caseName")
        [ -n "$state" ] || state=QUEUED
        cases[$tag]=$(( ${cases[$tag]:-0} + 1 ))
        [ -z "${firstC[$tag]:-}" ] && firstC[$tag]=$caseName
        lastC[$tag]=$caseName
        case "$state" in
            DONE)
                doneN[$tag]=$(( ${doneN[$tag]:-0} + 1 ))
                suite_case_terminated "$tag" "$caseName" && termN[$tag]=$(( ${termN[$tag]:-0} + 1 ))
                ;;
            FAILED)  failedN[$tag]=$(( ${failedN[$tag]:-0} + 1 )) ;;
            RUNNING) runN[$tag]=$(( ${runN[$tag]:-0} + 1 )) ;;
            QUEUED)  queuedN[$tag]=$(( ${queuedN[$tag]:-0} + 1 )) ;;
            *)       otherN[$tag]=$(( ${otherN[$tag]:-0} + 1 )) ;;
        esac
    done < <(suite_emit_case_index)

    mapfile -t tags < <(suite_all_tags_for_metadata)

    ui_section "Tag status"
    {
    printf '  %-16s %-6s %-5s %-5s %-6s %-7s %-6s %s\n' \
        "Tag" "Listed" "Cases" "Done" "Failed" "Running" "Queued" "Range"
    for tag in "${tags[@]}"; do
        local listed=no
        suite_tag_in_list "$tag" "${SUITE_TAGS[@]}" && listed=yes
        printf '  %-16s %-6s %-5s %-5s %-6s %-7s %-6s %s\n' \
            "$(ui_fit "$tag" 16)" "$listed" "${cases[$tag]:-0}" "${doneN[$tag]:-0}" \
            "${failedN[$tag]:-0}" "${runN[$tag]:-0}" \
            "$(( ${queuedN[$tag]:-0} + ${otherN[$tag]:-0} ))" \
            "${firstC[$tag]:+${firstC[$tag]}..${lastC[$tag]}}${termN[$tag]:+  (${termN[$tag]} terminated manually)}"
    done
    } | ui_paint
    for tag in "${tags[@]}"; do
        unfinished=$(( unfinished + ${failedN[$tag]:-0} + ${runN[$tag]:-0} + ${queuedN[$tag]:-0} + ${otherN[$tag]:-0} ))
    done

    highest=$(suite_highest_number "$SUITE_PREFIX")
    nextNumber=$((highest + 1))
    echo
    if [ -s "$SUITE_ROOT/stopped.nodes" ]; then
        ui_kv "Stopped nodes" "$(cut -f1 "$SUITE_ROOT/stopped.nodes" | tr '\n' ' ') (--stop-node; --start-node gives them back)"
    fi
    ui_kv "Highest case" "${SUITE_PREFIX}${highest}"
    ui_kv "Next case" "${SUITE_PREFIX}${nextNumber}"
    ui_kv "Suite files" "$SUITE_ROOT"
    if [ "$unfinished" -gt 0 ]; then
        ui_info "$unfinished case(s) are not DONE; preview with: allParametric -r -n"
    fi
    return 0
}

suite_seed_tag_matrix() {
    local tag=$1
    local caseName=$2
    local tagDir="$CASE_DIR/tags/$tag"
    local mainMatrix="$CASE_DIR/paramDatabase/caseMatrix.csv"
    local tagMatrix="$tagDir/paramDatabase/caseMatrix.csv"
    local header row existing

    [ -f "$mainMatrix" ] || return 1

    header=$(awk -F, '
        NR==1 {
            printf "caseName"
            for (i=3; i<=NF; i++) printf ",%s", $i
        }
    ' "$mainMatrix")

    row=$(awk -F, -v c="$caseName" -v t="$tag" '
        NR>1 && $1==c && $2==t {
            printf "%s", $1
            for (i=3; i<=NF; i++) printf ",%s", $i
            exit
        }
    ' "$mainMatrix")

    [ -n "$header" ] && [ -n "$row" ] || return 1
    mkdir -p "$tagDir/paramDatabase" || return 1

    if [ -f "$tagMatrix" ]; then
        IFS= read -r existing < "$tagMatrix"
        if [ "$existing" != "$header" ]; then
            ui_error "Tag $tag caseMatrix layout does not match the main caseMatrix"
            return 1
        fi
        awk -F, -v c="$caseName" 'NR==1 || $1 != c' "$tagMatrix" > "${tagMatrix}.tmp" || return 1
        printf '%s\n' "$row" >> "${tagMatrix}.tmp" || return 1
        mv "${tagMatrix}.tmp" "$tagMatrix"
    else
        {
            printf '%s\n' "$header"
            printf '%s\n' "$row"
        } > "$tagMatrix"
    fi
}

suite_rerun_cases() {
    local query line tag caseName
    local rc=0

    history_log "Tagged rerun requested" "Cases: $*"

    for query in "$@"; do
        if ! line=$(suite_resolve_case "$query"); then
            ui_error "Case not found or ambiguous: $query"
            history_log "Case rerun failed" \
                "Query: $query" \
                "Reason: case not found or ambiguous"
            rc=1
            continue
        fi
        IFS=$'\t' read -r tag caseName <<< "$line"

        if [ ! -d "$CASE_DIR/tags/$tag/parametricStudy/$caseName" ] && \
           [ -d "$CASE_DIR/parametricStudy/$caseName" ]; then
            if ! suite_seed_tag_matrix "$tag" "$caseName"; then
                ui_error "Cannot prepare tag $tag for rerunning merged case $caseName"
                history_log "Case rerun failed" \
                    "Tag: $tag" \
                    "Case: $caseName" \
                    "Reason: cannot prepare tag matrix"
                rc=1
                continue
            fi
        fi

        timings_seed 2>/dev/null || true
        if ! PARAMETRIC_TAG="$tag" "$(suite_engine)" "$CASE_DIR/tags/$tag" --rerun "$caseName"; then
            ui_error "Rerun failed for $tag/$caseName"
            history_log "Case rerun failed" "Tag: $tag" "Case: $caseName"
            rc=1
        fi
        timings_record_rerun "$tag" "$caseName" 2>/dev/null || true
    done

    return "$rc"
}

suite_rerun() {
    local rc

    suite_lock || return 1
    trap 'suite_unlock' EXIT

    suite_rerun_cases "$@"
    rc=$?

    suite_unlock
    trap - EXIT
    return "$rc"
}

# A case is complete only when the state says DONE, its archive exists, and a
# row exists in the tag or merged parameter table.
suite_case_complete() {
    local tag=$1
    local caseName=$2
    local state

    state=$(suite_case_state "$tag" "$caseName")
    [ -n "$state" ] || state=QUEUED
    [ "$state" == "DONE" ] || return 1

    if [ ! -d "$CASE_DIR/tags/$tag/parametricStudy/$caseName" ] && \
       [ ! -d "$CASE_DIR/parametricStudy/$caseName" ]; then
        return 1
    fi

    if [ -f "$CASE_DIR/tags/$tag/paramDatabase/paramTable.csv" ] && \
       grep -q "^$caseName," "$CASE_DIR/tags/$tag/paramDatabase/paramTable.csv"; then
        return 0
    fi
    if [ -f "$CASE_DIR/paramDatabase/paramTable.csv" ] && \
       grep -q "^$caseName," "$CASE_DIR/paramDatabase/paramTable.csv"; then
        return 0
    fi
    return 1
}

suite_case_values_from_matrix() {
    local tag=$1
    local caseName=$2
    local file="$CASE_DIR/tags/$tag/paramDatabase/caseMatrix.csv"

    [ -f "$file" ] || return 1

    awk -F, -v c="$caseName" '
        NR == 1 { next }
        $1 == c {
            out = ""
            for (i = 2; i <= NF; i++) {
                out = out (i > 2 ? " " : "") $i
            }
            print out
            found = 1
            exit
        }
        END { if (!found) exit 1 }
    ' "$file"
}

suite_rerun_unfinished() {
    local index tag caseName number state archive row matrix values action
    local total=0 runnable=0 blocked=0 finalizeOnly=0
    local rc=0 answer mainMatrix highest
    local -A tagTotal=() finalizeTags=()
    local -a plan=() finalizeList=() blockedList=() rerunList=()

    suite_lock || return 1
    trap 'suite_on_exit' EXIT
    trap 'SUITE_INTERRUPTED=1' INT TERM
    SUITE_INTERRUPTED=0
    SUITE_LOCAL_PIDS=()
    SCHED_RESUME=1

    suite_load_timezone

    if ! suite_read_tags; then
        suite_unlock
        trap - EXIT INT TERM
        return 1
    fi
    if ! suite_validate_tags; then
        suite_unlock
        trap - EXIT INT TERM
        return 1
    fi

    check_warn_unknown_keys
    if ! param_check_suite; then
        suite_unlock
        trap - EXIT INT TERM
        return 1
    fi

    timings_seed 2>/dev/null || true

    mkdir -p "$SUITE_ROOT/logs" "$SUITE_ROOT/tags"
    suite_adopt_orphans
    suite_rebuild_case_index
    index="$SUITE_ROOT/caseIndex.csv"
    if [ ! -f "$index" ]; then
        ui_error "No case index found at $index"
        suite_unlock
        trap - EXIT INT TERM
        return 1
    fi

    mainMatrix="$CASE_DIR/paramDatabase/caseMatrix.csv"

    # These maps are keyed by "tag|case".  They must be associative arrays:
    # an undeclared name becomes an indexed array and every key collapses to
    # element 0, so only the first finished case would ever be reported.
    declare -gA SUITE_CASE_NODE=()
    declare -gA SUITE_REPORTED=()
    SUITE_Q_TAG=()
    SUITE_Q_CASE=()
    SUITE_Q_VALUES=()
    declare -gA SUITE_COUNTS=()
    for tag in "${SUITE_TAGS[@]}"; do
        SUITE_COUNTS[$tag]=0
        tagTotal[$tag]=$(awk -F, -v t="$tag" 'NR>1 && $1==t {n++} END {print n+0}' "$index")
    done

    while IFS=, read -r tag caseName number <&3; do
        [ "$tag" == "tag" ] && continue
        [ -n "$tag" ] || continue
        suite_tag_in_list "$tag" "${SUITE_TAGS[@]}" || continue

        if suite_case_complete "$tag" "$caseName"; then
            continue
        fi

        total=$((total + 1))
        state=$(suite_case_state "$tag" "$caseName")
        [ -n "$state" ] || state=QUEUED

        archive=no
        if [ -d "$CASE_DIR/tags/$tag/parametricStudy/$caseName" ] || \
           [ -d "$CASE_DIR/parametricStudy/$caseName" ]; then
            archive=yes
        fi

        row=no
        if [ -f "$CASE_DIR/tags/$tag/paramDatabase/paramTable.csv" ] && \
           grep -q "^$caseName," "$CASE_DIR/tags/$tag/paramDatabase/paramTable.csv"; then
            row=yes
        elif [ -f "$CASE_DIR/paramDatabase/paramTable.csv" ] && \
             grep -q "^$caseName," "$CASE_DIR/paramDatabase/paramTable.csv"; then
            row=yes
        fi

        matrix=no
        if [ -f "$CASE_DIR/tags/$tag/paramDatabase/caseMatrix.csv" ] && \
           grep -q "^$caseName," "$CASE_DIR/tags/$tag/paramDatabase/caseMatrix.csv"; then
            matrix=yes
        elif [ -f "$mainMatrix" ] && grep -q "^$caseName," "$mainMatrix" && \
             [ -d "$CASE_DIR/parametricStudy/$caseName" ]; then
            matrix=seed
        fi

        action=$(suite_resume_action "$tag" "$caseName" "$state" "$archive" "$row" "$matrix")
        plan+=("$(printf '  %-20s %-12s %-6s %-9s %-8s %-4s %-7s %s' \
            "$tag" "$caseName" "$number" "$state" "$archive" "$row" "$matrix" "$action")")

        case "$action" in
            blocked)
                blocked=$((blocked + 1))
                blockedList+=("$tag/$caseName")
                continue
                ;;
            finalize)
                finalizeOnly=$((finalizeOnly + 1))
                finalizeTags[$tag]=1
                finalizeList+=("$tag/$caseName")
                continue
                ;;
        esac

        if [ "$matrix" == "seed" ]; then
            if ! suite_seed_tag_matrix "$tag" "$caseName"; then
                ui_warn "Cannot rebuild the tag matrix for $tag/$caseName"
                blocked=$((blocked + 1))
                blockedList+=("$tag/$caseName")
                continue
            fi
        fi

        if ! values=$(suite_case_values_from_matrix "$tag" "$caseName"); then
            ui_warn "Cannot read parameter values for $tag/$caseName"
            blocked=$((blocked + 1))
            blockedList+=("$tag/$caseName")
            continue
        fi

        SUITE_Q_TAG+=("$tag")
        SUITE_Q_CASE+=("$caseName")
        SUITE_Q_VALUES+=("$values")
        rerunList+=("$tag/$caseName")
        SUITE_COUNTS[$tag]=$(( ${SUITE_COUNTS[$tag]:-0} + 1 ))
        runnable=$((runnable + 1))
    done 3< "$index"

    if [ "$total" -eq 0 ]; then
        ui_ok "Nothing to resume: every case is DONE with an archive and a table row"
        suite_unlock
        trap - EXIT INT TERM
        return 0
    fi

    ui_section "Unfinished cases"
    {
        printf '  %-20s %-12s %-6s %-9s %-8s %-4s %-7s %s\n' \
            "Tag" "Case" "Number" "State" "Archive" "Row" "Matrix" "Action"
        printf '%s\n' "${plan[@]}"
    } | ui_paint
    echo
    ui_kv "Unfinished" "$total"
    ui_kv "To rerun" "$runnable"
    ui_kv "Finalize only" "$finalizeOnly (finished, only the tag database is missing)"
    [ "$blocked" -gt 0 ] && ui_warn "$blocked case(s) cannot be rerun: missing case matrix (restore it from a backup)"
    suite_resume_dict_warnings

    if [ "${DRY_RUN:-0}" -eq 1 ]; then
        ui_info "Dry run; no cases were rerun"
        suite_unlock
        trap - EXIT INT TERM
        return 0
    fi

    if [ "$runnable" -eq 0 ] && [ "$finalizeOnly" -eq 0 ]; then
        ui_error "No unfinished case can be rerun"
        suite_unlock
        trap - EXIT INT TERM
        return 1
    fi

    if [ "${CLEAN_YES:-0}" -ne 1 ]; then
        if [ ! -t 0 ]; then
            ui_error "Resume needs confirmation; run interactively or use --yes (-y)"
            suite_unlock
            trap - EXIT INT TERM
            return 1
        fi
        read -r -p "Rerun $runnable case(s) and finalize $finalizeOnly using the normal scheduler? [y/N] " answer
        case "$answer" in
            [yY]*) ;;
            *)
                ui_info "Cancelled"
                suite_unlock
                trap - EXIT INT TERM
                return 1
                ;;
        esac
    fi

    mapfile -t histMeta < <(history_metadata_bullets)
    history_log "Resume started" \
        "Tags: ${SUITE_TAGS[*]}" \
        "Cases to rerun ($runnable): ${rerunList[*]:-none}" \
        "Finalize only ($finalizeOnly): ${finalizeList[*]:-none}" \
        "Blocked ($blocked): ${blockedList[*]:-none}" \
        "${histMeta[@]}"

    SUITE_START_EPOCH=$(date +%s)

    # Only the selected cases restart from QUEUED.  Everything else keeps its
    # archive, table row, and status.  Old files of a case being rerun are
    # removed so old and new results cannot mix.
    for tag in "${SUITE_TAGS[@]}"; do
        mkdir -p "$CASE_DIR/tags/$tag/parametricWork" \
                 "$CASE_DIR/tags/$tag/parametricLogs" \
                 "$CASE_DIR/tags/$tag/parametricStatus"
    done
    local q
    for ((q=0;q<${#SUITE_Q_TAG[@]};q++)); do
        suite_clear_stale_case "${SUITE_Q_TAG[$q]}" "${SUITE_Q_CASE[$q]}"
    done
    suite_init_tag_statuses

    SUITE_ID="${SUITE_ID:-$(date +%Y%m%dT%H%M%S)-$$-$RANDOM}"
    export SUITE_ID
    SUITE_LOCAL_NODE="${SUITE_LOCAL_NODE:-$(parametric_node_label)}"
    export SUITE_LOCAL_NODE

    SUITE_SAVE_FAILED_TAGS=1

    declare -gA SUITE_TAG_DONE=()
    declare -gA SUITE_TAG_FAILED=()

    if [ ${#SUITE_Q_TAG[@]} -gt 0 ]; then
        if distributed_enabled; then
            distributed_init || {
                suite_unlock
                trap - EXIT INT TERM
                return 1
            }
            suite_load_tag_affinity || {
                suite_unlock
                trap - EXIT INT TERM
                return 1
            }
        else
            DIST_ENABLED=0
            if ! suite_available_cores; then
                suite_unlock
                trap - EXIT INT TERM
                return 1
            fi
        fi

        if [ "$DIST_ENABLED" -eq 0 ]; then
            for ((q=0;q<${#SUITE_Q_TAG[@]};q++)); do
                SUITE_CASE_NODE["${SUITE_Q_TAG[$q]}|${SUITE_Q_CASE[$q]}"]=$(suite_local_node_label)
            done
        fi

        ui_section "Resume plan"
        ui_kv "Tags" "${SUITE_TAGS[*]}"
        ui_kv "Suite ID" "$SUITE_ID"
        ui_kv "Start time" "$(fmt_wallclock "${SUITE_START_EPOCH:-$(date +%s)}")"
        ui_kv "Cases" "${#SUITE_Q_TAG[@]}"
        if [ "$SUITE_MIN_PROCESSORS" -eq "$SUITE_MAX_PROCESSORS" ]; then
            ui_kv "Processors / case" "$SUITE_MAX_PROCESSORS"
        else
            ui_kv "Processors / case" "$SUITE_MIN_PROCESSORS..$SUITE_MAX_PROCESSORS (per tag)"
        fi
        ui_kv "Concurrent cases" "$SUITE_MAX_PARALLEL"
        ui_kv "Execution" "$([ "$DIST_ENABLED" -eq 1 ] && printf 'distributed' || printf 'local')"
        if [ "$DIST_ENABLED" -eq 1 ]; then
            ui_kv "Worker runtime" "$DIST_RUNTIME"
            if [ "$DIST_RUNTIME" == "container" ]; then
                ui_kv "Container image" "$DIST_CONTAINER_IMAGE"
                ui_kv "Container mount" "$DIST_CONTAINER_MOUNT"
                ui_kv "Allmake" "$([ "$DIST_CONTAINER_ALLMAKE" -eq 1 ] && printf 'yes' || printf 'no')"
            fi
            distributed_print_plan
            if [ "${SUITE_AFFINITY_ENABLED:-0}" -eq 1 ]; then
                ui_section "Tag affinity"
                local value
                for tag in "${SUITE_TAGS[@]}"; do
                    value=${SUITE_TAG_ALLOWED[$tag]:-}
                    [ -z "$value" ] && value="all nodes"
                    [ "$value" == "__ALL__" ] && value="all nodes"
                    printf '  %-24s %s\n' "$tag" "$value"
                done
                ui_kv "Affinity fallback" "$([ "${SUITE_AFFINITY_FALLBACK:-1}" -eq 1 ] && echo yes || echo 'no (strict)')"
            fi
        else
            ui_kv "Available cores" "${SUITE_AVAILABLE_CORES:-?}"
            ui_kv "Safe ranks" "${SUITE_LOCAL_SAFE_RANKS:-?}"
        fi
        suite_print_case_table

        if [ "$DIST_ENABLED" -eq 1 ]; then
            if ! distributed_run_queue && [ "${SUITE_INTERRUPTED:-0}" -ne 1 ]; then
                ui_error "Distributed resume failed"
                rc=1
            fi
        else
            suite_run_queue
        fi
    else
        DIST_ENABLED=0
        ui_info "No case needs a new run; only finalizing finished cases"
    fi

    if [ "${SUITE_INTERRUPTED:-0}" -eq 1 ]; then
        suite_handle_interrupt "Resume"
        suite_unlock
        trap - EXIT INT TERM
        return 130
    fi

    sched_report

    local qdone qfailed doneCount failedCount
    local -a failedLines=()
    suite_collect_failures failedLines

    for tag in "${SUITE_TAGS[@]}"; do
        [ "${SUITE_COUNTS[$tag]:-0}" -gt 0 ] || [ -n "${finalizeTags[$tag]:-}" ] || continue

        # Count this batch first; the tag table may still contain old rows if
        # the tag cannot be finalized because of a failure.
        suite_update_tag_status "$tag"
        qdone=${SUITE_TAG_DONE[$tag]:-0}
        qfailed=${SUITE_TAG_FAILED[$tag]:-0}

        # suite_finalize_tag skips a tag whose count is zero.
        [ "${SUITE_COUNTS[$tag]:-0}" -eq 0 ] && SUITE_COUNTS[$tag]=${finalizeOnly}

        suite_finalize_tag "$tag" || true

        if [ "$qfailed" -gt 0 ]; then
            failedCount=$qfailed
            doneCount=$(( ${tagTotal[$tag]:-0} - qfailed ))
        else
            read -r doneCount failedCount < <(suite_tag_counts_from_table "$tag")
            [ "${doneCount:-0}" -lt "$qdone" ] && doneCount=$qdone
            [ "${failedCount:-0}" -lt "$qfailed" ] && failedCount=$qfailed
        fi

        SUITE_TAG_DONE[$tag]=${doneCount:-0}
        SUITE_TAG_FAILED[$tag]=${failedCount:-0}
        SUITE_COUNTS[$tag]=${tagTotal[$tag]:-0}
        suite_write_tag_final_status "$tag"
    done

    suite_rebuild_case_index
    suite_write_summary_all
    suite_write_cases_csv
    suite_print_case_table

    if suite_merge_enabled; then
        if ! suite_merge_tags; then
            ui_error "Tag merge failed; tag outputs were kept"
            rc=1
        fi
    fi

    highest=$(suite_highest_number "$SUITE_PREFIX")
    {
        printf 'prefix=%s\n' "$SUITE_PREFIX"
        printf 'lastCase=%s\n' "$highest"
        printf 'nextCase=%s\n' "$((highest + 1))"
    } > "$SUITE_ROOT/sequence"

    local endEpoch
    endEpoch=$(date +%s)
    ui_section "Resume summary"
    ui_kv "Tags" "${SUITE_TAGS[*]}"
    ui_kv "Start time" "$(fmt_wallclock "${SUITE_START_EPOCH:-$endEpoch}")"
    ui_kv "End time" "$(fmt_wallclock "$endEpoch")"
    ui_kv "Duration" "$(fmt_duration $(( endEpoch - ${SUITE_START_EPOCH:-$endEpoch} )))"
    ui_kv "Rerun cases" "${#SUITE_Q_TAG[@]}"
    ui_kv "Highest case" "${SUITE_PREFIX}${highest}"
    ui_kv "Next case" "${SUITE_PREFIX}$((highest + 1))"
    suite_print_summary_rows

    for tag in "${SUITE_TAGS[@]}"; do
        [ "${SUITE_TAG_FAILED[$tag]:-0}" -gt 0 ] && rc=1
    done

    local histStatus="completed"
    [ "$rc" -ne 0 ] && histStatus="completed with failures"
    history_log "Resume $histStatus" \
        "Tags: ${SUITE_TAGS[*]}" \
        "Cases rerun: ${#SUITE_Q_TAG[@]}" \
        "Finalized only: $finalizeOnly" \
        "$(suite_time_lines)" \
        "$(sched_history_lines)" \
        "$(suite_result_history_lines)" \
        "$([ ${#failedLines[@]} -gt 0 ] && printf 'Failed cases:\n')" \
        "$([ ${#failedLines[@]} -gt 0 ] && printf '  %s\n' "${failedLines[@]}")"

    suite_unlock
    trap - EXIT INT TERM
    return "$rc"
}

suite_case() {
    local query=$1 line tag caseName
    line=$(suite_resolve_case "$query") || {
        ui_error "Case not found or ambiguous: $query"
        return 1
    }
    IFS=$'\t' read -r tag caseName <<< "$line"

    # A case running on another node: show its details and the node's live log.
    if [ -f "$SUITE_ROOT/running/$tag.$caseName" ] && \
       [ "$(suite_case_state "$tag" "$caseName")" == "RUNNING" ]; then
        suite_case_remote_view "$tag" "$caseName"
        return $?
    fi

    if [ ! -d "$CASE_DIR/tags/$tag/parametricStudy/$caseName" ] && \
       [ -d "$CASE_DIR/parametricStudy/$caseName" ]; then
        PARAMETRIC_SUITE_BYPASS=1 PARAMETRIC_TAG="$tag" \
            "$(suite_engine)" "$CASE_DIR" --case "$caseName"
    else
        PARAMETRIC_TAG="$tag" "$(suite_engine)" "$CASE_DIR/tags/$tag" --case "$caseName"
    fi
}

# Run a command on the node that holds a running job (ssh) or here (local).
suite_loc_run() {
    if [ "$LOC_TRANSPORT" == "local" ]; then
        bash -c "$1"
    else
        ssh -o BatchMode=yes -o ConnectTimeout=10 "$LOC_NODE" "$1"
    fi
}

suite_case_remote_view() {
    local tag=$1 caseName=$2
    local LOC_NODE LOC_TRANSPORT LOC_RUNTIME LOC_ROOT
    local dict names values i answer elapsed log candidate where=""
    local -a header=() vals=()

    # shellcheck disable=SC1090
    . "$SUITE_ROOT/running/$tag.$caseName"

    PARAMETRIC_STATUS_DIR="$CASE_DIR/tags/$tag/parametricStatus" status_load "$caseName"
    dict="$CASE_DIR/tags/$tag/system/paramDict"
    elapsed=""
    [[ "${ST_START:-}" =~ ^[0-9]+$ ]] && elapsed=$(( $(date +%s) - ST_START ))

    ui_section "CASE $caseName   [running on $LOC_NODE]"
    {
        printf 'Tag\t%s\n' "$tag"
        printf 'State\t%s\n' "RUNNING"
        printf 'Node\t%s (%s, %s)\n' "$LOC_NODE" "$LOC_TRANSPORT" "$LOC_RUNTIME"
        [ -n "${ST_START:-}" ] && printf 'Started\t%s\n' "$(format_case_time "$ST_START")"
        [ -n "$elapsed" ] && printf 'Elapsed\t%s\n' "$(fmt_duration "$elapsed")"
        printf 'Run tag\t%s\n' "$(suite_dict_simple "$dict" runTag)"
        printf 'Comment\t%s\n' "$(suite_dict_simple "$dict" runComment)"
        printf 'Note\t%s\n' "$(suite_dict_simple "$dict" authorNote)"
        printf 'Job folder\t%s\n' "$LOC_ROOT"
    } | ui_columns2 | ui_paint

    # parameters from the tag's case matrix
    if values=$(suite_case_values_from_matrix "$tag" "$caseName"); then
        IFS=, read -r -a header < "$CASE_DIR/tags/$tag/paramDatabase/caseMatrix.csv" 2>/dev/null || true
        read -r -a vals <<< "$values"
        ui_section "PARAMETERS"
        for ((i=0;i<${#vals[@]};i++)); do
            ui_kv "${header[$((i+1))]:-p$i}" "${vals[$i]}"
        done
    fi

    # the log: full log first, then the summary log inside the workspace
    log=""
    for candidate in \
        "$LOC_ROOT/case/parametricLogs/full.$caseName.log" \
        "$LOC_ROOT/case/parametricWork/$caseName/parametricLogs/log.Allrun.$caseName" \
        "$LOC_ROOT/worker.log"; do
        if suite_loc_run "test -f '$candidate'" </dev/null >/dev/null 2>&1; then
            log=$candidate
            break
        fi
    done

    if [ -z "$log" ]; then
        ui_warn "No log file yet on $LOC_NODE under $LOC_ROOT"
        return 0
    fi

    answer=y
    if [ -t 0 ]; then
        read -r -p "Follow the live log from $LOC_NODE? [Y/n]: " answer
    fi
    case "$answer" in
        n|N|no|NO)
            return 0
            ;;
    esac

    if [ -t 0 ]; then
        ui_section "LIVE LOG on $LOC_NODE (last 20 lines, Ctrl-C to stop)"
        printf '  %s%s%s\n' "$UI_DIM" "$log" "$UI_RESET"
        trap ':' INT
        if [ "$LOC_TRANSPORT" == "local" ]; then
            tail -n 20 -F "$log"
        else
            ssh -tt -o BatchMode=yes -o ConnectTimeout=10 "$LOC_NODE" "tail -n 20 -F '$log'"
        fi
        trap - INT
    else
        ui_section "LOG on $LOC_NODE (last 20 lines)"
        printf '  %s%s%s\n' "$UI_DIM" "$log" "$UI_RESET"
        suite_loc_run "tail -n 20 '$log'" </dev/null
    fi
    return 0
}

suite_clean_main_tags() {
    local -a cleanTags=("$@")
    local matrix table mapFile tag caseName rowTag tagFile emptyDir
    local matrixHasTag=0 tableHasTag=0

    [ ${#cleanTags[@]} -eq 0 ] && return 0

    matrix="$CASE_DIR/paramDatabase/caseMatrix.csv"
    table="$CASE_DIR/paramDatabase/paramTable.csv"

    if [ -f "$matrix" ] && [ "$(head -n 1 "$matrix" | cut -d, -f2)" == "tag" ]; then
        matrixHasTag=1
    fi
    if [ -f "$table" ] && [ "$(head -n 1 "$table" | cut -d, -f2)" == "tag" ]; then
        tableHasTag=1
    fi
    if [ "$matrixHasTag" -eq 0 ] && [ "$tableHasTag" -eq 0 ]; then
        return 0
    fi

    if [ "$matrixHasTag" -eq 1 ]; then
        mapFile="$matrix"
    else
        mapFile="$table"
    fi

    while IFS=, read -r caseName rowTag rest; do
        [ "$caseName" == "caseName" ] && continue
        [ -z "$caseName" ] && continue
        for tag in "${cleanTags[@]}"; do
            if [ "$rowTag" == "$tag" ]; then
                rm -rf "$CASE_DIR/parametricStudy/$caseName"
                rm -f "$CASE_DIR/parametricStatus/${caseName}.status"
                rm -f "$CASE_DIR"/parametricLogs/*"${caseName}"* 2>/dev/null || true
                break
            fi
        done
    done < <(tail -n +2 "$mapFile")

    tagFile=$(mktemp "${TMPDIR:-/tmp}/parametricCleanTags.XXXXXX") || return 1
    printf '%s\n' "${cleanTags[@]}" > "$tagFile"

    if [ "$matrixHasTag" -eq 1 ]; then
        awk -F, 'NR==FNR { drop[$1]=1; next }
                 FNR==1 || !($2 in drop)' \
            "$tagFile" "$matrix" > "${matrix}.tmp" && mv "${matrix}.tmp" "$matrix"
    fi
    if [ "$tableHasTag" -eq 1 ]; then
        awk -F, 'NR==FNR { drop[$1]=1; next }
                 FNR==1 || !($2 in drop)' \
            "$tagFile" "$table" > "${table}.tmp" && mv "${table}.tmp" "$table"
    fi
    rm -f "$tagFile"

    if { [ ! -f "$matrix" ] || [ "$(wc -l < "$matrix")" -le 1 ]; } && \
       { [ ! -f "$table" ]  || [ "$(wc -l < "$table")"  -le 1 ]; }; then
        rm -rf "$CASE_DIR/parametricStudy" "$CASE_DIR/paramDatabase" \
               "$CASE_DIR/parametricWork" "$CASE_DIR/parametricLogs" \
               "$CASE_DIR/parametricStatus" "$CASE_DIR/coreScalingLogs"
    else
        for emptyDir in parametricStudy parametricWork parametricLogs parametricStatus coreScalingLogs; do
            if [ -d "$CASE_DIR/$emptyDir" ] && \
               [ -z "$(find "$CASE_DIR/$emptyDir" -mindepth 1 -print -quit 2>/dev/null)" ]; then
                rmdir "$CASE_DIR/$emptyDir" 2>/dev/null || true
            fi
        done
    fi
}

suite_results_exist() {
    local tag file

    for file in "$CASE_DIR/paramDatabase/caseMatrix.csv" \
                "$CASE_DIR/paramDatabase/paramTable.csv"; do
        if [ -f "$file" ] && [ "$(wc -l < "$file")" -gt 1 ]; then
            return 0
        fi
    done

    if [ -d "$CASE_DIR/parametricStudy" ] && \
       [ -n "$(find "$CASE_DIR/parametricStudy" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]; then
        return 0
    fi

    for tag in "$CASE_DIR"/tags/*; do
        [ -d "$tag" ] || continue
        for file in "$tag/paramDatabase/caseMatrix.csv" \
                    "$tag/paramDatabase/paramTable.csv"; do
            if [ -f "$file" ] && [ "$(wc -l < "$file")" -gt 1 ]; then
                return 0
            fi
        done
        if [ -d "$tag/parametricStudy" ] && \
           [ -n "$(find "$tag/parametricStudy" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]; then
            return 0
        fi
    done

    return 1
}

suite_clean() {
    local tag scope=individual answer removeSuite=0 suiteExisted=0

    [ -d "$SUITE_ROOT" ] && suiteExisted=1

    suite_lock || return 1
    trap 'suite_unlock' EXIT

    if ! suite_read_tags; then
        suite_unlock
        return 1
    fi
    if ! suite_validate_tags; then
        suite_unlock
        return 1
    fi

    # Without -T the whole study folder is cleaned: also the tag folders that have results
    # but are not (or no longer) in tagCases.  With -T only the named tags are touched.
    SUITE_CLEAN_TAGS=("${SUITE_TAGS[@]}")
    SUITE_CLEAN_UNLISTED=()
    if [ ${#TAG_FILTER[@]} -eq 0 ]; then
        local other listed t n
        while IFS= read -r other; do
            [ -n "$other" ] || continue
            listed=0
            for t in "${SUITE_TAGS[@]}"; do [ "$t" == "$other" ] && listed=1; done
            [ "$listed" -eq 0 ] || continue
            for n in parametricStudy paramDatabase parametricWork parametricLogs parametricStatus parametricRecovered coreScalingLogs; do
                if [ -e "$CASE_DIR/tags/$other/$n" ]; then
                    SUITE_CLEAN_TAGS+=("$other"); SUITE_CLEAN_UNLISTED+=("$other")
                    break
                fi
            done
        done < <(suite_all_tag_dirs)
    fi

    if [ "${DRY_RUN:-0}" -eq 1 ]; then
        [ "${CLEAN_YES:-0}" -eq 1 ] && scope=whole
        suite_print_clean_plan "$scope"
        ui_info "Dry run; nothing was changed"
        suite_unlock
        trap - EXIT
        return 0
    fi

    if [ "${CLEAN_YES:-0}" -eq 1 ]; then
        scope=whole
    elif [ -t 0 ]; then
        echo "Cleanup scope:"
        echo "  1) whole suite: remove all tag results and merged main results"
        echo "  2) individual tag: clean each selected tag and its merged main cases"
        read -r -p "Choose [1/2] (default 2): " answer
        [ "$answer" == "1" ] && scope=whole
    else
        ui_error "Cleanup needs confirmation; use --yes for whole-suite cleanup"
        suite_unlock
        return 1
    fi

    suite_print_run_metadata

    if [ "$scope" == "individual" ]; then
        if ! confirm_delete "Clean these tags, their merged main cases, and generated work/log/status folders?" "$(basename "$CASE_DIR")"; then
            suite_unlock
            return 1
        fi
    else
        if ! confirm_delete "Remove the selected tag results, merged main results, and generated work/log/status folders?" "$(basename "$CASE_DIR")"; then
            suite_unlock
            return 1
        fi
    fi

    if [ "$scope" == "whole" ]; then
        if [ ${#TAG_FILTER[@]} -eq 0 ]; then
            rm -rf \
                "$CASE_DIR/parametricStudy" \
                "$CASE_DIR/paramDatabase" \
                "$CASE_DIR/parametricWork" \
                "$CASE_DIR/parametricLogs" \
                "$CASE_DIR/parametricStatus" \
                "$CASE_DIR/coreScalingLogs"
            rm -f "$CASE_DIR/calculationScript.backup"
        else
            suite_clean_main_tags "${SUITE_CLEAN_TAGS[@]}"
        fi

        for tag in "${SUITE_CLEAN_TAGS[@]}"; do
            rm -rf \
                "$CASE_DIR/tags/$tag/parametricStudy" \
                "$CASE_DIR/tags/$tag/paramDatabase" \
                "$CASE_DIR/tags/$tag/parametricWork" \
                "$CASE_DIR/tags/$tag/parametricLogs" \
                "$CASE_DIR/tags/$tag/parametricStatus" \
                "$CASE_DIR/tags/$tag/parametricRecovered" \
                "$CASE_DIR/tags/$tag/coreScalingLogs"
            rm -f "$CASE_DIR/tags/$tag/calculationScript.backup"
            rm -f "$SUITE_ROOT/tags/$tag.status"
            ui_ok "Cleaned tag $tag"
        done
    else
        for tag in "${SUITE_CLEAN_TAGS[@]}"; do
            # The suite-level confirmation above covers every selected tag.
            PARAMETRIC_TAGGED_CHILD=1 PARAMETRIC_TAG="$tag" \
                "$(suite_engine)" "$CASE_DIR/tags/$tag" --clean --yes || true
        done
        suite_clean_main_tags "${SUITE_CLEAN_TAGS[@]}"
    fi

    if [ "$scope" == "whole" ] && [ ${#TAG_FILTER[@]} -eq 0 ]; then
        distributed_cleanup_remote all
    else
        distributed_cleanup_remote tags "${SUITE_CLEAN_TAGS[@]}"
        for tag in "${SUITE_CLEAN_TAGS[@]}"; do
            rm -rf "$SUITE_ROOT"/jobs/*/"$tag" 2>/dev/null || true
        done
    fi

    if [ "$scope" == "whole" ] && [ ${#TAG_FILTER[@]} -eq 0 ]; then
        # Whole-suite cleanup always removes the suite metadata.  There is
        # nothing left to report after all tag and merged results are gone.
        removeSuite=1
    elif suite_results_exist; then
        suite_rebuild_case_index
        suite_write_summary_all
        suite_write_cases_csv
    else
        removeSuite=1
    fi

    history_log "Cleanup completed" \
        "Scope: $scope" \
        "Tags: ${SUITE_CLEAN_TAGS[*]}${SUITE_CLEAN_UNLISTED[*]:+ (not in tagCases: ${SUITE_CLEAN_UNLISTED[*]})}" \
        "Removed: tag and merged results, work/log/status folders"

    suite_unlock
    trap - EXIT

    if [ "$removeSuite" -eq 1 ]; then
        rm -rf "$SUITE_ROOT"
        [ "$suiteExisted" -eq 1 ] && ui_ok "Removed parametricSuite"
    fi

    return 0
}

# --------------------------------------------------
# Helpers
# --------------------------------------------------

# Determine the case-name prefix without requiring every tag to be valid.
# Tags are authoritative (they must all share one prefix); the main paramDict
# is the fallback.  Sets SUITE_PREFIX; returns 1 when none can be found.
suite_resolve_prefix() {
    local tag value=""

    for tag in "${SUITE_TAGS[@]}"; do
        [ -f "$CASE_DIR/tags/$tag/system/paramDict" ] || continue
        value=$(suite_tag_prefix "$tag" | tr -d '[:space:]')
        [ -n "$value" ] && break
    done
    if [ -z "$value" ]; then
        for tag in $(suite_all_tag_dirs); do
            [ -f "$CASE_DIR/tags/$tag/system/paramDict" ] || continue
            value=$(suite_tag_prefix "$tag" | tr -d '[:space:]')
            [ -n "$value" ] && break
        done
    fi
    [ -n "$value" ] || value=$(suite_main_value prefix | tr -d '[:space:]')

    SUITE_PREFIX=$value
    [ -n "$SUITE_PREFIX" ]
}

# Fast, read-only lookup of a simple "key value;" or key "text"; entry.
# foamDictionary costs ~20 ms a call; metadata reports read hundreds of keys.
suite_dict_simple() {
    local file=$1
    local key=$2

    [ -f "$file" ] || return 0

    awk -v k="$key" '
        $0 ~ ("^[[:space:]]*" k "[[:space:]]") {
            line = $0
            sub("^[[:space:]]*" k "[[:space:]]+", "", line)
            if (substr(line, 1, 1) == "\"") {
                line = substr(line, 2)
                i = index(line, "\"")
                if (i > 0) line = substr(line, 1, i - 1)
            } else {
                sub(/[[:space:]]*;.*$/, "", line)
                sub(/[[:space:]]*\/\/.*$/, "", line)
            }
            print line
            exit
        }
    ' "$file"
}

# Case names on stdin -> "c1-4, c7, c9-12"
suite_format_case_ranges() {
    awk -v p="$SUITE_PREFIX" '
        {
            n = substr($0, length(p) + 1)
            if (n ~ /^[0-9]+$/) a[++c] = n + 0
            else other = other (other == "" ? "" : ", ") $0
        }
        END {
            for (i = 1; i <= c; i++)
                for (j = i + 1; j <= c; j++)
                    if (a[j] < a[i]) { t = a[i]; a[i] = a[j]; a[j] = t }
            out = ""
            i = 1
            while (i <= c) {
                s = a[i]; e = s
                while (i < c && a[i + 1] == e + 1) { i++; e = a[i] }
                seg = (s == e) ? p s : p s "-" e
                out = out (out == "" ? "" : ", ") seg
                i++
            }
            if (other != "") out = out (out == "" ? "" : ", ") other
            print out
        }
    '
}

# Case names of one tag (sorted), from the case index.
suite_tag_case_names() {
    local tag=$1
    local index="$SUITE_ROOT/caseIndex.csv"

    [ -f "$index" ] || return 0
    awk -F, -v t="$tag" 'NR > 1 && $1 == t { print $2 }' "$index" | sort -V
}

# One human-readable description of a tag for plans and history.
#   alpha: 4 case(s) c1-4; Run tag: x; Comment: y; Note: z
suite_tag_summary_line() {
    local tag=$1
    local dict="$CASE_DIR/tags/$tag/system/paramDict"
    local names count ranges runTag comment note

    names=$(suite_tag_case_names "$tag")
    count=$(printf '%s' "$names" | grep -c . || true)
    ranges=$(printf '%s\n' "$names" | suite_format_case_ranges)
    runTag=$(suite_dict_simple "$dict" runTag)
    comment=$(suite_dict_simple "$dict" runComment)
    note=$(suite_dict_simple "$dict" authorNote)

    printf '%s: %s case(s)%s' "$tag" "$count" "${ranges:+ ($ranges)}"
    [ -n "$runTag" ] && printf '; Run tag: %s' "$runTag"
    [ -n "$comment" ] && printf '; Comment: %s' "$comment"
    [ -n "$note" ] && printf '; Note: %s' "$note"
    printf '\n'
}

suite_print_tag_details() {
    local tag cases doneCount failedCount names ranges dict
    local runTag comment note listed

    for tag in "$@"; do
        dict="$CASE_DIR/tags/$tag/system/paramDict"
        names=$(suite_tag_case_names "$tag")
        cases=$(printf '%s' "$names" | grep -c . || true)
        ranges=$(printf '%s\n' "$names" | suite_format_case_ranges)
        read -r doneCount failedCount < <(suite_tag_counts_from_table "$tag")
        runTag=$(suite_dict_simple "$dict" runTag)
        comment=$(suite_dict_simple "$dict" runComment)
        note=$(suite_dict_simple "$dict" authorNote)
        listed=no
        suite_tag_in_list "$tag" "${SUITE_TAGS[@]}" && listed=yes

        printf '  %-14s %s case(s)%s  done %s, failed %s  [listed in tagCases: %s]\n' \
            "$tag" "$cases" "${ranges:+ ($ranges)}" "${doneCount:-0}" "${failedCount:-0}" "$listed"
        printf '      Run tag : %s\n' "${runTag:--}"
        printf '      Comment : %s\n' "${comment:--}"
        printf '      Note    : %s\n' "${note:--}"
    done
}

suite_tag_nodes_file() {
    local rel

    rel=$(suite_main_value tagNodesFile | tr -d '[:space:]')
    [ -z "$rel" ] && rel=system/tagNodes.conf

    if [ -f "$CASE_DIR/$rel" ]; then
        printf '%s' "$CASE_DIR/$rel"
    elif [ -f "$rel" ]; then
        printf '%s' "$rel"
    fi
}

# tagNodes.conf is positional: entry N belongs to the Nth tag in tagCases.
# When tags leave tagCases the matching entries must leave the file too, or
# every later tag silently inherits the wrong nodes.
#
#   suite_drop_tag_node_lines "<0-based positions>" "<new tag list>"
suite_drop_tag_node_lines() {
    local positions=$1
    local newList=$2
    local file tmp before after

    SUITE_TAGNODES_NOTE=""
    file=$(suite_tag_nodes_file)
    [ -n "$file" ] || return 0

    tmp="${file}.edit.$$"
    before=$(sed 's/#.*//' "$file" | grep -c '[^[:space:]]' || true)

    awk -v drop="$positions" -v newlist="$newList" '
        function flush() { if (have) { print held; have = 0 } }
        BEGIN { n = split(drop, d, " "); for (i = 1; i <= n; i++) dropIdx[d[i]] = 1; k = 0; kept = 0; have = 0 }
        {
            line = $0
            stripped = line
            sub(/#.*/, "", stripped)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", stripped)

            if (stripped == "") {
                if (line ~ /^[[:space:]]*#/ && line ~ /->/) {
                    flush()
                    held = line
                    have = 1
                    next
                }
                flush()
                if (line ~ /^[[:space:]]*#[[:space:]]*tagCases:/) line = "# tagCases: " newlist
                print line
                next
            }

            if (k in dropIdx) {
                have = 0          # also drops its "# line N -> tag" label
                k++
                next
            }
            if (have) {
                sub(/line [0-9]+/, "line " (kept + 1), held)
                print held
                have = 0
            }
            print line
            k++
            kept++
        }
        END { flush() }
    ' "$file" > "$tmp" && mv "$tmp" "$file" || { rm -f "$tmp"; return 1; }

    after=$(sed 's/#.*//' "$file" | grep -c '[^[:space:]]' || true)
    if [ "$before" != "$after" ]; then
        SUITE_TAGNODES_NOTE="Removed $((before - after)) entry line(s) from ${file#"$CASE_DIR"/} (positional file)"
    fi
    return 0
}

# Print the case index (tag,caseName,number) to stdout without touching disk.
suite_emit_case_index() {
    local tag dir base number statusFile statusCase statusTag
    local tagName tagTable tcase tnumber rest
    local mheader mtag mcase mnumber

    {
        printf 'tag,caseName,number\n'
        shopt -s nullglob
        for tag in "$CASE_DIR"/tags/*; do
            [ -d "$tag" ] || continue
            for dir in "$tag"/parametricStudy/"${SUITE_PREFIX}"[0-9]*; do
                [ -d "$dir" ] || continue
                base=${dir##*/}
                number=${base#"$SUITE_PREFIX"}
                [[ "$number" =~ ^[0-9]+$ ]] || continue
                printf '%s,%s,%s\n' "${tag##*/}" "$base" "$number"
            done
        done
        shopt -u nullglob

        # Failed or still-running cases have status files but no archive.
        shopt -s nullglob
        for statusFile in "$CASE_DIR"/tags/*/parametricStatus/"${SUITE_PREFIX}"[0-9]*.status; do
            [ -f "$statusFile" ] || continue
            statusCase=${statusFile##*/}
            statusCase=${statusCase%.status}
            statusTag=${statusFile#*/tags/}
            statusTag=${statusTag%%/*}
            number=${statusCase#"$SUITE_PREFIX"}
            [[ "$number" =~ ^[0-9]+$ ]] || continue
            printf '%s,%s,%s\n' "$statusTag" "$statusCase" "$number"
        done
        shopt -u nullglob

        # Cases that have a table row but no archive or status file.
        for tag in "$CASE_DIR"/tags/*; do
            [ -d "$tag" ] || continue
            tagName=${tag##*/}
            tagTable="$tag/paramDatabase/paramTable.csv"
            [ -f "$tagTable" ] || continue
            while IFS=, read -r tcase rest; do
                [ "$tcase" == "caseName" ] && continue
                [ -z "$tcase" ] && continue
                tnumber=${tcase#"$SUITE_PREFIX"}
                [[ "$tnumber" =~ ^[0-9]+$ ]] || continue
                printf '%s,%s,%s\n' "$tagName" "$tcase" "$tnumber"
            done < <(tail -n +2 "$tagTable")
        done

        # Cases merged into the main result tree.
        if [ -f "$CASE_DIR/paramDatabase/caseMatrix.csv" ]; then
            local -a mfields
            IFS= read -r mheader < "$CASE_DIR/paramDatabase/caseMatrix.csv"
            IFS=, read -r -a mfields <<< "$mheader"
            if [ "${mfields[1]:-}" == "tag" ]; then
                while IFS=, read -r mcase mtag mnumber; do
                    [ "$mcase" == "caseName" ] && continue
                    [ -z "$mcase" ] && continue
                    mnumber=${mcase#"$SUITE_PREFIX"}
                    [[ "$mnumber" =~ ^[0-9]+$ ]] || continue
                    printf '%s,%s,%s\n' "$mtag" "$mcase" "$mnumber"
                done < <(tail -n +2 "$CASE_DIR/paramDatabase/caseMatrix.csv")
            fi
        fi
    } | sort -t, -k3,3n -u
}

# Case groups: consecutive cases that share tag + run tag + comment + note are
# shown once, so a decision about 200 cases is a handful of lines.
suite_print_case_groups() {
    local tag caseName number state dict key
    local runTag comment note
    local curKey="" curTag="" curRunTag="" curComment="" curNote=""
    local -a names=()
    local -A stateCount=()
    local tagRunTag tagComment tagNote
    local differs=0 groupTerm=0

    # Emits one TSV row for the group collected so far.
    flush_group() {
        local ranges states s mark=""
        [ -n "$curKey" ] || return 0
        ranges=$(printf '%s\n' "${names[@]}" | suite_format_case_ranges)
        states=""
        for s in DONE FAILED RUNNING QUEUED; do
            [ -n "${stateCount[$s]:-}" ] && states+="${states:+, }$s ${stateCount[$s]}"
        done
        [ "${groupTerm:-0}" -gt 0 ] && states+=" (${groupTerm} term)"
        for s in "${!stateCount[@]}"; do
            case "$s" in DONE|FAILED|RUNNING|QUEUED) continue ;; esac
            states+="${states:+, }${s:-unknown} ${stateCount[$s]}"
        done

        dict="$CASE_DIR/tags/$curTag/system/paramDict"
        tagRunTag=$(suite_dict_simple "$dict" runTag)
        tagComment=$(suite_dict_simple "$dict" runComment)
        tagNote=$(suite_dict_simple "$dict" authorNote)
        if [ "$curRunTag" != "$tagRunTag" ] || [ "$curComment" != "$tagComment" ] || [ "$curNote" != "$tagNote" ]; then
            mark=" *"
            differs=1
        fi

        printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$ranges$mark" "$curTag" "$states" \
            "$curRunTag" "$curComment" "$curNote"
    }

    ui_section "Case groups (same tag, run tag, comment and note)"

    local file
    file=$(mktemp "${TMPDIR:-/tmp}/parametricGroups.XXXXXX") || return 1

    {
        printf 'Cases\tTag\tState\tRun tag\tComment\tNote\n'
        while IFS=, read -r tag caseName number; do
            [ "$tag" == "tag" ] && continue
            [ -z "$tag" ] && continue

            dict="$CASE_DIR/tags/$tag/parametricStudy/$caseName/system/paramDict"
            [ -f "$dict" ] || dict="$CASE_DIR/parametricStudy/$caseName/system/paramDict"
            [ -f "$dict" ] || dict="$CASE_DIR/tags/$tag/system/paramDict"

            runTag=$(suite_dict_simple "$dict" runTag)
            comment=$(suite_dict_simple "$dict" runComment)
            note=$(suite_dict_simple "$dict" authorNote)
            state=$(suite_case_state "$tag" "$caseName")
            [ -n "$state" ] || state=QUEUED

            key="$tag|$runTag|$comment|$note"
            if [ "$key" != "$curKey" ]; then
                flush_group
                curKey=$key
                curTag=$tag
                curRunTag=$runTag
                curComment=$comment
                curNote=$note
                names=()
                stateCount=()
                groupTerm=0
            fi
            names+=("$caseName")
            stateCount[$state]=$(( ${stateCount[$state]:-0} + 1 ))
            if [ "$state" == "DONE" ] && suite_case_terminated "$tag" "$caseName"; then
                groupTerm=$((groupTerm + 1))
            fi
        done < <(suite_emit_case_index)
        flush_group
        # the footnote flag travels through the subshell below via a marker row
        [ "$differs" -eq 1 ] && printf '@@DIFFERS@@\n'
    } > "$file" 2>/dev/null || true

    if [ ! -s "$file" ] || [ "$(wc -l < "$file")" -le 1 ]; then
        printf '  No cases yet.\n'
        rm -f "$file"
        unset -f flush_group
        return 0
    fi

    grep -v '^@@DIFFERS@@$' "$file" | ui_table "14,9,15,14,20,0" | ui_paint
    if grep -q '^@@DIFFERS@@$' "$file"; then
        printf '  %s* the case ran with metadata that differs from the tag'"'"'s current paramDict%s\n' "$UI_DIM" "$UI_RESET"
    fi
    rm -f "$file"
    unset -f flush_group
}

# Apply a set of renames safely, even when new names overlap old ones
# (c1->c3, c2->c4, c3->c5 ...).  Every case first moves to a temporary name and
# then to its final name.  If any step fails, everything done so far is undone.
#
# Input (parallel global arrays): RN_TAG  RN_OLD  RN_NEW   (full case names)
suite_apply_renames() {
    local i n=${#RN_OLD[@]} tmp
    local -a stepTag=() stepFrom=() stepTo=()
    local failed=0 k

    for ((i=0;i<n;i++)); do
        [ "${RN_OLD[$i]}" == "${RN_NEW[$i]}" ] && continue
        tmp="${SUITE_PREFIX}__r${$}_${i}"
        stepTag+=("${RN_TAG[$i]}")
        stepFrom+=("${RN_OLD[$i]}")
        stepTo+=("$tmp")
    done
    for ((i=0;i<n;i++)); do
        [ "${RN_OLD[$i]}" == "${RN_NEW[$i]}" ] && continue
        tmp="${SUITE_PREFIX}__r${$}_${i}"
        stepTag+=("${RN_TAG[$i]}")
        stepFrom+=("$tmp")
        stepTo+=("${RN_NEW[$i]}")
    done

    # Write-ahead journal: if the machine dies half way (power cut), the next
    # command that takes the suite lock rolls the renames back from this file.
    suite_journal_write stepTag stepFrom stepTo

    local done=0
    for ((k=0;k<${#stepFrom[@]};k++)); do
        # test hook: simulate a power cut after N rename steps
        if [ -n "${PARAMETRIC_TEST_CRASH_AFTER:-}" ] && [ "$k" -ge "$PARAMETRIC_TEST_CRASH_AFTER" ]; then
            kill -9 $$
        fi
        if suite_renumber_case_files "${stepTag[$k]}" "${stepFrom[$k]}" "${stepTo[$k]}"; then
            done=$((k + 1))
        else
            ui_error "Renaming ${stepFrom[$k]} -> ${stepTo[$k]} failed; undoing earlier renames"
            # The failed step may have moved part of its files.
            suite_renumber_case_files "${stepTag[$k]}" "${stepTo[$k]}" "${stepFrom[$k]}" 2>/dev/null || true
            for ((k=done-1;k>=0;k--)); do
                suite_renumber_case_files "${stepTag[$k]}" "${stepTo[$k]}" "${stepFrom[$k]}" || \
                    ui_error "Could not undo ${stepTo[$k]} -> ${stepFrom[$k]}"
            done
            failed=1
            break
        fi
    done

    rm -f "$SUITE_ROOT/renumber.journal"
    return "$failed"
}

suite_journal_write() {
    local -n _jt=$1 _jf=$2 _jo=$3
    local k tmp="$SUITE_ROOT/renumber.journal.tmp"

    mkdir -p "$SUITE_ROOT"
    : > "$tmp"
    for ((k=0;k<${#_jf[@]};k++)); do
        printf '%s\t%s\t%s\n' "${_jt[$k]}" "${_jf[$k]}" "${_jo[$k]}" >> "$tmp"
    done
    mv "$tmp" "$SUITE_ROOT/renumber.journal"
}

# Undo an interrupted renumbering.  Renames are safe to repeat: an item that is
# not at its new name is skipped, so the journal can be undone from any point.
suite_recover_renumber_journal() {
    local journal="$SUITE_ROOT/renumber.journal"
    local -a jt=() jf=() jo=()
    local tag from to k

    [ -f "$journal" ] || return 0

    while IFS=$'\t' read -r tag from to; do
        [ -n "$tag" ] || continue
        jt+=("$tag"); jf+=("$from"); jo+=("$to")
    done < "$journal"

    ui_warn "A renumbering was interrupted (power cut or kill); rolling it back"
    for ((k=${#jf[@]}-1;k>=0;k--)); do
        suite_renumber_case_files "${jt[$k]}" "${jo[$k]}" "${jf[$k]}" 2>/dev/null || \
            ui_warn "Could not move ${jo[$k]} back to ${jf[$k]}; check it by hand"
    done
    rm -f "$journal"
    ui_ok "Interrupted renumbering rolled back; run it again if you still want it"
    history_log "Interrupted renumbering rolled back" \
        "Steps undone: ${#jf[@]}" \
        "Reason: the previous renumbering did not finish (power cut or kill)"
    suite_rebuild_case_index 2>/dev/null || true
}

# Rebuild every derived file after cases or tags changed.
suite_refresh_after_edit() {
    local highest

    suite_rebuild_case_index
    suite_write_summary_all
    suite_write_cases_csv

    if [ -n "${SUITE_PREFIX:-}" ]; then
        highest=$(suite_highest_number "$SUITE_PREFIX")
        {
            printf 'prefix=%s\n' "$SUITE_PREFIX"
            printf 'lastCase=%s\n' "$highest"
            printf 'nextCase=%s\n' "$((highest + 1))"
        } > "$SUITE_ROOT/sequence"
    fi

    rm -f "$SUITE_ROOT/queue.csv"
}

# Print the renumber plan table: Old / New / Tag; no-op rows are marked.
suite_print_renumber_plan() {
    local -n _tags=$1 _old=$2 _new=$3
    local i changed=0 same=0

    printf '\n  %-16s %-16s %s\n' "Old case" "New case" "Tag"
    for ((i=0;i<${#_old[@]};i++)); do
        if [ "${_old[$i]}" == "${_new[$i]}" ]; then
            same=$((same + 1))
            printf '  %-16s %-16s %s  (unchanged)\n' "${_old[$i]}" "${_new[$i]}" "${_tags[$i]}"
        else
            changed=$((changed + 1))
            printf '  %-16s %-16s %s\n' "${_old[$i]}" "${_new[$i]}" "${_tags[$i]}"
        fi
    done
    RN_CHANGED=$changed
    RN_SAME=$same
}

# Lines "tag: old -> new" for the history (changed cases only).
suite_renumber_history_lines() {
    local i
    for ((i=0;i<${#RN_OLD[@]};i++)); do
        [ "${RN_OLD[$i]}" == "${RN_NEW[$i]}" ] && continue
        printf '  %s: %s -> %s\n' "${RN_TAG[$i]}" "${RN_OLD[$i]}" "${RN_NEW[$i]}"
    done
}

# Check that no target name is taken by a case that is not itself moving.
# Uses the RN_* arrays; prints the clash and returns 1.
suite_check_rename_targets() {
    local i new idxTag idxCase idxNumber
    local -A movingOld=() existing=() ignoreTag=()
    local t

    for ((i=0;i<${#RN_OLD[@]};i++)); do
        movingOld["${RN_OLD[$i]}"]=1
    done
    for t in "${RN_IGNORE_TAGS[@]}"; do
        ignoreTag[$t]=1
    done

    # Case names are unique across ALL tags, so a target must be free in the
    # whole suite, not only inside the tag that is being renumbered.
    if [ -f "$SUITE_ROOT/caseIndex.csv" ]; then
        while IFS=, read -r idxTag idxCase idxNumber; do
            [ "$idxTag" == "tag" ] && continue
            [ -n "${ignoreTag[$idxTag]:-}" ] && continue
            existing[$idxCase]=$idxTag
        done < "$SUITE_ROOT/caseIndex.csv"
    fi

    for ((i=0;i<${#RN_OLD[@]};i++)); do
        new=${RN_NEW[$i]}
        [ "${RN_OLD[$i]}" == "$new" ] && continue
        [ -n "${movingOld[$new]:-}" ] && continue

        if [ -n "${existing[$new]:-}" ]; then
            ui_error "Target case already exists: $new (in tag ${existing[$new]}; needed for ${RN_OLD[$i]} in tag ${RN_TAG[$i]})"
            ui_error "Choose a different --start so the new numbers do not hit other cases"
            return 1
        fi
        if suite_renumber_check_collision "${RN_TAG[$i]}" "${RN_OLD[$i]}" "$new" "${RN_IGNORE_TAGS[@]}"; then
            ui_error "Target case already exists: $new (leftover files; needed for ${RN_OLD[$i]} in tag ${RN_TAG[$i]})"
            ui_error "Choose a different --start so the new numbers do not hit other cases"
            return 1
        fi
    done
    return 0
}

# Called once after the run loop stopped because of Ctrl-C / SIGTERM.
# Stops everything, recovers partial files from the nodes, marks the cases
# that were running as FAILED (interrupted), and records it in the history.
suite_handle_interrupt() {
    rm -f "$SUITE_ROOT/stopped.nodes" 2>/dev/null
    local context=$1
    local i tag caseName state node reason now start
    local -a interrupted=() notStarted=() finished=() recovered=()

    ui_warn "Interrupted; stopping active cases"
    SUITE_RECOVERED=()
    rm -rf "$SUITE_ROOT/running"

    suite_cancel_active

    now=$(date +%s)
    for ((i=0;i<${#SUITE_Q_TAG[@]};i++)); do
        tag=${SUITE_Q_TAG[$i]}
        caseName=${SUITE_Q_CASE[$i]}
        state=$(suite_case_state "$tag" "$caseName")

        case "$state" in
            RUNNING)
                PARAMETRIC_STATUS_DIR="$CASE_DIR/tags/$tag/parametricStatus" \
                    status_load "$caseName"
                node=${ST_NODE:-${SUITE_CASE_NODE["$tag|$caseName"]:-}}
                start=${ST_START:-$now}
                reason="interrupted by user"
                if [ -d "$CASE_DIR/tags/$tag/parametricWork/$caseName" ]; then
                    reason+="; partial files in tags/$tag/parametricWork/$caseName"
                fi
                PARAMETRIC_STATUS_DIR="$CASE_DIR/tags/$tag/parametricStatus" \
                    status_set "$caseName" FAILED "$start" "$now" "$((now - start))" 130 "$reason" "$node"
                interrupted+=("$tag/$caseName${node:+ @ $node}")
                ;;
            FAILED)
                # A terminal Ctrl-C also reaches the local workers, which then
                # record a generic failure; name the real cause.
                PARAMETRIC_STATUS_DIR="$CASE_DIR/tags/$tag/parametricStatus" \
                    status_load "$caseName"
                if [ "${ST_RC:-}" == "130" ] || [ "${ST_RC:-}" == "143" ]; then
                    reason="interrupted by user"
                    [ -d "$CASE_DIR/tags/$tag/parametricWork/$caseName" ] && \
                        reason+="; partial files in tags/$tag/parametricWork/$caseName"
                    PARAMETRIC_STATUS_DIR="$CASE_DIR/tags/$tag/parametricStatus" \
                        status_set "$caseName" FAILED "${ST_START:-$now}" "${ST_END:-$now}" "${ST_ELAPSED:-0}" "$ST_RC" "$reason" "${ST_NODE:-}"
                    interrupted+=("$tag/$caseName${ST_NODE:+ @ $ST_NODE}")
                fi
                ;;
            QUEUED) notStarted+=("$tag/$caseName") ;;
            DONE)   finished+=("$tag/$caseName") ;;
        esac
    done

    ui_section "Interrupted"
    ui_kv "Finished before the stop" "${#finished[@]}"
    ui_kv "Stopped while running" "${#interrupted[@]}"
    ui_kv "Never started" "${#notStarted[@]}"
    [ ${#interrupted[@]} -gt 0 ] && ui_kv "Stopped cases" "${interrupted[*]}"
    if [ ${#SUITE_RECOVERED[@]} -gt 0 ]; then
        ui_kv "Recovered files" "${#SUITE_RECOVERED[@]} case(s)"
        for line in "${SUITE_RECOVERED[@]}"; do
            printf '      %s\n' "$line"
        done
    fi
    ui_info "Continue later with: allParametric -r   (preview with -r -n)"

    history_log "$context interrupted" \
        "Tags: ${SUITE_TAGS[*]}" \
        "$(suite_time_lines)" \
        "Finished before the stop: ${finished[*]:-none}" \
        "Stopped while running: ${interrupted[*]:-none}" \
        "Never started: ${notStarted[*]:-none}" \
        "Recovered from nodes: ${SUITE_RECOVERED[*]:-nothing}" \
        "Resume with: allParametric -r"
}

# Remove everything a previous attempt left for one case so that a rerun
# starts from the base case and cannot mix old and new files.
suite_clear_stale_case() {
    local tag=$1
    local caseName=$2
    local tagDir="$CASE_DIR/tags/$tag"

    rm -rf "$tagDir/parametricStudy/$caseName"
    # A workspace may hold partial files recovered from a stopped or lost run.
    # Keep them under parametricRecovered/ instead of deleting them.
    if [ -n "$(find "$tagDir/parametricWork/$caseName" -mindepth 1 -print -quit 2>/dev/null)" ]; then
        mkdir -p "$tagDir/parametricRecovered"
        mv "$tagDir/parametricWork/$caseName" \
           "$tagDir/parametricRecovered/$caseName.$(date +%Y%m%dT%H%M%S)" 2>/dev/null || \
            rm -rf "$tagDir/parametricWork/$caseName"
    else
        rm -rf "$tagDir/parametricWork/$caseName"
    fi
    rm -f "$tagDir/parametricStatus/${caseName}.status"
    rm -f "$tagDir/parametricLogs/worker.${caseName}.log" \
          "$tagDir/parametricLogs/full.${caseName}.log" \
          "$tagDir/parametricLogs/log.Allrun.${caseName}"
}

# Classify one unfinished case.  Prints: rerun | finalize | blocked
suite_resume_action() {
    local tag=$1 caseName=$2 state=$3 archive=$4 row=$5 matrix=$6

    if [ "$matrix" == "no" ]; then
        printf 'blocked'
    elif [ "$state" == "DONE" ] && [ "$archive" == "yes" ] && [ "$row" == "no" ]; then
        # Finished and archived, only the tag database was never written
        # (another case of the tag failed or the run was stopped).
        printf 'finalize'
    else
        printf 'rerun'
    fi
}

# Failed cases of the current queue with their reasons (call before the status
# files are removed by finalizing).  Usage: suite_collect_failures arrayName
suite_collect_failures() {
    local -n _out=$1
    local i tag caseName state node

    _out=()
    for ((i=0;i<${#SUITE_Q_TAG[@]};i++)); do
        tag=${SUITE_Q_TAG[$i]}
        caseName=${SUITE_Q_CASE[$i]}
        PARAMETRIC_STATUS_DIR="$CASE_DIR/tags/$tag/parametricStatus" \
            status_load "$caseName"
        [ "$ST_STATE" == "FAILED" ] || continue
        _out+=("$tag/$caseName on ${ST_NODE:--}: ${ST_REASON:-unknown} (exit ${ST_RC:-?})")
    done
}

# Per-tag results of the queue for the history.
suite_result_history_lines() {
    local tag total done failed

    for tag in "${SUITE_TAGS[@]}"; do
        total=${SUITE_COUNTS[$tag]:-0}
        done=${SUITE_TAG_DONE[$tag]:-0}
        failed=${SUITE_TAG_FAILED[$tag]:-0}
        printf 'Tag %s: %s done, %s failed (of %s)\n' "$tag" "$done" "$failed" "$total"
    done
}

# What --clean would remove (used by --dry-run).
suite_print_clean_plan() {
    local scope=$1
    local tag dir n
    local -a items

    ui_section "Clean plan ($scope)"
    printf '  Scope: %s\n' "$([ "$scope" == whole ] && echo 'whole suite (-y)' || echo 'per tag; each selected tag and its merged cases')"
    for dir in "$CASE_DIR" ; do
        items=()
        for n in parametricStudy paramDatabase parametricWork parametricLogs parametricStatus coreScalingLogs; do
            [ -e "$dir/$n" ] && items+=("$n")
        done
        printf '  %-18s %s\n' "main" "${items[*]:-nothing}"
    done
    local note
    for tag in "${SUITE_CLEAN_TAGS[@]:-${SUITE_TAGS[@]}}"; do
        items=(); note=""
        for n in parametricStudy paramDatabase parametricWork parametricLogs parametricStatus coreScalingLogs; do
            [ -e "$CASE_DIR/tags/$tag/$n" ] && items+=("$n")
        done
        case " ${SUITE_CLEAN_UNLISTED[*]:-} " in *" $tag "*) note="   (not in tagCases)" ;; esac
        # how much work is about to go: finished cases of the tag
        local doneN
        doneN=$(awk -F, 'NR == 1 { for (i = 1; i <= NF; i++) if ($i == "status") s = i; next } s && $s == "DONE" { n++ } END { print n + 0 }' \
            "$CASE_DIR/tags/$tag/paramDatabase/paramTable.csv" 2>/dev/null)
        [ "${doneN:-0}" -gt 0 ] && note="   ($doneN finished case(s))$note"
        printf '  %-18s %s%s\n' "tag $tag" "${items[*]:-nothing}" "$note"
    done
    [ "$scope" == whole ] && [ ${#TAG_FILTER[@]} -eq 0 ] && \
        printf '  %-18s %s\n' "suite files" "parametricSuite/ (index, summary, logs)"
    return 0
}

# --status for a plain (untagged) study.
single_study_status() {
    local table="$CASE_DIR/paramDatabase/paramTable.csv"
    local prefix highest total=0 doneN=0 failedN=0 state

    prefix=$(suite_main_value prefix | tr -d '[:space:]')
    highest=$(suite_highest_number_main "$prefix")

    if [ -f "$table" ]; then
        total=$(( $(wc -l < "$table") - 1 ))
        doneN=$(awk -F, 'NR==1 { for (i=1;i<=NF;i++) if ($i=="status") s=i; next } s && $s=="DONE" { n++ } END { print n+0 }' "$table")
        failedN=$(awk -F, 'NR==1 { for (i=1;i<=NF;i++) if ($i=="status") s=i; next } s && $s=="FAILED" { n++ } END { print n+0 }' "$table")
    fi

    ui_section "Case status (plain study)"
    printf '  %-6s %-5s %-6s\n' "Cases" "Done" "Failed"
    printf '  %-6s %-5s %-6s\n' "$total" "$doneN" "$failedN"
    echo
    ui_kv "Highest case" "${prefix}${highest}"
    ui_kv "Next case" "${prefix}$((highest + 1))"
    if [ "$total" -ne "$doneN" ]; then
        ui_info "$((total - doneN)) case(s) are not DONE; preview with: allParametric -r -n"
    fi
    return 0
}

# --------------------------------------------------
# Jobs left behind by a master that died (power cut, kill -9)
#
# parametricSuite/running/<tag>.<case> says where each job was running.  A
# clean stop or finish removes the entry, so any entry found at the start of
# a run or resume belongs to a dead master.  For each one:
#   finished  -> its results are pulled (the case counts as done)
#   failed    -> its archive and logs are pulled
#   running   -> the job is stopped and its partial files are pulled into
#                tags/<tag>/parametricWork/<case>
# and the node's work folder is removed.  A node that cannot be reached keeps
# its entry for the next attempt.
#   suite_adopt_orphans [discard]    discard = just stop and remove (for -d)
# --------------------------------------------------
suite_adopt_orphans() {
    local discard=${1:-}
    local f status
    local LOC_NODE LOC_TRANSPORT LOC_RUNTIME LOC_ROOT LOC_TAG LOC_CASE LOC_SUITE LOC_JOB LOC_CONTAINER
    local -a adopted=() recovered=() killed=() unreachable=()
    local saveRuntime=${DIST_RUNTIME:-openfoam} saveId=${DIST_SUITE_ID:-}

    [ -d "$SUITE_ROOT/running" ] || return 0

    declare -gA DIST_NODE_TRANSPORT DIST_NODE_CONTAINER DIST_NODE_SOURCE DIST_NODE_MOUNT
    SUITE_RECOVERED=()

    shopt -s nullglob
    for f in "$SUITE_ROOT"/running/*; do
        shopt -u nullglob
        LOC_NODE="" LOC_TRANSPORT="" LOC_RUNTIME="" LOC_ROOT="" LOC_TAG="" LOC_CASE="" LOC_SUITE="" LOC_JOB="" LOC_CONTAINER=""
        # shellcheck disable=SC1090
        . "$f"
        if [ -z "$LOC_TAG" ] || [ -z "$LOC_CASE" ] || [ -z "$LOC_NODE" ] || [ -z "$LOC_ROOT" ]; then
            rm -f "$f"
            continue
        fi

        DIST_NODE_TRANSPORT[$LOC_NODE]=$LOC_TRANSPORT
        DIST_NODE_CONTAINER[$LOC_NODE]=$LOC_CONTAINER
        DIST_RUNTIME=$LOC_RUNTIME
        DIST_SUITE_ID=$LOC_SUITE

        if [ "$LOC_TRANSPORT" == "ssh" ] && \
           ! ssh -o BatchMode=yes -o ConnectTimeout=10 "$LOC_NODE" true </dev/null >/dev/null 2>&1; then
            ui_warn "Node $LOC_NODE is not reachable; its job $LOC_TAG/$LOC_CASE could not be recovered (will retry next time)"
            unreachable+=("$LOC_TAG/$LOC_CASE@$LOC_NODE")
            shopt -s nullglob
            continue
        fi

        status=$(distributed_job_status "$LOC_NODE" "$LOC_ROOT" "$LOC_CASE")

        if [ "$status" == "running" ] || [ "$status" == "missing" ]; then
            suite_kill_orphan
            killed+=("$LOC_TAG/$LOC_CASE@$LOC_NODE")
        fi

        if [ -z "$discard" ]; then
            case "$status" in
                complete)
                    if distributed_pull_success "$LOC_NODE" "$LOC_ROOT" "$LOC_TAG" "$LOC_CASE" "$LOC_JOB"; then
                        adopted+=("$LOC_TAG/$LOC_CASE")
                        ui_ok "Recovered finished case $LOC_TAG/$LOC_CASE from $LOC_NODE (it finished while the master was down)"
                    fi
                    ;;
                failed)
                    distributed_pull_failure "$LOC_NODE" "$LOC_ROOT" "$LOC_TAG" "$LOC_CASE" "$LOC_JOB"
                    recovered+=("$LOC_TAG/$LOC_CASE (failed)")
                    ;;
                *)
                    if distributed_recover_partial "$LOC_NODE" "$LOC_ROOT" "$LOC_TAG" "$LOC_CASE"; then
                        recovered+=("$LOC_TAG/$LOC_CASE")
                    fi
                    PARAMETRIC_STATUS_DIR="$CASE_DIR/tags/$LOC_TAG/parametricStatus" \
                        status_set "$LOC_CASE" FAILED "" "$(date +%s)" "" 130 \
                        "master lost while running; partial files in tags/$LOC_TAG/parametricWork/$LOC_CASE" "$LOC_NODE"
                    ;;
            esac
        fi

        distributed_remove_job "$LOC_NODE" "$LOC_ROOT"
        rm -f "$f"
        shopt -s nullglob
    done
    shopt -u nullglob

    DIST_RUNTIME=$saveRuntime
    DIST_SUITE_ID=$saveId

    if [ $(( ${#adopted[@]} + ${#recovered[@]} + ${#killed[@]} + ${#unreachable[@]} )) -gt 0 ]; then
        history_log "Jobs of an earlier run found on the nodes (master was lost)" \
            "Finished while the master was down, results pulled: ${adopted[*]:-none}" \
            "Stopped and partial files recovered: ${recovered[*]:-none}" \
            "Still running, now stopped: ${killed[*]:-none}" \
            "Node unreachable, retry later: ${unreachable[*]:-none}"
    fi
    return 0
}

# Stop the job described by the LOC_* variables.
suite_kill_orphan() {
    local pid=""

    if [ "$LOC_RUNTIME" == "container" ] && [ "$LOC_TRANSPORT" == "ssh" ] && [ -n "$LOC_CONTAINER" ]; then
        ssh -o BatchMode=yes -o ConnectTimeout=10 "$LOC_NODE" \
            "docker rm -f '$LOC_CONTAINER' >/dev/null 2>&1 || true" </dev/null >/dev/null 2>&1
        return 0
    fi

    if [ "$LOC_TRANSPORT" == "local" ]; then
        [ -f "$LOC_ROOT/job.pid" ] && pid=$(cat "$LOC_ROOT/job.pid" 2>/dev/null)
        [ -n "$pid" ] && kill_process_tree "$pid" TERM
        sleep 1
        [ -n "$pid" ] && kill_process_tree "$pid" KILL
    else
        pid=$(ssh -o BatchMode=yes -o ConnectTimeout=10 "$LOC_NODE" "cat '$LOC_ROOT/job.pid'" </dev/null 2>/dev/null || true)
        if [ -n "$pid" ]; then
            ssh -o BatchMode=yes -o ConnectTimeout=10 "$LOC_NODE" \
                "kill -TERM -$pid 2>/dev/null || kill -TERM $pid 2>/dev/null; sleep 1; kill -KILL -$pid 2>/dev/null || kill -KILL $pid 2>/dev/null; true" \
                </dev/null >/dev/null 2>&1
        fi
    fi
}


# -r: the values come from the case matrix.  Say so when they no longer match
# what the tag's paramDict lists, so an edit of the paramDict is not expected to
# change a resumed case.
suite_resume_dict_warnings() {
    local i tag dict j name v list ok
    local -a names=() vals=() notes=()
    local -A setRows=() hasSets=()

    for ((i=0;i<${#SUITE_Q_CASE[@]};i++)); do
        tag=${SUITE_Q_TAG[$i]}
        dict="$CASE_DIR/tags/$tag/system/paramDict"
        read -r -a names <<< "${SUITE_PARAM_LIST[$tag]:-}"
        read -r -a vals <<< "${SUITE_Q_VALUES[$i]}"

        if [ -z "${hasSets[$tag]:-}" ]; then
            if foamDictionary "$dict" -entry sets >/dev/null 2>&1; then
                hasSets[$tag]=1
                setRows[$tag]=$(foamDictionary "$dict" -entry sets -value | grep -oE '\([^)]*\)' | tr -d '()' | \
                    awk '{ s = ""; for (k = 1; k <= NF; k++) s = s (k > 1 ? " " : "") ($k + 0 == $k ? $k + 0 : $k); print s }')
            else
                hasSets[$tag]=0
            fi
        fi

        ok=1
        if [ "${hasSets[$tag]}" == "1" ]; then
            local norm
            norm=$(printf '%s\n' "${vals[*]}" | awk '{ s = ""; for (k = 1; k <= NF; k++) s = s (k > 1 ? " " : "") ($k + 0 == $k ? $k + 0 : $k); print s }')
            printf '%s\n' "${setRows[$tag]}" | grep -qxF -- "$norm" || ok=0
        else
            for ((j=0;j<${#names[@]};j++)); do
                name=${names[$j]}
                v=${vals[$j]:-}
                list=$(foamDictionary "$dict" -entry "$name" -value 2>/dev/null | tr -d '();')
                [ -n "$list" ] || continue
                local hit=0 item
                for item in $list; do
                    awk -v a="$v" -v b="$item" 'BEGIN { exit !(a == b) }' && { hit=1; break; }
                done
                [ "$hit" -eq 1 ] || ok=0
            done
        fi

        [ "$ok" -eq 0 ] && notes+=("$tag/${SUITE_Q_CASE[$i]}: $(suite_case_parameters "$tag" "${SUITE_Q_VALUES[$i]}")")
    done

    [ ${#notes[@]} -eq 0 ] && return 0

    ui_warn "${#notes[@]} case(s) will run with values that system/paramDict does not list (resume uses the stored case matrix):"
    for ((i=0;i<${#notes[@]} && i<8;i++)); do
        printf '         %s\n' "${notes[$i]}" >&2
    done
    ui_warn "Editing the paramDict does not change a resumed case.  To change its values edit tags/<tag>/paramDatabase/caseMatrix.csv, or delete the case (-D) and add the new values with -a."
}

# The note stored with a case ("terminated manually by ...", failure reasons).
suite_case_reason() {
    local tag=$1 caseName=$2 table value

    if [ -f "$CASE_DIR/tags/$tag/parametricStatus/$caseName.status" ]; then
        value=$(sed -n 's/^reason=//p' "$CASE_DIR/tags/$tag/parametricStatus/$caseName.status" | head -n1)
        [ -n "$value" ] && { printf '%s' "$value"; return 0; }
    fi
    for table in "$CASE_DIR/tags/$tag/paramDatabase/paramTable.csv" "$CASE_DIR/paramDatabase/paramTable.csv"; do
        [ -f "$table" ] || continue
        value=$(awk -F, -v c="$caseName" '
            NR==1 { for (i=1;i<=NF;i++) if ($i=="reason") r=i; next }
            $1==c && r { print $r; exit }' "$table")
        [ -n "$value" ] && { printf '%s' "$value"; return 0; }
    done
    return 0
}

suite_case_terminated() {
    case "$(suite_case_reason "$1" "$2")" in
        "terminated manually"*) return 0 ;;
    esac
    return 1
}

# --------------------------------------------------
# Cases that repeat parameter values which already exist
# --------------------------------------------------

# "name=value" pairs, sorted by name, numbers normalised (10 == 10.0).
#   suite_value_key "M T" "10 30"
suite_value_key() {
    awk -v names="$1" -v vals="$2" 'BEGIN {
        n = split(names, nm, " "); split(vals, v, " ")
        for (i = 1; i <= n; i++) {
            x = v[i]; if (x != "" && x + 0 == x) x = x + 0
            pair[i] = nm[i] "=" x
        }
        for (i = 1; i <= n; i++) for (j = i + 1; j <= n; j++)
            if (pair[j] < pair[i]) { t = pair[i]; pair[i] = pair[j]; pair[j] = t }
        out = ""; for (i = 1; i <= n; i++) out = out (i > 1 ? " " : "") pair[i]
        print out
    }'
}

# Every case that already exists as "key<TAB>tag<TAB>case".  Tags that this run
# is about to back up or delete are left out; with -a nothing is left out.
suite_existing_keys() {
    local reset="" tag
    [ "$MODE" != "--append" ] && reset=" ${SUITE_TAGS[*]} "

    local matrix
    for matrix in "$CASE_DIR"/tags/*/paramDatabase/caseMatrix.csv "$CASE_DIR/paramDatabase/caseMatrix.csv"; do
        [ -f "$matrix" ] || continue
        tag=""
        case "$matrix" in "$CASE_DIR"/tags/*) tag=${matrix#"$CASE_DIR"/tags/}; tag=${tag%%/*} ;; esac
        [ -n "$tag" ] && case "$reset" in *" $tag "*) continue ;; esac
        awk -F, -v tagdir="$tag" -v reset="$reset" '
            function norm(x) { return (x != "" && x + 0 == x) ? x + 0 : x }
            NR == 1 { hasTag = ($2 == "tag"); first = hasTag ? 3 : 2
                      for (i = first; i <= NF; i++) names[i] = $i; nf = NF; next }
            {
                t = hasTag ? $2 : tagdir
                if (index(reset, " " t " ") > 0) next
                n = 0
                for (i = first; i <= nf; i++) pair[++n] = names[i] "=" norm($i)
                for (i = 1; i <= n; i++) for (j = i + 1; j <= n; j++)
                    if (pair[j] < pair[i]) { x = pair[i]; pair[i] = pair[j]; pair[j] = x }
                out = ""; for (i = 1; i <= n; i++) out = out (i > 1 ? " " : "") pair[i]
                print out "\t" t "\t" $1
            }' "$matrix"
    done
}

# Run tag / comment / note of an existing case, or of a tag when it is new.
suite_repeat_meta() {
    local tag=$1 caseName=$2 dict
    dict="$CASE_DIR/tags/$tag/parametricStudy/$caseName/system/paramDict"
    [ -f "$dict" ] || dict="$CASE_DIR/parametricStudy/$caseName/system/paramDict"
    [ -f "$dict" ] || dict="$CASE_DIR/tags/$tag/system/paramDict"
    printf '        Run tag: %s\n        Comment: %s\n        Note:    %s\n' \
        "$(suite_dict_simple "$dict" runTag)" "$(suite_dict_simple "$dict" runComment)" \
        "$(suite_dict_simple "$dict" authorNote)"
}

# Returns 0 to go on (decisions are written to parametricSuite/skip.<tag>),
# 1 to abort.
suite_resolve_repeats() {
    local tag key etag ecase line caseName values hit i
    local -A existing=() skipTag=()
    local -a rTag=() rValues=() rExTag=() rExCase=() rNew=() matches=()
    local answer choice=""
    local -a ran=() skipped=()

    while IFS=$'\t' read -r key etag ecase; do
        existing[$key]+="${existing[$key]:+;}$etag|$ecase"
    done < <(suite_existing_keys)
    [ ${#existing[@]} -eq 0 ] && return 0

    local next
    next=$(( $(suite_highest_number "$SUITE_PREFIX") + 1 ))

    for tag in "${SUITE_TAGS[@]}"; do
        rm -f "$SUITE_ROOT/queue.$tag.dry"
        if ! suite_generate_tag_cases "$tag" "$next" "$SUITE_ROOT/queue.$tag.dry" dry; then
            ui_error "Case generation failed for tag $tag (see $SUITE_ROOT/logs/generate.$tag.dry.log)"
            return 1
        fi
        while IFS=$'\t' read -r caseName values; do
            [ -n "$caseName" ] || continue
            key=$(suite_value_key "${SUITE_PARAM_LIST[$tag]:-}" "$values")
            hit=${existing[$key]:-}
            [ -n "$hit" ] || continue
            rTag+=("$tag"); rValues+=("$values")
            rExTag+=("$hit"); rExCase+=("")
        done < "$SUITE_ROOT/queue.$tag.dry"
        rm -f "$SUITE_ROOT/queue.$tag.dry"
    done

    [ ${#rTag[@]} -eq 0 ] && return 0

    ui_section "Repeated parameter values"
    printf '  %d new case(s) have exactly the parameter values of an existing case.\n' "${#rTag[@]}"

    if [ ! -t 0 ]; then
        local m list
        for ((i=0;i<${#rTag[@]};i++)); do
            list=""
            IFS=';' read -r -a matches <<< "${rExTag[$i]}"
            for m in "${matches[@]}"; do
                list+="${list:+, }${m%%|*}/${m#*|} ($(suite_case_state "${m%%|*}" "${m#*|}"))"
            done
            printf '    tag %s (%s)  =  %s\n' "${rTag[$i]}" \
                "$(suite_case_parameters "${rTag[$i]}" "${rValues[$i]}")" "$list"
        done
        ui_error "Nothing was started: these repeats need a decision and there is no terminal."
        ui_info "Run again from a terminal to choose per case (run again / skip / abort), or change the"
        ui_info "values in the tag paramDict so that they are new, or delete the old case first (-D)."
        return 1
    fi

    for ((i=0;i<${#rTag[@]};i++)); do
        if [ -z "$choice" ]; then
            echo
            printf '  %sRepeat %d of %d%s\n' "$UI_BOLD" "$((i + 1))" "${#rTag[@]}" "$UI_RESET"
            printf '    NEW   tag %s   %s\n' "${rTag[$i]}" "$(suite_case_parameters "${rTag[$i]}" "${rValues[$i]}")"
            suite_repeat_meta "${rTag[$i]}" ""
            IFS=';' read -r -a matches <<< "${rExTag[$i]}"
            local shown=0 m
            for m in "${matches[@]}"; do
                [ "$shown" -ge 3 ] && break
                printf '    SAME AS  %s/%s  (%s)\n' "${m%%|*}" "${m#*|}" "$(suite_case_state "${m%%|*}" "${m#*|}")"
                suite_repeat_meta "${m%%|*}" "${m#*|}"
                shown=$((shown + 1))
            done
            [ ${#matches[@]} -gt 3 ] && printf '    ... and %d more existing case(s) with the same values\n' $((${#matches[@]} - 3))
            while :; do
                read -r -p "  [r] run it again in tag ${rTag[$i]}   [s] skip this case   [a] abort everything   (R / S = same for all remaining): " answer
                case "$answer" in
                    r|s) break ;;
                    a|A) ui_info "Aborted; nothing was started"; rm -f "$SUITE_ROOT"/skip.*; return 1 ;;
                    R|S) choice=$answer; break ;;
                    *)   echo "  Please answer r, s, a, R or S." ;;
                esac
            done
        else
            answer=$choice
        fi
        case "$answer" in
            r|R) ran+=("${rTag[$i]}:$(suite_case_parameters "${rTag[$i]}" "${rValues[$i]}")") ;;
            s|S)
                printf '%s\n' "${rValues[$i]}" >> "$SUITE_ROOT/skip.${rTag[$i]}"
                skipped+=("${rTag[$i]}:$(suite_case_parameters "${rTag[$i]}" "${rValues[$i]}")")
                ;;
        esac
    done

    history_log "Repeated parameter values decided" \
        "Run again: ${ran[*]:-none}" \
        "Skipped: ${skipped[*]:-none}"
    return 0
}
