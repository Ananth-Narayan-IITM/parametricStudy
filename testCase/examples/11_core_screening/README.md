# 11 Core screening

`coreScreening true` (or `--core-screening`) runs the base case alone on one node with 1, 2, 4 ... ranks (`coreList`, the first must be 1), one after the other, then prints speedup and efficiency and recommends the rank count: the fewest ranks within 5 % of the fastest time.  `--node N` chooses the node.  Nothing is stored in the case tables; the numbers are in `coreScalingLogs/`.  The stand-in solver here gets faster with more ranks but with diminishing returns.

Run it:

```bash
bash testCase/examples/11_core_screening/run.sh
```

It works in a temporary copy and uses a stand-in solver (no OpenFOAM needed).

What it runs:

- `-n` shows what would run
- run: three timed runs, the summary table and the recommendation
- `coreScalingLogs/coreScaling.csv`
