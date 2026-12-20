# 09 Somebody else starts work on your node

While a case runs, the script starts CPU burners (the 'owner' of the node).  The engine measures the load, prints ONE warning that the node exceeded its capacity, changes nothing for the running case, and the closing summary names the episode.  New cases would not start there until the load is under the limit (loadGuard).

Run it:

```bash
bash testCase/examples/09_foreign_load/run.sh
```

It works in a temporary copy (the repo stays clean) and uses a stand-in solver, so no OpenFOAM is needed.

What it runs:

- node limited to 6 cores (10 burners exceed it even when the PC is busy) (`nodes.conf`) so the warning is certain
- burners start after 3 s and stop after 8 s
