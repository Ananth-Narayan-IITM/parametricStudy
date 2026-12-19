# 02 A failing case, -r and -R

The base case is broken (the stand-in solver fails while the file `BROKEN` exists), so every case ends FAILED and the run exits with code 1.  The log of a case is kept (`-c`).  After the base case is repaired, `-r` finishes exactly the cases that are not DONE; `-R` reruns named ones.

Run it:

```bash
bash testCase/examples/02_failure_resume/run.sh
```

It works in a temporary copy (the repo stays clean) and uses a stand-in solver, so no OpenFOAM is needed.

What it runs:

- run: three cases FAILED, exit code 1
- `-c ex1` shows state, reason and the log tail
- repair the base case (remove `BROKEN`), `-r` finishes all three
- `-R ex2` reruns one case from the base case
