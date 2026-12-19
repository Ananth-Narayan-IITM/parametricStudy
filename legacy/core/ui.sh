#!/bin/bash

# --------------------------------------------------
# Console UI helpers
#
# Colours are enabled only for interactive terminals and
# can be disabled with NO_COLOR=1.
# --------------------------------------------------

UI_ANSI=0

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ] && [ "${TERM:-dumb}" != "dumb" ]; then
    if [ "$(tput colors 2>/dev/null || echo 0)" -gt 0 ]; then
        UI_ANSI=1
    fi
fi
# PARAMETRIC_COLOR=always forces colour (for example when piping to less -R).
[ "${PARAMETRIC_COLOR:-}" == "always" ] && [ -z "${NO_COLOR:-}" ] && UI_ANSI=1

# Terminal background: light or dark.  PARAMETRIC_THEME=light|dark overrides;
# otherwise COLORFGBG ("fg;bg", set by many terminals) decides; dark is assumed.
ui_detect_theme() {
    local bg

    case "${PARAMETRIC_THEME:-}" in
        light|dark) printf '%s' "$PARAMETRIC_THEME"; return 0 ;;
    esac
    if [ -n "${COLORFGBG:-}" ]; then
        bg=${COLORFGBG##*;}
        case "$bg" in
            7|15) printf 'light'; return 0 ;;
            [0-6]|8|default) printf 'dark'; return 0 ;;
        esac
    fi
    printf 'dark'
}

UI_THEME=$(ui_detect_theme)

if [ "$UI_ANSI" -eq 1 ]; then
    UI_RESET=$'\033[0m'
    UI_BOLD=$'\033[1m'
    UI_DIM=$'\033[2m'
    if [ "$(tput colors 2>/dev/null || echo 8)" -ge 256 ]; then
        if [ "$UI_THEME" == "light" ]; then
            # darker shades stay readable on a white background
            UI_RED=$'\033[38;5;160m'
            UI_GREEN=$'\033[38;5;28m'
            UI_YELLOW=$'\033[38;5;130m'
            UI_CYAN=$'\033[38;5;25m'
            UI_ACCENT=$'\033[1;38;5;54m'
        else
            # lighter shades stay readable on a black background
            UI_RED=$'\033[38;5;203m'
            UI_GREEN=$'\033[38;5;78m'
            UI_YELLOW=$'\033[38;5;221m'
            UI_CYAN=$'\033[38;5;80m'
            UI_ACCENT=$'\033[1;38;5;147m'
        fi
    else
        UI_RED=$'\033[31m'
        UI_GREEN=$'\033[32m'
        UI_YELLOW=$'\033[33m'
        UI_CYAN=$'\033[36m'
        UI_ACCENT=$'\033[1m'
    fi
else
    UI_RESET=""
    UI_BOLD=""
    UI_DIM=""
    UI_RED=""
    UI_GREEN=""
    UI_YELLOW=""
    UI_CYAN=""
    UI_ACCENT=""
fi

# Colour the state words (DONE FAILED RUNNING QUEUED SKIPPED PARTIAL ...) in
# already aligned table text.  Pass-through when colour is off.
ui_paint() {
    if [ "$UI_ANSI" -ne 1 ]; then
        cat
        return
    fi
    sed -E \
        -e "s/(^|[ (])(DONE)([ ,)]|$)/\1${UI_GREEN}\2${UI_RESET}\3/g" \
        -e "s/(^|[ (])(FAILED)([ ,)]|$)/\1${UI_RED}${UI_BOLD}\2${UI_RESET}\3/g" \
        -e "s/(^|[ (])(RUNNING)([ ,)]|$)/\1${UI_CYAN}${UI_BOLD}\2${UI_RESET}\3/g" \
        -e "s/(^|[ (])(QUEUED|PARTIAL|INCOMPLETE)([ ,)]|$)/\1${UI_YELLOW}\2${UI_RESET}\3/g" \
        -e "s/(^|[ (])(SKIPPED|EMPTY)([ ,)]|$)/\1${UI_DIM}\2${UI_RESET}\3/g" \
        -e "s/(^|[ (])(rerun)([ ,)]|$)/\1${UI_YELLOW}\2${UI_RESET}\3/g" \
        -e "s/(^|[ (])(finalize)([ ,)]|$)/\1${UI_CYAN}\2${UI_RESET}\3/g" \
        -e "s/(^|[ (])(blocked)([ ,)]|$)/\1${UI_RED}\2${UI_RESET}\3/g"
}

if [ -z "${UI_WIDTH:-}" ]; then
    if [ -t 1 ]; then
        UI_WIDTH=$(tput cols 2>/dev/null || echo 64)
    else
        UI_WIDTH=64
    fi
fi

if ! [[ "$UI_WIDTH" =~ ^[0-9]+$ ]]; then
    UI_WIDTH=64
fi

[ "$UI_WIDTH" -lt 60 ] && UI_WIDTH=60
[ "$UI_WIDTH" -gt 120 ] && UI_WIDTH=120

ui_rule() {
    printf '%s' "$UI_DIM"
    printf '%*s' "$UI_WIDTH" '' | tr ' ' '-'
    printf '%s\n' "$UI_RESET"
}

ui_fit() {
    local text=$1
    local width=$2

    [ "$width" -le 0 ] && { printf ''; return; }

    if [ "${#text}" -le "$width" ]; then
        printf '%s' "$text"
    else
        printf '%s~' "${text:0:$((width - 1))}"
    fi
}

ui_banner() {
    local title=$1
    local subtitle=${2:-}

    echo
    ui_rule
    printf '%s%s%s\n' "$UI_ACCENT" "$title" "$UI_RESET"

    if [ -n "$subtitle" ]; then
        printf '%s%s%s\n' "$UI_DIM" "$subtitle" "$UI_RESET"
    fi

    ui_rule
}

ui_section() {
    local title=$1

    echo
    printf '%s%s%s\n' "$UI_ACCENT" "$title" "$UI_RESET"
    ui_rule
}

ui_info() {
    printf '%s[INFO]%s %s\n' "$UI_CYAN$UI_BOLD" "$UI_RESET" "$*"
}

ui_ok() {
    printf '%s[ OK ]%s %s\n' "$UI_GREEN$UI_BOLD" "$UI_RESET" "$*"
}

ui_warn() {
    printf '%s[WARN]%s %s%s%s\n' "$UI_YELLOW$UI_BOLD" "$UI_RESET" "$UI_YELLOW" "$*" "$UI_RESET" >&2
}

ui_error() {
    printf '%s[FAIL]%s %s%s%s\n' "$UI_RED$UI_BOLD" "$UI_RESET" "$UI_RED" "$*" "$UI_RESET" >&2
}

ui_kv() {
    printf '  %s%-20s%s %s\n' "$UI_DIM" "$1" "$UI_RESET" "$2"
}

ui_case() {
    printf '  %s%-14s%s %s\n' "$UI_BOLD" "$1" "$UI_RESET" "$2"
}

ui_debug() {
    if [ "${DEBUG:-0}" = "1" ]; then
            printf '%s[DEBUG]%s %s\n' "$UI_DIM" "$UI_RESET" "$*"
    fi
}

# --------------------------------------------------
# Compact tables
# --------------------------------------------------

# ui_table "w1,w2,...,0"   (TSV on stdin, first line = header)
# Fixed widths per column; 0 for the last column means "the rest of the line".
# Cells wrap onto extra lines instead of being cut, empty cells show "-".
ui_table() {
    local widths=$1

    awk -F'\t' -v W="$widths" -v TOTAL="${UI_WIDTH:-80}" \
        -v HS="$UI_DIM" -v HE="$UI_RESET" '
        function wrap(txt, width, col,    words, nw, k, line, c, wd) {
            c = 0
            if (txt == "") txt = "-"
            nw = split(txt, words, " ")
            line = ""
            for (k = 1; k <= nw; k++) {
                wd = words[k]
                while (length(wd) > width) {
                    if (line != "") { cell[col, ++c] = line; line = "" }
                    cell[col, ++c] = substr(wd, 1, width)
                    wd = substr(wd, width + 1)
                }
                if (line == "") line = wd
                else if (length(line) + 1 + length(wd) <= width) line = line " " wd
                else { cell[col, ++c] = line; line = wd }
            }
            if (line != "" || c == 0) cell[col, ++c] = line
            return c
        }
        BEGIN {
            n = split(W, w, ",")
            used = 0
            for (i = 1; i < n; i++) used += w[i] + 1
            if (w[n] + 0 == 0) { w[n] = TOTAL - used - 2; if (w[n] < 10) w[n] = 10 }
        }
        {
            maxl = 1
            for (i = 1; i <= n; i++) {
                cnt[i] = wrap($i, w[i], i)
                if (cnt[i] > maxl) maxl = cnt[i]
            }
            for (l = 1; l <= maxl; l++) {
                line = "  "
                for (i = 1; i <= n; i++) {
                    t = (l <= cnt[i]) ? cell[i, l] : ""
                    if (i < n) line = line sprintf("%-*s ", w[i], t)
                    else line = line t
                }
                sub(/ +$/, "", line)
                if (NR == 1) printf "%s%s%s\n", HS, line, HE
                else print line
            }
            if (NR == 1) {
                rule = "  "
                for (i = 1; i <= n; i++) {
                    for (k = 0; k < w[i]; k++) rule = rule "-"
                    if (i < n) rule = rule " "
                }
                printf "%s%s%s\n", HS, rule, HE
            }
        }'
}

# ui_columns2   ("label<TAB>value" lines on stdin)
# Two columns on a wide terminal, one on a narrow one.  Values are cut with ~.
ui_columns2() {
    awk -F'\t' -v TOTAL="${UI_WIDTH:-80}" -v LS="$UI_DIM" -v LE="$UI_RESET" '
        { lab[NR] = $1; val[NR] = $2 }
        END {
            cols = (TOTAL >= 100) ? 2 : 1
            half = (cols == 2) ? int((NR + 1) / 2) : NR
            cw = int((TOTAL - 4) / cols)
            vw = cw - 19
            for (r = 1; r <= half; r++) {
                line = ""
                for (c = 0; c < cols; c++) {
                    i = r + c * half
                    if (i > NR) break
                    v = val[i]
                    if (length(v) > vw) v = substr(v, 1, vw - 1) "~"
                    cell = sprintf("%s%-17s%s %s", LS, lab[i], LE, v)
                    if (c == 0 && cols == 2) {
                        pad = vw - length(v)
                        if (pad < 0) pad = 0
                        cell = cell sprintf("%*s", pad + 2, "")
                    }
                    line = line cell
                }
                print "  " line
            }
        }'
}

# --------------------------------------------------
# Confirmation before anything is deleted
#
#   confirm_delete "What will happen" [what is being deleted]
#
# The user must read six random characters and type them, e.g.
#
#       Captcha:   w | 3 | Q | 2 | t | w          ->  type  w3Q2tw
#
# Nothing can be copied from the screen and nothing is typed on reflex.  Letters
# (upper and lower case) and digits only; the look-alikes 0 O o 1 l I are never
# used, so every character can be read without doubt.  Case matters.  With
# PARAMETRIC_CONFIRM=math a small arithmetic question is asked instead.
# Enter alone, a wrong answer, or no terminal (without --yes) cancels.
# --------------------------------------------------

UI_CAPTCHA_UPPER="ABCDEFGHJKLMNPQRSTUVWXYZ"     # no I, O
UI_CAPTCHA_LOWER="abcdefghijkmnpqrstuvwxyz"     # no l, o
UI_CAPTCHA_DIGIT="23456789"                     # no 0, 1

# Print a 6 character code: at least one upper case letter, one lower case
# letter and one digit.
ui_captcha() {
    local all="$UI_CAPTCHA_UPPER$UI_CAPTCHA_LOWER$UI_CAPTCHA_DIGIT"
    local code n
    local -a nums=()

    while :; do
        # six random 16-bit numbers from one read of the kernel generator
        read -r -a nums < <(od -An -N12 -tu2 /dev/urandom 2>/dev/null)
        code=""
        for n in "${nums[@]}"; do
            code+=${all:$((n % ${#all})):1}
        done
        # fallback when /dev/urandom is unavailable
        if [ ${#code} -ne 6 ]; then
            code=""
            for n in 1 2 3 4 5 6; do
                code+=${all:$((RANDOM % ${#all})):1}
            done
        fi
        [[ "$code" =~ [A-Z] ]] && [[ "$code" =~ [a-z] ]] && [[ "$code" =~ [0-9] ]] && break
    done
    printf '%s' "$code"
}

# "w3Q2tw" -> "w | 3 | Q | 2 | t | w"
ui_captcha_display() {
    local code=$1 i out=""

    for ((i=0;i<${#code};i++)); do
        out+="${out:+ | }${code:$i:1}"
    done
    printf '%s' "$out"
}

confirm_delete() {
    local prompt=$1
    local token=${2:-}
    local a b q expected answer op question

    if [ "${CLEAN_YES:-0}" -eq 1 ]; then
        return 0
    fi

    if [ ! -t 0 ]; then
        ui_error "Deletion needs confirmation; run interactively or use --yes"
        return 1
    fi

    printf '\n'
    printf '  %s CONFIRM %s %s\n' "${UI_RED}${UI_BOLD}" "$UI_RESET" "$prompt"

    if [ "${PARAMETRIC_CONFIRM:-captcha}" != "math" ]; then
        local code
        code=$(ui_captcha)
        [ -n "$token" ] && printf '  About to delete: %s%s%s\n' "$UI_BOLD" "$token" "$UI_RESET"
        printf '  %sThis cannot be undone.  Press Enter alone to cancel.%s\n\n' "$UI_DIM" "$UI_RESET"
        printf '      Captcha:   %s%s%s\n\n' "$UI_BOLD" "$(ui_captcha_display "$code")" "$UI_RESET"
        printf '  Type the 6 characters without spaces or bars (upper/lower case matters): '
        read -r answer
        answer=${answer//[[:space:]|]/}

        if [ -z "$answer" ]; then
            ui_info "Cancelled; nothing was changed"
            return 1
        fi
        if [ "$answer" == "$code" ]; then
            return 0
        fi
        ui_error "That is not the captcha; cancelled, nothing was changed"
        return 1
    fi

    op=$((RANDOM % 4))
    case "$op" in
        0)
            a=$((RANDOM % 8 + 2))
            b=$((RANDOM % 8 + 2))
            expected=$((a + b))
            question="$a + $b"
            ;;
        1)
            a=$((RANDOM % 8 + 4))
            b=$((RANDOM % (a - 1) + 1))
            expected=$((a - b))
            question="$a - $b"
            ;;
        2)
            a=$((RANDOM % 6 + 2))
            b=$((RANDOM % 6 + 2))
            expected=$((a * b))
            question="$a * $b"
            ;;
        *)
            b=$((RANDOM % 6 + 2))
            q=$((RANDOM % 6 + 2))
            a=$((b * q))
            expected=$q
            question="$a / $b"
            ;;
    esac

    printf '  %sThis cannot be undone.  Press Enter alone to cancel.%s\n' "$UI_DIM" "$UI_RESET"
    printf '  Safety check: what is %s%s%s? ' "$UI_BOLD" "$question" "$UI_RESET"
    read -r answer

    if [ -z "$answer" ]; then
        ui_info "Cancelled"
        return 1
    fi

    if [[ "$answer" =~ ^[0-9]+$ ]] && [ "$answer" -eq "$expected" ]; then
        return 0
    fi

    ui_error "Incorrect answer; cancelled"
    return 1
}
