# paramstudy

Parametric study engine for OpenFOAM and DAFoam.  It creates every case of a parameter sweep, decides
which case runs on which node and when, runs them, copies the results back, keeps tables and an Excel
report, and **learns from every finished case** so the next schedule is better.

* **Python runs only on the master PC.**  It plans, schedules, launches, watches, collects and learns.
* **The nodes get only thin bash.**  `paramstudy/node/probe.sh` and `worker.sh` are piped over ssh into a
  job folder together with the case; the folder is deleted when the results are back.  Nothing is installed
  or kept on a node, so there is no engine code to update on any node.
* The old bash engine is kept in `legacy/` (with its tests) for comparison.

```text
master PC (Python)                          node (bash only)
------------------                          ----------------
paramstudy -y   --ssh/rsync-->   <tempRoot>/jobs/<suite>/<tag>/<case>/
  scheduler, model, tables         case/  worker.sh  job.env
  probe  <-- load, cores, state    worker.sh -> ./Allrun -> job.state
  collect <-- results  --rsync--   (job folder removed)
```

## Install

```bash
make venv          # .venv with rich, openpyxl, numpy, pytest, ruff
bin/paramstudy -h  # or:  make check   (lint + tests + docs)
bin/paramstudy -e  # optional: add to PATH and enable tab completion
```

Requirements: Python >= 3.10, `rsync` and `ssh` on the master; `bash`, `rsync` on a node (no Python).
`requirements.txt` and `pyproject.toml` list the Python packages.

## Quick start

```bash
bin/paramstudy study -k            # check parameters, scripts, nodes, disk, numbering
bin/paramstudy study -P            # plan: which case where (times once there is history)
bin/paramstudy study -y            # run (earlier results are kept as [backupN]...)
bin/paramstudy study -l -v         # status of every case
bin/paramstudy study --excel       # Excel report
```

`study/` is a folder with `system/paramDict`, `tags/<tag>/...` and optionally `system/nodes.conf`.  Ready-made
scenarios (no OpenFOAM needed) are in `testCase/examples/`; real OpenFOAM and
DAFoam cases in `testCase/openfoam` and `testCase/container`.

## Options

Single letters can be bundled (`-yn`) and `--name=value` works.  All options of the bash engine are kept; where a
better name exists the old one stays as an alias.

| Group | Options |
|---|---|
| Run modes | `-b --backup` (default), `-d --delete`, `-a --append`, `-T --tag T...` |
| Run control | `-r --resume`, `-R --rerun C...`, `-X --terminate C...`, `-W --reason`, `-n --dry-run`, `-y --yes` |
| Inspect | `-l --status` (`-v`), `-m --metadata`, `-c --case`, `-H --history [N]`, `-k --check`, `-P --plan`, `--excel [FILE]` |
| Tags and numbers | `-t --delete-tags` (`--unlist`, `--purge`), `-D --delete-cases`, `--renumber-tags T...` (`-S N`), **`--close-gaps`**, `-M --merge-tags`, `--append-from DIR` (`--on-duplicate`, `--prefer-model`) |
| Nodes | `--stop-node N...` (`--kill-running`), `--start-node N...` |
| Scheduling and model | `--schedule MODE`, `-C --calibrate [C...]` (`--node`, `--repeat`, `--default`), `--show-timings` (`--model-show`), `--forget-timings` (`--model-forget`) |
| Look | `--theme NAME|FILE`, `--no-color` |
| Setup | `-e --export`, `--completion`, `-V`, `-h` |

`paramstudy -h` prints everything with examples.  Senseless combinations are refused with a reason
(`-x -m`, `-d -a`, `-S` without a numbering command ...).  A typo in a tag or case name suggests the right one.

## Scheduling

`--schedule` (or `scheduling` in paramDict): `fifo`, `longestFirst`, `shortestFirst`, `area`, `bestFit`, `auto`.

| Scheduler | Order | Node rule |
|---|---|---|
| `fifo` | queue order | first node with free ranks, never waits |
| `longestFirst` | longest estimate first | node where the case finishes earliest; may wait for a clearly better busy node |
| `shortestFirst` | shortest first (early results) | earliest finish |
| `area` | duration x ranks, largest first | earliest finish (good with mixed rank counts) |
| `bestFit` | longest first | among near-best finishers the tightest fit, leaving fewest idle ranks |
| `auto` (default) | simulates the others on the learned model and uses the one with the **shortest predicted lead time**; queue order while the history is thin | |

The same decision function drives `-P` and a real run, so the plan shows what the run will do.  After every
finished case the model is refitted and (for `auto`) the choice is made again.  Backfilling: a case that waits
for a better node does not block later cases.  Tag affinity (`tagNodes.conf`, positional) with
`tagAffinityFallback` is respected.

## The timing model (self-correcting)

Every DONE case is an observation (tag, node, wall time, parameters, CPU load).  The model keeps

* a **case cost** per tag: robust weighted regression on the logarithm of the numeric parameters (median while
  there are too few samples), outliers down-weighted by a MAD rule;
* a **node multiplier** that corrects the calibrated speed, learned only from tags that ran on at least two
  nodes, shrunk towards 1 for nodes with few cases;
* a **feedback bias** per node: when three predictions in a row miss in the same direction the correction grows
  (integral control) and fades again when the misses stop; one outlier is not a trend;
* **time decay** (`timingHalfLife` days) and **recency** (newer cases of a node count more), so a lasting change
  is followed within a few cases;
* a **drift flag**: when the latest predictions are all far off the confidence drops and `auto` trusts the model less.

Failed, terminated and zero-time cases never teach anything.  Files: `paramTimings/observations.csv` (append only,
includes the estimate that was made for each case), `model.csv`, `nodeSpeed.csv`, `contention.csv`.
`system/nodeSpeed.conf` (your own ranking) wins over everything.  After a run the learned speeds are folded into
the **default model of this PC** in `models/default/` (stored in the repo, see its README), so a new study starts
from what all earlier studies learned.  `--show-timings` shows ranking, case costs, error of the predictions and the
estimates of the waiting cases; `-C` measures node speed and the slowdown under load with a benchmark case.

## When somebody else uses your node

Every probe reports the busy cores of a node.  Our own ranks are subtracted; the rest is *foreign* load.  When the node
is over its capacity the engine prints **one warning per episode**, for example

```text
[WARN] node pascal exceeded its capacity: 21.8 cores busy (limit 21 of 24); ours 3, others 18.8 - somebody
       else started work there. Running cases are left alone; no new case goes to pascal until it has room
```

and does **nothing** to the running cases.  The next cases are planned around it: `nodeLoadGuard` keeps them
off a node without free cores, and the estimates include the slowdown of an over-subscribed node.  The closing
summary names each episode.  `--stop-node` takes a node away explicitly.

## Case numbers and gaps

Cases are numbered `prefix1, prefix2, ...` over all tags.  Deleting cases (`-t`, `-D`) leaves gaps.

* `-a` (append) and `-k` warn: `case numbers have gaps: missing 2-3 ... paramstudy --close-gaps`.
* `--close-gaps [-S N]` renumbers **all** cases from 1 in their order, with no gap; results, tables, logs and the
  timing history follow.  `-n` previews it.
* `strictNumbering true` in paramDict makes `-a` stop on a gap instead of warning.
* A fresh run of only some tags (`-d -T t`) fills the lowest free numbers first.

## Mistakes and failures: what happens

| Situation | Behaviour |
|---|---|
| Typo in a paramDict key, tag or case | warning/error with "did you mean ...?" |
| Parameter missing in `calculationScript` or `.geo` | `-k` and the run stop before anything starts, with the line to add |
| Unknown or unsupported setting (`coreScreening`, `continueFromPrevious`) | refused with the legacy command to use; `storeAllTime` warns |
| No terminal and no `--yes` | destructive questions answer *no*; nothing is deleted |
| Same parameter values under another tag | listed; you confirm, or the run aborts before anything starts |
| Second run on the same study | refused (`parametricSuite/study.lock`) |
| ssh drops while launching | 3 attempts with growing delay, then the case is FAILED with the reason; the run goes on |
| Node unreachable during a run | its cases stay on the node and are checked again; after 10 minutes they are FAILED (`-r` repeats them) |
| Node full disk / not writable temp folder | node excluded, reason shown (`minFreeDiskGB`) |
| Case cannot fit any node (ranks) | FAILED at once with the fix; the queue is not blocked |
| Worker died, job folder vanished | needs two consecutive readings, then FAILED |
| Results cannot be copied back | FAILED, the job folder is kept on the node and named |
| Ctrl-C | running cases are stopped and recorded; a second Ctrl-C leaves them running |
| Master crash / power cut | all state files are written atomically; `jobs.json` lets the next run take over running cases |
| Smoke test (`smokeCases`) | the cheapest cases first on different nodes; if all fail nothing else starts |
| Damaged observation row | skipped, never fatal |

## Colours

Colours come from a JSON profile mapping roles to `rich` styles (`ok warn error title header key value dim pending running
done failed terminated node tag border info`).  Shipped: `themes/default.json`, `light`, `colorblind` (Okabe-Ito),
`mono`.  Use `--theme NAME|FILE`, the variable `PARAMSTUDY_THEME`, or `~/.config/paramstudy/theme.json`.  Mistakes
in a theme name the role.  `NO_COLOR=1` / `--no-color` switch colour off, `FORCE_COLOR=1` forces it into a pipe.

## Output

Tables are drawn with `rich`; the Excel workbook (`parametricStudy.xlsx`, also `--excel`) has a Summary sheet,
a sheet with all cases, one sheet per tag (status colours, frozen header, filters, auto widths), the Timings
(observations with their estimate) and the Nodes.  The file is written to a temporary name and renamed, so a
workbook that is open in a viewer is never half-written.

## Differences from the bash engine

Not ported (refused or warned, with the legacy command to use): `coreScreening`, `continueFromPrevious`
(chained runs) and `storeAllTime` reconstruction.  `legacy/allParametric` keeps all of them.

## Container runtime (DAFoam)

`workerRuntime container` follows the design of the bash engine, driven from the master:

1. Per node the source tree `containerSource` (`auto` = `$HOME/AM24D038/DAFoam`) is bind-mounted at
   `containerMount` in **one container per node and study** (`docker run -d`, user `containerUser`, `containerShmSize`,
   group `containerGroup`).
2. With `containerAllmake true` `./Allmake` runs once in each container (log on failure, `containerAllmakeTimeout`),
   so the solver of the tree (for example `ehdFoam_b4R11`) is built before the first case.
3. Every case runs with `docker exec` in its job folder, which must lie inside the source tree (`tempRoot` of the node
   in `nodes.conf`); it is deleted afterwards like any other job folder.  Files made by the container user are
   world-writable (umask 000), so the folder can always be removed.
4. The containers are removed when the run ends.  `-k` checks the image, the source folder and the tempRoot.

Peak memory is not recorded in this mode.  Tested for real on `node1` (image `dafoam-stable:v6`).

## Development

```bash
make check         # ruff lint + format check, pytest (fake ssh nodes), doxygen without warnings
make test          # tests + coverage
make examples      # run every scenario of testCase/examples
make remote-test NODE=pascal TEMP=/path/on/node ENVSCRIPT=/path/env.sh   # real ssh node
make docs          # doxygen -> docs/doxygen/html
```

The tests run on this PC: ssh nodes are simulated by `tests/bin/ssh` and `tests/bin/rsync` (they run the "remote"
command locally), the solver is a few lines of bash.  Every docstring uses Doxygen tags (`@brief`, `@param`, `@return`).
