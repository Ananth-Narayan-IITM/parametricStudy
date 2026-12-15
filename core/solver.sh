#!/bin/bash

run_simulation() {

    caseName=$1

    mkdir -p parametricLogs
    logFile="parametricLogs/log.Allrun.${caseName}"
    timeFile="parametricLogs/${caseName}_time.txt"

    # Keep the full command log outside the case directory.  Case
    # Allclean scripts often remove local log files.
    export RUN_LOG_FILE="$PARAMETRIC_LOG_DIR/full.${caseName}.log"

    ui_info "Running simulation for $caseName"

    # Ensure runtime cores are visible to Allrun
    NP=${NP:-1}

    # -----------------------------
    # Capture timing metadata
    # -----------------------------
    startTime=$(TZ="${LOG_TIMEZONE:-Asia/Kolkata}" date '+%Y-%m-%d %H:%M:%S')
    startEpoch=$(date +%s)

    # The pid is recorded so that "allParametric -X <case>" can stop the solver
    # of this case (and nothing else).  exec keeps it the pid of Allrun itself.
    bash -c 'echo $$ > .allrun.pid; exec bash ./Allrun' > "$logFile" 2>&1
    runRc=$?
    rm -f .allrun.pid

    # Manual termination (allParametric -X): the user stopped the solver on
    # purpose, e.g. because the run was not going to converge.  That is a
    # finished case, not a failure: keep what exists and archive it normally.
    termFile="${PARAMETRIC_STATUS_DIR:-parametricStatus}/${caseName}.terminate"
    if [ -f "$termFile" ]; then
        handle_manual_termination "$caseName" "$termFile" "$runRc"
        runRc=0
    fi

    endEpoch=$(date +%s)
    endTime=$(TZ="${LOG_TIMEZONE:-Asia/Kolkata}" date '+%Y-%m-%d %H:%M:%S')

    elapsed=$((endEpoch - startEpoch))

    echo "${startTime}|${endTime}|${elapsed}" > "$timeFile"

    if [ "$runRc" -eq 0 ]; then
        ui_ok "Completed $caseName in ${elapsed}s using $NP core(s)"
    else
        ui_error "Simulation failed for $caseName after ${elapsed}s"
    fi

    return "$runRc"
}

# Called in the case workspace after the solver was stopped by -X.
handle_manual_termination() {
    local caseName=$1 termFile=$2 solverRc=$3
    local by comment when

    by=$(sed -n 's/^by=//p' "$termFile" | head -n1)
    comment=$(sed -n 's/^comment=//p' "$termFile" | head -n1)
    when=$(sed -n 's/^time=//p' "$termFile" | head -n1)

    ui_warn "$caseName was terminated manually by ${by:-the user}: ${comment:-no reason given}"

    {
        printf 'Case terminated manually\n'
        printf 'Case:        %s\n' "$caseName"
        printf 'Terminated:  %s\n' "$(fmt_wallclock "${when:-$(date +%s)}")"
        printf 'By:          %s\n' "${by:-unknown}"
        printf 'Reason:      %s\n' "${comment:-none}"
        printf 'Solver exit: %s (stopped on request through the file ABORT)\n' "$solverRc"
    } > TERMINATED.txt
    printf 'terminated manually by %s: %s' "${by:-the user}" "${comment:-no reason given}" > .terminated

    # Parallel runs keep their latest data in processor*/.  Reconstruct it so
    # the archive holds a normal time directory; if that is impossible keep the
    # processor folders themselves so nothing is lost.
    if compgen -G "processor*" >/dev/null 2>&1; then
        if command -v reconstructPar >/dev/null 2>&1 && \
           reconstructPar -latestTime >> "parametricLogs/reconstruct.${caseName}.log" 2>&1; then
            ui_info "Reconstructed the latest time of $caseName"
        else
            : > .keep_processors
            ui_warn "Could not reconstruct $caseName; the processor folders are archived instead"
        fi
    fi
    rm -f "$termFile" ABORT
}
