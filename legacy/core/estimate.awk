# --------------------------------------------------
# Wall-clock estimate of new cases from finished ones
#
# Portable awk (mawk and gawk).  Input records, tab separated:
#
#   CFG <key> <value>      now (epoch), halflife (days), minsamples, knn
#   S   <node> <speed>     relative node speed (fastest = 1.0)
#   M   <tag> <rho>        correction learned from earlier estimate errors
#   H   <node> <curve>     slowdown of the node under load (contention.awk)
#   O   <csv row>          one finished case:
#         epoch,tag,case,solver,node,ranks,cells,wall,peakKB,load,status,est,engine,params
#   Q   <idx> <tag> <solver> <ranks> <cells> <params>   a case to estimate
#         params = name=value;name=value
#
# Output, one line per Q record:
#
#   E <idx> <ref> <conf> <method> <n> <memKB> <err>
#
#   ref     seconds on a node of speed 1.0 for the case's own ranks,
#           -1 when there are too few finished cases
#   conf    none | low | medium | high
#   method  knn | ridge | none
#   n       finished cases used
#   memKB   peak memory expected for the case (0 = unknown)
#   err     median relative error of the method on the finished cases
#
# Work of a finished case = wall (divided by the slowdown of its node under the
# load it ran with, when known) * ranks * speed(node): the seconds it would
# have needed on one rank of a speed-1.0 node.  A new case is estimated from
# its nearest finished neighbours (inverse distance in parameter space, newer
# runs weigh more) or from a ridge regression of log(work) on the parameters,
# whichever predicted the finished cases better when each was left out.
# --------------------------------------------------

function absv(x) { return x < 0 ? -x : x }

function num(s) { return (s != "" && s == s + 0) }

function csvsplit(line, arr,    n) {
    n = split(line, arr, ",")
    return n
}

# insertion sort of a[1..n] (numbers), used for medians
function sortn(a, n,    i, j, t) {
    for (i = 2; i <= n; i++) {
        t = a[i]
        for (j = i - 1; j >= 1 && a[j] > t; j--) a[j + 1] = a[j]
        a[j + 1] = t
    }
}

function median(a, n,    tmp, i) {
    if (n < 1) return 1e9
    for (i = 1; i <= n; i++) tmp[i] = a[i]
    sortn(tmp, n)
    if (n % 2) return tmp[(n + 1) / 2]
    return (tmp[n / 2] + tmp[n / 2 + 1]) / 2
}

# ---- load -----------------------------------------------------------------

BEGIN {
    FS = "\t"
    now = 0; halflife = 90; minsamples = 5; knn = 6
    nq = 0
}

$1 == "CFG" {
    if ($2 == "now") now = $3 + 0
    else if ($2 == "halflife") halflife = $3 + 0
    else if ($2 == "minsamples") minsamples = $3 + 0
    else if ($2 == "knn") knn = $3 + 0
    else if ($2 == "report") report = $3 + 0
    next
}
$1 == "S" { speed[$2] = $3 + 0; next }
$1 == "M" { rho[$2] = $3 + 0; next }
$1 == "H" { h_define($2, $3); next }

$1 == "O" {
    nf = csvsplit($2, f)
    if (nf < 11) next
    if (f[11] != "DONE") next
    wall = f[8] + 0; ranks = f[6] + 0
    if (wall <= 0 || ranks <= 0) next
    t = f[2]
    k = ++on[t]
    oEpoch[t, k] = f[1] + 0
    oSolver[t, k] = f[4]
    oNode[t, k] = f[5]
    oRanks[t, k] = ranks
    oCells[t, k] = f[7] + 0
    oWall[t, k] = wall
    # mean ranks of other cases on the node while it ran ("" = not recorded)
    oLoad[t, k] = (num(f[10]) && f[10] + 0 >= 0) ? f[10] + 0 : -1
    oPeak[t, k] = f[9] + 0
    pstr = ""
    for (i = 14; i <= nf; i++) pstr = pstr (i > 14 ? "," : "") f[i]
    np = split(pstr, pp, ";")
    for (i = 1; i <= np; i++) {
        eq = index(pp[i], "=")
        if (eq < 2) continue
        nm = substr(pp[i], 1, eq - 1)
        vl = substr(pp[i], eq + 1)
        oVal[t, k, nm] = vl
        if (!((t, nm) in known)) { known[t, nm] = 1; nnames[t]++; names[t, nnames[t]] = nm }
    }
    next
}

$1 == "Q" {
    nq++
    qIdx[nq] = $2; qTag[nq] = $3; qSolver[nq] = $4
    qRanks[nq] = $5 + 0; qCells[nq] = $6 + 0
    np = split($7, pp, ";")
    for (i = 1; i <= np; i++) {
        eq = index(pp[i], "=")
        if (eq < 2) continue
        qVal[nq, substr(pp[i], 1, eq - 1)] = substr(pp[i], eq + 1)
    }
    next
}

# ---- helpers on a prepared tag ----------------------------------------------

# Parameter value on the scale used for distances and regression: the log for
# strictly positive parameters that span at least a factor 2, else the value.
function tv(t, nm, v) {
    if (ulog[t, nm]) return log(v + 0)
    return v + 0
}

function nodespeed(nd) {
    if ((nd in speed) && speed[nd] > 0) return speed[nd]
    return 1
}

# Keep only the newest 1500 finished cases of a tag, compute work and weights.
function prepare(t,    n, i, first, m, k) {
    if (t in prepared) return
    prepared[t] = 1
    n = on[t] + 0
    first = 1
    if (n > 1500) first = n - 1500 + 1
    m = 0
    for (i = first; i <= n; i++) {
        m++
        # per-tag compact arrays 1..m
        # a case that shared its node took longer than it would have alone
        lw = oWall[t, i]
        if (oLoad[t, i] > 0) lw = lw / (1 + hcurve(oNode[t, i], oLoad[t, i]))
        cWork[t, m] = lw * oRanks[t, i] * nodespeed(oNode[t, i])
        cCells[t, m] = oCells[t, i]
        cPeak[t, m] = oPeak[t, i]
        age = (now - oEpoch[t, i]) / 86400
        if (age < 0) age = 0
        w = (halflife > 0) ? exp(-0.693147 * age / halflife) : 1
        if (w < 0.001) w = 0.001
        cRec[t, m] = w
        cSrc[t, m] = i
    }
    cn[t] = m

    # parameter statistics over the kept cases
    for (k = 1; k <= nnames[t]; k++) {
        nm = names[t, k]
        isnum[t, nm] = 1; ulog[t, nm] = 0; lo = ""; hi = ""; cnt = 0; allpos = 1
        for (i = 1; i <= m; i++) {
            v = oVal[t, cSrc[t, i], nm]
            if (v == "") continue
            if (!num(v)) { isnum[t, nm] = 0; break }
            v += 0
            if (v <= 0) allpos = 0
            if (lo == "" || v < lo) lo = v
            if (hi == "" || v > hi) hi = v
            cnt++
        }
        if (isnum[t, nm] && allpos && cnt > 0 && lo > 0 && hi >= 2 * lo) ulog[t, nm] = 1
        lo = ""; hi = ""; s = 0; ss = 0; cnt = 0
        if (isnum[t, nm]) {
            for (i = 1; i <= m; i++) {
                v = oVal[t, cSrc[t, i], nm]
                if (v == "") continue
                v = tv(t, nm, v)
                if (lo == "" || v < lo) lo = v
                if (hi == "" || v > hi) hi = v
                s += v; ss += v * v; cnt++
            }
        }
        span[t, nm] = (hi != "" && lo != "") ? hi - lo : 0
        if (isnum[t, nm] && cnt > 0) {
            mean[t, nm] = s / cnt
            var = ss / cnt - mean[t, nm] * mean[t, nm]
            sd[t, nm] = var > 1e-18 ? sqrt(var) : 0
        } else { mean[t, nm] = 0; sd[t, nm] = 0 }
    }

    # cells usable when most finished cases have them
    c = 0
    for (i = 1; i <= m; i++) if (cCells[t, i] > 0) c++
    cellsOK[t] = (m > 0 && c >= 0.8 * m)

    loo(t)
}

# distance between finished case i and a parameter vector (query q, or case j)
function dist_obs(t, i, j,    k, nm, a, b, d, s, c) {
    s = 0; c = 0
    for (k = 1; k <= nnames[t]; k++) {
        nm = names[t, k]
        a = oVal[t, cSrc[t, i], nm]; b = oVal[t, cSrc[t, j], nm]
        if (a == "" || b == "") { s += 0.25; c++; continue }
        if (isnum[t, nm]) {
            d = (span[t, nm] > 0) ? absv(tv(t, nm, a) - tv(t, nm, b)) / span[t, nm] : 0
        } else d = (a == b) ? 0 : 1
        s += d * d; c++
    }
    return c > 0 ? sqrt(s / c) : 0
}

function dist_query(t, q, i,    k, nm, a, b, d, s, c) {
    s = 0; c = 0
    for (k = 1; k <= nnames[t]; k++) {
        nm = names[t, k]
        a = qVal[q, nm]; b = oVal[t, cSrc[t, i], nm]
        if (a == "" || b == "") { s += 0.25; c++; continue }
        if (isnum[t, nm]) {
            if (!num(a)) d = 1
            else {
                sp = span[t, nm]
                d = (sp > 0 && (!ulog[t, nm] || a > 0)) ? absv(tv(t, nm, a) - tv(t, nm, b)) / sp : 0
                if (d > 3) d = 3
            }
        } else d = (a == b) ? 0 : 1
        s += d * d; c++
    }
    return c > 0 ? sqrt(s / c) : 0
}

# nearest-neighbour value (work, or work per cell) for a query described either
# by case index j of the finished cases (leave-one-out) or by query q.
# useCells: work is divided by cells.
function knn_predict(t, q, j, useCells, cellsQ,    m, i, d, kk, sel, selw, nsel, w, tot, sum, k, worst, wi, y) {
    m = cn[t]; nsel = 0
    for (i = 1; i <= m; i++) {
        if (j > 0 && i == j) continue
        if (useCells && cCells[t, i] <= 0) continue
        d = (j > 0) ? dist_obs(t, j, i) : dist_query(t, q, i)
        # keep the knn nearest in sel[] (distance), idx in selw[]
        if (nsel < knn) {
            nsel++; sel[nsel] = d; selw[nsel] = i
        } else {
            worst = 1
            for (k = 2; k <= nsel; k++) if (sel[k] > sel[worst]) worst = k
            if (d < sel[worst]) { sel[worst] = d; selw[worst] = i }
        }
    }
    if (nsel == 0) return -1
    tot = 0; sum = 0
    for (k = 1; k <= nsel; k++) {
        wi = cRec[t, selw[k]] / ((0.05 + sel[k]) * (0.05 + sel[k]))
        y = cWork[t, selw[k]]
        if (useCells) y = y / cCells[t, selw[k]]
        tot += wi; sum += wi * y
    }
    lastNearest = selw[1]
    # remember the nearest finished cases for the memory estimate
    nn = nsel
    for (k = 1; k <= nsel; k++) nnIdx[k] = selw[k]
    return sum / tot
}

# ---- ridge regression of log(work) -------------------------------------------

# Build the feature row of finished case i (or of query q when i == 0) into x[]
function features(t, i, q, x,    k, nm, v, p) {
    p = 1; x[1] = 1
    for (k = 1; k <= nnames[t]; k++) {
        nm = names[t, k]
        if (!isnum[t, nm] || sd[t, nm] <= 0) continue
        v = (i > 0) ? oVal[t, cSrc[t, i], nm] : qVal[q, nm]
        if (v == "" || !num(v) || (ulog[t, nm] && v + 0 <= 0)) v = mean[t, nm]
        else v = tv(t, nm, v)
        p++
        x[p] = (v - mean[t, nm]) / sd[t, nm]
        if (x[p] > 4) x[p] = 4
        if (x[p] < -4) x[p] = -4
    }
    if (cellsOK[t]) {
        v = (i > 0) ? cCells[t, i] : qCells[q]
        if (v <= 0) v = cmean[t]
        p++
        x[p] = (log(v) - clmean[t]) / (clsd[t] > 0 ? clsd[t] : 1)
    }
    return p
}

# Weighted ridge fit on the finished cases except `skip` (0 = none).
# Coefficients to beta[1..p]; returns p, or 0 when it cannot be fitted.
function ridge_fit(t, skip, beta,    m, i, a, b, p, x, A, B, w, lam, r, c, piv, f, tmp, y) {
    m = cn[t]
    p = nfeat[t]
    for (a = 1; a <= p; a++) { B[a] = 0; for (b = 1; b <= p; b++) A[a, b] = 0 }
    for (i = 1; i <= m; i++) {
        if (i == skip) continue
        features(t, i, 0, x)
        y = log(cWork[t, i])
        w = cRec[t, i]
        for (a = 1; a <= p; a++) {
            B[a] += w * x[a] * y
            for (b = 1; b <= p; b++) A[a, b] += w * x[a] * x[b]
        }
    }
    lam = 0.5
    for (a = 2; a <= p; a++) A[a, a] += lam
    A[1, 1] += 1e-9
    # Gaussian elimination with partial pivoting
    for (c = 1; c <= p; c++) {
        piv = c
        for (r = c + 1; r <= p; r++) if (absv(A[r, c]) > absv(A[piv, c])) piv = r
        if (absv(A[piv, c]) < 1e-12) return 0
        if (piv != c) {
            for (b = 1; b <= p; b++) { tmp = A[c, b]; A[c, b] = A[piv, b]; A[piv, b] = tmp }
            tmp = B[c]; B[c] = B[piv]; B[piv] = tmp
        }
        for (r = c + 1; r <= p; r++) {
            f = A[r, c] / A[c, c]
            if (f == 0) continue
            for (b = c; b <= p; b++) A[r, b] -= f * A[c, b]
            B[r] -= f * B[c]
        }
    }
    for (c = p; c >= 1; c--) {
        tmp = B[c]
        for (b = c + 1; b <= p; b++) tmp -= A[c, b] * beta[b]
        beta[c] = tmp / A[c, c]
    }
    return p
}

# Leave-one-out quality of both methods for a tag.
function loo(t,    m, i, e, k, tmp, nk, yk, pk, ok, x, p, beta, nloo, step, cnt, sx, sxx, v) {
    m = cn[t]

    # log-cells statistics (for the ridge feature)
    if (cellsOK[t]) {
        sx = 0; sxx = 0; cnt = 0
        for (i = 1; i <= m; i++) if (cCells[t, i] > 0) { v = log(cCells[t, i]); sx += v; sxx += v * v; cnt++ }
        clmean[t] = sx / cnt
        var = sxx / cnt - clmean[t] * clmean[t]
        clsd[t] = var > 1e-12 ? sqrt(var) : 0
        sx = 0
        for (i = 1; i <= m; i++) if (cCells[t, i] > 0) sx += cCells[t, i]
        cmean[t] = sx / cnt
    }

    # nearest neighbours
    nk = 0
    step = (m > 300) ? int(m / 300) : 1
    for (i = 1; i <= m; i += step) {
        useC = cellsOK[t] && cCells[t, i] > 0
        yk = knn_predict(t, 0, i, useC, 0)
        if (yk <= 0) continue
        pk = useC ? yk * cCells[t, i] : yk
        nk++
        tmp[nk] = absv(log(pk / cWork[t, i]))
    }
    knnErr[t] = (nk > 0) ? median(tmp, nk) : 1e9

    # ridge
    ridgeErr[t] = 1e9; ridgeOK[t] = 0
    nfeat[t] = 0
    # the real feature count comes from one dry build of a feature row
    features(t, 1, 0, x)
    p = 0; for (k in x) p++
    nfeat[t] = p
    if (m >= 8 && p >= 2 && p <= m / 2 && p <= 12) {
        if (ridge_fit(t, 0, beta) == p) {
            ridgeOK[t] = 1
            for (k = 1; k <= p; k++) rbeta[t, k] = beta[k]
            nk = 0
            step = (m > 120) ? int(m / 120) : 1
            for (i = 1; i <= m; i += step) {
                if (ridge_fit(t, i, beta) != p) continue
                features(t, i, 0, x)
                e = 0; for (k = 1; k <= p; k++) e += beta[k] * x[k]
                nk++
                tmp[nk] = absv(e - log(cWork[t, i]))
            }
            ridgeErr[t] = (nk > 0) ? median(tmp, nk) : 1e9
        }
    }
}

# ---- answer the queries ----------------------------------------------------

END {
    # report mode: how well each tag is predicted (used by --show-timings)
    if (report) {
        for (t in on) {
            if (on[t] >= minsamples) {
                prepare(t)
                printf "R\t%s\t%d\t%.3f\t%.3f\n", t, cn[t], (knnErr[t] > 1e8 ? -1 : knnErr[t]), (ridgeErr[t] > 1e8 ? -1 : ridgeErr[t])
            } else printf "R\t%s\t%d\t-1\t-1\n", t, on[t]
        }
    }
    for (q = 1; q <= nq; q++) {
        t = qTag[q]
        m = on[t] + 0
        ref = -1; conf = "none"; method = "none"; used = 0; mem = 0; err = 0
        if (m >= minsamples) {
            prepare(t)
            used = cn[t]
            useC = cellsOK[t] && qCells[q] > 0
            kv = knn_predict(t, q, 0, useC, qCells[q])
            kRef = -1
            if (kv > 0) kRef = useC ? kv * qCells[q] : kv
            # memory: largest peak among the nearest finished cases
            mem = 0
            if (kv > 0) {
                for (k = 1; k <= nn; k++) {
                    pk = cPeak[t, nnIdx[k]]
                    if (pk > 0) {
                        if (useC && cCells[t, nnIdx[k]] > 0) pk = pk * qCells[q] / cCells[t, nnIdx[k]]
                        if (pk > mem) mem = pk
                    }
                }
            }
            rRef = -1
            if (ridgeOK[t]) {
                p = nfeat[t]
                for (k = 1; k <= p; k++) beta[k] = rbeta[t, k]
                features(t, 0, q, x)
                e = 0; for (k = 1; k <= p; k++) e += beta[k] * x[k]
                if (e > -20 && e < 30) rRef = exp(e)
            }
            if (rRef > 0 && (kRef <= 0 || ridgeErr[t] < knnErr[t])) {
                work = rRef; method = "ridge"; err = ridgeErr[t]
            } else if (kRef > 0) {
                work = kRef; method = "knn"; err = knnErr[t]
            } else work = -1
            if (work > 0) {
                r = (t in rho && rho[t] > 0) ? rho[t] : 1
                ref = work * r / (qRanks[q] > 0 ? qRanks[q] : 1)
                if (ref < 0.001) ref = 0.001
                if (used >= 10 && err < 0.25) conf = "high"
                else if (err < 0.6) conf = "medium"
                else conf = "low"
            }
        }
        printf "E\t%s\t%.3f\t%s\t%s\t%d\t%.0f\t%.3f\n", qIdx[q], ref, conf, method, used, mem, (err > 1e8 ? -1 : err)
    }
}
