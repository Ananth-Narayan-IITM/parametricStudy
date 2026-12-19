#!/bin/bash

# --------------------------------------------------
# How busy was the node while a case ran?
#
# The master knows every case it started and on which node.  For each running
# case it integrates "ranks of the OTHER cases of this run on the same node"
# over time; at the end the mean is the load the case had to share the node
# with (0 = it ran alone).  The value goes into the "load" column of
# paramTimings/observations.csv and lets the estimates tell a case that was
# slow because the node was full from one that is slow by itself.
#
# This is independent of the scheduler: it also runs with `scheduling fifo`.
# Foreign load (other users) is not counted here.
# --------------------------------------------------

declare -gA LT_NODE=()
declare -gA LT_RANKS=()
declare -gA LT_T0=()
declare -gA LT_LAST=()
declare -gA LT_XSUM=()
declare -gA LT_X=()

lt_reset() {
    LT_NODE=(); LT_RANKS=(); LT_T0=(); LT_LAST=(); LT_XSUM=(); LT_X=()
}

# Bring every running case up to now.  Call before the set of running cases changes.
lt_tick() {
    local now key k2 other dt
    now=$(date +%s)
    for key in "${!LT_NODE[@]}"; do
        dt=$((now - ${LT_LAST[$key]}))
        [ "$dt" -gt 0 ] || continue
        other=0
        for k2 in "${!LT_NODE[@]}"; do
            [ "$k2" == "$key" ] && continue
            [ "${LT_NODE[$k2]}" == "${LT_NODE[$key]}" ] && other=$((other + ${LT_RANKS[$k2]}))
        done
        LT_XSUM[$key]=$(( ${LT_XSUM[$key]} + other * dt ))
        LT_LAST[$key]=$now
    done
}

# lt_launch <tag> <case> <node> <ranks>
lt_launch() {
    local key="$1|$2" now
    lt_tick
    now=$(date +%s)
    LT_NODE[$key]=$3; LT_RANKS[$key]=${4:-1}; LT_T0[$key]=$now; LT_LAST[$key]=$now; LT_XSUM[$key]=0
    unset 'LT_X[$key]'
}

# lt_finish <tag> <case>: the mean load is kept in LT_X
lt_finish() {
    local key="$1|$2" el
    [ -n "${LT_NODE[$key]+x}" ] || return 0
    lt_tick
    el=$(( $(date +%s) - ${LT_T0[$key]} ))
    if [ "$el" -gt 0 ]; then
        LT_X[$key]=$(awk -v s="${LT_XSUM[$key]}" -v e="$el" 'BEGIN { printf "%.2f", s / e }')
    else
        LT_X[$key]=0.00
    fi
    unset 'LT_NODE[$key]' 'LT_RANKS[$key]' 'LT_T0[$key]' 'LT_LAST[$key]' 'LT_XSUM[$key]'
}

# Other busy ranks on a node right now (from the running cases)
lt_busy_ranks() {
    local node=$1 key sum=0
    for key in "${!LT_NODE[@]}"; do
        [ "${LT_NODE[$key]}" == "$node" ] && sum=$((sum + ${LT_RANKS[$key]}))
    done
    printf '%s' "$sum"
}
