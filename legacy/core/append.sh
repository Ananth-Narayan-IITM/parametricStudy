#!/bin/bash

# --------------------------------------------------
# --append-from <folder> [--tag T] [--on-duplicate keep|skip] [--prefer-model existing|incoming]
#
# Adds the finished cases of another study folder (another PC, the HPC, an older copy) to this one.
#
#   * The cases get the next free numbers of THIS study, in the order of their old numbers
#     (this study ends at c64, the folder has c1..c8: they become c65..c72).
#   * Everything of a case follows it: result folder, logs, the rows of caseMatrix / paramTable.
#   * A case whose tag and parameter values exist here already is a duplicate: it is kept under
#     a new number, or skipped (--on-duplicate, else the user is asked).
#   * The timing history (paramTimings/observations.csv) of the cases is added, and the learned
#     model (model.csv, nodeSpeed.csv, contention.csv) is merged; where both have the same entry
#     with different values the user chooses which one is kept (--prefer-model, else asked).
#   * Nothing is changed before the plan is shown; -n shows it and stops.  A failure rolls back;
#     a crash is rolled back by the next --append-from.  Tables that were replaced are copied to
#     parametricImport/<time>/backup/.
#
# The folder that is read is never changed.
# --------------------------------------------------

append_core_awk() { printf '%s/%s' "$PARAMETRIC_CORE_DIR" "$1"; }

append_valid_name() {
    [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]
}

# Ask a question with one-letter answers.  append_ask <prompt> <letters>; the answer is in AP_ANSWER.
append_ask() {
    local prompt=$1 letters=$2 a
    AP_ANSWER=""
    if [ ! -t 0 ]; then return 1; fi
    while true; do
        printf '\n  %s ' "$prompt"
        read -r a || return 1
        a=${a,,}
        a=${a:0:1}
        if [ -n "$a" ] && [[ "$letters" == *"$a"* ]]; then AP_ANSWER=$a; return 0; fi
        if [ -z "$a" ]; then ui_info "Cancelled; nothing was changed"; AP_ANSWER=""; return 1; fi
        printf '  Please answer with one of: %s (Enter alone cancels)\n' "$letters"
    done
}

append_prefix_of() {
    local dir=$1 p="" t
    # foamDictionary cannot read a path with a space: read the line itself
    append_dict_prefix() {
        sed -n 's/^[[:space:]]*prefix[[:space:]][[:space:]]*\([^;[:space:]]*\)[[:space:]]*;.*/\1/p' "$1" 2>/dev/null | head -1 | tr -d '"'
    }
    p=$(append_dict_prefix "$dir/system/paramDict")
    if [ -z "$p" ]; then
        for t in "$dir"/tags/*/system/paramDict; do
            [ -f "$t" ] || continue
            p=$(append_dict_prefix "$t")
            [ -n "$p" ] && break
        done
    fi
    printf '%s' "$p"
}

# "tag<US>case<US>canonical parameters" (US = unit separator: an empty tag must survive "read") for every case of a caseMatrix.csv
append_matrix_rows() {
    awk -F, -v deftag="$2" '
        NR == 1 {
            n = NF
            for (i = 1; i <= n; i++) { h[i] = $i; sub(/\r$/, "", h[i]); if (h[i] == "tag") tc = i }
            m = 0
            for (i = 2; i <= n; i++) if (h[i] != "tag") ord[++m] = i
            for (a = 2; a <= m; a++) { t = ord[a]; for (b = a - 1; b >= 1 && h[ord[b]] > h[t]; b--) ord[b + 1] = ord[b]; ord[b + 1] = t }
            next
        }
        $1 == "" { next }
        {
            s = ""
            for (a = 1; a <= m; a++) { v = $(ord[a]); sub(/\r$/, "", v); s = s (a > 1 ? ";" : "") h[ord[a]] "=" v }
            tg = (tc && $tc != "") ? $tc : deftag
            printf "%s\037%s\037%s\n", tg, $1, s
        }' "$1"
}

# --------------------------------------------------
# Rolling back an unfinished import
# --------------------------------------------------

append_rollback_dir() {
    local d=$1 line f
    [ -f "$d/IN_PROGRESS" ] || return 0
    if [ -f "$d/created.list" ]; then
        while IFS= read -r line; do
            [ -n "$line" ] || continue
            case "$line" in
                "$CASE_DIR"/*) rm -rf -- "$line" ;;
            esac
        done < "$d/created.list"
    fi
    if [ -f "$d/backup.list" ]; then
        while IFS=$'\t' read -r f line; do
            [ -n "$f" ] || continue
            case "$f" in
                "$CASE_DIR"/*)
                    if [ "$line" == "none" ]; then rm -f -- "$f"
                    elif [ -f "$d/backup/$line" ]; then cp -p "$d/backup/$line" "$f"
                    fi
                    ;;
            esac
        done < "$d/backup.list"
    fi
    rm -f "$d/IN_PROGRESS"
    echo "rolled back" > "$d/result"
}

append_recover() {
    local d
    shopt -s nullglob
    for d in "$CASE_DIR"/parametricImport/*/; do
        d=${d%/}
        [ -f "$d/IN_PROGRESS" ] || continue
        ui_warn "An earlier --append-from did not finish (power cut or kill): rolling it back (${d##*/})"
        append_rollback_dir "$d"
        history_log "Interrupted import rolled back" "Import: ${d##*/}" "Reason: the import did not finish"
    done
    shopt -u nullglob
}

# --------------------------------------------------
# The command
# --------------------------------------------------

append_command() {
    local src=$APPEND_SRC tagged=$TAGGED_SUITE
    local destTag="" i k

    if [ -z "$src" ]; then ui_error "--append-from needs the folder to read"; return 1; fi
    if [ ! -d "$src" ]; then ui_error "Not a folder: $src"; return 1; fi
    src=$(cd "$src" && pwd -P) || { ui_error "Cannot open $src"; return 1; }
    if [ "$src" == "$(cd "$CASE_DIR" && pwd -P)" ]; then
        ui_error "The folder to append is this study itself"
        return 1
    fi

    if [ "$tagged" -eq 1 ]; then
        suite_read_tag_cases_all
    fi

    if [ ${#TAG_FILTER[@]} -gt 1 ]; then
        ui_error "--tag takes one tag here: the tag of this study that receives the cases (got: ${TAG_FILTER[*]})"
        return 1
    fi
    [ ${#TAG_FILTER[@]} -eq 1 ] && destTag=${TAG_FILTER[0]}

    if [ "$tagged" -eq 1 ] && [ -n "$destTag" ]; then
        append_valid_name "$destTag" || { ui_error "Invalid tag name: '$destTag'"; return 1; }
        if [ ! -d "$CASE_DIR/tags/$destTag" ] || [ ! -f "$CASE_DIR/tags/$destTag/system/paramDict" ]; then
            ui_error "This study has no tag '$destTag' (tags/$destTag/system/paramDict not found)"
            ui_info "Tags here: $(suite_all_tag_dirs | tr '\n' ' ')"
            ui_info "Create the tag first, or name an existing one"
            return 1
        fi
    fi
    if [ "$tagged" -eq 0 ] && [ -n "$destTag" ]; then
        ui_error "--tag does not apply: this study has no tags (tag false;): the cases go to the main folder"
        return 1
    fi

    # ---- read the folder ----
    local srcPrefix dstPrefix
    srcPrefix=$(append_prefix_of "$src")
    if [ "$tagged" -eq 1 ]; then
        local firstTag=${destTag:-}
        [ -n "$firstTag" ] || firstTag=$(suite_all_tag_names | head -1)
        [ -n "$firstTag" ] || firstTag=$(suite_all_tag_dirs | head -1)
        dstPrefix=$(suite_tag_prefix "$firstTag")
    else
        dstPrefix=$(foamDictionary "$CASE_DIR/system/paramDict" -entry prefix -value 2>/dev/null | tr -d '";[:space:]')
    fi
    if [ -z "$dstPrefix" ]; then ui_error "This study has no case prefix (prefix in system/paramDict)"; return 1; fi
    SUITE_PREFIX=$dstPrefix
    if [ -z "$srcPrefix" ]; then
        ui_warn "The folder has no system/paramDict with a prefix; assuming the same prefix as this study ($dstPrefix)"
        srcPrefix=$dstPrefix
    fi

    local -a rowNum=() rowTag=() rowOld=() rowCanon=() rowSide=() rowStatus=()
    local -A seen=()
    local sideDir sideTag t cs canon num n skippedNames=0 badNames=0

    append_scan_side() {
        local side=$1 deftag=$2 m
        m="$side/paramDatabase/caseMatrix.csv"
        [ -f "$m" ] || return 0
        while IFS=$'\037' read -r t cs canon; do
            [ -n "$cs" ] || continue
            if ! append_valid_name "$cs" || { [ -n "$t" ] && ! append_valid_name "$t"; }; then
                badNames=$((badNames + 1)); continue
            fi
            [ -n "${seen[$t|$cs]:-}" ] && continue
            num=${cs#"$srcPrefix"}
            if [ "$num" == "$cs" ] || ! [[ "$num" =~ ^[0-9]+$ ]]; then
                skippedNames=$((skippedNames + 1)); continue
            fi
            seen[$t|$cs]=1
            rowNum+=("$((10#$num))"); rowTag+=("$t"); rowOld+=("$cs"); rowCanon+=("$canon"); rowSide+=("$side")
        done < <(append_matrix_rows "$m" "$deftag")
    }

    shopt -s nullglob
    for sideDir in "$src"/tags/*/; do
        sideDir=${sideDir%/}; sideTag=${sideDir##*/}
        append_scan_side "$sideDir" "$sideTag"
    done
    shopt -u nullglob
    append_scan_side "$src" ""

    if [ "${#rowOld[@]}" -eq 0 ]; then
        ui_error "Nothing to append: no cases found in $src"
        ui_info "Expected paramDatabase/caseMatrix.csv in the folder, or in tags/<tag>/ of it"
        return 1
    fi
    [ "$badNames" -gt 0 ] && ui_warn "$badNames case/tag name(s) with unusual characters were ignored"
    [ "$skippedNames" -gt 0 ] && ui_warn "$skippedNames case(s) ignored: their name is not ${srcPrefix}<number>"

    # ---- where the cases go ----
    local anyEmptyTag=0
    for ((i=0;i<${#rowOld[@]};i++)); do
        [ -z "${rowTag[$i]}" ] && anyEmptyTag=1
    done
    local -a rowDest=()
    local -A srcTagsSeen=()
    for ((i=0;i<${#rowOld[@]};i++)); do
        if [ "$tagged" -eq 1 ]; then
            if [ -n "$destTag" ]; then
                rowDest+=("$destTag")
            elif [ -z "${rowTag[$i]}" ]; then
                ui_error "The folder has no tags, and this study has tags: say which tag receives the cases"
                ui_info "Example:  allParametric --append-from $src --tag <tag>   (tags here: $(suite_all_tag_dirs | tr '\n' ' '))"
                return 1
            else
                if [ ! -f "$CASE_DIR/tags/${rowTag[$i]}/system/paramDict" ]; then
                    ui_error "This study has no tag '${rowTag[$i]}' (the folder has it)"
                    ui_info "Tags here: $(suite_all_tag_dirs | tr '\n' ' ')"
                    ui_info "Create it, or put all cases in one tag of this study:  --tag <tag>"
                    return 1
                fi
                rowDest+=("${rowTag[$i]}")
            fi
        else
            if [ -n "${rowTag[$i]}" ]; then
                ui_error "The folder is a tagged study (tag ${rowTag[$i]}) and this study has no tags: not supported"
                ui_info "Make this study tagged first, or append the cases of one tag by hand"
                return 1
            fi
            rowDest+=("untagged")
        fi
        
    done

    # ---- the source must not be in use ----
    if [ -f "$src/parametricSuite/suite.lock" ] && command -v flock >/dev/null 2>&1; then
        if ! ( flock -n 8 ) 8<"$src/parametricSuite/suite.lock" 2>/dev/null; then
            ui_error "The folder is in use by a running study (its suite lock is held); wait until it has finished"
            return 1
        fi
    fi

    # ---- lock, recover, number ----
    local dryRun=${DRY_RUN:-0}
    if [ "$dryRun" -eq 0 ]; then
        suite_lock || return 1
        trap 'suite_unlock' EXIT
        append_recover
    fi

    # order: by the old number (then tag, then name)
    local -a order=()
    mapfile -t order < <(for ((i=0;i<${#rowOld[@]};i++)); do printf '%s\t%s\t%s\t%s\n' "${rowNum[$i]}" "${rowDest[$i]}" "${rowOld[$i]}" "$i"; done \
        | sort -t$'\t' -k1,1n -k2,2 -k3,3 | cut -f4)

    # duplicates: same destination tag and same parameter values already in this study
    local -A existing=()
    local dtag
    local -a dtags=()
    for ((i=0;i<${#rowDest[@]};i++)); do
        suite_tag_in_list "${rowDest[$i]}" "${dtags[@]}" || dtags+=("${rowDest[$i]}")
    done
    for dtag in "${dtags[@]}"; do
        local mt
        if [ "$tagged" -eq 1 ]; then
            for mt in "$CASE_DIR/tags/$dtag/paramDatabase/caseMatrix.csv" "$CASE_DIR/paramDatabase/caseMatrix.csv"; do
                [ -f "$mt" ] || continue
                while IFS=$'\037' read -r t cs canon; do
                    if [ "$mt" == "$CASE_DIR/paramDatabase/caseMatrix.csv" ]; then
                        [ "$t" == "$dtag" ] || continue
                    fi
                    existing["$dtag|$canon"]=$cs
                done < <(append_matrix_rows "$mt" "$dtag")
            done
        else
            mt="$CASE_DIR/paramDatabase/caseMatrix.csv"
            if [ -f "$mt" ]; then
                while IFS=$'\037' read -r t cs canon; do existing["$dtag|$canon"]=$cs; done < <(append_matrix_rows "$mt" "$dtag")
            fi
        fi
    done

    local -a dupOf=()
    local dupCount=0
    for ((i=0;i<${#rowOld[@]};i++)); do
        if [ -n "${existing[${rowDest[$i]}|${rowCanon[$i]}]:-}" ]; then
            dupOf[$i]=${existing[${rowDest[$i]}|${rowCanon[$i]}]}
            dupCount=$((dupCount + 1))
        else
            dupOf[$i]=""
        fi
    done

    local dupAction=${APPEND_DUP:-}
    if [ "$dupCount" -gt 0 ] && [ -z "$dupAction" ]; then
        ui_section "Cases that exist already"
        ui_info "Same tag and same parameter values as a case of this study:"
        printf '\n  %-12s %-12s %-12s %s\n' "In the folder" "Tag" "Here" "Parameters"
        for k in "${order[@]}"; do
            [ -n "${dupOf[$k]}" ] || continue
            printf '  %-12s %-12s %-12s %s\n' "${rowOld[$k]}" "${rowDest[$k]}" "${dupOf[$k]}" "$(ui_fit "${rowCanon[$k]//;/ }" 60)"
        done
        if [ "${CLEAN_YES:-0}" -eq 1 ]; then
            dupAction=keep
            ui_info "-y given: the duplicates are kept as new cases with the next numbers (--on-duplicate skip leaves them out)"
        elif [ "$dryRun" -eq 1 ]; then
            dupAction=keep
            ui_info "Dry run: shown as if kept (a real run asks, or use --on-duplicate keep|skip)"
        elif [ -t 0 ]; then
            printf '\n  [k] keep them as new cases with the next numbers   [s] skip them   (Enter cancels)'
            if ! append_ask "Your choice [k/s]:" "ks"; then trap - EXIT; suite_unlock; return 1; fi
            case "$AP_ANSWER" in k) dupAction=keep ;; s) dupAction=skip ;; esac
        else
            ui_error "$dupCount case(s) exist already and there is no terminal to ask"
            ui_info "Say what to do:  --on-duplicate keep   (new numbers)   or   --on-duplicate skip"
            [ "$dryRun" -eq 0 ] && { trap - EXIT; suite_unlock; }
            return 1
        fi
    fi
    dupAction=${dupAction:-keep}

    # numbers
    local highest next
    highest=$(suite_highest_number "$dstPrefix")
    next=$((highest + 1))
    local -a rowNew=() rowAct=()
    for ((i=0;i<${#rowOld[@]};i++)); do rowNew[$i]=""; rowAct[$i]=copy; done
    for k in "${order[@]}"; do
        if [ -n "${dupOf[$k]}" ] && [ "$dupAction" == "skip" ]; then
            rowAct[$k]=skip
            continue
        fi
        rowNew[$k]="${dstPrefix}${next}"
        next=$((next + 1))
    done
    local copyCount=0 skipCount=0
    for ((i=0;i<${#rowOld[@]};i++)); do
        [ "${rowAct[$i]}" == copy ] && copyCount=$((copyCount + 1)) || skipCount=$((skipCount + 1))
    done
    if [ "$copyCount" -eq 0 ]; then
        ui_ok "Nothing to append: every case of the folder exists already"
        [ "$dryRun" -eq 0 ] && { trap - EXIT; suite_unlock; }
        return 0
    fi

    # the names must be free, also on disk
    for k in "${order[@]}"; do
        [ "${rowAct[$k]}" == copy ] || continue
        local nm=${rowNew[$k]} dl
        for dl in "$CASE_DIR/parametricStudy/$nm" "$CASE_DIR"/tags/*/parametricStudy/"$nm"; do
            if [ -e "$dl" ]; then
                ui_error "Case name $nm is already taken on disk: $dl"
                ui_info "Run  allParametric -l  to see the numbers in use, and remove the stray folder"
                [ "$dryRun" -eq 0 ] && { trap - EXIT; suite_unlock; }
                return 1
            fi
        done
    done

    # ---- the model ----
    local mdir="$src/paramTimings"
    local tmap tmp0
    tmp0=$(mktemp -d "${TMPDIR:-/tmp}/allParametric.append.XXXXXX") || return 1
    tmap="$tmp0/tagmap"
    : > "$tmap"
    local -A tmapSeen=()
    for ((i=0;i<${#rowOld[@]};i++)); do
        [ "${rowAct[$i]}" == copy ] || continue
        [ -n "${tmapSeen[${rowTag[$i]:--}]:-}" ] && continue
        tmapSeen[${rowTag[$i]:--}]=1
        printf '%s\t%s\n' "${rowTag[$i]}" "${rowDest[$i]}" >> "$tmap"
    done

    local conflictsFile="$tmp0/conflicts" kindName file srcFile dstFile
    : > "$conflictsFile"
    local haveModel=0
    if [ "$tagged" -eq 1 ] && [ -d "$mdir" ]; then
        for kindName in model:model.csv speed:nodeSpeed.csv contention:contention.csv; do
            file=${kindName#*:}; kindName=${kindName%%:*}
            srcFile="$mdir/$file"; dstFile="$(timings_dir)/$file"
            [ -f "$srcFile" ] || continue
            haveModel=1
            [ -f "$dstFile" ] || dstFile=""
            awk -f "$(append_core_awk appendmodel.awk)" -v op=conflicts -v kind="$kindName" \
                -v dst="$dstFile" -v src="$srcFile" -v tagmap="$tmap" | sed "s#^#$file\t#" >> "$conflictsFile"
        done
    fi

    local conflictCount
    conflictCount=$(wc -l < "$conflictsFile" | tr -d ' ')
    local prefer=${APPEND_PREFER:-}
    if [ "$conflictCount" -gt 0 ] && [ -z "$prefer" ]; then
        ui_section "The two models disagree"
        ui_info "Both studies learned a value for the same entry; only one can be kept"
        printf '\n  %-16s %-24s %-34s %s\n' "File" "Entry" "This study" "The folder"
        while IFS=$'\t' read -r file key a b; do
            printf '  %-16s %-24s %-34s %s\n' "$file" "$(ui_fit "$key" 24)" "$(ui_fit "$a" 34)" "$(ui_fit "$b" 40)"
        done < "$conflictsFile"
        if [ "${CLEAN_YES:-0}" -eq 1 ]; then
            prefer=existing
            ui_info "-y given: this study's values are kept (--prefer-model incoming takes those of the folder)"
        elif [ "$dryRun" -eq 1 ]; then
            prefer=existing
            ui_info "Dry run: shown as if this study's values are kept (a real run asks, or use --prefer-model existing|incoming)"
        elif [ -t 0 ]; then
            printf '\n  [e] keep the values of this study   [i] take the values of the folder   (Enter cancels)'
            if ! append_ask "Your choice [e/i]:" "ei"; then rm -rf "$tmp0"; trap - EXIT; suite_unlock; return 1; fi
            case "$AP_ANSWER" in e) prefer=existing ;; i) prefer=incoming ;; esac
        else
            ui_error "$conflictCount model entr(y/ies) differ and there is no terminal to ask"
            ui_info "Say which to keep:  --prefer-model existing   or   --prefer-model incoming"
            rm -rf "$tmp0"
            [ "$dryRun" -eq 0 ] && { trap - EXIT; suite_unlock; }
            return 1
        fi
    fi
    prefer=${prefer:-existing}

    # ---- the plan ----
    ui_section "Append plan"
    ui_kv "From" "$src"
    ui_kv "Into" "$CASE_DIR"
    ui_kv "Cases" "$copyCount to append$([ "$skipCount" -gt 0 ] && printf ', %s skipped as duplicates' "$skipCount")"
    ui_kv "Numbers" "${dstPrefix}$((highest + 1)) .. ${dstPrefix}$((next - 1))  (this study ends at ${dstPrefix}${highest})"
    [ "$haveModel" -eq 1 ] && ui_kv "Model" "merged ($conflictCount conflicting entr(y/ies): $prefer values kept)"
    printf '\n  %-12s %-12s %-12s %-12s %s\n' "Old case" "Old tag" "New case" "New tag" "Parameters / note"
    for k in "${order[@]}"; do
        local note
        if [ "${rowAct[$k]}" == skip ]; then
            note="duplicate of ${dupOf[$k]}: skipped"
            printf '  %-12s %-12s %-12s %-12s %s\n' "${rowOld[$k]}" "${rowTag[$k]:--}" "-" "${rowDest[$k]}" "$note"
        else
            note=$(ui_fit "${rowCanon[$k]//;/ }" 50)
            [ -n "${dupOf[$k]}" ] && note="$note  (same as ${dupOf[$k]}, kept)"
            printf '  %-12s %-12s %-12s %-12s %s\n' "${rowOld[$k]}" "${rowTag[$k]:--}" "${rowNew[$k]}" "${rowDest[$k]}" "$note"
        fi
    done

    if [ "$dryRun" -eq 1 ]; then
        echo
        ui_info "Dry run; nothing was changed"
        rm -rf "$tmp0"
        return 0
    fi

    if [ "${CLEAN_YES:-0}" -ne 1 ]; then
        if [ ! -t 0 ]; then
            ui_error "The append needs confirmation; run interactively or use --yes"
            rm -rf "$tmp0"; trap - EXIT; suite_unlock; return 1
        fi
        if ! append_ask "Append these $copyCount case(s) now?  [y/N]" "yn" || [ "$AP_ANSWER" != y ]; then
            ui_info "Cancelled; nothing was changed"
            rm -rf "$tmp0"; trap - EXIT; suite_unlock; return 1
        fi
    fi

    append_apply "$tmp0" "$tmap" "$prefer" "$srcPrefix" "$dstPrefix" "$src" "$tagged" || {
        local arc=$?
        rm -rf "$tmp0"; trap - EXIT; suite_unlock
        return "$arc"
    }

    rm -rf "$tmp0"
    suite_unlock
    trap - EXIT
    return 0
}

# Write the plan to disk (journal) and do it.  The arrays of append_command are visible here (dynamic scope).
append_apply() {
    local tmp0=$1 tmap=$2 prefer=$3 srcPrefix=$4 dstPrefix=$5 src=$6 tagged=$7
    local stamp jdir i k side dside layout old new tg
    local -A dstLayout=()
    local created="" t

    stamp=$(date +%Y%m%d-%H%M%S)-$$
    jdir="$CASE_DIR/parametricImport/$stamp"
    mkdir -p "$jdir/backup" || { ui_error "Cannot create $jdir"; return 1; }
    : > "$jdir/created.list"; : > "$jdir/backup.list"
    printf '%s\n' "$src" > "$jdir/source"
    echo "$$" > "$jdir/IN_PROGRESS"

    # layout of each destination tag: where its tables live
    local dtag
    for ((i=0;i<${#rowDest[@]};i++)); do
        dtag=${rowDest[$i]}
        [ -n "${dstLayout[$dtag]:-}" ] && continue
        if [ "$tagged" -eq 0 ]; then dstLayout[$dtag]=flat
        elif [ -f "$CASE_DIR/tags/$dtag/paramDatabase/paramTable.csv" ] || [ -f "$CASE_DIR/tags/$dtag/paramDatabase/caseMatrix.csv" ]; then
            dstLayout[$dtag]=tag
        elif [ -f "$CASE_DIR/paramDatabase/paramTable.csv" ] && \
             awk -F, -v t="$dtag" 'NR==1 { for (i=1;i<=NF;i++) if ($i=="tag") g=i; next } g && $g==t { f=1 } END { exit !f }' "$CASE_DIR/paramDatabase/paramTable.csv"; then
            dstLayout[$dtag]=main
        elif suite_merge_enabled; then
            dstLayout[$dtag]=main
        else
            dstLayout[$dtag]=tag
        fi
    done

    local fail=0 step=0
    append_fail() { ui_error "$1"; fail=1; }
    append_crashpoint() {
        step=$((step + 1))
        if [ -n "${PARAMETRIC_TEST_APPEND_CRASH:-}" ] && [ "$step" -gt "$PARAMETRIC_TEST_APPEND_CRASH" ]; then kill -9 $$; fi
    }

    # ---- files of the cases ----
    local pair from to dir logDst resDst meshSrc
    local -a pairs=()
    for k in "${order[@]}"; do
        [ "${rowAct[$k]}" == copy ] || continue
        old=${rowOld[$k]}; new=${rowNew[$k]}; side=${rowSide[$k]}; dtag=${rowDest[$k]}
        case "${dstLayout[$dtag]}" in
            tag) dside="$CASE_DIR/tags/$dtag" ;;
            *)   dside="$CASE_DIR" ;;
        esac
        if [ -d "$side/parametricStudy/$old" ]; then
            mkdir -p "$dside/parametricStudy" || { append_fail "Cannot create $dside/parametricStudy"; break; }
            resDst="$dside/parametricStudy/$new"
            if [ -e "$resDst" ]; then append_fail "Target exists: $resDst"; break; fi
            printf '%s\n' "$resDst" >> "$jdir/created.list"
            if ! cp -a "$side/parametricStudy/$old" "$resDst"; then append_fail "Copy failed: $side/parametricStudy/$old"; break; fi
        fi
        append_crashpoint
        if [ -d "$side/parametricLogs" ]; then
            for pair in "log.Allrun.$old|log.Allrun.$new" "full.$old.log|full.$new.log" "worker.$old.log|worker.$new.log" \
                        "${old}_time.txt|${new}_time.txt" "${old}_calc.txt|${new}_calc.txt"; do
                from=${pair%%|*}; to=${pair#*|}
                [ -f "$side/parametricLogs/$from" ] || continue
                mkdir -p "$dside/parametricLogs"
                [ -e "$dside/parametricLogs/$to" ] && continue
                printf '%s\n' "$dside/parametricLogs/$to" >> "$jdir/created.list"
                cp -p "$side/parametricLogs/$from" "$dside/parametricLogs/$to" || { append_fail "Copy failed: $from"; break 2; }
            done
        fi
        if [ -f "$side/paramDatabase/${old}_mesh.txt" ]; then
            mkdir -p "$dside/paramDatabase"
            printf '%s\n' "$dside/paramDatabase/${new}_mesh.txt" >> "$jdir/created.list"
            cp -p "$side/paramDatabase/${old}_mesh.txt" "$dside/paramDatabase/${new}_mesh.txt" || { append_fail "Copy failed: ${old}_mesh.txt"; break; }
        fi
    done

    # ---- the tables: one merged file per destination, replaced at the end ----
    local -a replaceSrc=() replaceDst=()
    if [ "$fail" -eq 0 ]; then
        local -A doneTable=()
        local tbl wantTag srcName dstFile mapf outf sideKey
        for dtag in "${dtags[@]}"; do
            case "${dstLayout[$dtag]}" in
                tag) dside="$CASE_DIR/tags/$dtag" ;;
                *)   dside="$CASE_DIR" ;;
            esac
            # one incoming table per source side that has cases for this destination tag
            local -A sidesSeen=()
            for ((i=0;i<${#rowOld[@]};i++)); do
                [ "${rowDest[$i]}" == "$dtag" ] && [ "${rowAct[$i]}" == copy ] || continue
                [ -n "${sidesSeen[${rowSide[$i]}]:-}" ] && continue
                sidesSeen[${rowSide[$i]}]=1
                for tbl in caseMatrix paramTable; do
                    srcName="${rowSide[$i]}/paramDatabase/$tbl.csv"
                    [ -f "$srcName" ] || continue
                    dstFile="$dside/paramDatabase/$tbl.csv"
                    case "${dstLayout[$dtag]}:$tbl" in
                        tag:caseMatrix|flat:caseMatrix) wantTag=0 ;;
                        *) wantTag=1 ;;
                    esac
                    mapf="$tmp0/map.$tbl.$RANDOM"
                    for ((k=0;k<${#rowOld[@]};k++)); do
                        [ "${rowDest[$k]}" == "$dtag" ] && [ "${rowAct[$k]}" == copy ] && [ "${rowSide[$k]}" == "${rowSide[$i]}" ] || continue
                        printf '%s\t%s\t%s\n' "${rowOld[$k]}" "${rowNew[$k]}" "$dtag"
                    done | sort -t$'\t' -k2,2V > "$mapf.unsorted"
                    # in the order of the new numbers
                    awk -F'\t' '{ n = $2; sub(/^[^0-9]*/, "", n); printf "%d\t%s\n", n, $0 }' "$mapf.unsorted" | sort -n | cut -f2- > "$mapf"
                    outf="$tmp0/out.$tbl.$RANDOM"
                    # merge on top of an earlier merge for the same destination file
                    if [ -n "${doneTable[$dstFile]:-}" ]; then srcName2=${doneTable[$dstFile]}; else srcName2=$dstFile; [ -f "$srcName2" ] || srcName2=""; fi
                    if ! awk -f "$(append_core_awk append.awk)" -v dst="$srcName2" -v src="$srcName" -v map="$mapf" -v tag="$dtag" -v wantTag="$wantTag" > "$outf"; then
                        append_fail "Cannot merge $srcName"; break 3
                    fi
                    doneTable[$dstFile]=$outf
                done
            done
            unset sidesSeen
        done
    fi

    # ---- model files and history ----
    local obsOut="" modelOut=()
    if [ "$fail" -eq 0 ] && [ "$tagged" -eq 1 ] && [ -d "$src/paramTimings" ]; then
        local kindName file
        for kindName in model:model.csv speed:nodeSpeed.csv contention:contention.csv; do
            file=${kindName#*:}; kindName=${kindName%%:*}
            [ -f "$src/paramTimings/$file" ] || continue
            local dfile="$(timings_dir)/$file" outm="$tmp0/model.$file"
            [ -f "$dfile" ] || dfile=""
            if ! awk -f "$(append_core_awk appendmodel.awk)" -v op=merge -v kind="$kindName" -v pref="$prefer" \
                    -v dst="$dfile" -v src="$src/paramTimings/$file" -v tagmap="$tmap" > "$outm"; then
                append_fail "Cannot merge the model file $file"; break
            fi
            doneTable["$(timings_dir)/$file"]=$outm
        done
        if [ "$fail" -eq 0 ] && [ -f "$src/paramTimings/observations.csv" ]; then
            local omap="$tmp0/obsmap"
            : > "$omap"
            for ((i=0;i<${#rowOld[@]};i++)); do
                [ "${rowAct[$i]}" == copy ] || continue
                printf '%s\t%s\t%s\t%s\n' "${rowTag[$i]}" "${rowOld[$i]}" "${rowNew[$i]}" "${rowDest[$i]}" >> "$omap"
            done
            obsOut="$tmp0/obs.out"
            local dobs="$(timings_obs_file)"
            {
                if [ -f "$dobs" ]; then cat "$dobs"; else echo "$TIMINGS_OBS_HEADER"; fi
                awk -F, -v OFS=, -v omap="$omap" '
                    BEGIN { while ((getline l < omap) > 0) { split(l, q, "\t"); nn[q[1] SUBSEP q[2]] = q[3]; dt[q[1] SUBSEP q[2]] = q[4] } }
                    NR == 1 { next }
                    { k = $2 SUBSEP $3; if (k in nn) { $2 = dt[k]; $3 = nn[k]; print } }' "$src/paramTimings/observations.csv"
            } > "$obsOut" || append_fail "Cannot merge the history"
            [ "$fail" -eq 0 ] && doneTable["$dobs"]=$obsOut
        fi
    fi

    # ---- replace the tables (the old ones are kept in backup/) ----
    if [ "$fail" -eq 0 ]; then
        local target newf rel
        for target in "${!doneTable[@]}"; do
            newf=${doneTable[$target]}
            mkdir -p "$(dirname "$target")"
            if [ -f "$target" ]; then
                rel=$(printf '%s' "${target#"$CASE_DIR"/}" | tr '/' '_')
                cp -p "$target" "$jdir/backup/$rel" || { append_fail "Cannot back up $target"; break; }
                printf '%s\t%s\n' "$target" "$rel" >> "$jdir/backup.list"
            else
                printf '%s\t%s\n' "$target" none >> "$jdir/backup.list"
            fi
        done
    fi
    if [ "$fail" -eq 0 ]; then
        for target in "${!doneTable[@]}"; do
            append_crashpoint
            cp "${doneTable[$target]}" "$target.append.$$" && mv "$target.append.$$" "$target" || { append_fail "Cannot write $target"; rm -f "$target.append.$$"; break; }
        done
    fi

    if [ "$fail" -ne 0 ]; then
        ui_error "The append failed; undoing it"
        append_rollback_dir "$jdir"
        history_log "Append failed" "From: $src" "Result: rolled back"
        return 1
    fi

    # ---- derived files, history ----
    if [ "$tagged" -eq 1 ]; then
        suite_refresh_after_edit
    fi
    rm -f "$jdir/IN_PROGRESS"
    echo "done" > "$jdir/result"
    {
        printf 'old\ttag\tnew\tnewTag\n'
        for k in "${order[@]}"; do
            [ "${rowAct[$k]}" == copy ] && printf '%s\t%s\t%s\t%s\n' "${rowOld[$k]}" "${rowTag[$k]}" "${rowNew[$k]}" "${rowDest[$k]}"
        done
    } > "$jdir/map.tsv"

    local lines=""
    for k in "${order[@]}"; do
        [ "${rowAct[$k]}" == copy ] || continue
        lines+="  ${rowDest[$k]}: ${rowOld[$k]} -> ${rowNew[$k]}"$'\n'
    done
    history_log "Cases appended from another study" \
        "From: $src" \
        "Cases: $copyCount (skipped duplicates: $skipCount)" \
        "Numbers: ${dstPrefix}$((highest + 1)) .. ${dstPrefix}$((next - 1))" \
        "Duplicates: $dupAction" \
        "Model conflicts: $conflictCount (kept: $prefer)" \
        "Backup of replaced tables: parametricImport/$stamp/backup" \
        "Appended (tag: old -> new):" \
        "${lines%$'\n'}"

    ui_ok "Appended $copyCount case(s): ${dstPrefix}$((highest + 1)) .. ${dstPrefix}$((next - 1))"
    ui_info "The old -> new names are in parametricImport/$stamp/map.tsv; the replaced tables are in its backup/ folder"
    return 0
}
