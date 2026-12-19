# --------------------------------------------------
# Slowdown of a node under load (shared by estimate.awk and plan.awk)
#
# Loaded with  awk -f contention.awk -f <program>.awk ...
#
# A curve is a list "x:h,x:h,..." (x = ranks of OTHER cases busy on the node,
# h = extra time as a fraction: a case takes (1 + h) times as long as alone),
# sorted by x.  It starts at the origin (0, 0) implicitly and is interpolated
# linearly.  Beyond the last point the last slope continues, for at most as far
# again as the last point lies from the origin; then it stays flat.
# --------------------------------------------------

# H record:  H <node> <curve>
function h_define(nd, list,    n, a, i, p, k) {
    n = split(list, a, ",")
    k = 0
    for (i = 1; i <= n; i++) {
        split(a[i], p, ":")
        if (p[1] == "" || p[2] == "") continue
        k++
        hx[nd, k] = p[1] + 0
        hh[nd, k] = p[2] + 0
    }
    hn[nd] = k
}

function hcurve(nd, x,    n, i, x0, h0, slope, xe) {
    n = hn[nd] + 0
    if (n < 1 || x <= 0) return 0
    x0 = 0; h0 = 0
    for (i = 1; i <= n; i++) {
        if (x <= hx[nd, i]) {
            if (hx[nd, i] <= x0) return hh[nd, i]
            return h0 + (hh[nd, i] - h0) * (x - x0) / (hx[nd, i] - x0)
        }
        x0 = hx[nd, i]; h0 = hh[nd, i]
    }
    # beyond the last measured point
    if (n >= 2) slope = (hh[nd, n] - hh[nd, n - 1]) / (hx[nd, n] - hx[nd, n - 1])
    else slope = hh[nd, n] / hx[nd, n]
    if (slope < 0) slope = 0
    xe = x
    if (xe > 2 * hx[nd, n]) xe = 2 * hx[nd, n]
    return hh[nd, n] + slope * (xe - hx[nd, n])
}

# one-off query from the shell:  awk -v H_QUERY=1 -v H_CURVE="4:0.1,8:0.5" -v H_X=6 -f contention.awk
BEGIN {
    if (H_QUERY != "") {
        h_define("q", H_CURVE)
        printf "%.4f\n", hcurve("q", H_X + 0)
        exit
    }
}
