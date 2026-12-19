#!/bin/bash

# --------------------------------------------------
# Checks done before (and on request, instead of) a run
#
#   allParametric -k / --check     report every finding, change nothing
#
# The same parameter check runs automatically before a run, a rerun and a
# resume, so a typo stops the study at once instead of producing cases that all
# ran with the base values.
# --------------------------------------------------

CHECK_OK=0
CHECK_WARN=0
CHECK_FAIL=0

# Print a finding on stdout (the report is meant to be read or piped as a whole).
chk() {
    local level=$1
    shift
    case "$level" in
        ok)   CHECK_OK=$((CHECK_OK + 1));     printf '%s[ OK ]%s %s\n' "$UI_GREEN$UI_BOLD" "$UI_RESET" "$*" ;;
        warn) CHECK_WARN=$((CHECK_WARN + 1)); printf '%s[WARN]%s %s%s%s\n' "$UI_YELLOW$UI_BOLD" "$UI_RESET" "$UI_YELLOW" "$*" "$UI_RESET" ;;
        fail) CHECK_FAIL=$((CHECK_FAIL + 1)); printf '%s[FAIL]%s %s%s%s\n' "$UI_RED$UI_BOLD" "$UI_RESET" "$UI_RED" "$*" "$UI_RESET" ;;
        hint) printf '       %s-> %s%s\n' "$UI_DIM" "$*" "$UI_RESET" ;;
    esac
}

# Every key the engine reads.  Anything else at the top level of a paramDict is
# reported (typos such as "distibuted" are otherwise ignored silently).
CHECK_KNOWN_KEYS=" FoamFile solver studyType prefix processors tag tagCases tagMerge distributed nodesFile
 tagNodesFile tagAffinityFallback coreScreening coreList coreEffMin optimalCore availableCores
 maxConcurrentCases utilizationTarget continueFromPrevious storeAllTime logTimeZone nodeLoadGuard
 nodeLoadMargin nodeLoadInterval capacityWaitReport meshFile meshOut meshParameters geoParameters
 runComment runTag authorNote runUser nodeIp sshIp identitySource node nodeAlias transport suiteId jobId
 parameters sets workerRuntime containerImage containerUser containerSource containerMount
 containerEnvScript containerGroup containerShmSize containerAllmake containerAllmakeLocal
 containerAllmakeTimeout containerKeepOnFailure scheduling smokeCases smokeWait smokeFailFast
 minSamples timingHalfLife terminateWait "
CHECK_KNOWN_KEYS=" $(printf '%s' "$CHECK_KNOWN_KEYS" | tr '\n' ' ' | tr -s ' ') "

# Closest known key for a typo (edit distance <= 2), empty when none.
check_suggest_key() {
    local word=$1

    printf '%s\n' $CHECK_KNOWN_KEYS | awk -v w="$word" '
        function lev(a, b,    i, j, la, lb, d, c, m) {
            la = length(a); lb = length(b)
            for (i = 0; i <= la; i++) d[i, 0] = i
            for (j = 0; j <= lb; j++) d[0, j] = j
            for (i = 1; i <= la; i++)
                for (j = 1; j <= lb; j++) {
                    c = (substr(a, i, 1) == substr(b, j, 1)) ? 0 : 1
                    m = d[i-1, j] + 1
                    if (d[i, j-1] + 1 < m) m = d[i, j-1] + 1
                    if (d[i-1, j-1] + c < m) m = d[i-1, j-1] + c
                    d[i, j] = m
                }
            return d[la, lb]
        }
        NF { dist = lev(tolower(w), tolower($0)); if (best == "" || dist < bd) { best = $0; bd = dist } }
        END { if (best != "" && bd <= 2) print best }'
}

# Warn about keys that no part of the engine reads.
#   check_lint_dict <dict> <label>
check_lint_dict() {
    local dict=$1 label=$2
    local key hint n
    local -A own=()

    [ -f "$dict" ] || return 0

    # parameter names and their value lists are legitimate keys too
    for n in $(foamDictionary "$dict" -entry parameters -value 2>/dev/null | tr -d '();') \
             $(foamDictionary "$dict" -entry meshParameters -value 2>/dev/null | tr -d '();'); do
        own[$n]=1
    done

    for key in $(foamDictionary "$dict" -keywords 2>/dev/null); do
        [ -n "${own[$key]:-}" ] && continue
        case "$CHECK_KNOWN_KEYS" in *" $key "*) continue ;; esac
        hint=$(check_suggest_key "$key")
        chk warn "$label: unknown key '$key' is ignored by the engine${hint:+ (did you mean '$hint'?)}"
    done
}

# Number of cases a paramDict generates (sets rows, or the product of the lists).
check_case_count() {
    local dict=$1
    local names n count=1 len sets

    sets=$(foamDictionary "$dict" -entry sets -value 2>/dev/null)
    if [ -n "$sets" ]; then
        printf '%s' "$sets" | grep -oE '\([^)]*\)' | wc -l | tr -d ' '
        return 0
    fi

    names=$(foamDictionary "$dict" -entry parameters -value 2>/dev/null | tr -d '();')
    for n in $names; do
        len=$(foamDictionary "$dict" -entry "$n" -value 2>/dev/null | tr -d '();' | wc -w | tr -d ' ')
        [ "$len" -gt 0 ] && count=$((count * len))
    done
    printf '%s' "$count"
}

# Check the parameters of one case directory (a tag, or the study itself).
#
#   param_check_dir <dir> <label>
#
# Every name in "parameters" must be changeable:
#   * listed in geoParameters  -> a line "name = value;" must exist in the .geo file
#   * otherwise                -> a line "name value;" must exist in calculationScript
# Prints the problems with a recommendation and returns the number of errors.
# With CHECK_MODE=1 the findings go to the report (chk), otherwise to stderr.
param_check_dir() {
    local dir=$1 label=$2
    local dict="$dir/system/paramDict" script="$dir/calculationScript"
    local studyType meshFile meshPath name line g rows width found isGeo declared
    local errors=0
    local -a names=() geo=()

    param_say() {
        if [ "${CHECK_MODE:-0}" -eq 1 ]; then
            chk "$@"
        else
            case "$1" in
                fail) shift; ui_error "$*" ;;
                warn) shift; ui_warn "$*" ;;
                hint) shift; printf '       -> %s\n' "$*" >&2 ;;
            esac
        fi
    }

    if [ ! -f "$dict" ]; then
        param_say fail "$label: system/paramDict not found"
        unset -f param_say
        return 1
    fi

    param_load_dict "$dict"
    names=("${PD_NAMES[@]}")
    geo=("${PD_GEO[@]}")
    studyType=$PD_STUDY
    if [ "$PD_LEGACY" -eq 1 ]; then
        param_say warn "$label: 'meshParameters' is the old form; write  parameters (${names[*]});  geoParameters (${geo[*]});"
    fi
    declared=$(foamDictionary "$dict" -entry studyType -value 2>/dev/null | tr -d '"[:space:]')
    if [ -n "$declared" ] && { [ "$declared" == "gridIndependence" ] && [ "$studyType" == "parametricStudy" ] || \
        { [ "$declared" != "parametricStudy" ] && [ "$declared" != "gridIndependence" ]; }; }; then
        param_say warn "$label: 'studyType $declared' is not used any more; the study type is derived from geoParameters: $studyType"
    fi
    meshFile=$(foamDictionary "$dict" -entry meshFile -value 2>/dev/null | tr -d '"')
    meshPath="$dir/$meshFile"

    if [ ${#names[@]} -eq 0 ]; then
        param_say fail "$label: no parameters listed ('parameters (A B);' in system/paramDict)"
        errors=$((errors + 1))
    fi

    # geoParameters entries must be parameters
    for g in "${geo[@]}"; do
        found=0
        for name in "${names[@]}"; do [ "$name" == "$g" ] && found=1; done
        if [ "$found" -eq 0 ]; then
            param_say fail "$label: geoParameters lists '$g', which is not in parameters (${names[*]})"
            param_say hint "add '$g' to parameters, or remove it from geoParameters"
            errors=$((errors + 1))
        fi
    done

    for name in "${names[@]}"; do
        isGeo=0
        for g in "${geo[@]}"; do [ "$g" == "$name" ] && isGeo=1; done

        if [ "$isGeo" -eq 1 ]; then
            if [ -z "$meshFile" ] || [ ! -f "$meshPath" ]; then
                param_say fail "$label: '$name' is a mesh parameter but meshFile '${meshFile:-<not set>}' does not exist"
                param_say hint "set meshFile \"Mesh/<name>.geo\"; in system/paramDict"
                errors=$((errors + 1))
            elif ! geo_has_variable "$meshPath" "$name"; then
                param_say fail "$label: no line '$name = <value>;' in $meshFile"
                param_say hint "add  $name = <value>;  near the top of $meshFile, or remove '$name' from geoParameters"
                errors=$((errors + 1))
            fi
        else
            line=""
            [ -f "$script" ] && line=$(grep -E "^[[:space:]]*${name}[[:space:]]" "$script" | head -n1)
            if [ ! -f "$script" ]; then
                param_say fail "$label: calculationScript not found"
                errors=$((errors + 1))
            elif [ -z "$line" ]; then
                param_say fail "$label: parameter '$name' is not defined in calculationScript"
                if [ -n "$meshFile" ] && geo_has_variable "$meshPath" "$name"; then
                    param_say hint "'$name' is a variable of $meshFile: tell the engine with  geoParameters ($name);  in system/paramDict"
                else
                    param_say hint "add a line  $name <value>;  to calculationScript, or - if it is a variable of the .geo file - list it in  geoParameters ($name);"
                fi
                errors=$((errors + 1))
            elif printf '%s' "$line" | grep -q '#calc'; then
                param_say fail "$label: parameter '$name' is defined with #calc in calculationScript and cannot be replaced"
                param_say hint "give '$name' a plain value:  $name <value>;  and compute the derived values from it"
                errors=$((errors + 1))
            fi
        fi

        # a value list is needed unless "sets" provides the values
        if ! foamDictionary "$dict" -entry sets >/dev/null 2>&1; then
            if ! foamDictionary "$dict" -entry "$name" >/dev/null 2>&1; then
                param_say fail "$label: parameter '$name' has no value list in system/paramDict"
                param_say hint "add  $name (v1 v2 ...);  or define  sets ( (..) (..) );"
                errors=$((errors + 1))
            fi
        fi
    done

    # every row of "sets" needs one value per parameter
    if foamDictionary "$dict" -entry sets >/dev/null 2>&1 && [ ${#names[@]} -gt 0 ]; then
        width=${#names[@]}
        rows=$(foamDictionary "$dict" -entry sets -value | grep -oE '\([^)]*\)' | tr -d '()' | \
            awk -v w="$width" 'NF != w { bad++ } END { print bad + 0 }')
        if [ "$rows" -gt 0 ]; then
            param_say fail "$label: $rows row(s) of 'sets' do not have $width values (one per parameter: ${names[*]})"
            errors=$((errors + 1))
        fi
    fi

    unset -f param_say
    return "$errors"
}

# Run param_check_dir for every tag the run will use; return 1 on errors.
#   param_check_suite     (uses SUITE_TAGS)
param_check_suite() {
    local tag total=0 rc

    for tag in "${SUITE_TAGS[@]}"; do
        param_check_dir "$CASE_DIR/tags/$tag" "tag $tag"
        rc=$?
        total=$((total + rc))
    done
    if [ "$total" -gt 0 ]; then
        ui_error "$total parameter problem(s); nothing was started.  Run  allParametric -k  for the full report."
        return 1
    fi
    return 0
}

# Cheap warnings shown before a run: unknown keys in the paramDicts.
check_warn_unknown_keys() {
    local tag

    check_lint_quiet "$CASE_DIR/system/paramDict" "system/paramDict"
    for tag in "${SUITE_TAGS[@]}"; do
        check_lint_quiet "$CASE_DIR/tags/$tag/system/paramDict" "tags/$tag/system/paramDict"
    done
}

check_lint_quiet() {
    local out line

    out=$(CHECK_MODE=1 check_lint_dict "$1" "$2")
    [ -n "$out" ] || return 0
    while IFS= read -r line; do
        line=${line#*\[WARN\]}
        line=$(printf '%s' "$line" | sed -E 's/\x1b\[[0-9;]*m//g; s/^ +//')
        ui_warn "$line"
    done <<< "$out"
    return 0
}

# --------------------------------------------------
# One node (or the local machine)
# --------------------------------------------------
check_node_script() {
    local temp=$1 envScript=$2 runtime=$3 image=$4

    cat <<EOS
t='$temp'
[ "\$t" = auto ] && t="\$HOME/.parametricStudy"
mkdir -p "\$t" 2>/dev/null
[ -n '$envScript' ] && [ '$envScript' != none ] && . '$envScript' >/dev/null 2>&1
echo "NPROC=\$(nproc 2>/dev/null)"
echo "FOAM=\$(command -v foamDictionary >/dev/null 2>&1 && echo yes || echo no)"
echo "RSYNC=\$(command -v rsync >/dev/null 2>&1 && echo yes || echo no)"
echo "SETSID=\$(command -v setsid >/dev/null 2>&1 && echo yes || echo no)"
echo "WRITABLE=\$([ -w "\$t" ] && echo yes || echo no)"
echo "FREEKB=\$(df -Pk "\$t" 2>/dev/null | awk 'NR==2{print \$4}')"
echo "TEMP=\$t"
EOS
    if [ "$runtime" == "container" ]; then
        cat <<EOS
echo "DOCKER=\$(command -v docker >/dev/null 2>&1 && echo yes || echo no)"
echo "IMAGE=\$(docker image inspect '$image' >/dev/null 2>&1 && echo yes || echo no)"
EOS
    fi
}

check_node() {
    local name=$1 transport=$2 cores=$3 temp=$4 envScript=$5 runtime=$6 image=$7 maxProc=$8
    local out key value
    local NPROC="" FOAM="" RSYNC="" SETSID="" WRITABLE="" FREEKB="" TEMP="" DOCKER="" IMAGE=""

    if [ "$transport" == "local" ]; then
        out=$(check_node_script "$temp" "$envScript" "$runtime" "$image" | bash 2>/dev/null)
    else
        if ! out=$(check_node_script "$temp" "$envScript" "$runtime" "$image" | \
                   ssh -o BatchMode=yes -o ConnectTimeout=10 "$name" 'bash -s' 2>&1); then
            chk fail "node $name: cannot connect over ssh"
            chk hint "test with: ssh -o BatchMode=yes $name hostname   (needs a passwordless key; see README 12.3)"
            return 1
        fi
    fi

    while IFS='=' read -r key value; do
        case "$key" in
            NPROC) NPROC=$value ;; FOAM) FOAM=$value ;; RSYNC) RSYNC=$value ;;
            SETSID) SETSID=$value ;; WRITABLE) WRITABLE=$value ;; FREEKB) FREEKB=$value ;;
            TEMP) TEMP=$value ;; DOCKER) DOCKER=$value ;; IMAGE) IMAGE=$value ;;
        esac
    done <<< "$out"

    chk ok "node $name ($transport): ${NPROC:-?} logical cores"

    if [ "$runtime" == "container" ]; then
        if [ "$DOCKER" == "yes" ]; then chk ok "node $name: docker available"; else
            chk fail "node $name: docker is not installed or not in PATH"; fi
        if [ "$IMAGE" == "yes" ]; then chk ok "node $name: image $image present"; else
            chk fail "node $name: image '$image' not found (docker pull / docker load)"; fi
    else
        if [ "$FOAM" == "yes" ]; then
            chk ok "node $name: foamDictionary available in a non-interactive shell"
        else
            chk fail "node $name: foamDictionary is not available in a non-interactive shell"
            chk hint "set the 6th nodes.conf field to an env script that sources OpenFOAM (README 12.5)"
        fi
    fi
    if [ "$transport" == "ssh" ]; then
        if [ "$RSYNC" == "yes" ] && [ "$SETSID" == "yes" ]; then
            chk ok "node $name: rsync and setsid present"
        else
            chk fail "node $name: rsync and setsid are required (rsync=$RSYNC setsid=$SETSID)"
        fi
    fi
    if [ "$WRITABLE" == "yes" ]; then
        chk ok "node $name: temp root writable ($TEMP)"
    else
        chk fail "node $name: temp root not writable ($TEMP)"
    fi
    if [[ "$FREEKB" =~ ^[0-9]+$ ]]; then
        if [ "$FREEKB" -lt 1048576 ]; then
            chk fail "node $name: only $((FREEKB / 1024)) MB free in the temp root"
        elif [ "$FREEKB" -lt 10485760 ]; then
            chk warn "node $name: only $((FREEKB / 1048576)) GB free in the temp root"
        else
            chk ok "node $name: $((FREEKB / 1048576)) GB free"
        fi
    fi
    if [[ "$NPROC" =~ ^[0-9]+$ ]] && [ "$maxProc" -gt "$NPROC" ]; then
        chk warn "node $name: only $NPROC cores; the largest tag needs $maxProc ranks"
    fi
    return 0
}

# --------------------------------------------------
# The report
# --------------------------------------------------
run_check() {
    local tag dict total=0 count maxProc=1 p prefix firstPrefix=""
    local tagged=0 file line name transport rank cores temp envScript extra
    local runtime image freeKB tnFile entries nNodes avail
    local -a keep=() allTags=()

    CHECK_MODE=1
    CHECK_OK=0 CHECK_WARN=0 CHECK_FAIL=0

    ui_section "Check: $CASE_DIR"

    if suite_is_enabled; then
        tagged=1
        suite_read_tag_cases_all
        if [ ${#TAG_FILTER[@]} -gt 0 ]; then
            for tag in "${SUITE_TAGS[@]}"; do
                suite_tag_in_list "$tag" "${TAG_FILTER[@]}" && keep+=("$tag")
            done
            if [ ${#keep[@]} -eq 0 ]; then
                chk fail "none of the requested tags is in tagCases (${SUITE_TAGS[*]})"
            fi
            SUITE_TAGS=("${keep[@]}")
        fi
    fi

    # ---- configuration ----
    ui_section "Configuration"
    check_lint_dict "$CASE_DIR/system/paramDict" "system/paramDict"

    if [ "$tagged" -eq 1 ]; then
        if [ ${#SUITE_TAGS[@]} -eq 0 ]; then
            chk fail "tagCases is empty"
            chk hint "list the tags to run:  tagCases (coarse fine);"
        else
            chk ok "tagged suite with ${#SUITE_TAGS[@]} tag(s): ${SUITE_TAGS[*]}"
        fi

        for tag in "${SUITE_TAGS[@]}"; do
            dict="$CASE_DIR/tags/$tag/system/paramDict"
            if [ ! -d "$CASE_DIR/tags/$tag" ]; then
                chk fail "tag $tag: folder tags/$tag does not exist"
                continue
            fi
            if [ ! -f "$dict" ]; then
                chk fail "tag $tag: system/paramDict missing"
                continue
            fi
            [ -f "$CASE_DIR/tags/$tag/calculationScript" ] || chk fail "tag $tag: calculationScript missing"
            if [ ! -f "$CASE_DIR/tags/$tag/Allrun" ]; then
                chk fail "tag $tag: Allrun missing (the file that runs the solver)"
            elif [ ! -x "$CASE_DIR/tags/$tag/Allrun" ]; then
                chk warn "tag $tag: Allrun is not executable (it is started with bash, so this is only a warning)"
            fi

            prefix=$(suite_tag_prefix "$tag" | tr -d '[:space:]')
            if [ -z "$prefix" ]; then
                chk fail "tag $tag: no prefix"
            elif [ -z "$firstPrefix" ]; then
                firstPrefix=$prefix
            elif [ "$prefix" != "$firstPrefix" ]; then
                chk fail "tag $tag: prefix '$prefix' differs from '$firstPrefix' (all tags must share one prefix)"
            fi

            p=$(suite_tag_processors "$tag" | tr -d '[:space:]')
            if ! [[ "$p" =~ ^[0-9]+$ ]] || [ "$p" -lt 1 ]; then
                chk fail "tag $tag: processors '$p' is not a positive integer"
            elif [ "$p" -gt "$maxProc" ]; then
                maxProc=$p
            fi

            if suite_tag_true "$tag" tag; then
                chk fail "tag $tag: contains 'tag true' (tags must not enable tagging)"
            fi
            if suite_tag_true "$tag" coreScreening || suite_tag_true "$tag" continueFromPrevious; then
                chk fail "tag $tag: coreScreening / continueFromPrevious are not supported in a suite"
            fi

            check_lint_dict "$dict" "tag $tag"

            if param_check_dir "$CASE_DIR/tags/$tag" "tag $tag"; then
                count=$(check_case_count "$dict")
                total=$((total + count))
                param_load_dict "$dict"
                chk ok "tag $tag: $PD_STUDY; parameters (${PD_NAMES[*]}) are all changeable; $count case(s)"
            fi
        done
        [ ${#SUITE_TAGS[@]} -gt 0 ] && chk ok "$total case(s) in total"
    else
        prefix=$(foamDictionary "$CASE_DIR/system/paramDict" -entry prefix -value 2>/dev/null | tr -d '"[:space:]')
        if [ -n "$prefix" ]; then chk ok "plain study, prefix $prefix"; else chk fail "no prefix in system/paramDict"; fi
        [ -f "$CASE_DIR/Allrun" ] || chk fail "Allrun missing"
        if param_check_dir "$CASE_DIR" "study"; then
            count=$(check_case_count "$CASE_DIR/system/paramDict")
            param_load_dict "$CASE_DIR/system/paramDict"
            chk ok "$PD_STUDY; parameters (${PD_NAMES[*]}) are all changeable; $count case(s)"
        fi
        maxProc=$(foamDictionary "$CASE_DIR/system/paramDict" -entry processors -value 2>/dev/null | tr -d '[:space:]')
        [[ "$maxProc" =~ ^[0-9]+$ ]] || maxProc=1
    fi

    # ---- tag nodes file: positional ----
    if [ "$tagged" -eq 1 ] && is_true "$(suite_main_value distributed)"; then
        tnFile=$(suite_tag_nodes_file)
        if [ -n "$tnFile" ]; then
            entries=$(sed 's/#.*//' "$tnFile" | grep -c '[^[:space:]]' || true)
            mapfile -t allTags < <(suite_all_tag_names)
            if [ "$entries" -gt "${#allTags[@]}" ]; then
                chk fail "tagNodes file has $entries entries for ${#allTags[@]} tag(s) in tagCases (positional: line N = Nth tag)"
            elif [ "$entries" -lt "${#allTags[@]}" ]; then
                chk warn "tagNodes file has $entries entries for ${#allTags[@]} tag(s); the rest use all nodes"
            else
                chk ok "tagNodes file: $entries entries match tagCases"
            fi
        fi
    fi

    # ---- this machine ----
    ui_section "Master"
    if command -v foamDictionary >/dev/null 2>&1; then chk ok "foamDictionary available"; else chk fail "foamDictionary not found: source OpenFOAM first"; fi
    if command -v flock >/dev/null 2>&1; then chk ok "flock available (suite locking)"; else chk fail "flock missing: required for suite locking"; fi
    freeKB=$(df -Pk "$CASE_DIR" 2>/dev/null | awk 'NR==2{print $4}')
    if [[ "$freeKB" =~ ^[0-9]+$ ]]; then
        if [ "$freeKB" -lt 1048576 ]; then
            chk fail "case directory: only $((freeKB / 1024)) MB free"
        elif [ "$freeKB" -lt 10485760 ]; then
            chk warn "case directory: only $((freeKB / 1048576)) GB free; pulled results are stored here"
        else
            chk ok "case directory: $((freeKB / 1048576)) GB free"
        fi
    fi
    if [ -f "$CASE_DIR/parametricSuite/renumber.journal" ]; then
        chk warn "an interrupted renumbering is pending; any editing command or -r repairs it"
    fi
    if [ -d "$CASE_DIR/parametricSuite/running" ] && [ -n "$(ls -A "$CASE_DIR/parametricSuite/running" 2>/dev/null)" ]; then
        chk warn "jobs of an earlier run are recorded as running ($(ls "$CASE_DIR/parametricSuite/running" | wc -l | tr -d ' ')): -r recovers or stops them"
    fi
    if ! is_true "$(suite_main_value distributed)"; then
        avail=$(parametric_detect_cores | awk '{print $1}')
        if [[ "$avail" =~ ^[0-9]+$ ]] && [ "$maxProc" -gt "$avail" ]; then
            chk fail "processors ($maxProc) exceed the $avail physical cores of this machine"
        else
            chk ok "$avail physical cores; the largest case needs $maxProc"
        fi
    fi

    # ---- nodes ----
    if is_true "$(suite_main_value distributed)"; then
        ui_section "Nodes"
        if ! distributed_load_runtime_config; then
            chk fail "worker runtime configuration is invalid"
        fi
        runtime=${DIST_RUNTIME:-openfoam}
        image=${DIST_CONTAINER_IMAGE:-}
        file=$(distributed_nodes_file)
        if [ ! -f "$file" ]; then
            chk fail "nodes file not found: $file"
        else
            nNodes=0
            while IFS= read -r line || [ -n "$line" ]; do
                line=${line%%#*}
                read -r name transport rank cores temp envScript extra <<< "$line"
                [ -z "${name:-}" ] && continue
                if [ -z "${transport:-}" ] || [ -z "${rank:-}" ] || [ -z "${cores:-}" ] || \
                   [ -z "${temp:-}" ] || [ -n "${extra:-}" ]; then
                    chk fail "nodes file: bad line '$line' (name transport rank cores tempRoot [envScript])"
                    continue
                fi
                if [ "$transport" != "local" ] && [ "$transport" != "ssh" ]; then
                    chk fail "node $name: transport must be local or ssh (got '$transport')"
                    continue
                fi
                nNodes=$((nNodes + 1))
                # The local node of a container study is the master container
                # itself: it needs OpenFOAM (from the container environment
                # script), not docker or the image.
                if [ "$runtime" == "container" ] && [ "$transport" == "local" ]; then
                    local localEnv=${envScript:-none}
                    [ "$localEnv" == none ] && localEnv=${DIST_CONTAINER_ENV_SCRIPT:-none}
                    [ -f "$localEnv" ] || localEnv=none
                    check_node "$name" "$transport" "$cores" "$temp" "$localEnv" "openfoam" "" "$maxProc" </dev/null
                else
                    check_node "$name" "$transport" "$cores" "$temp" "${envScript:-none}" "$runtime" "$image" "$maxProc" </dev/null
                fi
            done < "$file"
            [ "$nNodes" -eq 0 ] && chk fail "no nodes configured in $file"
        fi
    fi

    # ---- scheduling ----
    check_scheduling

    # ---- summary ----
    ui_section "Result"
    printf '  %s%d ok%s, %s%d warning(s)%s, %s%d error(s)%s\n' \
        "$UI_GREEN" "$CHECK_OK" "$UI_RESET" "$UI_YELLOW" "$CHECK_WARN" "$UI_RESET" "$UI_RED" "$CHECK_FAIL" "$UI_RESET"
    if [ "$CHECK_FAIL" -gt 0 ]; then
        ui_info "fix the errors above before starting a run"
        return 1
    fi
    if [ "$CHECK_WARN" -gt 0 ]; then
        ui_info "warnings do not stop a run; read them once"
    else
        ui_ok "everything needed for a run is in place"
    fi
    return 0
}

# --------------------------------------------------
# "Parameter summary": what a run is about to do, before it starts
#
#   param_print_summary <dir> <label>
#
# Study type, every parameter with where it is changed and its values, and how
# the number of cases comes about.
# --------------------------------------------------
param_print_summary() {
    local dir=$1 label=$2
    local dict="$dir/system/paramDict" meshFile n isGeo g vals count=1 factors="" nSets rows

    param_load_dict "$dict"
    meshFile=$(foamDictionary "$dict" -entry meshFile -value 2>/dev/null | tr -d '"')
    nSets=$(foamDictionary "$dict" -entry sets -value 2>/dev/null | grep -oE '\([^)]*\)' | wc -l | tr -d ' ')

    printf '  %s%s%s   study: %s%s%s\n' "$UI_BOLD" "$label" "$UI_RESET" "$UI_ACCENT" "$PD_STUDY" "$UI_RESET"

    local table cnt
    table=$'Parameter\tChanged in\tValues\n'
    for n in "${PD_NAMES[@]}"; do
        isGeo=0
        for g in "${PD_GEO[@]}"; do [ "$g" == "$n" ] && isGeo=1; done
        vals=$(foamDictionary "$dict" -entry "$n" -value 2>/dev/null | tr -d '();' | xargs)
        if [ "$isGeo" -eq 1 ]; then
            table+=$(printf '%s\t.geo (%s)\t%s' "$n" "${meshFile:-?}" "${vals:--}")$'\n'
        else
            table+=$(printf '%s\tcalculationScript\t%s' "$n" "${vals:--}")$'\n'
        fi
        if [ -n "$vals" ]; then
            cnt=$(printf '%s\n' $vals | wc -l | tr -d ' ')
            count=$((count * cnt))
            factors+="${factors:+ x }$cnt"
        fi
    done
    printf '%s' "$table" | ui_table "14,30,0" | sed 's/^/ /'

    if [ "${nSets:-0}" -gt 0 ]; then
        printf '  explicit sets: %s case(s) (the value lists above are not combined)\n' "$nSets"
        rows=$(foamDictionary "$dict" -entry sets -value | grep -oE '\([^)]*\)' | tr -d '()' | head -n 6 | \
            awk -v names="${PD_NAMES[*]}" 'BEGIN{ n = split(names, nm, " ") } { s = ""; for (i = 1; i <= NF; i++) s = s (i > 1 ? "  " : "") nm[i] "=" $i; print "     " s }')
        printf '%s\n' "$rows"
    else
        printf '  combinations: %s = %s case(s)\n' "$factors" "$count"
    fi
}

# --------------------------------------------------
# Scheduling: settings, your node ranking, timing history
# --------------------------------------------------
check_scheduling() {
    local msg ov line name factor known obs n now age cal calNodes
    local -a nodeNames=()

    ui_section "Scheduling"
    sched_load_config
    for msg in "${SCHED_CFG_ERRORS[@]}"; do chk fail "$msg"; done
    [ ${#SCHED_CFG_ERRORS[@]} -eq 0 ] && chk ok "scheduling $SCHED_MODE_CFG (smoke test $SCHED_SMOKE case(s), at least $SCHED_MIN_SAMPLES finished cases per tag)"

    mapfile -t nodeNames < <(sched_nodes_conf 2>/dev/null | cut -f1)

    ov=$(timings_override_file)
    if [ -f "$ov" ]; then
        n=0
        while IFS= read -r line || [ -n "$line" ]; do
            line=${line%%#*}
            read -r name factor msg <<< "$line"
            [ -n "${name:-}" ] || continue
            n=$((n + 1))
            if [ -z "${factor:-}" ] || [ -n "${msg:-}" ] || ! [[ "$factor" =~ ^([0-9]+\.?[0-9]*|\.[0-9]+)$ ]] || \
               ! awk -v f="$factor" 'BEGIN { exit !(f >= 0.001 && f <= 1000) }'; then
                chk fail "system/nodeSpeed.conf: bad line '$line' (expected: name factor, a number from 0.001 to 1000)"
                continue
            fi
            known=0
            for msg in "${nodeNames[@]}"; do [ "$msg" == "$name" ] && known=1; done
            if [ "$known" -eq 0 ] && [ ${#nodeNames[@]} -gt 0 ]; then
                chk warn "system/nodeSpeed.conf: node '$name' is not in the nodes file"
            fi
        done < "$ov"
        [ "$n" -gt 0 ] && chk ok "system/nodeSpeed.conf: your ranking for $n node(s) is used"
    fi

    cal=$(timings_speed_file)
    now=$(date +%s)
    if [ -f "$cal" ]; then
        while IFS=, read -r name factor age _; do
            [ "$name" == "node" ] && continue
            [ -n "$name" ] || continue
            if [[ "$age" =~ ^[0-9]+$ ]] && [ $((now - age)) -gt $((180 * 86400)) ]; then
                chk warn "node $name: calibration is $(( (now - age) / 86400 )) days old"
                chk hint "measure again with: allParametric --calibrate"
            fi
        done < "$cal"
    elif distributed_enabled 2>/dev/null && [ ${#nodeNames[@]} -gt 1 ]; then
        chk hint "the nodes are not ranked; --calibrate measures their speed (optional)"
    fi

    obs=$(timings_obs_file)
    if [ -f "$obs" ]; then
        n=$(awk -F, 'NR > 1 && $11 == "DONE" { c++ } END { print c + 0 }' "$obs")
        chk ok "timing history: $n finished case(s) recorded"
    else
        chk ok "timing history: none yet (it is recorded after every finished case)"
    fi
}
