#!/bin/bash

# --------------------------------------------------
# Distributed tagged-suite execution
#
# The master keeps the authoritative queue, case numbers,
# databases, and merge state.  Workers execute one case
# in an isolated job directory and publish PULL_COMPLETE
# only after the archive, status, and metadata are ready.
# --------------------------------------------------

DIST_ENABLED=0
DIST_NODES=()
DIST_RANK_ORDER=()
DIST_SUITE_ID=""
DIST_TOTAL_SLOTS=0
DIST_MAX_PARALLEL=0

DIST_LOAD_GUARD=1
DIST_LOAD_MARGIN=0
DIST_LOAD_INTERVAL=5
DIST_LAST_CAPACITY_MSG=0
DIST_UTILIZATION_TARGET=0.9
DIST_CAPACITY_REPORT=1

DIST_RUNTIME="openfoam"
DIST_CONTAINER_IMAGE=""
DIST_CONTAINER_USER="dafoamuser"
DIST_CONTAINER_SOURCE="auto"
DIST_CONTAINER_MOUNT="/home/dafoamuser/mount"
DIST_CONTAINER_ENV_SCRIPT="/home/dafoamuser/dafoam/loadDAFoam.sh"
DIST_CONTAINER_ALLMAKE=1
DIST_CONTAINER_ALLMAKE_LOCAL=0
DIST_CONTAINER_ALLMAKE_TIMEOUT=900
DIST_CONTAINER_SHM_SIZE=""
DIST_CONTAINER_GROUP="daFoamReadWrite"
DIST_CONTAINER_KEEP_ON_FAILURE=1
DIST_CONTAINER_PREFIX="parametric"

declare -gA DIST_NODE_TRANSPORT=()
declare -gA DIST_NODE_RANK=()
declare -gA DIST_NODE_CORES=()
declare -gA DIST_NODE_ACTIVE=()
declare -gA DIST_NODE_ONLINE=()
declare -gA DIST_NODE_TEMP=()
declare -gA DIST_NODE_HOST=()
declare -gA DIST_NODE_ENV=()
declare -gA DIST_NODE_HOST_USER=()
declare -gA DIST_NODE_HOST_IP=()
declare -gA DIST_NODE_SOURCE=()
declare -gA DIST_NODE_MOUNT=()
declare -gA DIST_NODE_CONTAINER_TEMP=()
declare -gA DIST_NODE_CONTAINER=()
declare -gA DIST_NODE_GID=()
declare -gA DIST_NODE_FREE=()
declare -gA DIST_NODE_NPROC=()
declare -gA DIST_NODE_PHYS=()
declare -gA DIST_NODE_EFFECTIVE=()
declare -gA DIST_NODE_SOCKETS=()
declare -gA DIST_NODE_SAFE_RANKS=()
declare -gA DIST_NODE_ACTIVE_RANKS=()
declare -gA DIST_JOB_PROCESSORS=()
DIST_PICKED_NODE=""
DIST_PICKED_OVERFLOW=0
declare -gA DIST_NODE_CPU_IDLE=()
declare -gA DIST_NODE_CPU_TOTAL=()
declare -gA DIST_NODE_CPU_TS=()

declare -gA DIST_ACTIVE=()
declare -gA DIST_JOB_NODE=()
declare -gA DIST_JOB_TAG=()
declare -gA DIST_JOB_CASE=()
declare -gA DIST_JOB_VALUES=()
declare -gA DIST_JOB_ROOT=()
declare -gA DIST_JOB_CONTAINER_ROOT=()

distributed_enabled() {
    local value
    value=$(foamDictionary "$CASE_DIR/system/paramDict" -entry distributed -value 2>/dev/null | tr -d '"[:space:]')
    case "${value,,}" in
        true|1|yes|on) return 0 ;;
        *)             return 1 ;;
    esac
}

distributed_load_runtime_config() {
    local value

    value=$(foamDictionary "$CASE_DIR/system/paramDict" -entry workerRuntime -value 2>/dev/null | tr -d '"[:space:]')
    DIST_RUNTIME=${value:-openfoam}
    DIST_RUNTIME=${DIST_RUNTIME,,}
    case "$DIST_RUNTIME" in
        openfoam|container) ;;
        *)
            ui_error "workerRuntime must be openfoam or container (got '$DIST_RUNTIME')"
            return 1
            ;;
    esac

    DIST_CONTAINER_IMAGE=$(foamDictionary "$CASE_DIR/system/paramDict" -entry containerImage -value 2>/dev/null | tr -d '"[:space:]')
    DIST_CONTAINER_USER=$(foamDictionary "$CASE_DIR/system/paramDict" -entry containerUser -value 2>/dev/null | tr -d '"[:space:]')
    DIST_CONTAINER_SOURCE=$(foamDictionary "$CASE_DIR/system/paramDict" -entry containerSource -value 2>/dev/null | tr -d '"[:space:]')
    DIST_CONTAINER_MOUNT=$(foamDictionary "$CASE_DIR/system/paramDict" -entry containerMount -value 2>/dev/null | tr -d '"[:space:]')
    DIST_CONTAINER_ENV_SCRIPT=$(foamDictionary "$CASE_DIR/system/paramDict" -entry containerEnvScript -value 2>/dev/null | tr -d '"[:space:]')
    DIST_CONTAINER_SHM_SIZE=$(foamDictionary "$CASE_DIR/system/paramDict" -entry containerShmSize -value 2>/dev/null | tr -d '"[:space:]')
    DIST_CONTAINER_GROUP=$(foamDictionary "$CASE_DIR/system/paramDict" -entry containerGroup -value 2>/dev/null | tr -d '"[:space:]')

    DIST_CONTAINER_USER=${DIST_CONTAINER_USER:-dafoamuser}
    DIST_CONTAINER_SOURCE=${DIST_CONTAINER_SOURCE:-auto}
    DIST_CONTAINER_MOUNT=${DIST_CONTAINER_MOUNT:-/home/dafoamuser/mount}
    DIST_CONTAINER_ENV_SCRIPT=${DIST_CONTAINER_ENV_SCRIPT:-/home/dafoamuser/dafoam/loadDAFoam.sh}
    DIST_CONTAINER_GROUP=${DIST_CONTAINER_GROUP:-daFoamReadWrite}

    value=$(foamDictionary "$CASE_DIR/system/paramDict" -entry containerAllmake -value 2>/dev/null | tr -d '"[:space:]')
    if [ -z "$value" ]; then
        DIST_CONTAINER_ALLMAKE=1
    elif is_true "$value"; then
        DIST_CONTAINER_ALLMAKE=1
    else
        DIST_CONTAINER_ALLMAKE=0
    fi

    value=$(foamDictionary "$CASE_DIR/system/paramDict" -entry containerAllmakeLocal -value 2>/dev/null | tr -d '"[:space:]')
    if is_true "$value"; then
        DIST_CONTAINER_ALLMAKE_LOCAL=1
    else
        DIST_CONTAINER_ALLMAKE_LOCAL=0
    fi

    value=$(foamDictionary "$CASE_DIR/system/paramDict" -entry containerAllmakeTimeout -value 2>/dev/null | tr -d '"[:space:]')
    if [[ "$value" =~ ^[0-9]+$ ]] && [ "$value" -gt 0 ]; then
        DIST_CONTAINER_ALLMAKE_TIMEOUT=$value
    fi

    value=$(foamDictionary "$CASE_DIR/system/paramDict" -entry containerKeepOnFailure -value 2>/dev/null | tr -d '"[:space:]')
    if [ -z "$value" ]; then
        DIST_CONTAINER_KEEP_ON_FAILURE=1
    elif is_true "$value"; then
        DIST_CONTAINER_KEEP_ON_FAILURE=1
    else
        DIST_CONTAINER_KEEP_ON_FAILURE=0
    fi

    if [ "$DIST_RUNTIME" == "container" ] && [ -z "$DIST_CONTAINER_IMAGE" ]; then
        ui_error "workerRuntime=container requires containerImage in the main paramDict"
        return 1
    fi

    return 0
}

distributed_nodes_file() {
    local file
    file=$(foamDictionary "$CASE_DIR/system/paramDict" -entry nodesFile -value 2>/dev/null | tr -d '"[:space:]')
    file=${file:-system/nodes.conf}

    case "$file" in
        /*) ;;
        *) file="$CASE_DIR/$file" ;;
    esac

    printf '%s' "$file"
}

distributed_ssh() {
    local node=$1
    shift
    ssh -o BatchMode=yes -o ConnectTimeout=10 "$node" "$@"
}

distributed_node_temp() {
    printf '%s' "${DIST_NODE_TEMP[$1]:-}"
}

# Sample /proc/stat twice and keep the idle/total jiffy delta.  The result is
# cached per node so the scheduler does not SSH for every pick.
distributed_sample_node_cpu() {
    local node=$1
    local out i1 t1 i2 t2 now

    now=$(date +%s)
    if [ -n "${DIST_NODE_CPU_TS[$node]:-}" ] && \
       [ $((now - ${DIST_NODE_CPU_TS[$node]})) -lt "$DIST_LOAD_INTERVAL" ] && \
       [ -n "${DIST_NODE_CPU_TOTAL[$node]:-}" ]; then
        return 0
    fi

    if [ "${DIST_NODE_TRANSPORT[$node]}" == "local" ]; then
        out=$( {
            # printf avoids awk's default %.6g, which turns large jiffy
            # counters into scientific notation (e.g. 2.52973e+10).
            awk '/^cpu /{printf "%.0f %.0f\n", $5, $2+$3+$4+$5+$6+$7+$8}' /proc/stat
            sleep 0.5
            awk '/^cpu /{printf "%.0f %.0f\n", $5, $2+$3+$4+$5+$6+$7+$8}' /proc/stat
        } 2>/dev/null )
    else
        out=$(distributed_ssh "$node" \
            "awk '/^cpu /{printf \"%.0f %.0f\\n\", \$5, \$2+\$3+\$4+\$5+\$6+\$7+\$8}' /proc/stat; sleep 0.5; awk '/^cpu /{printf \"%.0f %.0f\\n\", \$5, \$2+\$3+\$4+\$5+\$6+\$7+\$8}' /proc/stat" \
            </dev/null 2>/dev/null)
    fi

    i1=$(printf '%s\n' "$out" | awk 'NR==1{print $1}')
    t1=$(printf '%s\n' "$out" | awk 'NR==1{print $2}')
    i2=$(printf '%s\n' "$out" | awk 'NR==2{print $1}')
    t2=$(printf '%s\n' "$out" | awk 'NR==2{print $2}')

    DIST_NODE_CPU_TS[$node]=$now
    if [ -z "$i1" ] || [ -z "$t1" ] || [ -z "$i2" ] || [ -z "$t2" ] || \
       [ "$t2" -le "$t1" ]; then
        DIST_NODE_CPU_IDLE[$node]=""
        DIST_NODE_CPU_TOTAL[$node]=""
        return 1
    fi

    DIST_NODE_CPU_IDLE[$node]=$((i2 - i1))
    DIST_NODE_CPU_TOTAL[$node]=$((t2 - t1))
    return 0
}

distributed_node_free_cores() {
    local node=$1
    local capacity=${DIST_NODE_EFFECTIVE[$1]:-${DIST_NODE_CORES[$1]:-0}}
    local budget=${DIST_NODE_CORES[$1]:-$capacity}
    local idle total

    [ "$capacity" -ge 1 ] 2>/dev/null || capacity=${DIST_NODE_NPROC[$1]:-1}
    [ "$budget" -ge 1 ] 2>/dev/null || budget=$capacity

    if ! distributed_sample_node_cpu "$node"; then
        printf '%s' "$capacity"
        return 0
    fi
    idle=${DIST_NODE_CPU_IDLE[$node]}
    total=${DIST_NODE_CPU_TOTAL[$node]}
    # Scale the machine-wide idle fraction by the node's effective CPU
    # capacity (physical cores, clamped by affinity/quota), then never report
    # more free CPUs than the configured scheduling budget.
    awk -v c="$capacity" -v b="$budget" -v i="$idle" -v t="$total" \
        'BEGIN {
            if (t <= 0) { printf "%.1f", c; exit }
            f = c * i / t
            if (f > b) f = b
            printf "%.1f", f
        }'
}

distributed_node_has_capacity() {
    local node=$1
    local processors=${2:-${SUITE_MIN_PROCESSORS:-1}}
    local free cores safe active limit

    [ "${DIST_NODE_ONLINE[$node]:-0}" -eq 1 ] || return 1
    # taken away by --stop-node: nothing new goes there
    [ "${DIST_NODE_STOPPED[$node]:-0}" -eq 1 ] && return 1

    cores=${DIST_NODE_CORES[$node]:-0}
    [ "$cores" -ge "$processors" ] || return 1

    active=${DIST_NODE_ACTIVE_RANKS[$node]:-0}
    safe=${DIST_NODE_SAFE_RANKS[$node]:-$cores}
    limit=$safe
    [ "$limit" -lt "$processors" ] && limit=$processors
    [ $((active + processors)) -le "$limit" ] || return 1

    [ "${DIST_LOAD_GUARD:-1}" -eq 1 ] || return 0
    free=$(distributed_node_free_cores "$node")
    awk -v f="$free" -v p="$processors" -v m="${DIST_LOAD_MARGIN:-0}" \
        'BEGIN { exit !(f >= p + m) }'
}

distributed_report_capacity_wait() {
    local need=${1:-${SUITE_MIN_PROCESSORS:-1}}
    local idle=${2:-0}
    local now node free parts=""
    now=$(date +%s)
    [ $((now - ${DIST_LAST_CAPACITY_MSG:-0})) -ge 10 ] || return 0
    DIST_LAST_CAPACITY_MSG=$now

    for node in "${DIST_RANK_ORDER[@]}"; do
        [ "${DIST_NODE_ONLINE[$node]:-0}" -eq 1 ] || continue
        free=$(distributed_node_free_cores "$node")
        parts+="${parts:+, }$node free ${free}/${DIST_NODE_NPROC[$node]:-${DIST_NODE_CORES[$node]}} ranks ${DIST_NODE_ACTIVE_RANKS[$node]:-0} (safe ${DIST_NODE_SAFE_RANKS[$node]:-?})"
    done

    if [ "$idle" -eq 1 ]; then
        ui_warn "Waiting for capacity (${need} ranks): ${parts:-no node} [no active case in this suite; the nodes may be busy with another job]"
    else
        ui_info "Waiting for capacity (${need} ranks): ${parts:-no node}"
    fi
}

distributed_container_path() {
    local node=$1
    local hostPath=$2
    local source=${DIST_NODE_SOURCE[$node]:-}
    local mount=${DIST_NODE_MOUNT[$node]:-}

    if [ "$DIST_RUNTIME" != "container" ] || \
       [ "${DIST_NODE_TRANSPORT[$node]}" != "ssh" ]; then
        printf '%s' "$hostPath"
        return 0
    fi

    case "$hostPath" in
        "$source"/*)
            printf '%s/%s' "$mount" "${hostPath#"$source"/}"
            ;;
        *)
            return 1
            ;;
    esac
}

distributed_preflight_node() {
    local node=$1
    local transport=${DIST_NODE_TRANSPORT[$node]}
    local cores=${DIST_NODE_CORES[$node]}
    local temp=${DIST_NODE_TEMP[$node]}
    local envScript=${DIST_NODE_ENV[$node]:-}
    local home="" detectedCores="" host="" hostUser="" hostIp="" ipLine=""
    local source="" mount="$DIST_CONTAINER_MOUNT" containerTemp="" relative=""
    local gid="" containerName=""
    local coreOut="" coreEff="" corePhys="" coreSocks="" coreCps="" logicalDetected=""

    if [ "$transport" == "local" ]; then
        host=$(hostname 2>/dev/null || printf 'local')
        hostUser=$(id -un 2>/dev/null || printf '%s' "${USER:-unknown}")
        hostIp=$(hostname -I 2>/dev/null | awk '{print $1}')

        coreOut=$(parametric_detect_cores 2>/dev/null)
        if [ -n "$coreOut" ]; then
            read -r coreEff corePhys coreSocks coreCps logicalDetected <<< "$coreOut"
        fi
        : "${coreEff:=$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 1)}"
        : "${corePhys:=$coreEff}"
        : "${coreSocks:=1}"
        : "${coreCps:=$coreEff}"
        : "${logicalDetected:=$coreEff}"

        DIST_NODE_NPROC[$node]=$logicalDetected
        DIST_NODE_PHYS[$node]=$corePhys
        DIST_NODE_EFFECTIVE[$node]=$coreEff
        DIST_NODE_SOCKETS[$node]=$coreSocks
        [ "$cores" == "auto" ] && cores=$coreEff
        # Local workers always run under the case directory, so tempRoot is
        # informational for the local node.  Report the real location instead
        # of creating an unused ~/.parametricStudy.
        temp="$CASE_DIR/parametricSuite/jobs"
        # --plan only looks: it must not create folders
        if [ -z "${DIST_PREFLIGHT_READONLY:-}" ] && { ! mkdir -p "$temp" 2>/dev/null || [ ! -w "$temp" ]; }; then
            ui_error "Node $node: temp root is not writable: $temp"
            return 1
        fi

        if [ "$DIST_RUNTIME" == "container" ]; then
            if [ -r "$DIST_CONTAINER_ENV_SCRIPT" ]; then
                if ! ( . "$DIST_CONTAINER_ENV_SCRIPT" >/dev/null 2>&1 && command -v foamDictionary >/dev/null 2>&1 ); then
                    ui_error "Node $node: local container environment does not provide foamDictionary"
                    return 1
                fi
            elif ! command -v foamDictionary >/dev/null 2>&1; then
                ui_error "Node $node: foamDictionary is not available; start inside daFoamContainer"
                return 1
            fi
        fi
    else
        if ! command -v ssh >/dev/null 2>&1; then
            ui_error "Distributed mode requires ssh"
            return 1
        fi
        if [ "$DIST_RUNTIME" == "container" ]; then
            if ! command -v tar >/dev/null 2>&1 && ! command -v rsync >/dev/null 2>&1; then
                ui_error "Distributed container mode requires tar or rsync on the master"
                return 1
            fi
        elif ! command -v rsync >/dev/null 2>&1; then
            ui_error "Distributed OpenFOAM mode requires rsync on the master"
            return 1
        fi

        local info="" sshError=""
        if ! info=$(distributed_ssh "$node" \
            'printf "%s\n" "$HOME"; nproc; hostname; id -un; hostname -I' 2>&1); then
            sshError=$info
            ui_error "Node $node: cannot connect or run nproc (check passwordless SSH)"
            [ -n "$sshError" ] && printf '       ssh: %s\n' "$sshError" >&2
            ui_warn "Test: ssh -o BatchMode=yes -o ConnectTimeout=10 $node 'hostname; nproc'"
            ui_warn "Check ~/.ssh/config HostName/User/IdentityFile, authorized_keys, and port 22"
            return 1
        fi

        if [ -n "$info" ]; then
            {
                IFS= read -r home
                IFS= read -r detectedCores
                IFS= read -r host
                IFS= read -r hostUser
                IFS= read -r ipLine
            } <<< "$info"
            hostIp=${ipLine%% *}
        fi

        if [ -z "$home" ] || [ -z "$detectedCores" ]; then
            ui_error "Node $node: SSH works but HOME/nproc output is incomplete"
            return 1
        fi

        coreOut=$(parametric_cores_script | distributed_ssh "$node" 'sh -s' 2>/dev/null)
        if [ -n "$coreOut" ]; then
            read -r coreEff corePhys coreSocks coreCps logicalDetected <<< "$(parametric_parse_cores "$coreOut")"
        fi
        : "${coreEff:=$detectedCores}"
        : "${corePhys:=$detectedCores}"
        : "${coreSocks:=1}"
        : "${coreCps:=$detectedCores}"
        : "${logicalDetected:=$detectedCores}"

        DIST_NODE_NPROC[$node]=$logicalDetected
        DIST_NODE_PHYS[$node]=$corePhys
        DIST_NODE_EFFECTIVE[$node]=$coreEff
        DIST_NODE_SOCKETS[$node]=$coreSocks
        [ "$cores" == "auto" ] && cores=$coreEff

        if [ "$DIST_RUNTIME" == "container" ]; then
            if ! distributed_ssh "$node" 'command -v docker >/dev/null 2>&1 && command -v tar >/dev/null 2>&1' >/dev/null 2>&1; then
                ui_error "Node $node: docker and tar are required for container workers"
                return 1
            fi

            source=$DIST_CONTAINER_SOURCE
            if [ "$source" == "auto" ]; then
                source="$home/AM24D038/DAFoam"
            fi
            if [[ "$source" != /* ]]; then
                ui_error "Node $node: containerSource must be an absolute path or auto"
                return 1
            fi
            if ! distributed_ssh "$node" "test -d '$source' && test -w '$source'" >/dev/null 2>&1; then
                ui_error "Node $node: container source is missing or not writable: $source"
                return 1
            fi

            if [ "$temp" == "auto" ]; then
                temp="$source/parametricStudy/.parametricWork"
            fi
            if [[ "$temp" != "$source"/* ]]; then
                ui_error "Node $node: tempRoot must be inside containerSource for container workers"
                ui_error "  containerSource: $source"
                ui_error "  tempRoot       : $temp"
                return 1
            fi
            relative=${temp#"$source"/}
            if [ -z "$relative" ] || [[ "$relative" == ..* ]]; then
                ui_error "Node $node: invalid container tempRoot relative path: $temp"
                return 1
            fi
            containerTemp="$mount/$relative"

            if ! distributed_ssh "$node" "docker image inspect '$DIST_CONTAINER_IMAGE' >/dev/null 2>&1"; then
                ui_error "Node $node: container image not found: $DIST_CONTAINER_IMAGE"
                return 1
            fi

            if [ -n "$DIST_CONTAINER_GROUP" ]; then
                gid=$(distributed_ssh "$node" "getent group '$DIST_CONTAINER_GROUP' | cut -d: -f3" 2>/dev/null | tr -d '[:space:]')
                if [ -z "$gid" ]; then
                    ui_error "Node $node: container group not found: $DIST_CONTAINER_GROUP"
                    return 1
                fi
            fi

            if [ -z "${DIST_PREFLIGHT_READONLY:-}" ] && \
               ! distributed_ssh "$node" "mkdir -p '$temp' && test -w '$temp'" >/dev/null 2>&1; then
                ui_error "Node $node: container temp root is not writable: $temp"
                return 1
            fi

            if [ -n "$gid" ] && [ -z "${DIST_PREFLIGHT_READONLY:-}" ]; then
                if ! distributed_ssh "$node" \
                    "chgrp '$gid' '$temp' && chmod 2775 '$temp'" >/dev/null 2>&1; then
                    ui_warn "Node $node: could not set container group on $temp"
                fi
            fi

            containerName="${DIST_CONTAINER_PREFIX}-${DIST_SUITE_ID}-${node}"
        else
            if ! distributed_ssh "$node" 'command -v setsid >/dev/null 2>&1 && command -v rsync >/dev/null 2>&1' >/dev/null 2>&1; then
                ui_error "Node $node: setsid and rsync are required"
                return 1
            fi
            [ "$temp" == "auto" ] && temp="$home/.parametricStudy"
            if [ -z "${DIST_PREFLIGHT_READONLY:-}" ] && \
               ! distributed_ssh "$node" "mkdir -p '$temp' && test -w '$temp'" >/dev/null 2>&1; then
                ui_error "Node $node: temp root is not writable: $temp"
                return 1
            fi
        fi
    fi

    if [ "$DIST_RUNTIME" == "openfoam" ]; then
        if [ -n "$envScript" ] && [ "$envScript" != "none" ]; then
            if [ "$transport" == "local" ]; then
                if [ ! -r "$envScript" ]; then
                    ui_error "Node $node: environment script is not readable: $envScript"
                    return 1
                fi
            elif ! distributed_ssh "$node" "test -r '$envScript'" >/dev/null 2>&1; then
                ui_error "Node $node: environment script is not readable: $envScript"
                return 1
            fi
        fi

        if [ "$transport" == "local" ]; then
            if [ "$envScript" != "none" ]; then
                if ! ( . "$envScript" >/dev/null 2>&1 && command -v foamDictionary >/dev/null 2>&1 ); then
                    ui_error "Node $node: envScript does not provide foamDictionary"
                    return 1
                fi
            elif ! command -v foamDictionary >/dev/null 2>&1; then
                ui_error "Node $node: foamDictionary is not in PATH; source OpenFOAM or set envScript"
                return 1
            fi
        else
            local envProbe="command -v foamDictionary >/dev/null 2>&1"
            if [ "$envScript" != "none" ]; then
                envProbe=". '$envScript' >/dev/null 2>&1 && command -v foamDictionary >/dev/null 2>&1"
            fi
            if ! distributed_ssh "$node" "$envProbe" >/dev/null 2>&1; then
                ui_error "Node $node: foamDictionary is not available in non-interactive SSH"
                ui_warn "Set the sixth nodes.conf field to an envScript that sources OpenFOAM"
                return 1
            fi
        fi
    fi

    if ! [[ "$cores" =~ ^[0-9]+$ ]] || [ "$cores" -lt 1 ]; then
        ui_error "Node $node: invalid core count '$cores'"
        return 1
    fi

    if [ "$cores" -lt "${SUITE_MIN_PROCESSORS:-1}" ]; then
        ui_error "Node $node: cores ($cores) is less than the smallest tag processors (${SUITE_MIN_PROCESSORS:-1})"
        return 1
    fi

    DIST_NODE_CORES[$node]=$cores
    DIST_NODE_TEMP[$node]=$temp
    DIST_NODE_HOST[$node]=$host
    DIST_NODE_HOST_USER[$node]=$hostUser
    DIST_NODE_HOST_IP[$node]=$hostIp
    DIST_NODE_SOURCE[$node]=$source
    DIST_NODE_MOUNT[$node]=$mount
    DIST_NODE_CONTAINER_TEMP[$node]=$containerTemp
    DIST_NODE_CONTAINER[$node]=$containerName
    DIST_NODE_GID[$node]=$gid
    DIST_NODE_SAFE_RANKS[$node]=$(parametric_safe_ranks "$cores" "$DIST_UTILIZATION_TARGET")
    DIST_NODE_ACTIVE[$node]=0
    DIST_NODE_ACTIVE_RANKS[$node]=0
    DIST_NODE_ONLINE[$node]=1
}

distributed_init() {
    local file line name transport rank cores temp envScript extra
    local seen=""
    local total=0
    local maxCases value

    DIST_ENABLED=0
    if ! distributed_enabled; then
        return 0
    fi

    DIST_ENABLED=1
    distributed_load_runtime_config || return 1
    DIST_UTILIZATION_TARGET=$(parametric_read_utilization)

    value=$(foamDictionary "$CASE_DIR/system/paramDict" -entry nodeLoadGuard -value 2>/dev/null | tr -d '"[:space:]')
    if [ -n "$value" ] && ! is_true "$value"; then
        DIST_LOAD_GUARD=0
    else
        DIST_LOAD_GUARD=1
    fi
    value=$(foamDictionary "$CASE_DIR/system/paramDict" -entry nodeLoadMargin -value 2>/dev/null | tr -d '"[:space:]')
    if [[ "$value" =~ ^[0-9]+$ ]]; then
        DIST_LOAD_MARGIN=$value
    fi
    value=$(foamDictionary "$CASE_DIR/system/paramDict" -entry nodeLoadInterval -value 2>/dev/null | tr -d '"[:space:]')
    if [[ "$value" =~ ^[0-9]+$ ]] && [ "$value" -ge 1 ]; then
        DIST_LOAD_INTERVAL=$value
    fi

    value=$(foamDictionary "$CASE_DIR/system/paramDict" -entry capacityWaitReport -value 2>/dev/null | tr -d '"[:space:]')
    if [ -n "$value" ] && ! is_true "$value"; then
        DIST_CAPACITY_REPORT=0
    else
        DIST_CAPACITY_REPORT=1
    fi

    DIST_SUITE_ID=${SUITE_ID:-}
    [ -z "$DIST_SUITE_ID" ] && DIST_SUITE_ID="$(date +%Y%m%dT%H%M%S)-$$"

    file=$(distributed_nodes_file)
    if [ ! -f "$file" ]; then
        ui_error "Distributed mode is enabled but nodes file is missing: $file"
        return 1
    fi

    DIST_NODES=()
    DIST_RANK_ORDER=()
    DIST_NODE_TRANSPORT=()
    DIST_NODE_RANK=()
    DIST_NODE_CORES=()
    DIST_NODE_ACTIVE=()
    DIST_NODE_ONLINE=()
    DIST_NODE_TEMP=()
    DIST_NODE_HOST=()
    DIST_NODE_ENV=()
    DIST_NODE_HOST_USER=()
    DIST_NODE_HOST_IP=()
    DIST_NODE_SOURCE=()
    DIST_NODE_MOUNT=()
    DIST_NODE_CONTAINER_TEMP=()
    DIST_NODE_CONTAINER=()
    DIST_NODE_GID=()
    DIST_NODE_FREE=()
    DIST_NODE_NPROC=()
    DIST_NODE_PHYS=()
    DIST_NODE_EFFECTIVE=()
    DIST_NODE_SOCKETS=()
    DIST_NODE_SAFE_RANKS=()
    DIST_NODE_ACTIVE_RANKS=()
    DIST_JOB_PROCESSORS=()
    DIST_NODE_CPU_IDLE=()
    DIST_NODE_CPU_TOTAL=()
    DIST_NODE_CPU_TS=()

    while IFS= read -r line || [ -n "$line" ]; do
        line=${line%%#*}
        read -r name transport rank cores temp envScript extra <<< "$line"
        [ -z "${name:-}" ] && continue

        if [ -z "${transport:-}" ] || [ -z "${rank:-}" ] || \
           [ -z "${cores:-}" ] || [ -z "${temp:-}" ] || [ -n "${extra:-}" ]; then
            ui_error "Invalid nodes.conf line (expected: name transport rank cores tempRoot [envScript]): $line"
            return 1
        fi

        [ -z "${envScript:-}" ] && envScript=none
        if [ "$envScript" != "none" ] && [[ "$envScript" != /* ]]; then
            ui_error "Node $name: envScript must be an absolute path or none"
            return 1
        fi

        if ! [[ "$name" =~ ^[A-Za-z0-9_.-]+$ ]]; then
            ui_error "Invalid node name: '$name'"
            return 1
        fi
        if [ "$transport" != "local" ] && [ "$transport" != "ssh" ]; then
            ui_error "Node $name: transport must be local or ssh"
            return 1
        fi
        if ! [[ "$rank" =~ ^[0-9]+$ ]]; then
            ui_error "Node $name: rank must be a non-negative integer"
            return 1
        fi
        if [ "$cores" != "auto" ] && { ! [[ "$cores" =~ ^[0-9]+$ ]] || [ "$cores" -lt 1 ]; }; then
            ui_error "Node $name: cores must be auto or a positive integer"
            return 1
        fi
        if [ "$temp" != "auto" ] && [[ "$temp" != /* ]]; then
            ui_error "Node $name: tempRoot must be auto or an absolute path"
            return 1
        fi

        case " $seen " in
            *" $name "*) ui_error "Duplicate node name: $name"; return 1 ;;
        esac
        seen="$seen $name"

        DIST_NODES+=("$name")
        DIST_NODE_TRANSPORT[$name]=$transport
        DIST_NODE_RANK[$name]=$rank
        DIST_NODE_CORES[$name]=$cores
        DIST_NODE_TEMP[$name]=$temp
        DIST_NODE_ENV[$name]=$envScript
    done < "$file"

    if [ ${#DIST_NODES[@]} -eq 0 ]; then
        ui_error "No nodes configured in $file"
        return 1
    fi

    mapfile -t DIST_RANK_ORDER < <(
        for name in "${DIST_NODES[@]}"; do
            printf '%s\t%s\n' "${DIST_NODE_RANK[$name]}" "$name"
        done | sort -n -k1,1 -k2,2 | cut -f2
    )

    local slots minP=${SUITE_MIN_PROCESSORS:-1}
    [ "$minP" -lt 1 ] && minP=1

    for name in "${DIST_RANK_ORDER[@]}"; do
        distributed_preflight_node "$name" || return 1
        slots=$(( ${DIST_NODE_SAFE_RANKS[$name]} / minP ))
        [ "$slots" -lt 1 ] && slots=1
        total=$((total + slots))
        DIST_NODE_FREE[$name]=$(distributed_node_free_cores "$name")
        if awk -v f="${DIST_NODE_FREE[$name]}" -v p="$minP" \
            'BEGIN { exit !(f < p) }'; then
            ui_warn "Node $name: only ${DIST_NODE_FREE[$name]} free core(s); cases will wait for capacity"
        fi
    done

    DIST_TOTAL_SLOTS=$total

    local tag2 p2 capable
    for tag2 in "${SUITE_TAGS[@]}"; do
        p2=$(suite_tag_processors_of "$tag2")
        capable=0
        for name in "${DIST_RANK_ORDER[@]}"; do
            [ "${DIST_NODE_CORES[$name]}" -ge "$p2" ] && capable=1
        done
        if [ "$capable" -eq 0 ]; then
            ui_error "Tag '$tag2' needs $p2 ranks but no node has that many cores"
            return 1
        fi
    done

    maxCases=$(foamDictionary "$CASE_DIR/system/paramDict" -entry maxConcurrentCases -value 2>/dev/null | tr -d '[:space:]')
    if [ "$maxCases" == "auto" ] || [ -z "$maxCases" ]; then
        DIST_MAX_PARALLEL=$DIST_TOTAL_SLOTS
    else
        if ! [[ "$maxCases" =~ ^[0-9]+$ ]] || [ "$maxCases" -lt 1 ]; then
            ui_error "Invalid maxConcurrentCases: $maxCases"
            return 1
        fi
        DIST_MAX_PARALLEL=$maxCases
        [ "$DIST_MAX_PARALLEL" -gt "$DIST_TOTAL_SLOTS" ] && \
            DIST_MAX_PARALLEL=$DIST_TOTAL_SLOTS
    fi

    [ "$DIST_MAX_PARALLEL" -lt 1 ] && DIST_MAX_PARALLEL=1
    if [ "${#SUITE_Q_TAG[@]}" -gt 0 ] && \
       [ "$DIST_MAX_PARALLEL" -gt "${#SUITE_Q_TAG[@]}" ]; then
        DIST_MAX_PARALLEL=${#SUITE_Q_TAG[@]}
    fi
    SUITE_MAX_PARALLEL=$DIST_MAX_PARALLEL

    return 0
}

distributed_print_plan() {
    local node

    [ "$DIST_ENABLED" -eq 1 ] || return 0

    ui_section "Nodes"
    printf '  %-14s %-6s %-6s %-6s %-6s %-7s %-7s %s\n' \
        "Node" "Rank" "Cores" "Phys" "Safe" "FreeCPU" "Ranks" "Temp root"

    for node in "${DIST_RANK_ORDER[@]}"; do
        printf '  %-14s %-6s %-6s %-6s %-6s %-7s %-7s %s\n' \
            "$node" "${DIST_NODE_RANK[$node]}" "${DIST_NODE_CORES[$node]}" \
            "${DIST_NODE_PHYS[$node]:-?}" "${DIST_NODE_SAFE_RANKS[$node]:-?}" \
            "${DIST_NODE_FREE[$node]:-?}" "${DIST_NODE_ACTIVE_RANKS[$node]:-0}" \
            "${DIST_NODE_TEMP[$node]}"
    done
}

distributed_sync_node() {
    local node=$1
    local temp=${DIST_NODE_TEMP[$node]}
    local tag
    local engineRoot="$PARAMETRIC_CORE_DIR/.."
    local useRsync=0

    [ "${DIST_NODE_TRANSPORT[$node]}" == "ssh" ] || return 0

    command -v rsync >/dev/null 2>&1 && useRsync=1

    if ! distributed_ssh "$node" "mkdir -p '$temp/engine' '$temp/bases'" >/dev/null 2>&1; then
        ui_error "Node $node: cannot create remote directories under $temp"
        return 1
    fi

    if [ "$useRsync" -eq 1 ]; then
        if ! rsync -a --delete "$engineRoot/allParametric" "$node:$temp/engine/"; then
            ui_error "Node $node: failed to synchronize allParametric"
            return 1
        fi
        # (the default model of this PC stays here: the workers do not plan)
        if ! rsync -a --delete --exclude='model/*.csv' --exclude='model/*.log' "$engineRoot/core/" "$node:$temp/engine/core/"; then
            ui_error "Node $node: failed to synchronize core/"
            return 1
        fi
    else
        if ! distributed_ssh "$node" "rm -rf '$temp/engine' && mkdir -p '$temp/engine'"; then
            ui_error "Node $node: cannot reset remote engine directory"
            return 1
        fi
        if ! tar -C "$engineRoot" --exclude='core/model/*.csv' --exclude='core/model/*.log' -cf - allParametric core | \
            distributed_ssh "$node" "tar -C '$temp/engine' -xf -"; then
            ui_error "Node $node: failed to synchronize engine with tar"
            return 1
        fi
    fi

    for tag in "${SUITE_TAGS[@]}"; do
        if [ "$useRsync" -eq 1 ]; then
            if ! rsync -a --delete \
                --exclude='parametricStudy/' \
                --exclude='paramDatabase/' \
                --exclude='parametricWork/' \
                --exclude='parametricLogs/' \
                --exclude='parametricStatus/' \
                --exclude='coreScalingLogs/' \
                --exclude='[[]backup*[]]*' \
                --exclude='processor*/' \
                --exclude='log.*' \
                --exclude='dynamicCode/' \
                "$CASE_DIR/tags/$tag/" "$node:$temp/bases/$tag/"; then
                ui_error "Node $node: failed to synchronize tag base $tag"
                return 1
            fi
        else
            if ! distributed_ssh "$node" "rm -rf '$temp/bases/$tag' && mkdir -p '$temp/bases/$tag'"; then
                ui_error "Node $node: cannot reset remote tag base $tag"
                return 1
            fi
            if ! tar -C "$CASE_DIR/tags/$tag" \
                --exclude='parametricStudy' \
                --exclude='paramDatabase' \
                --exclude='parametricWork' \
                --exclude='parametricLogs' \
                --exclude='parametricStatus' \
                --exclude='coreScalingLogs' \
                --exclude='[[]backup*[]]*' \
                --exclude='processor*' \
                --exclude='log.*' \
                --exclude='dynamicCode' \
                -cf - . | distributed_ssh "$node" "tar -C '$temp/bases/$tag' -xf -"; then
                ui_error "Node $node: failed to synchronize tag base $tag with tar"
                return 1
            fi
        fi
    done

    return 0
}

distributed_sync_all() {
    local node

    [ "$DIST_ENABLED" -eq 1 ] || return 0

    for node in "${DIST_RANK_ORDER[@]}"; do
        distributed_sync_node "$node" || return 1
    done
}

distributed_start_containers() {
    local node name source mount temp gid image user hostName hostUser hostIp
    local shmArg groupArg startLog

    [ "$DIST_RUNTIME" == "container" ] || return 0

    for node in "${DIST_RANK_ORDER[@]}"; do
        [ "${DIST_NODE_TRANSPORT[$node]}" == "ssh" ] || continue
        [ "${DIST_NODE_ONLINE[$node]:-0}" -eq 1 ] || continue

        name=${DIST_NODE_CONTAINER[$node]}
        source=${DIST_NODE_SOURCE[$node]}
        mount=${DIST_NODE_MOUNT[$node]}
        temp=${DIST_NODE_TEMP[$node]}
        gid=${DIST_NODE_GID[$node]:-}
        image=$DIST_CONTAINER_IMAGE
        user=$DIST_CONTAINER_USER
        hostName=${DIST_NODE_HOST[$node]}
        hostUser=${DIST_NODE_HOST_USER[$node]}
        hostIp=${DIST_NODE_HOST_IP[$node]}
        startLog="$SUITE_ROOT/logs/container.start.$node.log"

        groupArg=""
        [ -n "$gid" ] && groupArg="--group-add '$gid'"
        shmArg=""
        [ -n "$DIST_CONTAINER_SHM_SIZE" ] && shmArg="--shm-size '$DIST_CONTAINER_SHM_SIZE'"

        if ! distributed_ssh "$node" \
            "docker rm -f '$name' >/dev/null 2>&1 || true; docker run -d --name '$name' $groupArg -u '$user' --mount type=bind,src='$source',target='$mount' $shmArg -e PARAMETRIC_HOST_USER='$hostUser' -e PARAMETRIC_HOST_IP='$hostIp' -e PARAMETRIC_HOST_NODE='$hostName' -e PARAMETRIC_RUNTIME=container -e PARAMETRIC_CONTAINER_IMAGE='$image' -e PARAMETRIC_CONTAINER_NAME='$name' '$image' bash -c 'umask 0002; trap : TERM INT; sleep infinity & wait'" \
            > "$startLog" 2>&1; then
            ui_error "Node $node: could not start container '$name'"
            tail -n 20 "$startLog" >&2 2>/dev/null || true
            return 1
        fi

        if ! distributed_ssh "$node" "docker inspect -f '{{.State.Running}}' '$name'" 2>/dev/null | grep -q true; then
            ui_error "Node $node: container '$name' is not running"
            return 1
        fi
    done

    return 0
}

distributed_compile_containers() {
    local node name envScript mount temp log pid
    local -a pids=()
    local -a nodes=()
    local failed=0

    [ "$DIST_RUNTIME" == "container" ] || return 0

    if [ "$DIST_CONTAINER_ALLMAKE_LOCAL" -eq 1 ]; then
        if [ ! -d "$DIST_CONTAINER_MOUNT" ]; then
            ui_error "containerAllmakeLocal is enabled but $DIST_CONTAINER_MOUNT is not mounted"
            return 1
        fi
        if [ ! -x "$DIST_CONTAINER_MOUNT/Allmake" ]; then
            ui_error "containerAllmakeLocal is enabled but $DIST_CONTAINER_MOUNT/Allmake is missing"
            return 1
        fi
        ui_info "Compiling local container source with ./Allmake"
        if ! (
            . "$DIST_CONTAINER_ENV_SCRIPT" >/dev/null 2>&1 || exit 1
            cd "$DIST_CONTAINER_MOUNT" || exit 1
            ./Allmake
        ) > "$CASE_DIR/parametricSuite/logs/allmake.local.log" 2>&1; then
            ui_error "Local ./Allmake failed; see $CASE_DIR/parametricSuite/logs/allmake.local.log"
            return 1
        fi
    fi

    [ "$DIST_CONTAINER_ALLMAKE" -eq 1 ] || return 0

    for node in "${DIST_RANK_ORDER[@]}"; do
        [ "${DIST_NODE_TRANSPORT[$node]}" == "ssh" ] || continue
        [ "${DIST_NODE_ONLINE[$node]:-0}" -eq 1 ] || continue

        name=${DIST_NODE_CONTAINER[$node]}
        envScript=$DIST_CONTAINER_ENV_SCRIPT
        mount=${DIST_NODE_MOUNT[$node]}
        temp=${DIST_NODE_TEMP[$node]}
        log="$SUITE_ROOT/logs/allmake.$node.log"

        nodes+=("$node")
        (
            if command -v timeout >/dev/null 2>&1; then
                timeout "$DIST_CONTAINER_ALLMAKE_TIMEOUT" \
                    ssh -o BatchMode=yes -o ConnectTimeout=10 "$node" \
                    "docker exec '$name' bash -c '. '$envScript'; cd '$mount'; ./Allmake'" \
                    > "$log" 2>&1
            else
                distributed_ssh "$node" \
                    "docker exec '$name' bash -c '. '$envScript'; cd '$mount'; ./Allmake'" \
                    > "$log" 2>&1
            fi
        ) &
        pids+=($!)
    done

    local i
    for ((i=0;i<${#pids[@]};i++)); do
        if ! wait "${pids[$i]}"; then
            ui_error "Node ${nodes[$i]}: ./Allmake failed; see $SUITE_ROOT/logs/allmake.${nodes[$i]}.log"
            failed=1
        fi
    done

    return "$failed"
}

distributed_cancel_jobs() {
    local job node root pid

    if [ "$DIST_RUNTIME" == "container" ]; then
        distributed_stop_containers
    fi

    for job in "${!DIST_ACTIVE[@]}"; do
        node=${DIST_JOB_NODE[$job]}
        root=${DIST_JOB_ROOT[$job]}
        [ -n "$root" ] || continue

        if [ "${DIST_NODE_TRANSPORT[$node]}" == "local" ]; then
            pid=""
            [ -f "$root/job.pid" ] && pid=$(cat "$root/job.pid" 2>/dev/null)
            [ -n "$pid" ] && kill_process_tree "$pid" TERM
        elif [ "$DIST_RUNTIME" == "openfoam" ]; then
            pid=$(distributed_ssh "$node" "cat '$root/job.pid'" 2>/dev/null || true)
            if [ -n "$pid" ]; then
                distributed_ssh "$node" "kill -TERM -$pid 2>/dev/null || kill -TERM $pid 2>/dev/null || true" >/dev/null 2>&1 || true
            fi
        fi
    done

    sleep 1

    for job in "${!DIST_ACTIVE[@]}"; do
        node=${DIST_JOB_NODE[$job]}
        root=${DIST_JOB_ROOT[$job]}
        [ -n "$root" ] || continue

        if [ "${DIST_NODE_TRANSPORT[$node]}" == "local" ]; then
            pid=""
            [ -f "$root/job.pid" ] && pid=$(cat "$root/job.pid" 2>/dev/null)
            [ -n "$pid" ] && kill_process_tree "$pid" KILL
        elif [ "$DIST_RUNTIME" == "openfoam" ]; then
            pid=$(distributed_ssh "$node" "cat '$root/job.pid'" 2>/dev/null || true)
            if [ -n "$pid" ]; then
                distributed_ssh "$node" "kill -KILL -$pid 2>/dev/null || kill -KILL $pid 2>/dev/null || true" >/dev/null 2>&1 || true
            fi
        fi
    done

    # Files must come back before the remote work areas are removed.
    distributed_recover_active_jobs

    distributed_cleanup_remote all
}

distributed_stop_containers() {
    local node name

    [ "$DIST_RUNTIME" == "container" ] || return 0

    for node in "${DIST_RANK_ORDER[@]}"; do
        [ "${DIST_NODE_TRANSPORT[$node]}" == "ssh" ] || continue
        name=${DIST_NODE_CONTAINER[$node]}
        [ -n "$name" ] || continue
        distributed_ssh "$node" "docker rm -f '$name' >/dev/null 2>&1 || true" \
            >/dev/null 2>&1 || true
    done
}

distributed_write_job_file() {
    local file=$1
    local node=$2
    local tag=$3
    local caseName=$4
    local values=$5
    local transport=${DIST_NODE_TRANSPORT[$node]}

    if [ "$DIST_RUNTIME" == "container" ] && [ "$transport" == "ssh" ]; then
        transport=container
    fi

    {
        printf 'SUITE_ID=%q\n' "$DIST_SUITE_ID"
        printf 'JOB_ID=%q\n' "${DIST_SUITE_ID}-${caseName}"
        printf 'TAG=%q\n' "$tag"
        printf 'CASE_NAME=%q\n' "$caseName"
        printf 'CASE_VALUES=%q\n' "$values"
        printf 'NODE_NAME=%q\n' "$node"
        printf 'TRANSPORT=%q\n' "$transport"
    } > "$file"
}

distributed_prepare_local_case() {
    local tag=$1
    local jobRoot=$2

    mkdir -p "$jobRoot/case" || return 1

    if command -v rsync >/dev/null 2>&1; then
        rsync -a \
            --exclude='parametricStudy/' \
            --exclude='paramDatabase/' \
            --exclude='parametricWork/' \
            --exclude='parametricLogs/' \
            --exclude='parametricStatus/' \
            --exclude='coreScalingLogs/' \
            --exclude='[[]backup*[]]*' \
            --exclude='processor*/' \
            --exclude='log.*' \
            --exclude='dynamicCode/' \
            "$CASE_DIR/tags/$tag/" "$jobRoot/case/" || return 1
    else
        (
            cd "$CASE_DIR/tags/$tag" || exit 1
            tar --exclude='parametricStudy' \
                --exclude='paramDatabase' \
                --exclude='parametricWork' \
                --exclude='parametricLogs' \
                --exclude='parametricStatus' \
                --exclude='coreScalingLogs' \
                --exclude='[[]backup*[]]*' \
                --exclude='processor*' \
                --exclude='log.*' \
                --exclude='dynamicCode' \
                -cf - . | ( cd "$jobRoot/case" && tar -xf - )
        ) || return 1
    fi

    return 0
}

distributed_job_root() {
    local node=$1
    local tag=$2
    local jobId=$3
    local temp

    if [ "${DIST_NODE_TRANSPORT[$node]}" == "local" ]; then
        printf '%s' "$CASE_DIR/parametricSuite/jobs/$DIST_SUITE_ID/$tag/$jobId"
    else
        temp=${DIST_NODE_TEMP[$node]}
        printf '%s' "$temp/jobs/$DIST_SUITE_ID/$tag/$jobId"
    fi
}

# One failed ssh/scp must not put a node out of the study for good: try the launch
# up to three times (the node has to answer again within a few seconds).  A job
# that was in fact started is never started twice.
distributed_launch_with_retry() {
    local node=$1 tag=$2 caseName=$3 values=$4 jobId=$5
    local attempt=1 max=3 jobRoot delay

    while :; do
        distributed_launch_case "$node" "$tag" "$caseName" "$values" "$jobId" && return 0
        [ "$attempt" -ge "$max" ] && return 1
        [ "${SUITE_INTERRUPTED:-0}" -eq 1 ] && return 1

        if [ "${DIST_NODE_TRANSPORT[$node]}" == "ssh" ]; then
            jobRoot=$(distributed_job_root "$node" "$tag" "$jobId")
            if distributed_ssh "$node" "test -s '$jobRoot/job.pid'" </dev/null >/dev/null 2>&1; then
                JOB_ROOT=$jobRoot
                return 0
            fi
        fi
        delay=$((attempt * 2))
        ui_info "Launching $tag/$caseName on $node did not work (attempt $attempt of $max); trying again in ${delay}s"
        sleep "$delay" 9>&-
        attempt=$((attempt + 1))
    done
}

distributed_launch_case() {
    local node=$1
    local tag=$2
    local caseName=$3
    local values=$4
    local jobId=$5
    local jobRoot
    local tmpEnv=""
    local envScript=${DIST_NODE_ENV[$node]:-none}
    local setup=""

    jobRoot=$(distributed_job_root "$node" "$tag" "$jobId")

    if [ "${DIST_NODE_TRANSPORT[$node]}" == "local" ]; then
        rm -rf "$jobRoot" || return 1
        mkdir -p "$jobRoot" || return 1
        distributed_prepare_local_case "$tag" "$jobRoot" || return 1
        distributed_write_job_file "$jobRoot/job.env" "$node" "$tag" "$caseName" "$values" || return 1

        (
            cd "$jobRoot" || exit 1
            umask 0002
            if [ "$envScript" != "none" ]; then
                . "$envScript" >/dev/null 2>&1 || exit 1
            fi
            PARAMETRIC_WORKER=1 \
            PARAMETRIC_JOB_FILE="$jobRoot/job.env" \
            setsid nohup "$(suite_engine)" "$jobRoot/case" \
                </dev/null >worker.log 2>&1 9>&- &
            echo $! > job.pid
        ) || return 1
    else
        local temp=${DIST_NODE_TEMP[$node]}
        tmpEnv=$(mktemp "${TMPDIR:-/tmp}/parametricJob.XXXXXX") || return 1
        distributed_write_job_file "$tmpEnv" "$node" "$tag" "$caseName" "$values" || {
            rm -f "$tmpEnv"
            return 1
        }

        if ! distributed_ssh "$node" \
            "rm -rf '$jobRoot' && mkdir -p '$jobRoot' && cp -a '$temp/bases/$tag' '$jobRoot/case'"; then
            rm -f "$tmpEnv"
            return 1
        fi

        if ! scp -q "$tmpEnv" "$node:$jobRoot/job.env"; then
            rm -f "$tmpEnv"
            return 1
        fi
        rm -f "$tmpEnv"

        if [ "$DIST_RUNTIME" == "container" ]; then
            local containerName=${DIST_NODE_CONTAINER[$node]}
            local containerJobRoot containerEngine containerCase
            local tmpLaunch
            containerJobRoot=$(distributed_container_path "$node" "$jobRoot") || return 1
            containerEngine=$(distributed_container_path "$node" "$temp/engine/allParametric") || return 1
            containerCase=$(distributed_container_path "$node" "$jobRoot/case") || return 1

            tmpLaunch=$(mktemp "${TMPDIR:-/tmp}/parametricLaunch.XXXXXX") || return 1
            {
                printf '#!/bin/bash\n'
                printf 'umask 0002\n'
                printf '. %q >/dev/null 2>&1 || exit 1\n' "$DIST_CONTAINER_ENV_SCRIPT"
                printf 'cd %q || exit 1\n' "$containerJobRoot"
                printf 'PARAMETRIC_WORKER=1 PARAMETRIC_JOB_FILE=%q ' "$containerJobRoot/job.env"
                printf 'setsid bash -c %q _ %q %q </dev/null >worker.log 2>&1 &\n' \
                    'echo $$ > job.pid; exec "$1" "$2"' \
                    "$containerEngine" "$containerCase"
            } > "$tmpLaunch" || {
                rm -f "$tmpLaunch"
                return 1
            }

            if ! scp -q "$tmpLaunch" "$node:$jobRoot/launch.sh"; then
                rm -f "$tmpLaunch"
                return 1
            fi
            rm -f "$tmpLaunch"

            local gid=${DIST_NODE_GID[$node]:-}
            if [ -n "$gid" ]; then
                if ! distributed_ssh "$node" \
                    "chgrp -R '$gid' '$jobRoot' && chmod -R g+rwX '$jobRoot' && find '$jobRoot' -type d -exec chmod g+s {} +"; then
                    return 1
                fi
            fi

            if ! distributed_ssh "$node" \
                "docker exec -d '$containerName' bash '$containerJobRoot/launch.sh'"; then
                return 1
            fi

            local waitCount=0
            while [ ! -s "$jobRoot/job.pid" ] && [ "$waitCount" -lt 30 ]; do
                sleep 0.1
                waitCount=$((waitCount + 1))
            done
        else
            if [ "$envScript" != "none" ]; then
                setup=". '$envScript' >/dev/null 2>&1 || exit 1; "
            fi

            if ! distributed_ssh "$node" \
                "cd '$jobRoot' || exit 1; ${setup}umask 0002; PARAMETRIC_WORKER=1 PARAMETRIC_JOB_FILE='$jobRoot/job.env' setsid nohup '$temp/engine/allParametric' '$jobRoot/case' </dev/null >worker.log 2>&1 & echo \$! >job.pid"; then
                return 1
            fi
        fi
    fi

    JOB_ROOT=$jobRoot
    return 0
}

distributed_job_status() {
    local node=$1
    local jobRoot=$2
    local caseName=${3:-}
    local out

    if [ "${DIST_NODE_TRANSPORT[$node]}" == "local" ]; then
        if [ -f "$jobRoot/PULL_COMPLETE" ]; then
            printf 'complete'
        elif [ -f "$jobRoot/FAILED" ]; then
            printf 'failed'
        else
            local pid=""
            [ -f "$jobRoot/job.pid" ] && pid=$(cat "$jobRoot/job.pid" 2>/dev/null)
            if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
                printf 'running'
            else
                printf 'missing'
            fi
        fi
        return 0
    fi

    if [ "$DIST_RUNTIME" == "container" ]; then
        local containerName=${DIST_NODE_CONTAINER[$node]}
        local statusFile="$jobRoot/case/parametricStatus/${caseName}.status"
        if ! out=$(distributed_ssh "$node" \
            "if [ -f '$jobRoot/PULL_COMPLETE' ]; then echo complete; elif [ -f '$jobRoot/FAILED' ]; then echo failed; else pid=\$(cat '$jobRoot/job.pid' 2>/dev/null || true); if [ -n \"\$pid\" ] && docker exec '$containerName' kill -0 \"\$pid\" >/dev/null 2>&1; then echo running; elif [ -f '$statusFile' ] && grep -qE '^state=(DONE|FAILED)' '$statusFile'; then echo running; else echo missing; fi; fi" 2>/dev/null); then
            printf 'unreachable'
            return 0
        fi
        printf '%s' "$out"
        return 0
    fi

    if ! out=$(distributed_ssh "$node" \
        "if [ -f '$jobRoot/PULL_COMPLETE' ]; then echo complete; elif [ -f '$jobRoot/FAILED' ]; then echo failed; else pid=\$(cat '$jobRoot/job.pid' 2>/dev/null || true); if [ -n \"\$pid\" ] && kill -0 \"\$pid\" 2>/dev/null; then echo running; else echo missing; fi; fi" 2>/dev/null); then
        printf 'unreachable'
        return 0
    fi

    printf '%s' "$out"
}

distributed_copy_remote_dir() {
    local node=$1
    local remoteDir=$2
    local localDir=$3

    mkdir -p "$localDir" || return 1

    if command -v rsync >/dev/null 2>&1; then
        # BatchMode + ConnectTimeout: an unreachable node must not hang the
        # recovery after a stop.
        rsync -a -e "ssh -o BatchMode=yes -o ConnectTimeout=10" \
            "$node:$remoteDir/" "$localDir/"
        return $?
    fi

    if ! distributed_ssh "$node" "tar -C '$remoteDir' -cf - ." | tar -C "$localDir" -xf -; then
        return 1
    fi
    return 0
}

distributed_copy_remote_file() {
    local node=$1
    local remoteFile=$2
    local localFile=$3

    mkdir -p "$(dirname "$localFile")" || return 1

    if command -v rsync >/dev/null 2>&1; then
        rsync -a -e "ssh -o BatchMode=yes -o ConnectTimeout=10" \
            "$node:$remoteFile" "$localFile"
        return $?
    fi

    distributed_ssh "$node" "cat '$remoteFile'" > "$localFile"
}

distributed_pull_success() {
    local expectedNode=$1
    local expectedJobRoot=$2
    local expectedTag=$3
    local expectedCase=$4
    local expectedJob=$5
    local staging="$SUITE_ROOT/pull/$expectedJob"
    local tagDir="$CASE_DIR/tags/$expectedTag"
    local marker=""
    local markerSuite markerJob markerTag markerCase markerState markerNode
    local markerStart markerEnd markerElapsed markerExit markerReason
    # Keep marker fields local so sourcing the marker cannot overwrite
    # master queue variables.
    local suiteId jobId tag caseName node transport state exitCode reason
    local archivePath startTime endTime elapsedTime peakMemKB=""

    rm -rf "$staging"
    mkdir -p "$staging/archive" "$staging/logs" "$staging/db" || return 1

    if [ "${DIST_NODE_TRANSPORT[$expectedNode]}" == "local" ]; then
        cp -a "$expectedJobRoot/case/parametricStudy/$expectedCase/." "$staging/archive/" || return 1
        [ -f "$expectedJobRoot/case/parametricStatus/${expectedCase}.status" ] && \
            cp -a "$expectedJobRoot/case/parametricStatus/${expectedCase}.status" "$staging/status" || true
        if [ -d "$expectedJobRoot/case/parametricLogs" ]; then
            cp -a "$expectedJobRoot/case/parametricLogs/." "$staging/logs/" || true
        fi
        if [ -d "$expectedJobRoot/case/paramDatabase" ]; then
            cp -a "$expectedJobRoot/case/paramDatabase/." "$staging/db/" || true
        fi
        cp -a "$expectedJobRoot/PULL_COMPLETE" "$staging/PULL_COMPLETE" || return 1
        [ -f "$expectedJobRoot/job.env" ] && \
            cp -a "$expectedJobRoot/job.env" "$staging/job.env" || true
    else
        if ! distributed_copy_remote_dir "$expectedNode" \
            "$expectedJobRoot/case/parametricStudy/$expectedCase" "$staging/archive"; then
            return 1
        fi
        distributed_copy_remote_file "$expectedNode" \
            "$expectedJobRoot/case/parametricStatus/${expectedCase}.status" "$staging/status" 2>/dev/null || true
        distributed_copy_remote_dir "$expectedNode" \
            "$expectedJobRoot/case/parametricLogs" "$staging/logs" 2>/dev/null || true
        distributed_copy_remote_dir "$expectedNode" \
            "$expectedJobRoot/case/paramDatabase" "$staging/db" 2>/dev/null || true
        if ! distributed_copy_remote_file "$expectedNode" \
            "$expectedJobRoot/PULL_COMPLETE" "$staging/PULL_COMPLETE"; then
            return 1
        fi
        distributed_copy_remote_file "$expectedNode" \
            "$expectedJobRoot/job.env" "$staging/job.env" 2>/dev/null || true
    fi

    marker="$staging/PULL_COMPLETE"
    [ -f "$marker" ] || return 1

    # Marker is shell-sourceable and includes the identity of this job.
    # shellcheck disable=SC1090
    . "$marker"
    markerSuite=${suiteId:-}
    markerJob=${jobId:-}
    markerTag=${tag:-}
    markerCase=${caseName:-}
    markerState=${state:-DONE}
    markerNode=${node:-$expectedNode}
    markerStart=${startTime:-}
    markerEnd=${endTime:-}
    markerElapsed=${elapsedTime:-}
    markerExit=${exitCode:-0}
    markerReason=${reason:-}
    [[ "${peakMemKB:-}" =~ ^[0-9]+$ ]] && SCHED_PEAK_KB["$expectedTag|$expectedCase"]=$peakMemKB

    if [ "$markerSuite" != "$DIST_SUITE_ID" ] || \
       [ "$markerJob" != "$expectedJob" ] || \
       [ "$markerTag" != "$expectedTag" ] || \
       [ "$markerCase" != "$expectedCase" ]; then
        ui_error "Ignoring stale or mismatched PULL_COMPLETE for $expectedJob"
        rm -rf "$staging"
        return 1
    fi

    if [ -z "$(find "$staging/archive" -mindepth 1 -print -quit 2>/dev/null)" ]; then
        ui_error "PULL_COMPLETE without archive for $expectedJob"
        rm -rf "$staging"
        return 1
    fi

    mkdir -p "$tagDir/parametricStudy" "$tagDir/parametricStatus" \
             "$tagDir/parametricLogs" "$tagDir/paramDatabase" || return 1

    rm -rf "$tagDir/parametricStudy/$expectedCase"
    mv "$staging/archive" "$tagDir/parametricStudy/$expectedCase" || return 1

    if [ -f "$staging/status" ]; then
        cp -a "$staging/status" "$tagDir/parametricStatus/${expectedCase}.status" || return 1
    else
        PARAMETRIC_STATUS_DIR="$tagDir/parametricStatus" \
            status_set "$expectedCase" "$markerState" "$markerStart" \
                "$markerEnd" "$markerElapsed" "$markerExit" "$markerReason" \
                "$markerNode"
    fi

    if [ -d "$staging/logs" ]; then
        cp -a "$staging/logs/." "$tagDir/parametricLogs/" 2>/dev/null || true
    fi
    if [ -d "$staging/db" ]; then
        cp -a "$staging/db/." "$tagDir/paramDatabase/" 2>/dev/null || true
    fi

    mkdir -p "$SUITE_ROOT/jobs/$expectedJob"
    cp -a "$marker" "$SUITE_ROOT/jobs/$expectedJob/PULL_COMPLETE" 2>/dev/null || true
    [ -f "$staging/job.env" ] && \
        cp -a "$staging/job.env" "$SUITE_ROOT/jobs/$expectedJob/" 2>/dev/null || true

    rm -rf "$staging"
    distributed_remove_job "$expectedNode" "$expectedJobRoot"
    return 0
}

distributed_pull_failure() {
    local expectedNode=$1
    local expectedJobRoot=$2
    local expectedTag=$3
    local expectedCase=$4
    local expectedJob=$5
    local staging="$SUITE_ROOT/pull/$expectedJob"
    local tagDir="$CASE_DIR/tags/$expectedTag"
    local markerRc=1 markerReason="worker failed" markerNode=$expectedNode
    local suiteId jobId tag caseName node transport state exitCode reason
    local archivePath startTime endTime elapsedTime

    rm -rf "$staging"
    mkdir -p "$staging/logs" "$staging/archive" || return 1

    if [ "${DIST_NODE_TRANSPORT[$expectedNode]}" == "local" ]; then
        [ -f "$expectedJobRoot/case/parametricStatus/${expectedCase}.status" ] && \
            cp -a "$expectedJobRoot/case/parametricStatus/${expectedCase}.status" "$staging/status" || true
        [ -d "$expectedJobRoot/case/parametricLogs" ] && \
            cp -a "$expectedJobRoot/case/parametricLogs/." "$staging/logs/" || true
        [ -f "$expectedJobRoot/FAILED" ] && \
            cp -a "$expectedJobRoot/FAILED" "$staging/FAILED" || true
        [ -d "$expectedJobRoot/case/parametricStudy/$expectedCase" ] && \
            cp -a "$expectedJobRoot/case/parametricStudy/$expectedCase/." "$staging/archive/" || true
    else
        distributed_copy_remote_file "$expectedNode" \
            "$expectedJobRoot/case/parametricStatus/${expectedCase}.status" "$staging/status" 2>/dev/null || true
        distributed_copy_remote_dir "$expectedNode" \
            "$expectedJobRoot/case/parametricLogs" "$staging/logs" 2>/dev/null || true
        distributed_copy_remote_file "$expectedNode" \
            "$expectedJobRoot/FAILED" "$staging/FAILED" 2>/dev/null || true
        # A failed case is archived like a finished one; bring it back so the
        # solver output can be inspected exactly as for a local failure.
        if distributed_remote_dir_exists "$expectedNode" \
            "$expectedJobRoot/case/parametricStudy/$expectedCase"; then
            distributed_copy_remote_dir "$expectedNode" \
                "$expectedJobRoot/case/parametricStudy/$expectedCase" "$staging/archive" 2>/dev/null || true
        fi
    fi

    if [ -f "$staging/FAILED" ]; then
        # shellcheck disable=SC1090
        . "$staging/FAILED"
        markerRc=${exitCode:-1}
        markerReason=${reason:-worker failed}
        markerNode=${node:-$expectedNode}
    fi

    mkdir -p "$tagDir/parametricStatus" "$tagDir/parametricLogs" \
             "$tagDir/paramDatabase" "$SUITE_ROOT/jobs/$expectedJob"

    if [ -n "$(find "$staging/archive" -mindepth 1 -print -quit 2>/dev/null)" ]; then
        mkdir -p "$tagDir/parametricStudy"
        rm -rf "$tagDir/parametricStudy/$expectedCase"
        mv "$staging/archive" "$tagDir/parametricStudy/$expectedCase" 2>/dev/null || true
    fi

    if [ -f "$staging/status" ]; then
        cp -a "$staging/status" "$tagDir/parametricStatus/${expectedCase}.status" || true
    else
        PARAMETRIC_STATUS_DIR="$tagDir/parametricStatus" \
            status_set "$expectedCase" FAILED "" "" "" "$markerRc" "$markerReason" \
                "$markerNode"
    fi

    if [ -d "$staging/logs" ]; then
        cp -a "$staging/logs/." "$tagDir/parametricLogs/" 2>/dev/null || true
    fi
    [ -f "$staging/FAILED" ] && \
        cp -a "$staging/FAILED" "$SUITE_ROOT/jobs/$expectedJob/" 2>/dev/null || true

    rm -rf "$staging"
    return 0
}

distributed_remove_job() {
    local node=$1
    local jobRoot=$2

    if [ "${DIST_NODE_TRANSPORT[$node]}" == "local" ]; then
        rm -rf "$jobRoot"
    else
        distributed_force_rm "$node" "$jobRoot" \
            "${DIST_NODE_SOURCE[$node]:-}" "${DIST_NODE_MOUNT[$node]:-}" \
            >/dev/null 2>&1 || true
    fi
}

distributed_pick_node() {
    local tag=$1
    local processors=$2
    local node best="" bestScore=0 bestRank=0 score safe
    local allowed="__ALL__" pass
    local -a first=()
    local -a second=()
    local -a candidates=()

    DIST_PICKED_NODE=""
    DIST_PICKED_OVERFLOW=0

    if [ "${SUITE_AFFINITY_ENABLED:-0}" -eq 1 ]; then
        allowed=${SUITE_TAG_ALLOWED[$tag]:-__ALL__}
    fi

    if [ "$allowed" == "__ALL__" ]; then
        first=("${DIST_RANK_ORDER[@]}")
    else
        read -r -a first <<< "$allowed"
        for node in "${DIST_RANK_ORDER[@]}"; do
            case " $allowed " in
                *" $node "*) ;;
                *) second+=("$node") ;;
            esac
        done
    fi

    for pass in 1 2; do
        if [ "$pass" -eq 2 ]; then
            [ "${SUITE_AFFINITY_ENABLED:-0}" -eq 1 ] || break
            [ "${SUITE_AFFINITY_FALLBACK:-1}" -eq 1 ] || break
            [ ${#second[@]} -gt 0 ] || break
        fi

        if [ "$pass" -eq 1 ]; then
            candidates=("${first[@]}")
        else
            candidates=("${second[@]}")
        fi
        [ ${#candidates[@]} -gt 0 ] || continue

        best=""
        bestScore=0
        bestRank=0

        for node in "${candidates[@]}"; do
            [ "${DIST_NODE_ONLINE[$node]:-0}" -eq 1 ] || continue
            distributed_node_has_capacity "$node" "$processors" || continue

            safe=${DIST_NODE_SAFE_RANKS[$node]:-1}
            [ "$safe" -lt 1 ] && safe=1
            score=$(( ${DIST_NODE_ACTIVE_RANKS[$node]:-0} * 1000 / safe ))

            if [ -z "$best" ] || [ "$score" -lt "$bestScore" ] || \
               { [ "$score" -eq "$bestScore" ] && [ "${DIST_NODE_RANK[$node]}" -lt "$bestRank" ]; }; then
                best=$node
                bestScore=$score
                bestRank=${DIST_NODE_RANK[$node]}
            fi
        done

        if [ -n "$best" ]; then
            DIST_PICKED_NODE=$best
            [ "$pass" -eq 2 ] && DIST_PICKED_OVERFLOW=1
            return 0
        fi
    done

    return 1
}

distributed_mark_failed() {
    local tag=$1
    local caseName=$2
    local node=$3
    local reason=$4
    local values=$5

    local start end elapsed
    PARAMETRIC_STATUS_DIR="$CASE_DIR/tags/$tag/parametricStatus" \
        status_load "$caseName"
    start=${ST_START:-$(date +%s)}
    end=$(date +%s)
    elapsed=$((end - start))
    PARAMETRIC_STATUS_DIR="$CASE_DIR/tags/$tag/parametricStatus" \
        status_set "$caseName" FAILED "$start" "$end" "$elapsed" "1" \
            "$reason" "$node"
    SUITE_CASE_NODE["$tag|$caseName"]=$node
    suite_report_case_result "$tag" "$caseName"
    suite_update_tag_status "$tag" >/dev/null 2>&1 || true
}

distributed_run_queue() {
    local total=${#SUITE_Q_TAG[@]}
    local i j idx
    local activeTotal=0 pendingCount=$total
    local node tag caseName values jobId job status details p overflow
    local launchedAny anyOnline hasSpare completedAny maxParallel minP safe
    local -a pending=()

    if [ "$DIST_ENABLED" -ne 1 ]; then
        return 1
    fi

    DIST_ACTIVE=()
    DIST_JOB_NODE=()
    DIST_JOB_TAG=()
    DIST_JOB_CASE=()
    DIST_JOB_VALUES=()
    DIST_JOB_ROOT=()
    DIST_JOB_PROCESSORS=()

    for ((i=0;i<total;i++)); do
        pending[i]=1
    done

    local useLegacy pick
    nodestop_reset
    sched_begin

    if [ "${MODE:-}" == "--delete" ]; then
        distributed_cleanup_remote all
    fi
    [ "${SUITE_INTERRUPTED:-0}" -eq 1 ] && return 130

    distributed_sync_all || return 1
    [ "${SUITE_INTERRUPTED:-0}" -eq 1 ] && return 130

    if [ "$DIST_RUNTIME" == "container" ]; then
        if ! distributed_start_containers; then
            distributed_stop_containers
            return 1
        fi
        [ "${SUITE_INTERRUPTED:-0}" -eq 1 ] && return 130

        if ! distributed_compile_containers; then
            ui_error "Worker container compilation failed"
            distributed_stop_containers
            return 1
        fi
        [ "${SUITE_INTERRUPTED:-0}" -eq 1 ] && return 130
    fi

    maxParallel=${DIST_MAX_PARALLEL:-$total}
    [ "$maxParallel" -lt 1 ] && maxParallel=$total
    minP=${SUITE_MIN_PROCESSORS:-1}
    [ "$minP" -lt 1 ] && minP=1

    while [ "$pendingCount" -gt 0 ] || [ "$activeTotal" -gt 0 ]; do
        if [ "${SUITE_INTERRUPTED:-0}" -eq 1 ]; then
            break
        fi

        launchedAny=0
        completedAny=0
        nodestop_refresh

        while [ "$activeTotal" -lt "$maxParallel" ] && [ "$pendingCount" -gt 0 ] && \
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
                    DIST_PICKED_NODE=$SCHED_PICK_NODE
                    DIST_PICKED_OVERFLOW=$SCHED_PICK_OVER
                elif [ "$activeTotal" -eq 0 ] && [ "${SCHED_HOLDING:-0}" -eq 0 ]; then
                    # nothing running and nothing chosen: never stall, use the plain order
                    useLegacy=1
                fi
            fi
            if [ "$useLegacy" -eq 1 ]; then
                for ((j=0;j<total;j++)); do
                    [ "${pending[$j]:-0}" -eq 1 ] || continue
                    tag=${SUITE_Q_TAG[$j]}
                    p=$(suite_tag_processors_of "$tag")
                    if distributed_pick_node "$tag" "$p"; then
                        idx=$j
                        break
                    fi
                done
            fi
            [ "$idx" -lt 0 ] && break

            tag=${SUITE_Q_TAG[$idx]}
            caseName=${SUITE_Q_CASE[$idx]}
            values=${SUITE_Q_VALUES[$idx]}
            p=$(suite_tag_processors_of "$tag")
            node=$DIST_PICKED_NODE
            jobId="${DIST_SUITE_ID}-${caseName}"

            overflow=""
            [ "${DIST_PICKED_OVERFLOW:-0}" -eq 1 ] && overflow=" (overflow)"

            if distributed_launch_with_retry "$node" "$tag" "$caseName" "$values" "$jobId"; then
                DIST_ACTIVE[$jobId]=1
                DIST_JOB_NODE[$jobId]=$node
                DIST_JOB_TAG[$jobId]=$tag
                DIST_JOB_CASE[$jobId]=$caseName
                DIST_JOB_VALUES[$jobId]=$values
                DIST_JOB_ROOT[$jobId]=$JOB_ROOT
                DIST_JOB_PROCESSORS[$jobId]=$p
                DIST_NODE_ACTIVE[$node]=$(( ${DIST_NODE_ACTIVE[$node]:-0} + 1 ))
                DIST_NODE_ACTIVE_RANKS[$node]=$(( ${DIST_NODE_ACTIVE_RANKS[$node]:-0} + p ))
                activeTotal=$((activeTotal + 1))

                pending[$idx]=0
                pendingCount=$((pendingCount - 1))
                SUITE_CASE_NODE["$tag|$caseName"]=$node
                distributed_register_job "$tag" "$caseName" "$node" "$JOB_ROOT"

                PARAMETRIC_STATUS_DIR="$CASE_DIR/tags/$tag/parametricStatus" \
                    status_set "$caseName" RUNNING "$(date +%s)" "" "" "" "" "$node"

                details=$(suite_case_parameters "$tag" "$values")
                read -r runCount queueCount <<< "$(suite_state_counts)"
                SCHED_EST_TEXT=""
                [ "$SCHED_ACTIVE" -eq 1 ] && sched_note_launch "$idx" "$node"
                lt_launch "$tag" "$caseName" "$node" "$p"
                ui_info "Launching $tag/$caseName on $node${overflow}${details:+  ($details)}  ($p ranks)  [running $runCount, queued $queueCount]${SCHED_EST_TEXT:+  est $SCHED_EST_TEXT}"
                launchedAny=1
                continue
            fi

            DIST_NODE_ONLINE[$node]=0
            sched_mark_dirty
            ui_warn "Node $node failed to accept $tag/$caseName"

            anyOnline=0
            for node in "${DIST_RANK_ORDER[@]}"; do
                [ "${DIST_NODE_ONLINE[$node]:-0}" -eq 1 ] && anyOnline=1
            done
            [ "$anyOnline" -eq 0 ] && break
        done

        for job in "${!DIST_ACTIVE[@]}"; do
            node=${DIST_JOB_NODE[$job]}
            tag=${DIST_JOB_TAG[$job]}
            caseName=${DIST_JOB_CASE[$job]}
            values=${DIST_JOB_VALUES[$job]}
            status=$(distributed_job_status "$node" "${DIST_JOB_ROOT[$job]}" "$caseName")

            case "$status" in
                complete)
                    if distributed_pull_success "$node" "${DIST_JOB_ROOT[$job]}" \
                        "$tag" "$caseName" "$job"; then
                        suite_report_case_result "$tag" "$caseName"
                        suite_update_tag_status "$tag" >/dev/null 2>&1 || true
                    else
                        distributed_mark_failed "$tag" "$caseName" "$node" \
                            "result pull failed" "$values"
                    fi
                    completedAny=1
                    unset 'DIST_ACTIVE[$job]'
                    distributed_unregister_job "$tag" "$caseName"
                    activeTotal=$((activeTotal - 1))
                    DIST_NODE_ACTIVE[$node]=$(( ${DIST_NODE_ACTIVE[$node]:-1} - 1 ))
                    DIST_NODE_ACTIVE_RANKS[$node]=$(( ${DIST_NODE_ACTIVE_RANKS[$node]:-0} - ${DIST_JOB_PROCESSORS[$job]:-0} ))
                    unset 'DIST_JOB_PROCESSORS[$job]'
                    ;;
                failed)
                    distributed_pull_failure "$node" "${DIST_JOB_ROOT[$job]}" \
                        "$tag" "$caseName" "$job"
                    suite_report_case_result "$tag" "$caseName"
                    suite_update_tag_status "$tag" >/dev/null 2>&1 || true
                    completedAny=1
                    unset 'DIST_ACTIVE[$job]'
                    distributed_unregister_job "$tag" "$caseName"
                    activeTotal=$((activeTotal - 1))
                    DIST_NODE_ACTIVE[$node]=$(( ${DIST_NODE_ACTIVE[$node]:-1} - 1 ))
                    DIST_NODE_ACTIVE_RANKS[$node]=$(( ${DIST_NODE_ACTIVE_RANKS[$node]:-0} - ${DIST_JOB_PROCESSORS[$job]:-0} ))
                    unset 'DIST_JOB_PROCESSORS[$job]'
                    ;;
                unreachable)
                    DIST_NODE_ONLINE[$node]=0
                    sched_mark_dirty
                    distributed_mark_failed "$tag" "$caseName" "$node" \
                        "node unreachable" "$values"
                    completedAny=1
                    unset 'DIST_ACTIVE[$job]'
                    distributed_unregister_job "$tag" "$caseName"
                    activeTotal=$((activeTotal - 1))
                    DIST_NODE_ACTIVE[$node]=$(( ${DIST_NODE_ACTIVE[$node]:-1} - 1 ))
                    DIST_NODE_ACTIVE_RANKS[$node]=$(( ${DIST_NODE_ACTIVE_RANKS[$node]:-0} - ${DIST_JOB_PROCESSORS[$job]:-0} ))
                    unset 'DIST_JOB_PROCESSORS[$job]'
                    ;;
                missing)
                    distributed_pull_failure "$node" "${DIST_JOB_ROOT[$job]}" \
                        "$tag" "$caseName" "$job"
                    distributed_mark_failed "$tag" "$caseName" "$node" \
                        "worker exited without PULL_COMPLETE" "$values"
                    completedAny=1
                    unset 'DIST_ACTIVE[$job]'
                    distributed_unregister_job "$tag" "$caseName"
                    activeTotal=$((activeTotal - 1))
                    DIST_NODE_ACTIVE[$node]=$(( ${DIST_NODE_ACTIVE[$node]:-1} - 1 ))
                    DIST_NODE_ACTIVE_RANKS[$node]=$(( ${DIST_NODE_ACTIVE_RANKS[$node]:-0} - ${DIST_JOB_PROCESSORS[$job]:-0} ))
                    unset 'DIST_JOB_PROCESSORS[$job]'
                    ;;
            esac
        done

        [ "$completedAny" -eq 1 ] && sched_mark_dirty

        if [ "$launchedAny" -eq 0 ] && [ "$pendingCount" -gt 0 ] && [ "$completedAny" -eq 0 ]; then
            anyOnline=0
            hasSpare=0
            for node in "${DIST_RANK_ORDER[@]}"; do
                [ "${DIST_NODE_ONLINE[$node]:-0}" -eq 1 ] || continue
                anyOnline=1
                safe=${DIST_NODE_SAFE_RANKS[$node]:-0}
                [ "$safe" -lt 1 ] && safe=1
                if [ $(( ${DIST_NODE_ACTIVE_RANKS[$node]:-0} + minP )) -le "$safe" ]; then
                    hasSpare=1
                fi
            done

            if [ "$anyOnline" -eq 0 ]; then
                for ((j=0;j<total;j++)); do
                    [ "${pending[$j]:-0}" -eq 1 ] || continue
                    distributed_mark_failed "${SUITE_Q_TAG[$j]}" "${SUITE_Q_CASE[$j]}" \
                        "-" "no online node accepted the job" "${SUITE_Q_VALUES[$j]}"
                done
                pendingCount=0
                break
            fi

            if nodestop_all_stopped; then
                local nowS
                nowS=$(date +%s)
                if [ $((nowS - ${DIST_LAST_STOPPED_MSG:-0})) -ge 60 ]; then
                    DIST_LAST_STOPPED_MSG=$nowS
                    ui_info "Every node is stopped; waiting for  allParametric --start-node <node>"
                fi
            fi

            # Only surface this when the suite itself has nothing running.
            # During normal saturation the [running n, queued m] counters are
            # enough; a stall with zero active cases means external load or a
            # second job/suite is using the nodes.
            if [ "${DIST_CAPACITY_REPORT:-1}" -eq 1 ] && [ "$activeTotal" -eq 0 ] && \
               [ "$hasSpare" -eq 1 ]; then
                for ((j=0;j<total;j++)); do
                    [ "${pending[$j]:-0}" -eq 1 ] || continue
                    p=$(suite_tag_processors_of "${SUITE_Q_TAG[$j]}")
                    break
                done
                distributed_report_capacity_wait "$p" 1
            fi
        fi

        if [ "$pendingCount" -gt 0 ] || [ "$activeTotal" -gt 0 ]; then
            sleep 1 9>&-
        fi
    done

    # Stopped by the user: leave the jobs and their remote work areas alone.
    # suite_handle_interrupt stops them, copies the partial files back, and only
    # then removes the remote folders.  Cleaning up here would delete the files
    # before they could be recovered.
    if [ "${SUITE_INTERRUPTED:-0}" -eq 1 ]; then
        return 130
    fi

    nodestop_reset
    suite_report_finished_cases

    local t
    for t in "${SUITE_TAGS[@]}"; do
        suite_update_tag_status "$t" >/dev/null 2>&1 || true
    done

    rmdir "$SUITE_ROOT/jobs/$DIST_SUITE_ID" 2>/dev/null || true
    rmdir "$SUITE_ROOT/pull" 2>/dev/null || true

    if [ "$DIST_RUNTIME" == "container" ]; then
        local failures=0 idx2 caseState
        for ((idx2=0;idx2<total;idx2++)); do
            caseState=$(suite_case_state "${SUITE_Q_TAG[$idx2]}" "${SUITE_Q_CASE[$idx2]}")
            [ "$caseState" == "FAILED" ] && failures=$((failures + 1))
        done

        if [ "$failures" -eq 0 ] || [ "$DIST_CONTAINER_KEEP_ON_FAILURE" -eq 0 ]; then
            distributed_cleanup_remote all
        else
            ui_warn "Keeping worker containers after failure for debugging"
            # A later run of this case directory (-r) owns these containers and
            # removes them once it finishes cleanly.
            printf '%s\n' "$DIST_SUITE_ID" >> "$SUITE_ROOT/kept.suites" 2>/dev/null || true
            for node in "${DIST_RANK_ORDER[@]}"; do
                [ "${DIST_NODE_TRANSPORT[$node]}" == "ssh" ] || continue
                [ -n "${DIST_NODE_CONTAINER[$node]:-}" ] && \
                    ui_kv "Container $node" "${DIST_NODE_CONTAINER[$node]}"
            done
        fi
    else
        distributed_cleanup_remote all
    fi

    return 0
}

distributed_running_worker_names() {
    local node=$1
    [ "${DIST_RUNTIME:-openfoam}" == "container" ] || return 0
    ssh -o BatchMode=yes -o ConnectTimeout=10 "$node" \
        "docker ps --format '{{.Names}}' --filter 'name=$DIST_CONTAINER_PREFIX-'" \
        </dev/null 2>/dev/null || true
}

# Worker containers on this node that do not belong to the current suite.
distributed_foreign_workers() {
    local node=$1
    local names

    names=$(distributed_running_worker_names "$node")
    [ -n "$names" ] || return 0
    [ -n "${DIST_SUITE_ID:-}" ] || return 0
    local own kept
    own=$(distributed_own_suites)
    for kept in $own; do
        names=$(printf '%s\n' "$names" | grep -v -- "-${kept}-" || true)
    done
    printf '%s\n' "$names" | grep -v '^$' || true
}

# Suite ids that belong to this case directory: the current suite and the ones
# whose worker containers were kept after a failure.
distributed_own_suites() {
    local ids="${DIST_SUITE_ID:-}"
    if [ -f "$SUITE_ROOT/kept.suites" ]; then
        ids="$ids $(tr '\n' ' ' < "$SUITE_ROOT/kept.suites")"
    fi
    printf '%s' "$ids"
}

distributed_force_rm() {
    local node=$1
    local path=$2
    local source=${3:-}
    local mount=${4:-}
    local containerPath=""
    local running=""

    [ -n "$path" ] || return 0

    # Fast path: the shared group plus worker umask 0002 normally makes the
    # whole tree deletable by the SSH user.
    if distributed_ssh "$node" "rm -rf '$path'" </dev/null >/dev/null 2>&1; then
        return 0
    fi

    # In container mode the solver may have created directories before the
    # umask fix, or with a restrictive mode.  Container root can always
    # remove the mounted tree, so use the running worker or a helper.
    if [ "$DIST_RUNTIME" != "container" ] || [ -z "$source" ] || [ -z "$mount" ]; then
        return 1
    fi
    if [[ "$path" != "$source"/* ]]; then
        return 1
    fi
    containerPath="$mount/${path#"$source"/}"

    running=$(distributed_ssh "$node" \
        "docker ps -q --filter 'name=$DIST_CONTAINER_PREFIX-'" </dev/null 2>/dev/null | sed -n '1p')
    if [ -n "$running" ]; then
        distributed_ssh "$node" \
            "docker exec -u 0 '$running' rm -rf '$containerPath'" </dev/null >/dev/null 2>&1 || true
        if distributed_ssh "$node" "test ! -e '$path'" </dev/null >/dev/null 2>&1; then
            return 0
        fi
    fi

    if [ -n "$DIST_CONTAINER_IMAGE" ]; then
        distributed_ssh "$node" "docker run --rm --entrypoint /bin/sh -u 0 --mount type=bind,src='$source',target='$mount' '$DIST_CONTAINER_IMAGE' -c \"rm -rf '$containerPath'\"" </dev/null >/dev/null 2>&1 || true
    fi

    distributed_ssh "$node" "test ! -e '$path'" </dev/null >/dev/null 2>&1
}

distributed_cleanup_remote() {
    local scope=$1
    shift
    local -a cleanTags=("$@")
    local file line name transport rank cores temp envScript rest
    local home tag source mount ids output dir foreign cname foreignSuite sharedTemp filter

    distributed_enabled || return 0
    distributed_load_runtime_config || return 0

    file=$(distributed_nodes_file)
    [ -f "$file" ] || return 0

    while IFS= read -r line <&3 || [ -n "$line" ]; do
        line=${line%%#*}
        read -r name transport rank cores temp envScript rest <<< "$line"
        [ -z "${name:-}" ] && continue
        [ "${transport:-}" == "ssh" ] || continue

        source=""
        mount=""
        if [ "$DIST_RUNTIME" == "container" ]; then
            home=$(ssh -o BatchMode=yes -o ConnectTimeout=10 "$name" \
                'printf "%s" "$HOME"' </dev/null 2>/dev/null) || {
                ui_warn "Node $name: cannot resolve temp root for cleanup"
                continue
            }
            source=$DIST_CONTAINER_SOURCE
            [ "$source" == "auto" ] && source="$home/AM24D038/DAFoam"
            mount=$DIST_CONTAINER_MOUNT
            [ "${temp:-}" == "auto" ] && temp="$source/parametricStudy/.parametricWork"
        elif [ "${temp:-}" == "auto" ]; then
            home=$(ssh -o BatchMode=yes -o ConnectTimeout=10 "$name" \
                'printf "%s" "$HOME"' </dev/null 2>/dev/null) || {
                ui_warn "Node $name: cannot resolve temp root for cleanup"
                continue
            }
            temp="$home/.parametricStudy"
        fi

        if [ "$scope" == "all" ]; then
            # A node can run more than one suite.  Never delete another
            # suite's jobs, bases, engine, or containers.
            foreign=""
            sharedTemp=0
            if [ "$DIST_RUNTIME" == "container" ] && [ -n "${DIST_SUITE_ID:-}" ]; then
                foreign=$(distributed_foreign_workers "$name")
                for cname in $foreign; do
                    foreignSuite=${cname#"$DIST_CONTAINER_PREFIX"-}
                    foreignSuite=${foreignSuite%-*}
                    [ -n "$foreignSuite" ] || continue
                    if ssh -o BatchMode=yes -o ConnectTimeout=10 "$name" \
                        "test -d '$temp/jobs/$foreignSuite'" </dev/null >/dev/null 2>&1; then
                        sharedTemp=1
                        break
                    fi
                done
            fi

            if [ "$sharedTemp" -eq 1 ]; then
                ui_warn "Node $name: another suite is using $temp; keeping it in place"
                distributed_force_rm "$name" "$temp/jobs/$DIST_SUITE_ID" \
                    "$source" "$mount" || true
            else
                # Delete the tree before removing the worker containers so
                # container-owned directories can be removed as root if the
                # SSH user lacks permission.
                distributed_force_rm "$name" "$temp" "$source" "$mount" || true
            fi

            if [ "$DIST_RUNTIME" == "container" ]; then
                local filter="name=$DIST_CONTAINER_PREFIX-" ownId
                if [ -n "$foreign" ]; then
                    # Other suites are running here; only remove our own
                    # (the current suite and ones kept after a failure).
                    filter=""
                    for ownId in $(distributed_own_suites); do
                        filter="$filter --filter name=$DIST_CONTAINER_PREFIX-$ownId-"
                    done
                    filter=${filter# --filter }
                fi
                if ! ids=$(ssh -o BatchMode=yes -o ConnectTimeout=10 "$name" \
                    "docker ps -aq --filter $filter" </dev/null 2>&1); then
                    ui_warn "Node $name: container lookup failed: $ids"
                else
                    # Docker prints one ID per line.  Collapse them onto a
                    # single line, otherwise the remote shell treats the
                    # second and later IDs as commands and leaves those
                    # containers running.
                    ids=$(printf '%s' "$ids" | tr -s '[:space:]' ' ' | sed 's/^ *//; s/ *$//')
                    if [ -n "$ids" ]; then
                        if ! output=$(ssh -o BatchMode=yes -o ConnectTimeout=10 "$name" \
                            "docker rm -f $ids" </dev/null 2>&1); then
                            ui_warn "Node $name: container cleanup failed: $output"
                        fi
                        ids=$(ssh -o BatchMode=yes -o ConnectTimeout=10 "$name" \
                            "docker ps -aq --filter $filter" </dev/null 2>/dev/null || true)
                        ids=$(printf '%s' "$ids" | tr -d '[:space:]')
                        if [ -n "$ids" ]; then
                            ui_warn "Node $name: worker containers still present after cleanup"
                        fi
                    fi
                fi
            fi

            if [ "$sharedTemp" -eq 0 ]; then
                # Verify the temp tree is really gone; retry once through a
                # helper container now that the workers have been removed.
                if ! ssh -o BatchMode=yes -o ConnectTimeout=10 "$name" \
                    "test ! -e '$temp'" </dev/null >/dev/null 2>&1; then
                    distributed_force_rm "$name" "$temp" "$source" "$mount" || true
                fi
                if ! ssh -o BatchMode=yes -o ConnectTimeout=10 "$name" \
                    "test ! -e '$temp'" </dev/null >/dev/null 2>&1; then
                    ui_warn "Node $name: remote cleanup failed: $temp still exists"
                fi
            fi
        else
            for tag in "${cleanTags[@]}"; do
                while IFS= read -r dir; do
                    [ -n "$dir" ] || continue
                    distributed_force_rm "$name" "$dir" "$source" "$mount" || \
                        ui_warn "Node $name: remote cleanup failed for tag $tag: $dir"
                done < <(ssh -o BatchMode=yes -o ConnectTimeout=10 "$name" \
                    "ls -d '$temp/jobs'/*/'$tag' 2>/dev/null" </dev/null || true)
                distributed_force_rm "$name" "$temp/bases/$tag" "$source" "$mount" || \
                    ui_warn "Node $name: remote cleanup failed for tag $tag"
            done
        fi
    done 3< "$file"

    [ "$scope" == "all" ] && rm -f "$SUITE_ROOT/kept.suites" 2>/dev/null
    return 0
}

# --------------------------------------------------
# Worker side
# --------------------------------------------------

distributed_worker_write_marker() {
    local marker=$1
    local state=$2
    local rc=$3
    local reason=$4
    local caseName=$5
    local tag=$6
    local node=$7
    local transport=$8
    local archive=$9
    local start=${10:-}
    local end=${11:-}
    local elapsed=${12:-}
    local jobRoot
    local tmp

    jobRoot=$(dirname "$marker")
    tmp="${marker}.tmp.$$"

    {
        printf 'suiteId=%q\n' "$DIST_SUITE_ID"
        printf 'jobId=%q\n' "${PARAMETRIC_JOB_ID:-}"
        printf 'tag=%q\n' "$tag"
        printf 'caseName=%q\n' "$caseName"
        printf 'node=%q\n' "$node"
        printf 'transport=%q\n' "$transport"
        printf 'state=%q\n' "$state"
        printf 'exitCode=%q\n' "$rc"
        printf 'reason=%q\n' "${reason//$'\n'/ }"
        printf 'archivePath=%q\n' "$archive"
        printf 'startTime=%q\n' "$start"
        printf 'endTime=%q\n' "$end"
        printf 'elapsedTime=%q\n' "$elapsed"
        printf 'peakMemKB=%q\n' "${PARAMETRIC_PEAK_KB:-}"
    } > "$tmp" && mv "$tmp" "$marker"
}

# Largest total resident memory (KB) of the worker and everything it started,
# sampled every few seconds; the maximum is kept in the file.  Advisory only.
distributed_peak_sampler() {
    local root=$1 out=$2 max=0 cur
    command -v ps >/dev/null 2>&1 || return 0
    while kill -0 "$root" 2>/dev/null; do
        cur=$(ps -e -o pid=,ppid=,rss= 2>/dev/null | awk -v root="$root" '
            { par[$1] = $2; rss[$1] = $3; n++; id[n] = $1 }
            END {
                mark[root] = 1; changed = 1
                while (changed) {
                    changed = 0
                    for (i = 1; i <= n; i++) if (!(id[i] in mark) && (par[id[i]] in mark)) { mark[id[i]] = 1; changed = 1 }
                }
                for (i = 1; i <= n; i++) if (id[i] in mark) sum += rss[id[i]]
                print sum + 0
            }')
        if [[ "$cur" =~ ^[0-9]+$ ]] && [ "$cur" -gt "$max" ]; then
            max=$cur
            printf '%s\n' "$max" > "$out"
        fi
        sleep 5
    done
}

distributed_worker_run() {
    local jobFile=${PARAMETRIC_JOB_FILE:-}
    local jobRoot caseName values tag nodeName transport jobId
    local rc=0 reason start end elapsed
    local archiveDir
    local SUITE_ID JOB_ID TAG CASE_NAME CASE_VALUES NODE_NAME TRANSPORT

    if [ -z "$jobFile" ] || [ ! -f "$jobFile" ]; then
        ui_error "Worker job file not found: $jobFile"
        return 1
    fi

    # shellcheck disable=SC1090
    . "$jobFile"

    caseName=${CASE_NAME:-}
    values=${CASE_VALUES:-}
    tag=${TAG:-untagged}
    nodeName=${NODE_NAME:-local}
    transport=${TRANSPORT:-local}
    jobId=${JOB_ID:-}
    DIST_SUITE_ID=${SUITE_ID:-${DIST_SUITE_ID:-}}
    jobRoot=$(dirname "$jobFile")

    if [ -z "$caseName" ] || [ -z "$jobId" ] || [ -z "$DIST_SUITE_ID" ]; then
        ui_error "Worker job file is incomplete: $jobFile"
        return 1
    fi

    export PARAMETRIC_TAG="$tag"
    export PARAMETRIC_NODE_ALIAS="$nodeName"
    export PARAMETRIC_TRANSPORT="$transport"
    export PARAMETRIC_SUITE_ID="$DIST_SUITE_ID"
    export PARAMETRIC_JOB_ID="$jobId"

    PARAMETRIC_STUDY_DIR="$CASE_DIR/parametricStudy"
    PARAMETRIC_WORK_DIR="$CASE_DIR/parametricWork"
    PARAMETRIC_LOG_DIR="$CASE_DIR/parametricLogs"
    PARAMETRIC_STATUS_DIR="$CASE_DIR/parametricStatus"

    mkdir -p "$PARAMETRIC_STUDY_DIR" "$PARAMETRIC_WORK_DIR" \
             "$PARAMETRIC_LOG_DIR" "$PARAMETRIC_STATUS_DIR" || return 1

    load_config >/dev/null 2>&1 || {
        ui_error "Worker configuration failed for $tag/$caseName"
        distributed_worker_write_marker "$jobRoot/FAILED" "FAILED" 1 \
            "configuration failed" "$caseName" "$tag" "$nodeName" "$transport" ""
        return 1
    }

    local sampler=""
    rm -f "$jobRoot/peakmem.kb"
    distributed_peak_sampler "$$" "$jobRoot/peakmem.kb" >/dev/null 2>&1 &
    sampler=$!

    run_case "$caseName" "$values" > "$PARAMETRIC_LOG_DIR/worker.${caseName}.log" 2>&1
    rc=$?

    kill "$sampler" 2>/dev/null
    wait "$sampler" 2>/dev/null
    PARAMETRIC_PEAK_KB=$(cat "$jobRoot/peakmem.kb" 2>/dev/null)
    [[ "$PARAMETRIC_PEAK_KB" =~ ^[0-9]+$ ]] || PARAMETRIC_PEAK_KB=""
    export PARAMETRIC_PEAK_KB

    PARAMETRIC_STATUS_DIR="$PARAMETRIC_STATUS_DIR" status_load "$caseName"
    start=$ST_START
    end=$ST_END
    elapsed=$ST_ELAPSED
    reason=$ST_REASON
    archiveDir="$PARAMETRIC_STUDY_DIR/$caseName"

    if [ "$rc" -eq 0 ] && [ -d "$archiveDir" ]; then
        distributed_worker_write_marker "$jobRoot/PULL_COMPLETE" "DONE" 0 "" \
            "$caseName" "$tag" "$nodeName" "$transport" "$archiveDir" \
            "$start" "$end" "$elapsed"
    else
        [ "$rc" -eq 0 ] && rc=1
        [ -z "$reason" ] && reason="worker failed with exit code $rc"
        [ ! -d "$archiveDir" ] && [ "$rc" -eq 1 ] && \
            reason="case archive was not created"
        distributed_worker_write_marker "$jobRoot/FAILED" "FAILED" "$rc" "$reason" \
            "$caseName" "$tag" "$nodeName" "$transport" "$archiveDir" \
            "$start" "$end" "$elapsed"
    fi

    return "$rc"
}

# True when a directory exists on the node (local transport: on this host).
distributed_remote_dir_exists() {
    local node=$1
    local dir=$2

    if [ "${DIST_NODE_TRANSPORT[$node]}" == "local" ]; then
        [ -d "$dir" ]
    else
        distributed_ssh "$node" "test -d '$dir'" </dev/null >/dev/null 2>&1
    fi
}

# Bring the files of a job that never finished back to the master.
#
# The case workspace (time directories, processor folders, logs) is copied to
#   tags/<tag>/parametricWork/<case>
# which is where a locally stopped case also leaves its files, so the same
# inspection and resume workflow applies to local and remote cases.
distributed_recover_partial() {
    local node=$1
    local jobRoot=$2
    local tag=$3
    local caseName=$4
    local tagDir="$CASE_DIR/tags/$tag"
    local workSrc="$jobRoot/case/parametricWork/$caseName"
    local dest="$tagDir/parametricWork/$caseName"
    local recovered=0 size=""

    mkdir -p "$tagDir/parametricWork" "$tagDir/parametricLogs" 2>/dev/null || return 1

    ui_info "Recovering $tag/$caseName from $node (press Ctrl-C again to skip)"

    if distributed_remote_dir_exists "$node" "$workSrc"; then
        rm -rf "$dest"
        if [ "${DIST_NODE_TRANSPORT[$node]}" == "local" ]; then
            cp -a "$workSrc" "$dest" && recovered=1
        else
            distributed_copy_remote_dir "$node" "$workSrc" "$dest" && recovered=1
        fi
    fi

    # Logs of this job (solver output, worker log) next to the other logs.
    if [ "${DIST_NODE_TRANSPORT[$node]}" == "local" ]; then
        [ -d "$jobRoot/case/parametricLogs" ] && \
            cp -a "$jobRoot/case/parametricLogs/." "$tagDir/parametricLogs/" 2>/dev/null
        [ -f "$jobRoot/worker.log" ] && \
            cp -a "$jobRoot/worker.log" "$tagDir/parametricLogs/engine.${caseName}.log" 2>/dev/null
    else
        distributed_copy_remote_dir "$node" "$jobRoot/case/parametricLogs" \
            "$tagDir/parametricLogs" >/dev/null 2>&1
        distributed_copy_remote_file "$node" "$jobRoot/worker.log" \
            "$tagDir/parametricLogs/engine.${caseName}.log" >/dev/null 2>&1
    fi

    if [ "$recovered" -eq 1 ]; then
        size=$(fmt_dir_size "$dest")
        ui_ok "Recovered $tag/$caseName from $node: tags/$tag/parametricWork/$caseName (${size:-?} copied)"
        SUITE_RECOVERED+=("$tag/$caseName from $node -> tags/$tag/parametricWork/$caseName (${size:-?} copied)")
        return 0
    fi

    ui_warn "Nothing to recover for $tag/$caseName on $node (no workspace yet or node unreachable)"
    return 1
}

# After a stop: every job that is still registered either finished in the
# meantime (pull it normally) or is recovered as a partial case.
distributed_recover_active_jobs() {
    local job node tag caseName root status

    for job in "${!DIST_ACTIVE[@]}"; do
        node=${DIST_JOB_NODE[$job]}
        tag=${DIST_JOB_TAG[$job]}
        caseName=${DIST_JOB_CASE[$job]}
        root=${DIST_JOB_ROOT[$job]}
        [ -n "$root" ] || continue

        status=$(distributed_job_status "$node" "$root" "$caseName")

        case "$status" in
            complete)
                if distributed_pull_success "$node" "$root" "$tag" "$caseName" "$job"; then
                    suite_report_case_result "$tag" "$caseName"
                    continue
                fi
                ;;
            failed)
                distributed_pull_failure "$node" "$root" "$tag" "$caseName" "$job"
                suite_report_case_result "$tag" "$caseName"
                continue
                ;;
        esac

        distributed_recover_partial "$node" "$root" "$tag" "$caseName" || true

        # The remote work area is about to be deleted; a local job folder is
        # not covered by the remote cleanup, so remove it here.
        if [ "${DIST_NODE_TRANSPORT[$node]}" == "local" ]; then
            rm -rf "$root"
        fi
    done
}


# --------------------------------------------------
# Where is a running case?  (for "allParametric -c <case>")
#
# One small file per running case, parametricSuite/running/<tag>.<case>, tells
# the master's -c command which node and folder to read the live log from.
# --------------------------------------------------
distributed_register_job() {
    local tag=$1 caseName=$2 node=$3 jobRoot=$4

    mkdir -p "$SUITE_ROOT/running" 2>/dev/null || return 0
    {
        printf 'LOC_NODE=%q\n' "$node"
        printf 'LOC_TRANSPORT=%q\n' "${DIST_NODE_TRANSPORT[$node]}"
        printf 'LOC_RUNTIME=%q\n' "${DIST_RUNTIME:-openfoam}"
        printf 'LOC_ROOT=%q\n' "$jobRoot"
        printf 'LOC_TAG=%q\n' "$tag"
        printf 'LOC_CASE=%q\n' "$caseName"
        printf 'LOC_SUITE=%q\n' "${DIST_SUITE_ID:-}"
        printf 'LOC_JOB=%q\n' "${DIST_SUITE_ID:-}-$caseName"
        printf 'LOC_CONTAINER=%q\n' "${DIST_NODE_CONTAINER[$node]:-}"
    } > "$SUITE_ROOT/running/$tag.$caseName"
}

distributed_unregister_job() {
    rm -f "$SUITE_ROOT/running/$1.$2" 2>/dev/null
}
