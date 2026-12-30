#!/bin/bash
# parametricStudy thin worker: runs ONE case on this node.
#
# The master sends this file together with the case into a job folder; nothing is
# installed on the node.  The folder (where this script lives) holds
#   job.env   settings written by the master (RUNNER, ENV_SCRIPT, RUNTIME, ...)
#   case/     the prepared case
# and this script writes, in the same folder:
#   job.pid job.start job.end job.rc job.peak job.load job.state case.log
# job.state is written LAST: RUNNING, then DONE | FAILED | TERMINATED.
JOB=$(cd "$(dirname "$0")" && pwd) || exit 2
cd "$JOB" || exit 2
# shellcheck disable=SC1091
. ./job.env
# one thread per rank unless the study says otherwise: several cases on one node must not fight for cores
export NP="${NP:-1}" OMP_NUM_THREADS="${OMP_NUM_THREADS:-1}"
export OPENBLAS_NUM_THREADS="${OPENBLAS_NUM_THREADS:-$OMP_NUM_THREADS}" MKL_NUM_THREADS="${MKL_NUM_THREADS:-$OMP_NUM_THREADS}"
# Open MPI binds every job to cores 0,1,.. by default: two cases on one node then share the same cores
# (each at 50 %, eight at 12 %).  Not binding lets the kernel spread the ranks of all cases.
if [ "${MPI_BINDING:-none}" != keep ]; then
    export OMPI_MCA_hwloc_base_binding_policy="${MPI_BINDING:-none}" I_MPI_PIN=off
fi
echo $$ > job.pid
date +%s.%N > job.start
echo RUNNING > job.state
umask 0002
if [ -n "${ENV_SCRIPT:-}" ] && [ "$ENV_SCRIPT" != none ]; then
    # shellcheck disable=SC1090
    . "$ENV_SCRIPT" >/dev/null 2>&1 || { echo 127 > job.rc; date +%s.%N > job.end; echo FAILED > job.state; exit 127; }
fi
RUNNER=${RUNNER:-Allrun}
cd case || exit 2
# continueFromPrevious: .chain/seed.sh puts the previous result's fields (with the boundary conditions of this case)
# into 0 and 0.orig before the case script starts.  The case script learns it from PS_CHAIN / PS_CHAIN_FROM, so it
# can leave out what makes an initial condition (setFields, setExprFields, ...): the solution must not be reset.
SEED=""
if [ -f .chain/seed.sh ]; then
    SEED="bash .chain/seed.sh || exit 3; "
    export PS_CHAIN=1 PS_CHAIN_FROM
    PS_CHAIN_FROM=$(cut -d, -f1 .chain/info 2>/dev/null)
fi

if [ "${RUNTIME:-openfoam}" = container ]; then
    # the case runs in the study's container (docker exec) at the same place seen through the mount.
    # The container user is another uid: it must be able to write the case, and what it creates
    # (umask 000 in the container) must stay deletable by us when the job folder is removed.
    chmod -R a+rwX "$JOB/case" 2>/dev/null
    rm -f "$JOB/inner.pid"
    CE=""
    [ -n "${CENV:-}" ] && CE=". '$CENV' >/dev/null 2>&1; "
    # the output goes to the file from inside the container: a stream through 'docker exec' (the engine of
    # the node copies every line) can throttle a solver that prints a lot
    INNER="echo \$\$ > '$CPATH/inner.pid'; umask 000; export ${PS_CHAIN:+PS_CHAIN=1 PS_CHAIN_FROM='$PS_CHAIN_FROM'} NP='$NP' OMP_NUM_THREADS='$OMP_NUM_THREADS' OPENBLAS_NUM_THREADS='$OPENBLAS_NUM_THREADS' MKL_NUM_THREADS='$MKL_NUM_THREADS'; ${OMPI_MCA_hwloc_base_binding_policy:+export OMPI_MCA_hwloc_base_binding_policy='$OMPI_MCA_hwloc_base_binding_policy' I_MPI_PIN=off;} cd '$CPATH/case' || exit 2; ${CE}${SEED}exec bash ./$RUNNER > '$CPATH/case.log' 2>&1"
    setsid docker exec "$CONTAINER" setsid -w bash -c "$INNER" > "$JOB/docker.out" 2>&1 &
else
    setsid bash -c "${SEED}exec bash ./$RUNNER" > "$JOB/case.log" 2>&1 &
fi
CHILD=$!
echo "$CHILD" > "$JOB/job.child"

# sampler: peak memory of the case's process group (kB) and mean busy cores of the whole node
(
    peak=0; n=0; sum=0
    read -r _ u n1 s i w q sq _ < /proc/stat
    prev_idle=$((i + w)); prev_tot=$((u + n1 + s + i + w + q + sq))
    ncpu=$(nproc --all 2>/dev/null || echo 1)
    while kill -0 "$CHILD" 2>/dev/null; do
        sleep "${SAMPLE_EVERY:-5}"
        rss=$(ps -e -o pgid=,rss= 2>/dev/null | awk -v g="$CHILD" '$1==g{s+=$2}END{print s+0}')
        [ "${rss:-0}" -gt "$peak" ] && peak=$rss
        read -r _ u n1 s i w q sq _ < /proc/stat
        idle=$((i + w)); tot=$((u + n1 + s + i + w + q + sq))
        dt=$((tot - prev_tot)); di=$((idle - prev_idle))
        if [ "$dt" -gt 0 ]; then
            sum=$(awk -v a="$sum" -v d="$dt" -v di="$di" -v c="$ncpu" 'BEGIN{printf "%.3f", a + c*(d-di)/d}')
            n=$((n + 1))
            awk -v s="$sum" -v n="$n" 'BEGIN{printf "%.2f\n", s/n}' > "$JOB/job.load"
        fi
        prev_idle=$idle; prev_tot=$tot
        # in a container the pid group on the host is only the docker client: no memory figure then
        [ "${RUNTIME:-openfoam}" = container ] || echo "$peak" > "$JOB/job.peak"
    done
) &
SAMPLER=$!

on_term() {
    touch "$JOB/job.killed"
    if [ "${RUNTIME:-openfoam}" = container ] && [ -s "$JOB/inner.pid" ]; then
        docker exec "$CONTAINER" bash -c "kill -TERM -- -$(cat "$JOB/inner.pid") 2>/dev/null || kill -TERM $(cat "$JOB/inner.pid") 2>/dev/null"
    fi
    kill -TERM -- "-$CHILD" 2>/dev/null || kill -TERM "$CHILD" 2>/dev/null
}
trap on_term TERM INT HUP

wait "$CHILD"
rc=$?
# a trapped signal interrupts "wait": wait again for the real exit status
while kill -0 "$CHILD" 2>/dev/null; do wait "$CHILD" 2>/dev/null; rc=$?; sleep 0.2; done
kill "$SAMPLER" 2>/dev/null
wait "$SAMPLER" 2>/dev/null

[ -s "$JOB/docker.out" ] && cat "$JOB/docker.out" >> "$JOB/case.log"  # errors of docker exec itself
# storeAllTime: a parallel case keeps its written times in processor*/; bring every one of them back
if [ "${STORE_ALL_TIME:-0}" = 1 ] && ls -d "$JOB"/case/processor* >/dev/null 2>&1; then
    echo "[parametricStudy] storeAllTime: reconstructing all written times" >> "$JOB/case.log"
    if [ "${RUNTIME:-openfoam}" = container ]; then
        docker exec "$CONTAINER" bash -c "umask 000; cd '$CPATH/case' && ${CENV:+. '$CENV' >/dev/null 2>&1;} reconstructPar -time '0:' -noZero -newTimes" </dev/null >> "$JOB/case.log" 2>&1
    else
        (cd "$JOB/case" && reconstructPar -time '0:' -noZero -newTimes) </dev/null >> "$JOB/case.log" 2>&1
    fi || echo "[parametricStudy] storeAllTime: reconstructPar failed; the times the case left are archived" >> "$JOB/case.log"
fi
echo "$rc" > "$JOB/job.rc"
date +%s.%N > "$JOB/job.end"
if [ -f "$JOB/job.killed" ] || [ -f "$JOB/job.aborted" ] || [ -f "$JOB/case/ABORT" ]; then
    echo TERMINATED > "$JOB/job.state"
elif [ "$rc" -eq 0 ]; then
    echo DONE > "$JOB/job.state"
else
    echo FAILED > "$JOB/job.state"
fi
exit "$rc"
