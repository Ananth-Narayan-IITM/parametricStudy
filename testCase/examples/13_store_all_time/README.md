# 13 storeAllTime

A parallel OpenFOAM case writes its times into `processor*/`, which are not copied back.  With `storeAllTime yes` the node runs `reconstructPar -time '0:' -noZero -newTimes` after the solver (in the container for container runtime), so every written time is archived.  If `reconstructPar` fails the case stays DONE and the log says so.  The example puts a stand-in `reconstructPar` first in the PATH.

Run it:

```bash
bash testCase/examples/13_store_all_time/run.sh
```

It works in a temporary copy and uses a stand-in solver (no OpenFOAM needed).

What it runs:

- run with `storeAllTime yes`: the case folder holds the times 20, 40, 60
- run with `storeAllTime no`: only what the case script left
