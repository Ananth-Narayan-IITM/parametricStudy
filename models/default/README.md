# Default model of this PC

`nodeSpeed.csv` and `contention.csv` are the **default timing model**.  Every study run from this
checkout starts from it, so a new study does not need to be calibrated again.  They live in the repo
on purpose (they are small CSV files and part of the project's knowledge about the machines).

| File | Content | Written by |
|---|---|---|
| `nodeSpeed.csv` | speed of every node (1.0 = fastest), `host` ties a row to the master PC it was measured from (the node `local` is only valid on that PC) | `parametricStudy -C --default` and, refined after each run, `updateDefaultModel true` |
| `speedup.csv` | speedup of one run with p ranks against one rank (the built-in benchmark runs p ranks side by side), used to convert the cost of a tag to other rank counts | `parametricStudy -C --default` |
| `contention.csv` | slowdown of a node against the number of busy cores (column `copies` = busy cores: copies x ranks, plus other people's load seen while measuring) | `parametricStudy -C --default` |

Rules

* A node's row is **replaced** when the node is measured again and **added** when it is new; the rows
  of other nodes are never touched (`-C --node N...` measures only some nodes).
* After every run the engine folds what it learned into this model (`sync_default`): only for nodes
  with at least three finished cases, only when the study taught something about the node, and
  blended 50/50 (geometric mean) with the old value, so one bad day cannot spoil the model.
* A study's own measurement (`paramTimings/`) wins over this model, node by node; `system/nodeSpeed.conf`
  wins over both.
* `parametricStudy --forget-timings --default [--node N...]` clears it, `parametricStudy -x --model --default` too.
* The tests never touch this folder (they set `PARAMETRIC_MODEL_DIR`).

## Seed

Measured on host `poisson` (12 physical cores) and node `pascal` (shared, 24 physical cores, about 20 busy
at the time) with `testCase/examples/benchmark` (a solver-free CPU benchmark), two runs per level.
The copies ladder is limited to the free cores of a node so a measurement never crowds out its owner.
Measure again after a hardware or load change: `parametricStudy <study> -C <case> --default`.
