# Bash tab completion for allParametric.
#
# Installed by "allParametric -e" (sourced from ~/.bashrc).  To try it in the
# current shell only:
#     source core/completion.bash
# or
#     eval "$(allParametric --completion)"
#
# Completes options, tag names (from the case's tags/ folder), case names
# (from parametricStudy folders) and case directories.

_allParametric_case_dir() {
    local w
    for w in "${COMP_WORDS[@]:1}"; do
        [[ "$w" == -* ]] && continue
        if [ -f "$w/system/paramDict" ]; then
            printf '%s' "$w"
            return 0
        fi
    done
    printf '%s' "."
}

_allParametric_tags() {
    local dir=$1 d
    for d in "$dir"/tags/*/; do
        [ -d "$d" ] || continue
        d=${d%/}
        printf '%s\n' "${d##*/}"
    done
}

_allParametric_cases() {
    local dir=$1 d
    for d in "$dir"/parametricStudy/*/ "$dir"/tags/*/parametricStudy/*/ \
             "$dir"/tags/*/parametricStatus/*.status; do
        [ -e "$d" ] || continue
        d=${d%/}
        d=${d##*/}
        printf '%s\n' "${d%.status}"
    done | sort -uV
}

_allParametric() {
    local cur prev word opt dir i
    local opts="
        -a --append -b --backup -d --delete
        -m --metadata -l --status -r --resume -x --clean
        -t --delete-tags -D --delete-cases -X --terminate -W --reason -R --rerun -c --case
        --renumber-tags -S --start --unlist --purge
        -M --merge-tags -T --tag --append-from --on-duplicate --prefer-model
        --stop-node --start-node -P --plan -C --calibrate --node --repeat --default --model --schedule --show-timings --forget-timings
        -n --dry-run -y --yes
        -k --check -e --export -H --history -V --version -h --help --completion"

    COMPREPLY=()
    cur=${COMP_WORDS[COMP_CWORD]}
    prev=${COMP_WORDS[COMP_CWORD-1]}

    # Find the option that owns the word being completed.
    opt=""
    for ((i=COMP_CWORD-1; i>=1; i--)); do
        word=${COMP_WORDS[i]}
        if [[ "$word" == -* ]]; then
            opt=$word
            break
        fi
    done

    if [[ "$cur" == -* ]]; then
        COMPREPLY=($(compgen -W "$opts" -- "$cur"))
        return 0
    fi

    dir=$(_allParametric_case_dir)

    case "$opt" in
        -T|--tag|--tags|-t|--delete-tags|--renumber-tags|--forget-timings)
            COMPREPLY=($(compgen -W "$(_allParametric_tags "$dir")" -- "$cur"))
            ;;
        -c|--case|-C|--calibrate|-R|--rerun|-D|--delete-cases|-X|--terminate)
            COMPREPLY=($(compgen -W "$(_allParametric_cases "$dir")" -- "$cur"))
            ;;
        --stop-node|--start-node|--node|--nodes)
            COMPREPLY=($(compgen -W "$(awk '{ sub(/#.*/, ""); if ($1 != "") print $1 }' "$dir/system/nodes.conf" 2>/dev/null)" -- "$cur"))
            return 0
            ;;
        --schedule)
            COMPREPLY=($(compgen -W "auto fifo longestFirst shortestFirst" -- "$cur"))
            return 0
            ;;
        --on-duplicate)
            COMPREPLY=($(compgen -W "keep skip" -- "$cur"))
            return 0
            ;;
        --prefer-model)
            COMPREPLY=($(compgen -W "existing incoming" -- "$cur"))
            return 0
            ;;
        --append-from)
            COMPREPLY=($(compgen -d -- "$cur"))
            compopt -o filenames 2>/dev/null
            return 0
            ;;
        -S|--start|-H|--history|-W|--reason)
            COMPREPLY=()
            return 0
            ;;
    esac

    # Case directory (first positional word) or fall-through for list options.
    if [ ${#COMPREPLY[@]} -eq 0 ]; then
        COMPREPLY=($(compgen -d -- "$cur"))
        compopt -o filenames 2>/dev/null
    fi
    return 0
}

complete -F _allParametric allParametric
complete -F _allParametric ./allParametric
