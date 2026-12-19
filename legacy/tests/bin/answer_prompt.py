#!/usr/bin/env python3
"""answer_prompt.py -- run a command on a pseudo terminal and answer its prompts.

    answer_prompt.py MODE [-- command ...]

MODE decides how the arithmetic safety question ("what is 7 + 4?") is answered:
    right   the correct result
    wrong   the correct result plus one
    empty   just Enter
    text    the word "banana"
    yes     (for "[y/N]" prompts) y
    no      (for "[y/N]" prompts) n
Everything the command prints is echoed; the last line is RC=<exit status>.
"""
import os, pty, re, select, sys, time

mode = sys.argv[1]
cmd = sys.argv[sys.argv.index('--') + 1:]

def solve(text):
    m = re.search(r'what is (\d+) ([-+*/]) (\d+)\?', text)
    if not m:
        return None
    a, op, b = int(m.group(1)), m.group(2), int(m.group(3))
    return {'+': a + b, '-': a - b, '*': a * b, '/': a // b}[op]

pid, fd = pty.fork()
if pid == 0:
    os.execvp(cmd[0], cmd)

buf = ''
answered = set()
deadline = time.time() + 120
while time.time() < deadline:
    r, _, _ = select.select([fd], [], [], 0.5)
    if fd in r:
        try:
            data = os.read(fd, 4096).decode(errors='replace')
        except OSError:
            break
        if not data:
            break
        sys.stdout.write(data)
        buf += data
        m = re.search(r'what is (\d+) ([-+*/]) (\d+)\? $', buf)
        if m and 'q' not in answered:
            answered.add('q')
            ans = {'right': str(solve(buf)), 'wrong': str(solve(buf) + 1),
                   'empty': '', 'text': 'banana'}.get(mode, '')
            os.write(fd, (ans + '\n').encode())
        elif re.search(r'upper/lower case matters\): $', buf) and 't' not in answered:
            answered.add('t')
            m = re.findall(r'Captcha:\s+(\S) \| (\S) \| (\S) \| (\S) \| (\S) \| (\S)', buf)[-1]
            code = ''.join(m)
            ans = {'right': code, 'wrong': code[:-1] + ('x' if code[-1] != 'x' else 'y'),
                   'empty': '', 'text': 'banana', 'upper': code.swapcase(),
                   'spaced': ' | '.join(code), 'short': code[:-1]}.get(mode, '')
            os.write(fd, (ans + '\n').encode())
        elif buf.endswith('(R / S = same for all remaining): '):
            # repeated parameter values: mode "repeat:<answers>" gives one answer
            # per prompt, e.g. repeat:s,r,a ; the last answer is reused
            seq = mode.split(':', 1)[1].split(',') if mode.startswith('repeat:') else ['a']
            n = buf.count('(R / S = same for all remaining): ')
            ans = seq[min(n - 1, len(seq) - 1)]
            os.write(fd, (ans + '\n').encode())
            buf += '#'
        elif re.search(r'Your choice \[\w/\w\]: $', buf):
            # --append-from questions: mode "choose:k,i" gives one letter per question, in order
            # (an empty letter = just Enter, which cancels)
            seq = mode.split(':', 1)[1].split(',') if mode.startswith('choose:') else ['']
            n = len(re.findall(r'Your choice \[\w/\w\]: ', buf))
            os.write(fd, (seq[min(n - 1, len(seq) - 1)] + '\n').encode())
            buf += '#'
        elif buf.endswith('Enter alone cancels): ') and 'r' not in answered:
            answered.add('r')
            ans = {'empty': ''}.get(mode, 'residuals are diverging')
            os.write(fd, (ans + '\n').encode())
        elif buf.rstrip().endswith('[y/N]') and 'y' not in answered:
            answered.add('y')
            os.write(fd, (('y' if (mode == 'yes' or mode.startswith('choose:')) else 'n') + '\n').encode())
        elif re.search(r'Choose \[1/2\] \(default 2\): $', buf) and 'c' not in answered:
            answered.add('c')
            os.write(fd, b'2\n' if mode != 'whole' else b'1\n')
_, status = os.waitpid(pid, 0)
print("\nRC=%d" % (os.WEXITSTATUS(status) if os.WIFEXITED(status) else 128 + os.WTERMSIG(status)))
