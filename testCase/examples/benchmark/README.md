# Benchmark case for calibration

A solver-free CPU benchmark.  `parametricStudy -C --default` runs it alone on every node (node speed) and then as 1, 2, 3 ... copies at once (slowdown under load) and stores the result in `models/default/`, the default model that every study on this PC starts from.

Run it:

```bash
bash testCase/examples/benchmark/run.sh
```

It works in a temporary copy (the repo stays clean) and uses a stand-in solver, so no OpenFOAM is needed.

What it runs:

- `bash testCase/examples/benchmark/run.sh` calibrates the nodes of its `nodes.conf` into a temporary model
- to keep the result: add `--default` and run it on your own study with this case as the benchmark
