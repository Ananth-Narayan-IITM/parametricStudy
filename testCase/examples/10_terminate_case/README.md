# 10 Stopping a case on purpose

A case that does not converge is stopped without losing its files: `-X` creates the file `ABORT` in its working folder (the controlDict of a real case makes OpenFOAM write and stop when it appears).  The reason goes into the history.

Run it:

```bash
bash testCase/examples/10_terminate_case/run.sh
```

It works in a temporary copy (the repo stays clean) and uses a stand-in solver, so no OpenFOAM is needed.

What it runs:

- start a run in the background
- `-X ex1 -W "not converging"`
- the case becomes TERMINATED, its files stay, `-H` shows the reason
