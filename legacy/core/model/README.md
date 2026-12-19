# Default model of this PC

The engine ships **without** data about nodes.  `allParametric --calibrate <cases> --default`
stores what it measures here, in the two files below, for this PC only; every study run
from this PC then starts from it (nothing has to be calibrated again for a new study).

| File | Content | Written by |
|---|---|---|
| `nodeSpeed.csv` | speed of every node (1.0 = fastest); columns `node,speed,host,wall,benchmark` | `--calibrate <cases> --default` (the alone runs) |
| `contention.csv` | slowdown of every node under load | `--calibrate <cases> --default` (the copies) |

* A node's row is **replaced** when the node is measured again and **added** when it is new;
  the rows of the other nodes are not touched (`--node N...` measures only some nodes).
* `model.log` records what was done to the default model (calibrations, forgetting); a calibration with
  `--default` leaves nothing in the study.
* The files are not part of the engine: git ignores them (`.gitignore`), `copyToNodes` neither
  copies nor deletes them, and the engine copy staged on the workers does not contain them.
* A row with a `host` (the node named `local`, the master itself) applies only on that master.
* A study's own measurement (`paramTimings/`) wins over the default model, node by node, and
  `system/nodeSpeed.conf` wins over both.

Clearing: `allParametric --forget-timings --default [--node N...]`, or together with the results
`allParametric -x --model --default`.  See the README, section "Deleting: what is kept".
