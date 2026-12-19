# --------------------------------------------------
# Table merge for  allParametric --append-from
#
# Adds the rows of an incoming case table (caseMatrix.csv or paramTable.csv) to the table of the
# study, with the incoming cases under their new names.  Columns are matched by name: a column
# that only one side has is left empty on the other side's rows.
#
#   awk -f append.awk -v dst=<file or ""> -v src=<file> -v map=<map> -v tag=<tag> -v wantTag=0|1
#
#   map   lines "oldName<TAB>newName[<TAB>tag]"  (only these incoming cases are taken, in this order;
#         the third field is the tag the case gets, else the tag variable)
#   wantTag  1: the table has a tag column (the study's table keeps its own layout when it exists)
#
# Standard output is the merged table.  Plain awk: works with mawk and gawk.
# --------------------------------------------------

function readHeader(file, cols,    line, n, i, a) {
    n = 0
    if ((getline line < file) > 0) {
        n = split(line, a, ",")
        for (i = 1; i <= n; i++) { sub(/\r$/, "", a[i]); cols[i] = a[i] }
    }
    return n
}

function has(list, n, name,    i) {
    for (i = 1; i <= n; i++) if (list[i] == name) return i
    return 0
}

BEGIN {
    FS = ","; OFS = ","
    nm = 0
    while ((getline line < map) > 0) {
        if (line == "") continue
        split(line, f, "\t")
        nm++; oldOf[nm] = f[1]; newOf[f[1]] = f[2]; tagOf[f[1]] = (f[3] != "" ? f[3] : tag)
    }
    close(map)

    nd = 0
    if (dst != "") { nd = readHeader(dst, D); close(dst) }
    ns = readHeader(src, S); close(src)
    if (ns == 0 || S[1] != "caseName") { print "append.awk: not a case table: " src > "/dev/stderr"; exit 1 }

    # layout of the output: the study's own header first, then the columns only the incoming table has
    nu = 0
    if (nd > 0) {
        for (i = 1; i <= nd; i++) U[++nu] = D[i]
        outTag = has(D, nd, "tag") ? 1 : 0
    } else {
        U[++nu] = "caseName"
        if (wantTag + 0) U[++nu] = "tag"
        outTag = wantTag + 0
    }
    for (i = 2; i <= ns; i++) {
        if (S[i] == "tag") continue
        if (!has(U, nu, S[i])) U[++nu] = S[i]
    }
    if (outTag && !has(U, nu, "tag")) { # study table without tag column: never add it to the middle
        outTag = 0
    }

    line = ""
    for (i = 1; i <= nu; i++) line = line (i > 1 ? "," : "") U[i]
    print line

    # the study's own rows are copied as they are, padded to the new columns
    if (nd > 0) {
        first = 1
        while ((getline line < dst) > 0) {
            if (first) { first = 0; continue }
            if (line == "") continue
            sub(/\r$/, "", line)
            k = split(line, r, ",")
            out = line
            for (i = nd + 1; i <= nu; i++) out = out ","
            print out
        }
        close(dst)
    }

    # the incoming rows, by column name
    first = 1
    while ((getline line < src) > 0) {
        if (first) { first = 0; continue }
        if (line == "") continue
        sub(/\r$/, "", line)
        split(line, r, ",")
        c = r[1]
        if (!(c in newOf)) continue
        for (i = 1; i <= ns; i++) val[S[i]] = r[i]
        val["caseName"] = newOf[c]
        if ("jobId" in val) {
            j = val["jobId"]; suf = "-" c
            if (length(j) >= length(suf) && substr(j, length(j) - length(suf) + 1) == suf)
                val["jobId"] = substr(j, 1, length(j) - length(suf)) "-" newOf[c]
        }
        val["tag"] = tagOf[c]
        row[c] = ""
        out = ""
        for (i = 1; i <= nu; i++) out = out (i > 1 ? "," : "") ((U[i] in val) ? val[U[i]] : "")
        row[c] = out
        have[c] = 1
        delete val
    }
    close(src)
    for (i = 1; i <= nm; i++) if (oldOf[i] in have) print row[oldOf[i]]
    exit 0
}
