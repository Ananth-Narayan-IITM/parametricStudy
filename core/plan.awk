# --------------------------------------------------
# Schedule planner: which case goes to which node, and when
#
# Portable awk (mawk and gawk).  Pure function of its input, no side effects.
# Input records, tab separated:
#
#   CFG order <longest|shortest|model>   order of the ordinary cases (anything but shortest = longest first)
#   CFG neutral <sec>                time scale of a case without an estimate when no case has one
#   N <name> <safeRanks> <speed> <online 0|1> <memMB> <orderIndex> <cores>
#   H <node> <curve>      slowdown of the node under load (contention.awk)
#   R <node> <ranks> <remainingSec> <memKB> [smoke 0|1]   a case that is running now
#   C <idx> <ranks> <ref> <known 0|1> <allowed> <fallback> <smoke 0|1> <memKB>
#         ref      seconds on a node of speed 1.0 (ignored when known = 0)
#         allowed  comma separated nodes of the tag, or * for every node
#         fallback comma separated nodes it may overflow to, or - for none
#
# Output:
#
#   A <idx> <node> <startSec> <finishSec> <smoke> <overflow>   one per case
#   T <makespanSec>                                            end of the plan
#   U <node> <busyRankSec> <utilPercent>                       planned load
#   S <idx> <node> <startSec> <finishSec>                      the same case replayed in time (see below)
#   V <makespanSec>                                            end of the replay
#
# The planner sizes the slowdown of a case from the cases placed BEFORE it; a case placed later on
# the same node slows the earlier ones down without lengthening their reservation, so A / T are a
# little optimistic.  The replay (S / V) runs every node over time with the same assignment: all
# cases that are active at a moment share the node, each one progresses at 1 / (1 + slowdown of the
# others' ranks).  It decides nothing (placement, order and waiting come from A); it only gives the
# times that are SHOWN and the estimate recorded at launch.  A node without a slowdown curve keeps
# the planned times.
#
# Method: cases are taken in priority order (smoke cases first, then longest
# first); each goes to the node where it would FINISH earliest, counting the
# time it must wait for free ranks.  Every placement reserves its ranks (and
# memory) for its whole run, so later, smaller cases can only fill gaps that do
# not delay an earlier reservation (conservative backfilling).
# --------------------------------------------------

function absv(x) { return x < 0 ? -x : x }

BEGIN {
    FS = "\t"
    order = "longest"
    nn = 0; nr = 0; nc = 0
    BIG = 1e18
}

$1 == "CFG" {
    if ($2 == "order") order = $3
    else if ($2 == "neutral") neutralCfg = $3 + 0
    next
}
$1 == "N" {
    nn++
    nName[nn] = $2; nSafe[$2] = $3 + 0; nSpeed[$2] = ($4 + 0 > 0) ? $4 + 0 : 1
    nOnline[$2] = $5 + 0; nMem[$2] = $6 + 0; nOrd[$2] = $7 + 0
    nCores[$2] = ($8 + 0 > 0) ? $8 + 0 : 1000000
    next
}
$1 == "H" { h_define($2, $3); next }
$1 == "R" {
    nr++
    rNode[nr] = $2; rRanks[nr] = $3 + 0; rRem[nr] = $4 + 0; rMem[nr] = $5 + 0; rSmoke[nr] = $6 + 0
    next
}
$1 == "C" {
    nc++
    cIdx[nc] = $2; cRanks[nc] = $3 + 0; cRef[nc] = $4 + 0; cKnown[nc] = $5 + 0
    cAllowed[nc] = $6; cFallback[nc] = $7; cSmoke[nc] = $8 + 0; cMem[nc] = $9 + 0
    next
}

function inlist(list, name,    n, a, i) {
    if (list == "*") return 1
    if (list == "-" || list == "") return 0
    n = split(list, a, ",")
    for (i = 1; i <= n; i++) if (a[i] == name) return 1
    return 0
}

# ranks and memory used on a node at time x
function used_ranks(nd, x,    k, u) {
    u = 0
    for (k = 1; k <= ivn[nd]; k++) if (ivS[nd, k] <= x + 1e-9 && x < ivE[nd, k] - 1e-9) u += ivR[nd, k]
    return u
}
function used_mem(nd, x,    k, u) {
    u = 0
    for (k = 1; k <= ivn[nd]; k++) if (ivS[nd, k] <= x + 1e-9 && x < ivE[nd, k] - 1e-9) u += ivM[nd, k]
    return u
}

# mean ranks used on a node over [a, b)  (time weighted)
function mean_used(nd, a, b,    k, t, i, j, n, pts, x, m, tot, w) {
    if (b <= a + 1e-9) return used_ranks(nd, a)
    n = 0
    pts[++n] = a
    for (k = 1; k <= ivn[nd]; k++) {
        if (ivS[nd, k] > a && ivS[nd, k] < b) pts[++n] = ivS[nd, k]
        if (ivE[nd, k] > a && ivE[nd, k] < b) pts[++n] = ivE[nd, k]
    }
    pts[++n] = b
    for (i = 2; i <= n; i++) { t = pts[i]; for (j = i - 1; j >= 1 && pts[j] > t; j--) pts[j + 1] = pts[j]; pts[j + 1] = t }
    tot = 0
    for (i = 1; i < n; i++) {
        w = pts[i + 1] - pts[i]
        if (w <= 1e-9) continue
        m = (pts[i] + pts[i + 1]) / 2
        tot += used_ranks(nd, m) * w
    }
    return tot / (b - a)
}

# Time a case of `base` seconds (alone) needs on a node when it starts at s:
# slower by what the other cases there cost it (a few passes: the slower it
# is, the longer it overlaps the others)
function dur_at(nd, base, s,    d, i) {
    if (!(nd in hn) || hn[nd] < 1) return base
    d = base
    for (i = 1; i <= 4; i++) d = base * (1 + hcurve(nd, mean_used(nd, s, s + d)))
    return d
}

# True when `ranks` (and `mem` KB) fit on the node for the whole of [s, s+dur)
function fits(nd, ranks, mem, s, dur,    k, x, budgetKB, lim) {
    budgetKB = nMem[nd] * 1024 * 0.9
    # a case may use more ranks than the safe budget when it still fits the cores
    lim = (nSafe[nd] < ranks) ? ranks : nSafe[nd]
    if (used_ranks(nd, s) + ranks > lim) return 0
    if (mem > 0 && budgetKB > 0 && used_mem(nd, s) + mem > budgetKB) return 0
    for (k = 1; k <= ivn[nd]; k++) {
        x = ivS[nd, k]
        if (x > s + 1e-9 && x < s + dur - 1e-9) {
            if (used_ranks(nd, x) + ranks > lim) return 0
            if (mem > 0 && budgetKB > 0 && used_mem(nd, x) + mem > budgetKB) return 0
        }
    }
    return 1
}

# Earliest start >= 0 where the case fits; candidates are 0 and every end.
function earliest(nd, ranks, mem, base,    k, best, c, cand, nc2, i, j, t, dur) {
    nc2 = 0
    cand[++nc2] = 0
    for (k = 1; k <= ivn[nd]; k++) cand[++nc2] = ivE[nd, k]
    # sort candidates ascending
    for (i = 2; i <= nc2; i++) { t = cand[i]; for (j = i - 1; j >= 1 && cand[j] > t; j--) cand[j + 1] = cand[j]; cand[j + 1] = t }
    for (i = 1; i <= nc2; i++) {
        if (cand[i] < 0) continue
        dur = dur_at(nd, base, cand[i])
        if (fits(nd, ranks, mem, cand[i], dur)) { lastDur = dur; return cand[i] }
    }
    return -1
}

function reset_timelines(    i, nd, k) {
    delete ivS; delete ivE; delete ivR; delete ivM; delete ivn
    for (i = 1; i <= nn; i++) ivn[nName[i]] = 0
    for (i = 1; i <= nr; i++) {
        nd = rNode[i]
        if (!(nd in nSafe)) continue
        k = ++ivn[nd]
        ivS[nd, k] = 0
        ivE[nd, k] = (rRem[i] > 0.001) ? rRem[i] : 0.001
        ivR[nd, k] = rRanks[i]; ivM[nd, k] = rMem[i]
    }
}

# One planning pass.  Every case goes to the node where it FINISHES earliest.
# That also keeps a slow node away from a case that a faster node can finish
# sooner (even if the faster node must be waited for): a node whose run would
# end after the end of the whole plan never wins this comparison.
function plan_pass(    oi, c, i, nd, dur, s, fin, bestNode, bestFin, bestStart, bestOver, isOver, ok, k, pass) {
    reset_timelines()
    delete smokeUsed
    # a smoke case that already runs counts: the next one goes to another node
    for (i = 1; i <= nr; i++) if (rSmoke[i]) smokeUsed[rNode[i]] = 1
    makespan = 0
    for (oi = 1; oi <= nc; oi++) {
        c = ordIdx[oi]
        bestNode = ""; bestFin = BIG; bestStart = 0; bestOver = 0
        for (pass = 1; pass <= 2 && bestNode == ""; pass++) {
            # pass 1: two smoke cases go to different nodes when possible
            # pass 2: any node
            for (i = 1; i <= nn; i++) {
                nd = nName[i]
                if (!nOnline[nd]) continue
                isOver = 0
                if (!inlist(cAllowed[c], nd)) {
                    if (!inlist(cFallback[c], nd)) continue
                    isOver = 1
                }
                if (cRanks[c] > nCores[nd]) continue
                if (pass == 1 && cSmoke[c] && (nd in smokeUsed)) continue
                dur = cRefEff[c] / nSpeed[nd]
                s = earliest(nd, cRanks[c], cMem[c], dur)
                if (s < 0) continue
                fin = s + lastDur
                ok = 0
                if (bestNode == "") ok = 1
                else if (fin < bestFin - 1e-9) ok = 1
                else if (fin <= bestFin + 1e-9) {
                    if (isOver < bestOver) ok = 1
                    else if (isOver == bestOver && nSpeed[nd] > nSpeed[bestNode] + 1e-9) ok = 1
                    else if (isOver == bestOver && absv(nSpeed[nd] - nSpeed[bestNode]) <= 1e-9 && nOrd[nd] < nOrd[bestNode]) ok = 1
                }
                if (ok) { bestNode = nd; bestFin = fin; bestStart = s; bestOver = isOver }
            }
        }
        if (bestNode == "") {
            pNode[c] = ""; pStart[c] = -1; pFin[c] = -1; pOver[c] = 0
            continue
        }
        k = ++ivn[bestNode]
        ivS[bestNode, k] = bestStart; ivE[bestNode, k] = bestFin
        ivR[bestNode, k] = cRanks[c]; ivM[bestNode, k] = cMem[c]
        pNode[c] = bestNode; pStart[c] = bestStart; pFin[c] = bestFin; pOver[c] = bestOver
        if (cSmoke[c]) smokeUsed[bestNode] = 1
        if (bestFin > makespan) makespan = bestFin
    }
    for (i = 1; i <= nr; i++) if (rRem[i] > makespan) makespan = rRem[i]
}

# Replay of one node: the planned cases start at their planned time, or later when the ranks are not free
# yet; all active cases slow each other down by the curve of the node.  Sets simStart / simFin per case
# and returns the time at which the node is empty.
function simulate_node(nd,    k, c, i, j, m, na, np, t, used, x0, lim, steps, changed, bestDt, d, rate, dt, nxt, tmp, ord) {
    na = 0; np = 0
    delete aId; delete aR; delete aW; delete pId; delete pS; delete pR; delete pW; delete pDone; delete rateOf
    x0 = 0
    for (k = 1; k <= nr; k++) if (rNode[k] == nd) x0 += rRanks[k]
    for (k = 1; k <= nr; k++) if (rNode[k] == nd) {
        na++; aId[na] = -k; aR[na] = rRanks[k]
        aW[na] = ((rRem[k] > 0.001) ? rRem[k] : 0.001) / (1 + hcurve(nd, x0 - rRanks[k]))
    }
    for (c = 1; c <= nc; c++) if (pNode[c] == nd) {
        np++; pId[np] = c; pS[np] = pStart[c]; pR[np] = cRanks[c]; pW[np] = cRefEff[c] / nSpeed[nd]
    }
    # by planned start (stable)
    for (i = 2; i <= np; i++) {
        tmp = pId[i]; m = pS[i]; ord = pR[i]; x0 = pW[i]
        for (j = i - 1; j >= 1 && pS[j] > m + 1e-9; j--) { pId[j + 1] = pId[j]; pS[j + 1] = pS[j]; pR[j + 1] = pR[j]; pW[j + 1] = pW[j] }
        pId[j + 1] = tmp; pS[j + 1] = m; pR[j + 1] = ord; pW[j + 1] = x0
    }
    t = 0; steps = 0
    while ((na > 0 || np > 0) && steps++ < 100000) {
        # start what may start now (the ranks must be free; later cases may fill a gap)
        changed = 1
        while (changed) {
            changed = 0
            used = 0
            for (i = 1; i <= na; i++) used += aR[i]
            for (j = 1; j <= np; j++) {
                if (pDone[j]) continue
                if (pS[j] > t + 1e-9) break
                lim = (nSafe[nd] < pR[j]) ? pR[j] : nSafe[nd]
                if (used + pR[j] <= lim || na == 0) {
                    na++; aId[na] = pId[j]; aR[na] = pR[j]; aW[na] = pW[j]
                    simStart[pId[j]] = t
                    pDone[j] = 1; used += pR[j]; changed = 1
                }
            }
        }
        if (na == 0) {
            nxt = -1
            for (j = 1; j <= np; j++) if (!pDone[j]) { nxt = pS[j]; break }
            if (nxt < 0) break
            if (nxt > t) t = nxt
            else {
                # cannot happen (an empty node takes a case); do not loop for ever
                pDone[j] = 1; simStart[pId[j]] = t; na++; aId[na] = pId[j]; aR[na] = pR[j]; aW[na] = pW[j]
            }
            continue
        }
        used = 0
        for (i = 1; i <= na; i++) used += aR[i]
        bestDt = BIG
        for (i = 1; i <= na; i++) {
            rate = 1 / (1 + hcurve(nd, used - aR[i]))
            rateOf[i] = rate
            d = aW[i] / rate
            if (d < bestDt) bestDt = d
        }
        for (j = 1; j <= np; j++) if (!pDone[j] && pS[j] > t + 1e-9) { if (pS[j] - t < bestDt) bestDt = pS[j] - t; break }
        if (bestDt < 1e-6) bestDt = 1e-6
        dt = bestDt
        t += dt
        m = 0
        for (i = 1; i <= na; i++) {
            aW[i] -= rateOf[i] * dt
            if (aW[i] <= 1e-6) { if (aId[i] > 0) simFin[aId[i]] = t; continue }
            m++
            aId[m] = aId[i]; aR[m] = aR[i]; aW[m] = aW[i]
        }
        na = m
        # pending cases are compacted by pDone flags, nothing to do
    }
    return t
}

function simulate(    i, nd, c, tEnd) {
    simMake = 0
    for (c = 1; c <= nc; c++) { simStart[c] = pStart[c]; simFin[c] = pFin[c] }
    for (i = 1; i <= nn; i++) {
        nd = nName[i]
        if ((nd in hn) && hn[nd] >= 1) {
            tEnd = simulate_node(nd)
            if (tEnd > simMake) simMake = tEnd
        } else {
            for (c = 1; c <= nc; c++) if (pNode[c] == nd && pFin[c] > simMake) simMake = pFin[c]
            for (c = 1; c <= nr; c++) if (rNode[c] == nd && rRem[c] > simMake) simMake = rRem[c]
        }
    }
}

END {
    # neutral estimate for cases without history: the mean of the known ones
    sum = 0; cnt = 0
    for (c = 1; c <= nc; c++) if (cKnown[c] && cRef[c] > 0) { sum += cRef[c]; cnt++ }
    neutral = (cnt > 0) ? sum / cnt : ((neutralCfg > 0) ? neutralCfg : 1)
    for (c = 1; c <= nc; c++) cRefEff[c] = (cKnown[c] && cRef[c] > 0) ? cRef[c] : neutral

    # priority order: smoke cases first (input order), then by size
    no = 0
    for (c = 1; c <= nc; c++) used[c] = 0
    for (c = 1; c <= nc; c++) if (cSmoke[c]) { ordIdx[++no] = c; used[c] = 1 }
    while (no < nc) {
        best = 0
        for (c = 1; c <= nc; c++) {
            if (used[c]) continue
            if (best == 0) { best = c; continue }
            if (order == "shortest") {
                if (cRefEff[c] < cRefEff[best] - 1e-9) best = c
            } else {
                if (cRefEff[c] > cRefEff[best] + 1e-9) best = c
            }
        }
        ordIdx[++no] = best; used[best] = 1
    }

    plan_pass()
    simulate()

    for (oi = 1; oi <= nc; oi++) {
        c = ordIdx[oi]
        if (pNode[c] == "") printf "A\t%s\t-\t-1\t-1\t%d\t0\n", cIdx[c], cSmoke[c]
        else printf "A\t%s\t%s\t%.3f\t%.3f\t%d\t%d\n", cIdx[c], pNode[c], pStart[c], pFin[c], cSmoke[c], pOver[c]
    }
    printf "T\t%.3f\n", makespan
    for (oi = 1; oi <= nc; oi++) {
        c = ordIdx[oi]
        if (pNode[c] != "") printf "S\t%s\t%s\t%.3f\t%.3f\n", cIdx[c], pNode[c], simStart[c], simFin[c]
    }
    printf "V\t%.3f\n", simMake

    for (i = 1; i <= nn; i++) {
        nd = nName[i]
        busy = 0
        for (k = 1; k <= ivn[nd]; k++) {
            s = ivS[nd, k]; e = ivE[nd, k]
            if (e > makespan) e = makespan
            if (e > s) busy += ivR[nd, k] * (e - s)
        }
        util = (makespan > 0 && nSafe[nd] > 0) ? 100 * busy / (nSafe[nd] * makespan) : 0
        printf "U\t%s\t%.1f\t%.1f\n", nd, busy, util
    }
}
