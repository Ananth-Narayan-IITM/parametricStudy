# 01 Basic run

Two tags (`coarse`, `fine`) with four cases each.  Shows the check, the plan, a run, the status table and the Excel report.

Run it:

```bash
bash testCase/examples/01_basic/run.sh
```

It works in a temporary copy (the repo stays clean) and uses a stand-in solver, so no OpenFOAM is needed.

What it runs:

- `-k` check everything
- `-P` plan (no history yet: no times)
- run (`-y`)
- `-l -v` status of every case
- `--show-timings` what the scheduler learned
- `--excel` workbook
