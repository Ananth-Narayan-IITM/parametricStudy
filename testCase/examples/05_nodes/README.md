# 05 Several nodes

`distributed true` makes the master use every node of `nodes.conf`.  The nodes only receive bash (`probe.sh`, `worker.sh`) and the case folder; the job folder is deleted again when the results are back.  Here the ssh nodes are simulated on this PC with the ssh/rsync doubles of `tests/bin`; for real machines copy `nodes.conf.real.example` and use `-k` first.

Run it:

```bash
bash testCase/examples/05_nodes/run.sh
```

It works in a temporary copy (the repo stays clean) and uses a stand-in solver, so no OpenFOAM is needed.

What it runs:

- `-k` probes the nodes (cores, load, disk, solver)
- run: cases spread over local, nodeA and nodeB
- `--stop-node nodeA` takes a node away for the next run
- `--start-node` gives it back
