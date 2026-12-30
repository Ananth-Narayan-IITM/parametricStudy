#!/bin/bash
# parametricStudy probe: facts and job states of this node, as key=value lines.
# usage: bash -s -- <tempRoot> [jobDir ...]   (the master pipes this file to bash)
temp=$1; shift
cpu() { awk '/^cpu /{printf "%.0f %.0f\n",$5+$6,$2+$3+$4+$5+$6+$7+$8}' /proc/stat; }
logical=$(nproc --all 2>/dev/null || echo 1)
aff=$(nproc 2>/dev/null || echo "$logical")
phys=$(lscpu -p=core,socket 2>/dev/null | grep -v '^#' | sort -u | wc -l)
[ "${phys:-0}" -ge 1 ] || phys=$aff
[ "$phys" -gt "$aff" ] && phys=$aff
if [ -r /sys/fs/cgroup/cpu.max ]; then
    read -r quota period < /sys/fs/cgroup/cpu.max
    if [ "$quota" != max ] && [ "${period:-0}" -gt 0 ]; then
        q=$((quota / period)); [ "$q" -ge 1 ] && [ "$q" -lt "$phys" ] && phys=$q
    fi
fi
# Busy cores in PHYSICAL cores: the load of every logical cpu over the sample, summed per core and capped at 1 (two
# busy hyperthreads of one core are one core, which is what the limit of safe ranks is counted in).  The sample is
# PS_PROBE_SLEEP seconds (default 1.5: a burst of a fraction of a second, a short compile or a crash handler, no longer
# reads as a loaded node).  Without per-cpu data the old aggregate over all logical cpus is used.
cpus() { awk '/^cpu[0-9]+ /{print substr($1,4), $5+$6, $2+$3+$4+$5+$6+$7+$8}' /proc/stat; }
map=$(lscpu -p=cpu,core,socket 2>/dev/null | grep -v '^#' | awk -F, '{print $1, $3":"$2}')
s1=$(cpus); read -r i1 t1 < <(cpu); sleep "${PS_PROBE_SLEEP:-1.5}"; read -r i2 t2 < <(cpu); s2=$(cpus)
busy=$(awk -v a="$i1" -v b="$t1" -v c="$i2" -v d="$t2" -v n="$logical" 'BEGIN{dt=d-b; if(dt<=0){print -1}else printf "%.2f", n*(dt-(c-a))/dt}')
perc=$(awk -v map="$map" -v s1="$s1" -v s2="$s2" 'BEGIN{
    m=split(map,L,"\n"); for(i=1;i<=m;i++){split(L[i],f," "); core[f[1]]=f[2]}
    m=split(s1,L,"\n"); for(i=1;i<=m;i++){split(L[i],f," "); i1[f[1]]=f[2]; t1[f[1]]=f[3]}
    m=split(s2,L,"\n"); ok=0
    for(i=1;i<=m;i++){split(L[i],f," "); c=f[1]; if(!(c in t1)) continue; dt=f[3]-t1[c]; if(dt<=0) continue
        fr=1-(f[2]-i1[c])/dt; if(fr<0) fr=0; k=(c in core)?core[c]:"cpu" c; sum[k]+=fr; ok=1}
    if(!ok){print -1; exit}
    for(k in sum) b+=(sum[k]>1?1:sum[k]); printf "%.2f", b}')
case "$perc" in -1|"") ;; *) busy=$perc ;; esac
echo "host=$(hostname -s 2>/dev/null)"
# changes with every reboot: a job that was running before cannot be running now
echo "boot=$(cat "${PS_BOOT_ID_FILE:-/proc/sys/kernel/random/boot_id}" 2>/dev/null)"
echo "phys=$phys"
echo "logical=$logical"
echo "busy=$busy"
echo "load1=$(cut -d' ' -f1 /proc/loadavg)"
echo "memfreekb=$(awk '/MemAvailable/{print $2}' /proc/meminfo)"
if [ -n "$temp" ]; then
    mkdir -p "$temp" 2>/dev/null
    echo "diskfreekb=$(df -Pk "$temp" 2>/dev/null | awk 'NR==2{print $4}')"
    [ -w "$temp" ] && echo "writable=1" || echo "writable=0"
fi
for d in "$@"; do
    st=$(cat "$d/job.state" 2>/dev/null)
    if [ -z "$st" ]; then
        if [ -d "$d" ]; then st=STARTING; else st=MISSING; fi
    fi
    if [ "$st" = RUNNING ]; then
        pid=$(cat "$d/job.pid" 2>/dev/null)
        if ! kill -0 "$pid" 2>/dev/null; then
            # the worker may have finished between reading the state and checking its pid:
            # look at the state again before calling the job lost
            sleep 0.3
            st2=$(cat "$d/job.state" 2>/dev/null)
            if [ -n "$st2" ] && [ "$st2" != RUNNING ]; then st=$st2; else st=LOST; fi
        fi
    fi
    echo "job $d $st $(cat "$d/job.rc" 2>/dev/null || echo -) $(cat "$d/job.start" 2>/dev/null || echo -) $(cat "$d/job.end" 2>/dev/null || echo -) $(cat "$d/job.peak" 2>/dev/null || echo -) $(cat "$d/job.load" 2>/dev/null || echo -)"
done
