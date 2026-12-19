#!/usr/bin/env python3
"""interrupt_run.py -- run a command, send it a signal once a file appears.

    interrupt_run.py [--signal INT|TERM] [--wait-for GLOB] [--timeout SEC]
                     [--after SEC] OUTFILE -- command ...

The command's stdout/stderr go to OUTFILE.  The signal is sent once GLOB
matches (default: immediately after --after seconds).  Prints the command's
exit status as "RC=<n>".  SIGINT is reset to its default action in the child
because a shell that starts a background job leaves SIGINT ignored, which would
hide the very behaviour under test (Ctrl-C).
"""
import argparse, glob, os, signal, subprocess, sys, time

ap = argparse.ArgumentParser()
ap.add_argument('--signal', default='INT')
ap.add_argument('--wait-for', default='')
ap.add_argument('--timeout', type=float, default=60)
ap.add_argument('--after', type=float, default=0)
ap.add_argument('outfile')
ap.add_argument('cmd', nargs=argparse.REMAINDER)
a = ap.parse_args()
cmd = a.cmd[1:] if a.cmd and a.cmd[0] == '--' else a.cmd

def reset():
    signal.signal(signal.SIGINT, signal.SIG_DFL)
    os.setsid()

with open(a.outfile, 'w') as out:
    p = subprocess.Popen(cmd, stdout=out, stderr=subprocess.STDOUT,
                         stdin=subprocess.DEVNULL, preexec_fn=reset)
    deadline = time.time() + a.timeout
    while time.time() < deadline and p.poll() is None:
        if not a.wait_for or glob.glob(a.wait_for):
            break
        time.sleep(0.2)
    if p.poll() is None:
        time.sleep(a.after)
        # Ctrl-C reaches the whole foreground process group
        os.killpg(p.pid, getattr(signal, 'SIG' + a.signal)) if a.signal == 'INT' else p.send_signal(getattr(signal, 'SIG' + a.signal))
    try:
        rc = p.wait(timeout=120)
    except subprocess.TimeoutExpired:
        p.kill()
        rc = -9
print("RC=%d" % rc)
