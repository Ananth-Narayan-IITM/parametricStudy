# --------------------------------------------------
# Model merge for  allParametric --append-from
#
# One model file of the study (dst) and the same file of the incoming folder (src):
#
#   awk -f appendmodel.awk -v op=conflicts|merge -v kind=model|speed|contention \
#       -v dst=<file or ""> -v src=<file> -v tagmap=<file> -v pref=existing|incoming
#
#   model       model.csv       kind,name,value     rho/bias of a tag, speed of a node
#   speed       nodeSpeed.csv   node,speed,host,wall,benchmark     one row per node
#   contention  contention.csv  epoch,node,...      several rows per node (one block per node)
#
#   tagmap  lines "incomingTag<TAB>studyTag": the tag a learned value of the incoming folder belongs to.
#           A tag that is not in the map is not imported, so its learned values are left out.
#
# op=conflicts  prints "key<TAB>study value<TAB>incoming value" for every key both sides have with
#               different values (speeds differing by less than 0.5 % are the same).
# op=merge      prints the merged file: the study's rows (a conflicting one is replaced when
#               pref=incoming), then the incoming rows the study does not have.
# Plain awk: works with mawk and gawk.
# --------------------------------------------------

function absv(x) { return x < 0 ? -x : x }

function same(kind, a, b,    x, y, m) {
    if (a == b) return 1
    if (kind == "model" || kind == "speed") {
        x = a + 0; y = b + 0
        m = absv(x) > absv(y) ? absv(x) : absv(y)
        if (m == 0) return 1
        return (absv(x - y) / m < 0.005)
    }
    return 0
}

# load a file into keys / values / header; side is "d" or "s"
function load(file, side,    line, f, n, key, val, first, t) {
    first = 1
    while ((getline line < file) > 0) {
        sub(/\r$/, "", line)
        if (line == "") continue
        if (line ~ /^#/) continue
        if (first) {
            first = 0
            if (isHeader(line)) { if (side == "d") dhead = line; else shead = line; continue }
        }
        n = split(line, f, ",")
        if (kind == "model") {
            if (f[1] == "kind") continue
            if (f[1] == "rho" || f[1] == "bias") {
                if (side == "s") { if (!(f[2] in tmap)) continue; f[2] = tmap[f[2]] }
            }
            key = f[1] "," f[2]; val = f[3]
        } else if (kind == "speed") {
            if (f[1] == "node") continue
            key = f[1]; val = f[2]
        } else {
            if (f[2] == "node") continue
            key = f[2]; val = line
        }
        if (side == "d") {
            if (!(key in dkeyseen)) { dkeyseen[key] = 1; dorder[++nd] = key }
            if (kind == "contention") dval[key] = (key in dval ? dval[key] "\n" : "") val
            else { dval[key] = val; dline[key] = line }
        } else {
            if (!(key in skeyseen)) { skeyseen[key] = 1; sorder[++ns] = key }
            if (kind == "contention") sval[key] = (key in sval ? sval[key] "\n" : "") val
            else { sval[key] = val; sline[key] = line }
        }
    }
    close(file)
}

function isHeader(line) {
    return (line ~ /^kind,/ || line ~ /^node,/ || line ~ /^epoch,/)
}

BEGIN {
    FS = ","
    while ((getline l < tagmap) > 0) { split(l, q, "\t"); if (q[1] != "") tmap[q[1]] = q[2] }
    close(tagmap)
    dhead = ""; shead = ""
    if (dst != "") load(dst, "d")
    load(src, "s")
    dheader = (dhead != "" ? dhead : shead)

    if (op == "conflicts") {
        for (i = 1; i <= ns; i++) {
            k = sorder[i]
            if ((k in dval) && !same(kind, dval[k], sval[k])) {
                a = dval[k]; b = sval[k]
                gsub(/\n/, " | ", a); gsub(/\n/, " | ", b)
                printf "%s\t%s\t%s\n", k, (kind == "speed" ? dline[k] : a), (kind == "speed" ? sline[k] : b)
            }
        }
        exit 0
    }

    if (dheader != "") print dheader
    for (i = 1; i <= nd; i++) {
        k = dorder[i]
        useIn = ((k in sval) && !same(kind, dval[k], sval[k]) && pref == "incoming")
        emit(k, useIn)
    }
    for (i = 1; i <= ns; i++) {
        k = sorder[i]
        if (k in dval) continue
        emit(k, 1)
    }
    exit 0
}

function emit(k, fromSrc) {
    if (kind == "model") print k "," (fromSrc ? sval[k] : dval[k])
    else if (kind == "speed") print (fromSrc ? sline[k] : dline[k])
    else print (fromSrc ? sval[k] : dval[k])
}
