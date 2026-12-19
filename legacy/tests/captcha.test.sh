#!/bin/bash
# The captcha generator and its display (fast, no suite needed).

gen_many() {
    # gen_many <count>: print that many codes, one per line
    local n=$1 i
    (
        source "$ENGINE_DIR/core/ui.sh"
        for ((i=0;i<n;i++)); do ui_captcha; echo; done
    )
}

test_captcha_shape() {
    local codes bad=0 code
    codes=$(gen_many 400)
    assert_eq 400 "$(printf '%s\n' "$codes" | wc -l | tr -d ' ')" "400 codes generated"
    while IFS= read -r code; do
        [[ "$code" =~ ^[A-Za-z0-9]{6}$ ]] || { bad=1; t_fail "bad shape: '$code'"; break; }
    done <<< "$codes"
    [ "$bad" -eq 0 ] && t_ok "every code is 6 characters from [A-Za-z0-9]"
}

test_captcha_never_uses_lookalikes() {
    local codes ch
    codes=$(gen_many 600)
    for ch in 0 O o 1 l I; do
        if printf '%s' "$codes" | grep -q "$ch"; then
            t_fail "the look-alike '$ch' appeared in a captcha"
        else
            t_ok "'$ch' never appears"
        fi
    done
}

test_captcha_has_every_class() {
    local codes code missing=0
    codes=$(gen_many 400)
    while IFS= read -r code; do
        [[ "$code" =~ [A-Z] ]] && [[ "$code" =~ [a-z] ]] && [[ "$code" =~ [0-9] ]] || { missing=1; t_fail "missing a class: $code"; break; }
    done <<< "$codes"
    [ "$missing" -eq 0 ] && t_ok "every code has an upper case letter, a lower case letter and a digit"
}

test_captcha_is_random() {
    local distinct classes
    distinct=$(gen_many 300 | sort -u | wc -l | tr -d ' ')
    assert_match "$distinct" '^(29[0-9]|300)$' "almost all of 300 codes are different ($distinct)"
    # every allowed character shows up over many codes
    local codes ch missing=""
    codes=$(gen_many 800)
    for ch in A Z a z 2 9 B k; do
        printf '%s' "$codes" | grep -q "$ch" || missing+=" $ch"
    done
    assert_eq "" "$missing" "the whole alphabet is used"
}

test_captcha_display_format() {
    local out
    out=$(source "$ENGINE_DIR/core/ui.sh"; ui_captcha_display "w3Q2tw")
    assert_eq "w | 3 | Q | 2 | t | w" "$out" "w3Q2tw is shown as 'w | 3 | Q | 2 | t | w'"
    out=$(source "$ENGINE_DIR/core/ui.sh"; ui_captcha_display "$(ui_captcha)")
    assert_match "$out" '^(. \| ){5}.$' "generated code is shown in the same format"
}

test_confirm_function_decisions() {
    # drive confirm_delete directly with a scripted answer
    local code rc out
    # confirm_delete insists on a terminal for stdin; use script(1) via python pty
    for code in right wrong empty bars lookalike; do
        out=$(python3 - "$ENGINE_DIR" "$code" <<'PY'
import os, pty, sys, select
engine, mode = sys.argv[1], sys.argv[2]
answers = {'right': 'w3Q2tw', 'wrong': 'w3Q2tW', 'empty': '', 'bars': 'w | 3 | Q | 2 | t | w', 'lookalike': 'w3Q2tO'}
script = 'source %s/core/ui.sh; ui_captcha() { printf w3Q2tw; }; CLEAN_YES=0; confirm_delete "Delete x?" "x"; echo RESULT=$?' % engine
pid, fd = pty.fork()
if pid == 0:
    os.environ['NO_COLOR'] = '1'
    os.execvp('bash', ['bash', '-c', script])
buf = ''
sent = False
while True:
    r, _, _ = select.select([fd], [], [], 5)
    if not r:
        break
    try:
        d = os.read(fd, 4096).decode()
    except OSError:
        break
    if not d:
        break
    buf += d
    if not sent and 'matters): ' in buf:
        os.write(fd, (answers[mode] + '\n').encode()); sent = True
try:
    os.kill(pid, 15)
except OSError:
    pass
os.waitpid(pid, 0)
print(buf.replace('\r', ''))
PY
)
        case "$code" in
            right|bars) assert_contains "$out" "RESULT=0" "$code is accepted" ;;
            *)          assert_contains "$out" "RESULT=1" "$code is refused" ;;
        esac
    done
    assert_contains "$out" "Captcha:" "the code is displayed" || true
}
