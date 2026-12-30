# Examples

Self-contained, runnable scenarios.  Each folder has a `study/` (the case), a `run.sh` that works in a
temporary copy and a `README.md`.  They use a stand-in solver, so they run on any PC with the Python
environment (`make venv`).

| Folder | Shows |
|---|---|
| `01_basic` | check, plan, run, status, Excel |
| `02_failure_resume` | a failing case, `-r`, `-R`, `-c` |
| `03_append_and_gaps` | `-a`, `-D`, number-gap warnings, `--close-gaps` |
| `04_sets_and_geo` | explicit `sets`, mesh (`.geo`) parameters |
| `05_nodes` | several nodes, `--stop-node`, `--start-node` |
| `06_schedulers` | `fifo`, `longestFirst`, `shortestFirst`, `area`, `bestFit`, `auto` and predicted lead time |
| `07_model_feedback` | the self-correcting timing model |
| `08_themes` | colour profiles |
| `09_foreign_load` | the node owner starts work: one warning, nothing stopped |
| `10_terminate_case` | stop a case on purpose |
| `11_core_screening` | `coreScreening`: timing with 1, 2, 4 ... ranks, speedup, efficiency, recommendation |
| `12_continue_from_previous` | hysteresis chain: each case starts from the previous result, stop and resume |
| `14_continue_fan_out` | `continueFromPrevious first`: the first case is the parent, all others start from it in parallel |
| `13_store_all_time` | reconstruct and archive every written time |
| `benchmark` | solver-free benchmark for `-C` calibration |

`make examples` runs them all.  The real OpenFOAM case (backward-facing step, gmsh and blockMesh tags, `run.sh`) is in `testCase/openfoam`, the DAFoam case in `testCase/container`.
