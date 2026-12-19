# 06 Schedulers and the predicted lead time

After one run the model knows how long a case of each size takes.  `-P -d --schedule X` shows the plan of every scheduler with its predicted lead time; `auto` picks the best by simulation.  Schedulers: `fifo`, `longestFirst`, `shortestFirst`, `area`, `bestFit`, `auto`.

Run it:

```bash
bash testCase/examples/06_schedulers/run.sh
```

It works in a temporary copy (the repo stays clean) and uses a stand-in solver, so no OpenFOAM is needed.

What it runs:

- run once to build history
- `-P -d` for each scheduler (compare the lead times)
- the second run uses the chosen scheduler, the summary shows predicted against actual lead time
