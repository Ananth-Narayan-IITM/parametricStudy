# OpenFOAM Parametric Study Engine

This directory contains the controller and supporting modules for running
OpenFOAM parametric studies, grid-independence studies, and core-scaling
studies.  The current version supports **multiple cases running at the same
time**, limited by the number of available cores and the number of cores
requested per case, plus **tagged study suites** that share one global queue and
can optionally merge their results into the main case folders.  Suite cases can
run locally or on multiple nodes through passwordless SSH.

## Contents

1. [Directory layout](#1-directory-layout)
2. [Quick start](#2-quick-start)
3. [`system/paramDict` reference](#3-systemparamdict-reference)
4. [Execution flow](#4-execution-flow)
5. [Parallel case scheduler](#5-parallel-case-scheduler)
6. [Tagged studies / suite mode](#6-tagged-studies--suite-mode)
7. [Output layout](#7-output-layout)
8. [Console UI module](#8-console-ui-module)
9. [Case status dashboard](#9-case-status-dashboard)
10. [Reproducing the changes](#10-reproducing-the-changes)
11. [Notes](#11-notes)
12. [Distributed and container troubleshooting](#12-distributed-and-container-troubleshooting)
13. [CLI reference](#13-cli-reference)

---

## 1. Directory layout

```text
parametricStudy/
├── allParametric                  # main entry point
├── copyToNodes                    # code/template sync for worker nodes
├── testMultiNode                  # multi-node execution verification
├── core/
│   ├── ui.sh                       # console formatting helpers
│   ├── config.sh                   # paramDict reader and identity
│   ├── utils.sh                    # modes, append index, backup cleanup
│   ├── mesh.sh                     # gmsh parameter replacement
│   ├── physics.sh                  # calculationScript replacement
│   ├── solver.sh                   # Allrun wrapper and timing
│   ├── archive.sh                  # result archiving
│   ├── database.sh                 # CSV consolidation
│   ├── matrix.sh                   # persistent caseMatrix.csv
│   ├── cases.sh                    # case-matrix generation
│   ├── rerun.sh                    # rerun selected cases
│   ├── caseInfo.sh                 # --case details and logs
│   ├── clean.sh                    # generated-data cleanup
│   ├── status.sh                   # status files and dashboard
│   ├── runDetails.sh               # timing, logging, summary
│   ├── parallel.sh                 # parallel case scheduler
│   ├── coreScreening.sh            # core-scaling study
│   ├── suite.sh                    # tagged study controller
│   ├── distributed.sh              # node discovery, SSH workers, pulls
│   ├── timings.sh                  # history of finished cases, node speeds
│   ├── schedule.sh                 # smoke test, order, node choice (both schedulers)
│   ├── schedcmd.sh                 # --plan, --show-timings
│   ├── calibrate.sh                # --calibrate (node speed and slowdown under load, one ladder)
│   ├── model/                      # the default model of this PC (data written by --calibrate --default; none shipped)
│   ├── loadtrack.sh                # the load every case ran with (history column)
│   ├── contention.awk              # the slowdown curve, shared by the estimator and the planner
│   ├── estimate.awk                # wall-clock estimate of a new case
│   └── plan.awk                    # which case runs where and when
├── testCase/
│   ├── README.md                   # guide to the two examples
│   ├── openfoam/                   # OpenFOAM host example
│   │   ├── Allrun
│   │   ├── AllrunSimple
│   │   ├── Allclean
│   │   ├── calculationScript
│   │   ├── 0/
│   │   ├── constant/
│   │   ├── Mesh/
│   │   ├── system/
│   │   └── tags/                   # coarse/fine tagged examples
│   └── container/                  # daFoamContainer example
│       ├── runScript.py            # reduced mesh and nContinuation
│       ├── Mesh/h0R19.geo          # reduced 20 x 40 mesh
│       ├── system/
│       └── tags/h0R20/             # six T cases
└── Archive/
```

---

## 2. Quick start

```bash
cd "$FOAM_SRC/solutionMonitoring/parametricStudy"

# Install once: adds the engine to PATH and enables tab completion
./allParametric -e                  # writes ~/.bashrc; then: source ~/.bashrc
source ./allParametric -e           # alternative: updates the current shell directly

# Run (the case directory is optional when you are inside it)
cd /path/to/case
allParametric -d                    # delete old results, then run
allParametric                       # default: back up old results, then run
allParametric -a                    # keep old results, add new case numbers

# The three commands you will use most
allParametric -m                    # metadata: settings, tag comments, case groups
allParametric -r -n                 # what would a resume do?   (-r -y does it)
allParametric -t coarse -n          # what would deleting a tag remove? (-y does it)
```

Destructive commands (`-d`, `-D`, `-t`, `-N`, `-M`, `-x`) ask you to type a random
captcha before removing anything.  Enter or a wrong code cancels.
Use `-y` to skip the question in scripts; without a terminal `-y` is required.
Use `-n` (dry run) first when you are unsure: it prints exactly what would
change and touches nothing.

`./allParametric -e` writes a managed block into `~/.bashrc` (PATH and
completion, safe to repeat) and tells you to run `source ~/.bashrc` for the
current terminal; every new terminal loads it by itself.  `source
./allParametric -e` does both at once but only for the **current** terminal.
Only `-e`, `-h` and `-V` can be sourced; anything else is refused without closing
your shell.

`testCase/openfoam` includes a tagged example under `testCase/openfoam/tags` (`coarse` and `fine`)
and has `tag true` in its main `system/paramDict`.  To run it as the
original single study instead, set:

```text
tag false;
```

`testCase/openfoam/system/nodes.conf` starts with one local node, so the same case is
valid for a single machine.  To run the suite on several machines, add `ssh`
entries, set `distributed true` in the main `paramDict`, and synchronize the
code/templates with `./copyToNodes testCase/openfoam`.  See
[Distributed execution](#distributed-execution).

### Test case examples

`testCase/openfoam` is the host-OpenFOAM example.  It runs the EHD test case
with `coarse` and `fine` tags.

`testCase/container` is the daFoam container example.  It is based on the
`h0R20v58`–`h0R20v63` topology-optimization case with:

- a reduced 20 × 40 mesh instead of the original 90 × 180 mesh
- `nContinuation = 5` instead of 100
- six T cases
- `workerRuntime container`
- `tagMerge true`

Run it from inside `daFoamContainer`:

```bash
./allParametric testCase/container --delete
```

The container example requires the solver used by `runScript.py`
(`ehdFoam_b4R11`) to be available after `./Allmake` inside the container.

`--export` adds the real engine directory to `~/.bashrc` automatically for future
shells.  To update only the current shell, use:

```bash
source ./allParametric --export
```

That does **not** modify your shell startup file.  If you prefer to do it manually:

```bash
export PATH="/path/to/parametricStudy:$PATH"
```

Then:

```bash
cd /path/to/any/case
allParametric --delete
```

The case directory is resolved to an absolute path before the controller changes
into it, so background workers can always reach the base case.

### Case-run files

| File | Purpose |
|---|---|
| `testCase/openfoam/Allrun` | Entry point; includes `AllrunSimple` and `core/runDetails.sh` |
| `testCase/openfoam/AllrunSimple` | Plain OpenFOAM commands in one editable block; run this to check the case |
| `core/runDetails.sh` | Timing, log diversion, and summary |

`allParametric` exports `PARAMETRIC_CORE_DIR`, so `Allrun` can find
`core/runDetails.sh` both in the base case and inside worker directories.

To check a case before submitting it to a parametric study:

```bash
cd testCase/openfoam
./AllrunSimple
```

This prints the mesh, decomposition, solver, and reconstruction output directly,
with no timing wrapper.  All OpenFOAM commands are in the marked
`OPENFOAM COMMANDS` block, so you can add or reorder lines without changing the
runner.

To run the same case with the compact summary:

```bash
./Allrun
```

Full command output is written to a log outside the case directory when run
through the engine, so a case `Allclean` script cannot delete it.  The archived
case keeps it as `log.Allrun.full`.  Standalone `./Allrun` writes
`log.Allrun.full` in the case directory.

---

## 3. `system/paramDict` reference

```foam
solver              ehdFoam_b2R4;
studyType           parametricStudy;   // parametricStudy | gridIndependence
prefix              c0R6v;
processors          8;                // MPI ranks per case (per-tag allowed)

coreScreening       false;
coreList            (1 2 4 6 8 12);
coreEffMin          0.8;

availableCores      auto;             // auto = physical cores; or an integer
maxConcurrentCases  auto;             // auto | positive integer
utilizationTarget   0.9;              // safe rank budget = floor(physical * this)
nodeLoadGuard       true;             // distributed: skip nodes without free cores
nodeLoadMargin      0;                // extra free cores to keep per launch
nodeLoadInterval    5;                // seconds between CPU samples per node
capacityWaitReport  true;             // warn only when this suite has nothing running
continueFromPrevious false;            // true = chain serially from previous result
storeAllTime        no;               // yes = archive every numbered time dir
logTimeZone          Asia/Kolkata;     // IST by default; UTC, Europe/London, ...

meshFile            "Mesh/c0R6.geo";
meshOut             "Mesh/c0R6_OF.msh";

// user, IP, SSH origin, and node are recorded automatically at run time.
runComment          "Check";
runTag              "new revision";
authorNote          "Sweeping data";

parameters          (M T);            // parametricStudy
// meshParameters   (Nx Ny);           // gridIndependence

M                   (10 10 30);
T                   (10 3 6);

sets
(
    (10 30)
    (20 100)
);
```

### Parameters: calculationScript or .geo variables (and the study type)

Every name in `parameters` is changed in one of two places:

| Where the value lives | How it is declared | What the engine does |
|---|---|---|
| `calculationScript` (`M 10;`) | nothing (default) | replaces the line `M <value>;` |
| the gmsh `.geo` file (`Nx = 100;`) | `geoParameters (Nx Ny);` | `sed` replaces the value in the case's copy of `meshFile`; indentation and a trailing `// comment` are kept |

```foam
parameters     (M Nx Ny);
geoParameters  (Nx Ny);          // Nx and Ny are variables of meshFile
meshFile       "Mesh/c0R6.geo";
M  (10 20);
Nx (50 100);
Ny (100 200);
```

The study type needs no `studyType` entry; it follows from `geoParameters`:

| `geoParameters` | Study type (also in the result table) |
|---|---|
| none | `parametricStudy` |
| every parameter | `gridIndependence` |
| some of them | `gridIndependence+parametricStudy` |

The old `meshParameters (Nx Ny);` form still works (all of them are geo
parameters) and `-k` suggests the new spelling.  `continueFromPrevious` cannot be
combined with geoParameters because the mesh changes.

Before a run starts, **Parameter summary** prints for every tag the study type, each
parameter with where it is changed and its values, and how the case count arises
(`combinations: 2 x 3 = 6`, or the rows of `sets`); the case table that follows lists
every combination (`M=1 Nx=50`).

The base `.geo` is never modified; the changed copy is archived with each case.
`geoParameters` entries must also be in `parameters`.  If a parameter is found in
neither place the run stops before anything starts, for example:

```text
[FAIL] tag alpha: parameter 'Nx' is not defined in calculationScript
       -> 'Nx' is a variable of Mesh/c0R6.geo: tell the engine with  geoParameters (Nx);  in system/paramDict
```

The same check also catches a `#calc` parameter (cannot be replaced), a missing
value list, and `sets` rows with the wrong number of values.

### Repeated parameter values

Before a run numbers anything, every new case is compared with the **existing** cases
of all tags (parameter names and values, numbers compared as numbers: `10` equals
`10.0`).  The tags this run is about to delete or back up are not counted, and the
new cases of one run are not compared with each other.  For every repeat you see both
cases with their run tag, comment and note, and choose:

```text
  Repeat 1 of 4
    NEW   tag fine   M=10 T=30
        Run tag: tag-fine / Comment: Check-fine / Note: ...
    SAME AS  coarse/c0R6v1  (DONE)
        Run tag: tag-coarse / Comment: Check-coarse / Note: ...
  [r] run it again in tag fine   [s] skip this case   [a] abort everything   (R / S = same for all remaining):
```

- `r` runs it again in this tag; `s` skips it (the remaining cases are numbered without
  gaps); `a` aborts before anything is backed up, deleted or written; `R` / `S` apply
  your choice to all remaining repeats.
- Without a terminal nothing is started: the repeats are listed with the cases they
  match, with the ways out (change the values in the tag paramDict, delete the old case
  with `-D`, or run from a terminal and decide).
- The decisions are recorded in `parametricHistory.txt`.

### A launch that fails once

If starting a case on a node fails (a network hiccup), the launch is repeated up to
three times, 2 s and 4 s apart, before the node is given up for the rest of the run.
A case that was in fact started is never started twice.  Cases that were never
started because of a failed smoke test or missing capacity are `FAILED` with exit
code 125 ("not started"); `-r` runs them.

### Start, end and duration of a run

The suite plan (and the resume plan) shows the **start time**; the suite summary
shows **start time, end time and duration**.  The same three values (`Started`,
`Finished`, `Elapsed`) are written to the history entry of every finished,
failed or interrupted run in `parametricHistory.txt`.  Times use `logTimeZone`.

### 7.0 Checking before a run (`-k`)

`allParametric -k` (`--check`) prints one report and changes nothing; exit status
1 means a run would fail.  It checks: unknown keys in every paramDict (typos such
as `distibuted`, with a suggestion), tags, `Allrun`, prefix, processors, that every
parameter can be changed, the number of cases, the positional `tagNodes.conf`
against `tagCases`, disk space, cores, pending interrupted work, and for every
node: ssh, `foamDictionary` in a non-interactive shell, `rsync`/`setsid`, temp
root, free disk (container runtime: docker and the image on every `ssh` node).
The `local` node of a container study is the master container itself: it is
checked for OpenFOAM (through `containerEnvScript`), never for docker or the image,
so `-k` run inside `daFoamContainer` reports no docker errors for it.
`-T tag` limits it.
Runs, reruns and resumes repeat the parameter check and the unknown-key warning
automatically.

Two more guards: any run asks what to do with new cases whose parameter values
already exist (see *Repeated parameter values*), and `-r` warns when a case to rerun
holds values that the tag's `paramDict` no longer lists (resume uses the stored
`caseMatrix.csv`).

### Taking a node away from a running suite (`--stop-node`, `--start-node`)

Somebody needs one of the nodes while your suite runs on ten.  From any terminal on
the master:

```bash
allParametric --stop-node n3 -W "colleague runs a test on n3"   # nothing new goes to n3
allParametric --stop-node n3 n4 --terminate                     # ... and stop its cases now
allParametric --start-node n3                                   # n3 may be used again
```

- **Only for the suite that is running.**  The state is `parametricSuite/stopped.nodes`
  and is removed when the run ends; the next run starts with every node of
  `system/nodes.conf` (edit that file to change the nodes for good).  Without a
  running suite both commands refuse and say so.
- **The scheduler plans again** within a second: the cases that are still waiting
  are placed on the remaining nodes, with the usual order and node choice.
  `--start-node` puts the node back into the plan.  `-l` shows the stopped nodes.
- **Cases already running on the node** finish (the node drains).  With
  `--terminate` they are stopped at once (the process tree is killed; ABORT is not
  used because the node is needed now) and counted as **FAILED** with the reason
  `stopped: node n3 was taken away by <user>: <comment>`.  Their files are pulled
  back as for any failed case, and `allParametric -r` runs them again later.  Use
  `-X` for a single case that should finish properly through `ABORT`.
- **A comment is required**: it is asked for on a terminal (Enter alone cancels) or
  given with `-W`.  It is written to `parametricHistory.txt` together with the
  nodes, the cases that were running there and, with `--terminate`, the cases that
  were stopped.  `--start-node` may also take `-W`.
- If every node is stopped the suite waits (and says so) until a node is started;
  the cases do not fail.  `-n` shows what would happen.

### Terminating one case on purpose (`-X`)

When the log of a running case shows that it will not converge, stop just that case
from any terminal on the master:

```bash
allParametric -X c12 -W "residuals diverge after 200 iterations"
allParametric -X c12 c15 -W "bad mesh"          # several cases, one reason
allParametric -X c12                            # on a terminal: asks for the reason
```

- The reason is **required**: it is asked for when `-W` is missing, Enter alone
  cancels, and without a terminal `-W` must be given.
- The solver is **not killed**.  The engine creates an empty file `ABORT` in the
  working folder of the case (on the node where it runs, also inside a container),
  and the `controlDict` of the case makes OpenFOAM write its data and stop when that
  file appears; a kill can lose the data of the current write time.  `-X` waits up to
  `terminateWait` seconds (default 120) for the solver to end.  If it is still
  writing, nothing is killed: `ABORT` stays, the case is recorded as terminated when
  the solver ends, and a message says so (a solver that never stops does not watch
  the file `ABORT` in its `controlDict`).  In OpenFOAM the `abort` function object does
  this, e.g. `type abort; file "$FOAM_CASE/ABORT"; action writeNow;` in `functions`.  The suite goes on with all other cases.
- The case counts as **finished (state `DONE`)** with the note `terminated manually
  by <user>: <reason>`, not as a failure, so the tag is finalized normally and `-r`
  does not rerun it.
- The files that exist are kept and brought back to the usual place,
  `tags/<tag>/parametricStudy/<case>/` on the master.  A parallel case is
  reconstructed (`reconstructPar -latestTime`); if that is not possible the
  `processor*` folders are archived instead.  The archive holds `TERMINATED.txt`
  (who, when, reason, how the solver stopped).
- The reason is stored in the case status, the result table (`reason` column),
  `parametricHistory.txt`, and shown by `-c` (`State DONE (terminated manually)`),
  `-l` (`1 terminated manually`), `-m` (case groups: `DONE 4 (1 term)`) and in the
  `Completed ...` line of the run.
- Works for tagged and plain studies, local and node runs.  `-n` shows what would
  be stopped.  Only RUNNING cases can be terminated (a QUEUED case has not started;
  a finished one has nothing to stop).

### Scheduling rules

- `maxConcurrentCases auto` lets the scheduler fill the capacity:

  ```text
  local:      activeRanks + processors(tag) <= floor(availableCores * utilizationTarget)
  distributed: activeRanks(node) + processors(tag) <= max(safeRanks(node), processors(tag))
  ```

  `processors` is read per tag, so the old single-value formula no longer
  applies.  An explicit `maxConcurrentCases` still caps the number of running
  cases.

- In distributed mode the scheduler samples `/proc/stat` on a node for 0.5 s
  before assigning a case.  A node is used only when it has at least
  `processors + nodeLoadMargin` free CPUs; otherwise the case waits and the
  console prints, for example,
  `[INFO] Waiting for capacity (8 ranks): local free 3.4/24 ranks 2 (safe 10)`.
  Free CPUs are measured across the whole node, independent of the `cores`
  budget.
- The message appears only when this suite has **no active case** and a node
  still cannot take the next case.  During normal saturation (your own cases
  are running) the `[running n, queued m]` counters are enough and no warning
  is printed.  This also makes the warning useful when a second job or suite is
  using the nodes: the stalled suite reports it.
- Set `capacityWaitReport false` to silence the warning completely.
- Set `nodeLoadGuard false` only on dedicated machines.
- The `Nodes` table shows budget cores, physical cores, safe ranks, free CPUs,
  and active ranks.
- `logTimeZone` controls every human-readable timestamp.  It is also exported
  as `TZ` for the whole case process tree, so solver and `runScript.py`
  headers such as `Info : Started on ...` use the same local time.  If the
  container has no zoneinfo database, known zones such as `Asia/Kolkata` fall
  back to a fixed offset (`IST-5:30`).
- `coreScreening true` runs the core list sequentially and exits before the
  parametric matrix is generated.
- Duplicate parameter combinations are skipped with a warning before a case is
  registered, except when `continueFromPrevious true`.
- `continueFromPrevious true`:
  - forces one case at a time;
  - copies missing run scripts (`preProcessing`, `updateRunScript`,
    `runScript*.py`, `0.orig`) from the base case if an older archive lacks
    them;
  - skips duplicate detection, because hysteresis paths revisit the same values;
  - uses the previous archived case as the next starting point;
  - renames the previous latest time directory to `0` and removes its `uniform`
    folder, so `controlDict` needs no changes;
  - keeps the mesh unchanged throughout the study;
  - replaces `0.orig` with the seeded `0`, so `preProcessing` can still run its
    normal `Allclean` + `restore0Dir` sequence and restore the previous solution
    (removing `0.orig` alone would not work, because `Allclean` removes `0`);
  - stops the chain if a case fails and marks the remaining cases as `SKIPPED`.
- `continueFromPrevious` is not compatible with `coreScreening` or
  `gridIndependence`.

### Chained/hysteresis example

```foam
continueFromPrevious true;

parameters (M T);

sets
(
    (10 30)   // start from base 0
    (15 30)   // increase
    (20 30)   // increase
    (15 30)   // decrease
    (10 30)   // decrease
);
```

Each case after the first starts from the previous archived case.  The previous
latest time directory becomes the new `0` (with `uniform` removed), so the existing
`controlDict` `startTime`/`endTime` values are reused without modification.  The
mesh is kept from the previous case.

---

## 4. Execution flow

1. Resolve `CASE_DIR` to an absolute path.
2. Load `paramDict`.
3. Handle existing results according to `--delete`, `--append`, or `--backup`.
   `--delete` asks for confirmation before removing results.
4. Validate the core budget.
5. Run core screening if enabled; otherwise set the per-case core count.
6. Detect the append start index.
7. Generate the case matrix only.
8. Run the matrix through the parallel scheduler.
9. Consolidate the derived database.
10. Remove the temporary `calculationScript.backup`; archived results are kept.

---

## 5. Parallel case scheduler

Each case receives its own isolated working copy:

```text
parametricWork/<caseName>/
```

A case starts as soon as a slot is free.  It does not wait for a whole batch.

Per case:

```text
parametricWork/<caseName>/
├── 0/
├── constant/
├── Mesh/
├── system/
├── calculationScript
├── Allrun
└── AllrunSimple
```

The scheduler:

- copies the base case into the worker directory using reflink copies when the
  filesystem supports them;
- skips `constant/polyMesh` and `Mesh/*.msh`, because the mesh is rebuilt from
  the `.geo` source anyway;
- removes any stale `constant/polyMesh` in normal runs; chained runs keep the
  previous mesh;
- replaces the parameter values in the worker `calculationScript`;
- writes the derived `transportProperties` into the base `paramDatabase`;
- runs `Allrun` with `NP=processors`;
- copies timing metadata back to the base `parametricLogs`;
- archives the result into `parametricStudy/<caseName>`;
- with `storeAllTime yes`, reconstructs all parallel time directories before
  archiving, so every numbered time folder is kept (default `no`);
- removes the worker directory on success;
- keeps the worker directory on failure for debugging.

On success, `parametricWork`, `parametricLogs`, and `parametricStatus` are removed.
On failure, the failed workspace is preserved and the worker log is copied into the
archived case directory.

### 5.1 Scheduling by history

The engine remembers how long every finished case took and uses that to decide
**which case starts next and on which node**.  Nothing has to be configured:

- **With history** (at least 5 finished cases per tag) the longest cases start first and
  every case goes to the node where it would *finish* earliest.  The nodes finish together
  instead of one node working alone at the end.
- **Without history but with a model of the nodes** (a new study on a PC whose nodes were
  calibrated, `--calibrate`; see below) the cases start in queue order and the model decides
  *where* each one runs: the faster nodes get more cases, no node is packed beyond what its
  slowdown curve allows, and the two first cases run as a smoke test.  Nobody knows yet how long
  a case takes, so **no times are shown**: `-P` lists the node of each case and whether it starts at
  once or when a slot is free, with no estimate, start, end or predicted end, and the launch lines
  carry no `est`.  The run is recorded; the next run (`-a`, `-r`, `-d`) is planned by history for
  every tag that has at least 5 finished cases.  The estimates are made when a run starts, not during it.
- **Without either** (no history, no model) the cases start in queue order, first come, first served.
- `scheduling fifo` (paramDict) or `--schedule fifo` switches all of it off for a run.

- **`-P` numbers like the run.**  The `No.` column is the case number (`h0R21v17` -> 17), the number
  every other command shows; `Order` is only the place in the plan.  `-P` takes the run mode:
  `-P -a` shows the numbers an appending run will give (they continue after the highest case),
  `-P` alone (or with `-b`, `-d`) the numbers of a run that starts afresh.
- **Estimates arrive during the run.**  Every finished case adds a row to the history.  When at least one
  case finished since the last look (and 30 s have passed, `PARAMETRIC_REFRESH_SECONDS`), the cases that
  still wait are estimated again: a tag that reaches 5 finished cases gets estimates from then on (one
  message per tag), a run that placed cases by the model alone switches to planning by estimates
  ("Scheduling by timing history from here on"), the cases that run get an estimate too, and the live
  factor starts again.  Nothing is held back to wait for estimates, so this only helps cases that are
  still waiting: a study with more cases than free slots, a held case, a `-r` resume.
- **The times shown count what later cases cost.**  The planner places a case with the slowdown caused by
  the cases placed before it; a case placed later on the same node slows the earlier ones too.  After the
  plan is made, each node is replayed over time with the same assignment and the slowdown curves.  The
  replay decides nothing (where, in which order and whether to wait come from the plan); its times are
  the ones shown in `-P` (start, end, predicted end) and recorded as the estimate at launch.  A node
  without a slowdown curve keeps the planned times.
- **`--show-timings` uses the node speeds** of the planner, so a case that ran on a slow node is not an
  expensive case: the "typical error" is that of the estimator, not of the nodes.

- **The plan follows what really happens.**  `--calibrate` times a case alone on a
  node as well as with others beside it; a node that runs several cases at once is slower than that (shared memory
  bandwidth, other users).  During the run the scheduler compares every finished case
  with its estimate and keeps a factor per node (shown to the planner as a lower node
  speed); a case that runs longer than estimated counts at once, and is assumed to need
  another quarter of its time.  So a busy node does not hold back the waiting cases
  while other nodes are idle.  The factor lives for the run only; the history is not
  changed.
- **A smoke case whose planned node has no room** (too few free CPUs) goes to another
  node that has; the test does not wait for one busy node.

It applies to tagged suites, on one machine and on several nodes, and to `-r`.
A single untagged study keeps its own scheduler.

**What is remembered.**  `paramTimings/` in the case directory (kept by `-d`, `-t`
and `-x`):

| File | Content |
|---|---|
| `observations.csv` | One row per finished case: tag, node, ranks, wall seconds, cells, peak memory, **load** (mean ranks of the other cases on the node while it ran), parameters, status |
| `model.csv` | What was learned from estimate errors: a penalty per tag and a speed multiplier per node |
| `nodeSpeed.csv` | Speed of each node from `--calibrate` (the alone runs) |
| `calibration.csv` | The raw alone runs of a calibration kept in the study (not written with `--default`) |
| `contention.csv` | Slowdown of each node under load, from `--calibrate` (the copies) |

At the first run the tag tables of earlier runs are imported, so an existing study
has history from day one.  Failed and manually terminated cases are recorded but
never used for estimates.

The history is in the study, not in `core/model/`: `observations.csv` holds the rows of
all tags (the history of a tag is its rows), and no fitted model is stored: the estimate is
computed from the rows every time a run starts.  `model.csv` appears after the first finished
case that had an estimate.  The columns of `observations.csv`:

| Column | Meaning |
|---|---|
| `epoch` | When the case ended, in seconds since 1970-01-01 00:00 UTC (Unix time; `date -d @1797432867` prints it).  Newer cases weigh more (half-life `timingHalfLife`, 90 days); it also keeps a case from being recorded twice. |
| `tag`, `case`, `solver` | Which case; the solver of the tag |
| `node`, `ranks` | Where it ran, with how many ranks |
| `cells` | Mesh cells, when the case has a mesh before it runs (used as an extra estimate input) |
| `wall`, `peakKB` | Wall seconds and peak memory |
| `load` | Mean ranks of the other cases on the node while it ran (0 = alone) |
| `status`, `est`, `engine` | DONE, FAILED or TERMINATED; the estimate made at launch; the engine version |
| `params` | `name=value;name=value`: the parameters of the case |

The history does not depend on the case data: delete the results (`-x`, `-d`, `-t`) and the same
parameters get the same estimates, because the estimate comes from these rows.  Estimates are per tag:
a new tag name starts without history, and when the parameter names of a tag change the old rows
do not describe the new cases (use `--forget-timings <tag>` or a new tag name).

**The estimate.**  Every finished case is turned into *work*: wall time x ranks x
speed of its node (seconds on one rank of a speed-1.0 node).  A new case is
estimated from the finished cases of its tag:

1. its nearest neighbours in parameter space (inverse distance, newer runs weigh
   more; the half-life is `timingHalfLife`, 90 days), scaled by the number of cells
   when the mesh size is known; or
2. a regression of `log(work)` on the parameters (the log for parameters that span
   a factor of 2 or more), which also extrapolates beyond the values seen.

Whichever of the two predicted the finished cases better when each was left out is
used.  The time on a node is `work x penalty / (ranks x node speed)`.  The penalty
is learned: after every case `penalty <- penalty x exp(0.2 x ln(actual / estimated))`
(limited to 0.6 .. 1.6).  The same error moves the speed multiplier of the node a
little, unless you pinned that node.  If the history explains the times poorly the
estimate is flagged *low* confidence and is not used for decisions.

**The order and the node.**  Every time a case ends the planner recomputes:

1. the **smoke cases** first (below);
2. the other cases **longest first** (`--schedule shortestFirst` reverses this);
3. each case goes to the node with the **earliest finish time**: the time it would
   wait for free ranks plus its run time there.  A heavy case therefore takes a fast
   node, and it *waits* for a fast node that is busy rather than starting on a slow
   one - unless the slow node finishes it sooner.  A node whose run would end after
   the end of the whole plan never wins this comparison, so it is simply not used
   for that case;
4. every placement reserves its ranks (and memory) for the whole run, so smaller
   cases fill gaps only if they do not delay a reserved case (backfilling);
5. `tagNodes.conf` stays a rule: a tag runs on its nodes, and overflows to others only
   with `tagAffinityFallback true` and only when that finishes it sooner.

A case that no node can take (more ranks than cores, more memory than any node
has) is announced once and then started by the plain order when a node is free.
On shared nodes the planner counts only the CPUs that other people leave free
(the same measurement as `nodeLoadGuard`), so it does not plan more ranks on a busy
node than the load guard would start.

**Smoke test.**  Before the long cases, the `smokeCases` (default 2) cheapest cases
start first, on different nodes.  They are real cases of the study, so nothing is
wasted.  The rest waits until **one** of them has finished fine, which proves that the
setup works (a slow smoke case on a slow node does not hold the others back), or until
`smokeWait` seconds (default 120) have passed.  Wrong paths, a missing solver or a
broken node therefore show up within minutes.  If *every* smoke case fails
(`smokeFailFast true`) nothing else is started: the remaining cases are marked
`FAILED` ("not started: the smoke test failed") and `allParametric -r` runs them after
the cause is fixed.  A resume (`-r`) has no smoke test.  `smokeCases 0` switches it
off.

**Calibrating** (`--calibrate`, `-C`; never automatic).  One command measures what the scheduler
builds on, on every node of `system/nodes.conf` at the same time:

```bash
allParametric -P                                              # case names for the benchmarks
allParametric --calibrate h0R21v2 h0R21v8 h0R21v13 -n         # the levels per node, nothing started
allParametric --calibrate h0R21v2 h0R21v8 h0R21v13 --repeat 3 --default
allParametric --calibrate h0R21v2 h0R21v8 h0R21v13 --node navier --default   # a new node
```

For every benchmark case and node it runs **the case alone, then 2, 3 ... copies at the same
time up to the node's safe rank budget (never more: nothing is oversubscribed; a node with only
4 cores is measured with one 4-rank case), and a mix of the benchmarks**, `--repeat` times
(default 2; every second time in reverse order, so the alone run is repeated at the end as a
check).  The full ladder is always run, also for `--node`, and there is no time limit.  Two results
come out of the same runs:

| Result | From | Stored in |
|---|---|---|
| **Node speed** (the ranking, fastest = 1.0) | the alone runs (several cases are combined: geometric mean) | `paramTimings/nodeSpeed.csv` |
| **Slowdown under load** (a curve per node) | the wall time of every copy against the load it really had | `paramTimings/contention.csv` |

Cases are named `tag/case` or just `case`, as `allParametric -P` shows them; they may be cases
of an earlier run or cases the paramDict would generate, so **no case has to be run first**.  Without
names the cheapest finished case of every tag is used.  With `--node N...` only those nodes run the
ladder; the fastest node that has a stored speed runs the case alone as the yardstick, so the new
node's speed is relative to the ranking that exists and the other nodes keep all their data.  The
results of the calibration cases are not kept: the runs are private copies that are removed
afterwards, the study's own results are never touched.  Below 20 s the alone run is too short for a
reliable ranking and a warning says so.

**Slowdown under load.**  A node that runs several cases at once is slower per case than the same
case alone (shared memory bandwidth, caches): in the first real test a case took 468 s alone and
about 1100 s with two others beside it.  Plain `--calibrate` of one case per node would not show this,
which is why the copies are run.

- **Benchmarks.**  The number of ranks of a case is that of its tag.  Name one case per rank
  count you use (for 16 ranks name a case of a tag that uses 16).  Each node measures every
  benchmark that fits its cores, plus a mix of them when there are several.
- **Load guard.**  Before each level the node must have the CPUs free that the level needs
  (other users' work counts); the level waits, at most 15 minutes, then is skipped.
- **What it stores.**  For every level the mean load the copies really had (measured by the
  master, not assumed), the slowdown, the spread between repeats and the throughput.  The
  report says how many copies at once give the best throughput.
- **What the scheduler does with it.**  Estimates are made for a case *alone*: recorded walls are
  divided by the slowdown of their node under the load they ran with (the `load` column of
  `observations.csv`).  The planner multiplies by the slowdown the node will have at the planned
  load, so it spreads cases over nodes instead of packing one node until it crawls; `-P` and the
  launch messages show durations that include it.
- **Cost.**  Every level is a private run of the engine on the node (containers start, and
  compile once more for container studies), so a calibration takes hours on a large cluster.  Run it
  once per node and keep the result (`--default`).  The private copies are in `paramTimings/calibration.run/` and
  `calibration.load.run/` and are removed at the end; the logs of runs that failed are kept in
  `paramTimings/calibration.logs/`.  Ctrl-C stops it and changes nothing.

**The default model of this PC** (`--default`).  The engine ships **without** data about
nodes.  Add `--default` to a calibration and the result is stored in `core/model/` of the
engine of this PC (`nodeSpeed.csv`, `contention.csv`) instead of in the study:

```bash
allParametric --calibrate h0R21v2 h0R21v8 h0R21v13 --repeat 3 --default
allParametric --calibrate h0R21v2 h0R21v8 h0R21v13 --node navier --default    # a new node: its rows are added
```

Every study run from this PC then starts with a ranking and slowdown curves for those
nodes, without any calibration of its own; the history only refines them (the learned
correction of a node stays within +-40 % of its stored speed).  A node's row is **replaced**
when the node is measured again and **added** when it is new; the other rows stay.  The files
are not part of the engine: git ignores them, `copyToNodes` neither copies nor deletes them, and
the engine copy that the master stages on the workers does not contain them.  A row with a
`host` (the node `local`, the master itself) applies only on that master.  The default model
needs a writable engine folder (or `PARAMETRIC_MODEL_DIR=<folder>`).  A calibration with `--default`
leaves nothing in the study (no `paramTimings/`, no history entry); `core/model/model.log` records
what was done to the default model.

Order of precedence for the speed of a node: your `system/nodeSpeed.conf`, the study's own
`paramTimings/nodeSpeed.csv`, the default model, what the history taught (nodes without any
stored speed), 1.0.  The slowdown curves: the study's own `paramTimings/contention.csv`, then
the default model.  A calibration without `--default` stays in the study.

#### Deleting: what is kept

There are three kinds of data and each command touches exactly the ones named here:

| Data | Where | What it is |
|---|---|---|
| **Results** | `tags/*/parametricStudy`, `paramDatabase`, `parametricSuite`, ... | the cases themselves |
| **Study model** | `paramTimings/` of the study | history of the finished cases, learned corrections, the study's own calibration and curves |
| **Default model** | `core/model/` of this PC | what `--calibrate ... --default` measured, for every study on this PC |

| Command | Results | Study model | Default model |
|---|---|---|---|
| `-d`, `-a`, `-b`, `-r`, `-D`, `-t` (also `--unlist`, `--purge`), `-x` | as documented | **kept** | **kept** |
| `-x --model` | removed | **removed** (`-T`: only the history of those tags) | kept |
| `-x --model --default` | removed | removed | **removed** (all nodes) |
| `--forget-timings` | kept | **removed** (all of it) | kept |
| `--forget-timings T...` | kept | history of the tags `T...` | kept |
| `--forget-timings --node N...` | kept | what the study knows about the nodes `N...` (speed, curve, learned correction); the history stays | kept |
| `--forget-timings --default` | kept | kept | **removed** (all nodes) |
| `--forget-timings --default --node N...` | kept | kept | the rows of the nodes `N...` |

So deleting cases never costs you a calibration; the model goes only when you say `--model`
or `--forget-timings`, and the default model only when you also say `--default`.  Every one of
them shows what it will remove, supports `-n` (dry run) and asks for the confirmation code
(`-y` skips it).  A study's own measurement of a node overrides the default model for that node;
`--forget-timings --node N` removes it so that the default model applies again.

**Your own ranking always wins.**  `system/nodeSpeed.conf`:

```text
# node    speed (1.0 = reference, bigger = faster; 0.001 .. 1000)
node4     1.00
node5     0.55      # old CPU, shared with others
```

Order of precedence: your file, then the calibration (times a small learned
multiplier, at most +-40 %), then what was learned from history, then 1.0.  A node in
your file is never changed by learning.  `-k` checks the file; `--show-timings`
shows the effective speed of every node and where it came from.

**Looking at it.**

```bash
allParametric -P                  # --plan: order, node, start and end of every case; starts nothing
allParametric --show-timings      # history, accuracy per tag, node ranking
allParametric --forget-timings [tag ...]   # clear the study's history / model (asks for confirmation)
allParametric --forget-timings --default   # clear the default model of this PC (see "Deleting: what is kept")
```

`--plan` works while a run is going on.  During a planned run every launch line
shows the estimate (`est 12m00s`, `~` = no history for that case), and the end of
the run prints a table with the utilization of each node (busy rank-seconds / safe
ranks x wall time) and the median estimate error and how long the cases ran (first start to last end; the
suite duration also counts the preparation).  The history entry of the run records
the same.

| Key (main paramDict) | Default | Meaning |
|---|---|---|
| `scheduling` | `auto` | `auto` (history when there is enough), `fifo`, `longestFirst`, `shortestFirst` |
| `smokeCases` | `2` | cheapest cases started first; `0` = none |
| `smokeWait` | `120` | seconds to wait for them before the rest starts |
| `smokeFailFast` | `true` | stop everything when every smoke case fails |
| `minSamples` | `5` | finished cases per tag before estimates are used |
| `timingHalfLife` | `90` | days after which an old run counts half as much |
| `terminateWait` | `120` | seconds `-X` waits for the solver to stop after `ABORT` |

Peak memory is sampled on the node every few seconds (advisory); it is used to keep
a case away from a node that is too small, and is shown by `--show-timings`.

---

## 6. Tagged studies / suite mode

A tagged study runs several independent case configurations under one controller.

```text
caseDir/
├── system/paramDict                 # tag / tagCases
├── tags/
│   ├── coarse/
│   │   ├── system/paramDict         # independent config, no tag
│   │   ├── Mesh/
│   │   ├── calculationScript
│   │   ├── parametricStudy/
│   │   └── paramDatabase/
│   ├── medium/
│   └── fine/
└── parametricSuite/
    ├── caseIndex.csv
    ├── cases.csv
    ├── summary.csv
    ├── sequence
    ├── queue.csv
    └── tags/*.status
```

Enable it in the main `system/paramDict`:

```text
tag   true;
tagCases (coarse medium fine);
tagMerge false;                 // true = collect all results into main folders
availableCores 32;              // global suite budget
maxConcurrentCases auto;        // optional global cap
```

When `tag=false` (default), the main directory behaves exactly as a
normal single study.

Each selected tag must contain its own complete `system/paramDict`. Tag
`paramDict` files must not contain `tag` or `tagCases`.

The suite scheduler:

- builds one global queue containing all cases from all selected tags;
- reads `processors` from each tag, so different tags may use different ranks;
- starts the next case as soon as the node has enough free **ranks**;
- runs cases in their own tag directory;
- keeps per-tag `parametricStudy`, `paramDatabase`, logs, work and status;
- prints the planned queue before starting;
- reports each launch and each completion with the tag, case, node,
  end time, elapsed time, running cases, and queued cases.

#### Per-tag processors

Each tag may set its own `processors` in
`tags/<tag>/system/paramDict`.  All tags must still use the same `prefix`;
the case numbers remain global.

The distributed scheduler tracks **active ranks per node**, not case counts:

```text
capacity(node) = floor(physical cores * utilizationTarget)
case fits     = activeRanks(node) + processors(tag) <= max(capacity, processors(tag))
```

So a light tag can use 4 ranks while a heavy tag uses 16 on the same cluster,
and a node only accepts a case whose rank count fits.

#### Tag affinity

`system/tagNodes.conf` is **positional**: line N belongs to the Nth tag in
`tagCases`.  The tag names are not repeated, so they cannot drift out of sync.

```text
# line 1 -> tags[0]
# line 2 -> tags[1]
local pascal
node4 node5
all
node1
```

- one line per tag, in `tagCases` order; if you reorder `tagCases`, reorder
  this file at the same time;
- node names only (no rank numbers);
- `all` (or `*`) means every node;
- comments and blank lines are ignored but not counted;
- a missing line is allowed: the tag defaults to `all` and the suite prints a
  warning, so adding tags does not require editing this file first;
- extra data lines are rejected, because they no longer map to a tag; the suite
  stops and prints the expected mapping;
- unknown node names are rejected at suite start.

With `tagAffinityFallback true` (default) the scheduler is work-conserving:

1. try the tag's preferred nodes first;
2. if none has capacity, use any other node with capacity and mark the launch
   `(overflow)`;
3. when a node finishes its preferred work it is immediately available for
   other tags.

Set `tagAffinityFallback false` (or per-suite) for strict placement.  Affinity
applies to distributed mode; local mode has a single node.

At the start of a suite run the case table shows the tag, case name, state and
parameter values.  The same table is printed again at the end, so the queue and
the final status are visible together.

During the run, each launch and completion is reported in the same style as a
single untagged study:

```text
[INFO] Launching coarse/c0R6v1 on localA  (M=10 T=30)
[ OK ] Completed coarse/c0R6v1 at 2026-11-28 19:50:37 on localA  (00:00:40)
  Running              fine/c0R6v3@localB, fine/c0R6v4@localA
  Queue                none
```

Failed cases use the same layout with the failure reason:

```text
[FAIL] Failed fine/c0R6v3 at 2026-11-28 19:52:11 on localB after 00:00:40
       (exit 1: command or solver reported failure; reason: ...)
  Running              coarse/c0R6v2@localA
  Queue                fine/c0R6v4
```

### End-to-end tagged workflow

1. Enable the suite in the main `system/paramDict`:

   ```text
   tag        true;
   tagCases   (coarse fine);
   tagMerge   false;
   ```

2. Create each tag directory with its own complete configuration:

   ```text
   tags/coarse/system/paramDict
   tags/coarse/calculationScript
   tags/coarse/Allrun
   tags/coarse/AllrunSimple
   tags/coarse/Mesh/
   ```

3. Run all tags through the shared scheduler:

   ```bash
   allParametric --delete
   ```

   Or limit the run to selected tags:

   ```bash
   allParametric --append --tag coarse
   allParametric --tags "coarse fine" --append
   ```

4. Inspect progress and the per-tag case list:

   ```bash
   allParametric --status
   ```

5. Collect results in the main folders, if wanted:

   ```bash
   allParametric --merge-tags
   ```

   With `tagMerge true`, the same merge runs automatically after the suite
   finishes successfully.

6. Append another batch later:

   ```bash
   allParametric --append
   ```

   The suite index and summary keep both the merged cases and the new cases.

7. Inspect or rerun a case by name or `tag/case`:

   ```bash
   allParametric --case coarse/h0R20v4
   allParametric --rerun coarse/h0R20v4
   ```

8. Remove generated results when finished:

   ```bash
   allParametric --clean --yes
   ```

   This removes the results of **every tag folder that has generated data** (also tags
   that are not, or no longer, in `tagCases`; the plan lists them as "not in tagCases"),
   the merged main results, and `parametricSuite/` once no cases remain.  Tag configuration, `Mesh/`,
   scripts, and `system/` are kept.  Use `--tag <name>` to clean only one tag.

### Case numbering

The next case is always:

```text
highest existing number across all tags and merged main cases + 1
```

Deleting the highest case makes that number available again. Deleting an
intermediate case leaves the next number unchanged.  The number is recomputed
from the results on disk for every command, so nothing has to be "reset";
`-l` shows the next case.  (`--reset-sequence` is kept only to print that
notice.)

### Adding the cases of another study (`--append-from`)

The same study can be run in two places (this PC and the HPC): each folder has its own cases,
tables and history, and both start at `c1`.  Copy the other folder next to this study (or mount it)
and add its cases:

```bash
allParametric --append-from /data/hpcRun                 # tags of the folder = tags of this study
allParametric --append-from /data/hpcRun --tag coarse    # everything into the tag "coarse" of this study
allParametric --append-from /data/hpcRun -n              # show the plan, change nothing
```

(`--append` / `-a` is the run mode "keep the results"; the import has its own name.)

What happens:

| Step | Rule |
|---|---|
| Numbers | The cases get the next free numbers of **this** study, in the order of their old numbers: this study ends at `c64`, the folder has `c1`..`c8` -> `c65`..`c72`. |
| Tags | Without `--tag` a tag of the folder goes to the tag of the same name here (it must exist here; names are yours to choose). With `--tag T` all cases go to `T`, which is needed when the folder has no tags and this study has. A study without tags takes the cases into its main folder (`--tag` does not apply). |
| What follows a case | Result folder, logs, the rows of `caseMatrix.csv` and `paramTable.csv` (with the new name also in the job id), the timing history rows (`paramTimings/observations.csv`, with the tag of the target). The tables are merged by column name: a parameter only one side has is empty on the other side's rows. |
| Same parameters | A case with the same tag and the same parameter values as one that exists here is a duplicate. `--on-duplicate keep` keeps it as a new case with the next number, `skip` leaves it out; without the option you are asked (with `-y`: keep). Several cases of the folder with equal parameters are not duplicates of each other. |
| The model | `model.csv` (penalty per tag, speed per node), `nodeSpeed.csv` and `contention.csv` of the folder are merged into the model of this study. An entry only one side has is added. When both have the same entry with values that differ (more than 0.5 %) both are shown and you choose which to keep: `--prefer-model existing` (this study) or `incoming` (the folder); without the option you are asked (with `-y`: existing). A tag that was not imported brings no learned value. The default model of this PC is never touched. |
| Safety | The folder is only read (and refused while a study runs there). This study is locked. Nothing changes before the plan is shown; `-n` stops there. The replaced tables are copied to `parametricImport/<time>/backup/`, `map.tsv` there lists old -> new names, and the history records the import. A failure undoes everything; a crash (power cut) is undone by the next `--append-from`. |

Results land where the target tag keeps its results: in `tags/<tag>/` (not merged yet) or, for a study
that merges its tags (`tagMerge true`, or the tag has been merged with `-M`), in the main
`parametricStudy/` and `paramDatabase/` with the tag column.  Afterwards `-l`, `-m`, `-c`, `-R`, `-M`
and `-P -a` see the new cases like any other.  Nodes of the other machine that this study does not know
have speed 1.0 in the history; rank them in `system/nodeSpeed.conf` (or calibrate them) for estimates
that mean something.

### Suite commands

```bash
allParametric -a -T coarse                # add a new batch to one tag
allParametric -D h0R20v4 h0R20v7 -n       # preview deleting two cases
allParametric -c coarse/h0R20v4           # inspect a case
allParametric -R coarse/h0R20v4           # rerun a case from the base case
allParametric -l                          # status table and next case number
allParametric -m                          # metadata with comments
allParametric -M                          # merge tag results into the main tree
```

`-D` (`--delete-cases`) removes the selected archives, matrix rows and table
rows; it rebuilds each affected tag's `paramTable.csv` and updates the suite
index and summary.  Before deleting it prints the affected case, tag, `runTag`,
`runComment`, and `authorNote`, then asks the safety question.  **No backup is
made**; the deleted cases, with their comments, are listed in
`parametricHistory.txt`.  A suite lock prevents concurrent suite operations.

#### Deleting the results of tags (`-t`)

`-t` (`--delete-tags`) deletes the **results** of one or more tags: their cases,
tables, status, logs, and their rows and archives in the merged main tree.  The
tag itself stays configured, in `tagCases`, in `tagNodes.conf` and as a folder, so
it can be run again at once:

```bash
allParametric -t coarse fine -n          # preview
allParametric -t coarse fine -y          # delete the results
allParametric -d -T coarse               # run coarse again from scratch
allParametric -t fine --unlist -y        # also remove fine from tagCases and tagNodes.conf
allParametric -t fine --purge -y         # ... and delete the folder tags/fine
```

- **No backup is created.**  The data is gone; the history keeps the tag, its case
  range and its `runTag`/`runComment`/`authorNote`.
- `--unlist` removes the tag from `tagCases` (single-line and multi-line lists work,
  comments are kept) and its line from the **positional** `tagNodes.conf`, so the
  remaining tags keep their nodes.  The last tag can be unlisted too (`tagCases ()`).
- A tag folder that is no longer listed can still be cleaned with `-t <tag>` or
  removed with `-t <tag> --purge`.
- Remote copies of the tag base case on the nodes are removed as well.
- One damaged tag does not block cleaning a healthy one.

The command updates `caseIndex.csv`, `cases.csv`, `summary.csv`, `sequence` and
`deletedCases.csv`, and writes one history entry.

#### Closing the gaps in the numbering

To keep only the latest cases and number them from 1 again, delete the old results
and renumber what is left (two commands, each can be previewed with `-n`):

```bash
allParametric -t coarse fine -y                      # drop the old results
allParametric --renumber-tags final -S 1 -y          # final: c41-c60 -> c1-c20
```

(`-N A-B` of earlier versions combined both steps; it was removed because the two
commands are easier to understand and to check.)

#### Renumbering by tag

`--renumber-tags <tag...>` renumbers the cases of the selected tags without
deleting anything.  The first number is 1 by default; `-S N` changes it.

```bash
allParametric --renumber-tags tagName1 -S 10 -n
allParametric --renumber-tags tagName1 -S 10 -y

# several tags in one command: the numbering continues from tag to tag
allParametric --renumber-tags tagName1 tagName2 -S 10 -y
```

Case names are global across the suite, so a tag cannot be numbered into the
range of another tag; the command stops and asks for a different `-S`.  To give
each tag its own start, run it once per tag:

```bash
allParametric --renumber-tags tagName1 -S 10 -y
allParametric --renumber-tags tagName2 -S 100 -y
```

The files updated are the same as for `-N`.  Cases that already have the target
number are reported as `(unchanged)`; if nothing changes the command says so and
writes no history entry.

`parametricSuite` is coordination/reporting only:

| File | Purpose |
|---|---|
| `caseIndex.csv` | Maps tag, case name, and global case number |
| `cases.csv` | Per-case tag, case name, number, status, node, and failure reason |
| `summary.csv` | Per-tag counts, state, first/last case, and full case list |
| `queue.csv` | Queue for the current suite run |
| `sequence` | Latest highest and next case number |
| `tags/<tag>.status` | Per-tag progress and counts |
| `logs/` | Case-generation and tag-finalization logs |
| `suite.lock` | Prevents concurrent suite operations |

The suite summary is printed as a table:

```text
Tag          Cases  Done   Failed  Status     Cases
coarse       3      3      0       DONE       c0R6v1 c0R6v2 c0R6v3
fine         3      3      0       DONE       c0R6v4 c0R6v5 c0R6v6
```

Per-case results stay in each tag’s own `paramDatabase` unless
`tagMerge true` is set.  In that case the suite copies archives and merges the
matrix/table into the main `parametricStudy/` and `paramDatabase/`, adds the
`tag` column, and removes the tag result folders after a successful merge.
The merge can also be run explicitly with `--merge-tags`; that command asks for
confirmation before removing the tag result folders.  The automatic merge at the
end of a `tagMerge true` run does not prompt, because it is part of the run.

Merging is incremental.  Running `--append` later and merging again keeps the
existing main cases and adds the new ones.  A second batch of tags may introduce
new parameters or `calculationScript` keys; the main `caseMatrix.csv` and
`paramTable.csv` are expanded by column name, so the new columns are added and
existing rows receive empty values for them.  If a case was rerun in a tag, its
new archive and table row replace the older main row.  Rerunning or inspecting a
merged case works from the main result tree when the tag result has already been
removed.

Appending also updates `parametricSuite/caseIndex.csv`, `cases.csv`, and
`summary.csv` with both the already-merged cases and the new cases.  The
`parametricSuite/` folder is kept after a merge so `--status` can report
the complete suite; whole-suite cleanup removes it once there are no cases left.
Empty generated folders such as an empty `parametricLogs/` are removed after a
merge.

### Distributed execution

The same tagged suite can run on several machines.  Distributed mode is
disabled by default.

Main `system/paramDict`:

```text
distributed true;
nodesFile   system/nodes.conf;
```

`system/nodes.conf`:

```text
# name transport rank cores tempRoot
local local 0 auto auto
node1 ssh 1 auto auto /home/taylor/.parametricStudy.env
node2 ssh 2 auto auto /home/taylor/.parametricStudy.env
node3 ssh 3 auto auto /home/taylor/.parametricStudy.env
```

Fields:

| Field | Meaning |
|---|---|
| `name` | Display name, and SSH alias when `transport=ssh` |
| `transport` | `local` or `ssh` |
| `rank` | Scheduling tie-breaker; lower number is preferred |
| `cores` | `auto` (use `nproc`) or a positive integer |
| `tempRoot` | `auto` (`$HOME/.parametricStudy`) or an absolute path |
| `envScript` | Optional absolute path sourced before starting the remote worker |

`envScript` is important on machines where OpenFOAM is loaded by an interactive
shell only.  Non-interactive SSH does not run the interactive part of
`~/.bashrc`, so `foamDictionary`, the solver, or `mpirun` can be missing.

On the worker, create a small environment script:

```bash
cat > /home/taylor/.parametricStudy.env <<'EOF'
source /usr/lib/openfoam/openfoam2412/etc/bashrc
EOF
chmod 644 /home/taylor/.parametricStudy.env
```

Then list it as the sixth field:

```text
taylor ssh 1 auto auto /home/taylor/.parametricStudy.env
```

Check it over the same non-interactive SSH path:

```bash
ssh taylor '. /home/taylor/.parametricStudy.env; command -v foamDictionary; command -v ehdFoam_b2R4'
```

If OpenFOAM is loaded by a module system instead, put the `module load ...`
command in the same environment script.

Requirements:

- Passwordless, non-interactive SSH must work for every `transport=ssh` node.
- `ssh` and `rsync` must be available on the master.
- Each worker needs a writable `tempRoot`.
- Every node must be able to run at least one selected tag's `processors`.
  Tags may use different rank counts.

#### Passwordless SSH setup

The engine uses:

```bash
ssh -o BatchMode=yes -o ConnectTimeout=10 <node> ...
```

`BatchMode=yes` disables password and passphrase prompts.  The SSH key must
therefore be usable without interaction, or loaded in `ssh-agent`.

Inside the container, create a key if needed:

```bash
mkdir -p ~/.ssh
chmod 700 ~/.ssh
ssh-keygen -t ed25519 -N "" -f ~/.ssh/id_ed25519
```

Add an SSH alias.  The node name in `nodes.conf` must match the `Host` name:

```text
Host taylor
    HostName 10.21.153.233
    User taylor
    Port 22
    IdentityFile ~/.ssh/id_ed25519
    IdentitiesOnly yes
    StrictHostKeyChecking accept-new
```

Install the public key on the worker account:

```bash
ssh-copy-id -i ~/.ssh/id_ed25519.pub taylor
```

If `ssh-copy-id` cannot connect yet, append the contents of
`~/.ssh/id_ed25519.pub` to the worker’s `~/.ssh/authorized_keys` manually.

Check permissions:

```bash
chmod 700 ~/.ssh
chmod 600 ~/.ssh/config ~/.ssh/id_ed25519 ~/.ssh/authorized_keys
chmod 644 ~/.ssh/id_ed25519.pub
```

Test exactly what the engine needs:

```bash
ssh -o BatchMode=yes -o ConnectTimeout=10 taylor \
    'hostname; id -un; nproc; command -v rsync; command -v setsid'

rsync -a testCase/openfoam/system/nodes.conf taylor:/tmp/nodes-test.conf
```

Both commands must work without a password or passphrase prompt.

#### Docker networking

Inside a Docker container, `taylor` may not resolve because the container has
its own `/etc/hosts`.  Use the host LAN IP in `~/.ssh/config`:

```text
Host taylor
    HostName 10.21.153.233
```

If the host is reachable only through the Docker gateway, start the container
with:

```bash
--add-host=host.docker.internal:host-gateway
```

and use:

```text
Host taylor
    HostName host.docker.internal
```

Ensure the worker’s SSH server is listening on the container-visible interface
and that the firewall allows the connection.  If the machine has only one
compute node, use:

```text
local local 0 auto auto
```

and remove the `taylor ssh ...` entry.  `local` means the container itself;
`taylor ssh` means connecting back to the host over SSH.

#### SSH inside `daFoamContainer`

A `daFoamContainer` has its own `/home/dafoamuser/.ssh` and does not inherit the
host SSH config or keys.  Mounting the host `~/.ssh` directly usually fails
because the host user and container user have different UIDs.

Use a group-readable staging directory and copy it into the container at
startup:

```bash
mkdir -p "$HOME/.ssh-dafoam"
cp "$HOME/.ssh/config" "$HOME/.ssh/known_hosts" "$HOME/.ssh/id_ed25519" \
   "$HOME/.ssh/id_ed25519.pub" "$HOME/.ssh-dafoam/"
chgrp -R daFoamReadWrite "$HOME/.ssh-dafoam"
chmod 750 "$HOME/.ssh-dafoam"
chmod 640 "$HOME/.ssh-dafoam"/*
chmod 644 "$HOME/.ssh-dafoam/id_ed25519.pub"
```

Your `daFoamContainer` Docker command should mount it and install it before
starting bash:

```text
--mount type=bind,src=$HOME/.ssh-dafoam,target=/home/dafoamuser/.ssh-host,readonly
...
"$image" bash -c '
    mkdir -p /home/dafoamuser/.ssh
    cp -a /home/dafoamuser/.ssh-host/. /home/dafoamuser/.ssh/
    chmod 700 /home/dafoamuser/.ssh
    chmod 600 /home/dafoamuser/.ssh/config /home/dafoamuser/.ssh/id_ed25519 /home/dafoamuser/.ssh/known_hosts
    chmod 644 /home/dafoamuser/.ssh/id_ed25519.pub
    exec bash
'
```

The host `~/.ssh/config` must contain:

```text
Host taylor
    HostName 10.21.153.233
    User taylor
    Port 22
    IdentityFile ~/.ssh/id_ed25519
    IdentitiesOnly yes
    StrictHostKeyChecking accept-new
```

Inside the container, verify:

```bash
ssh -o BatchMode=yes -o ConnectTimeout=10 taylor 'hostname; id -un; nproc'
```

It must return `taylor` and the worker core count without prompting.  The same
staging method works for `pascal` or any other SSH alias.

Once SSH works, validate the full path with:

```bash
./testMultiNode --nodes-file testCase/openfoam/system/nodes.conf
```

#### Container runtime

To run remote workers inside `daFoamContainer`, set:

```text
workerRuntime container;

containerImage      dafoam-stable:v6;
containerUser       dafoamuser;
containerSource     auto;                     // $HOME/AM24D038/DAFoam on the worker
containerMount      /home/dafoamuser/mount;
containerEnvScript  /home/dafoamuser/dafoam/loadDAFoam.sh;
containerGroup      daFoamReadWrite;
containerShmSize    4g;
containerAllmake    true;
containerAllmakeLocal false;
containerAllmakeTimeout 900;
containerKeepOnFailure true;
```

The master may run inside `daFoamContainer`. The remote nodes are started as
persistent containers for the duration of the suite:

1. The master starts one container per remote node.
2. `containerAllmake true` runs `./Allmake` once per worker container.
3. Each case runs through `docker exec` inside that same container.
4. Containers are removed after a successful suite.

For container workers, `tempRoot` in `nodes.conf` must be inside
`containerSource`, because only the DAFoam source is mounted into the container.
With `tempRoot auto`, the engine uses:

```text
<containerSource>/parametricStudy/.parametricWork
```

The container path is derived by replacing `containerSource` with
`containerMount`.

The master container needs:

- SSH client and SSH key/config
- `known_hosts`
- `tar` or `rsync`
- network access to the worker hosts

It does not need Docker; Docker is invoked on the slave hosts through SSH.
Because `daFoamContainer` currently has no `rsync`, the engine falls back to
`tar` streams for code/template sync and result pulls.

Mount SSH credentials into the master container, for example:

```text
--mount type=bind,src=$HOME/.ssh,target=/home/dafoamuser/.ssh,readonly
```

or mount an SSH agent socket. Worker hosts need the Docker image, Docker
permission for the SSH user, the configured shared group, and a writable
`containerSource`.

The engine synchronizes its code and tag templates to the container temp root
automatically. `copyToNodes` is optional for container mode; if used, run it
from the host and set `tempRoot` explicitly inside `containerSource`, or let the
suite perform the synchronization.

The local `local` node runs inside the current master container. Remote `ssh`
nodes run inside their own daFoam containers. The test harness can validate this
path with:

```bash
./testMultiNode --runtime container --nodes-file testCase/container/system/nodes.conf
```

The solver in the real `testCase/container` case must exist inside the container after
`loadDAFoam.sh` and `./Allmake`. The lightweight `testMultiNode` case does not
require the production solver.


- The master keeps the authoritative queue and global case numbers.
- `cores auto` means **physical** cores (`lscpu` unique socket/core pairs),
  clamped by CPU affinity and cgroup quota.  Logical hyperthreads are not used
  as capacity.
- A node's safe rank budget is `floor(cores * utilizationTarget)` (default
  `0.9`).  A single case may still use up to `cores` ranks if it does not fit
  the 90 % target.
- The scheduler tracks active **ranks** per node and starts a case when
  `activeRanks + processors(tag) <= max(safeRanks, processors(tag))`.
  Node rank and load ratio break ties.
- `maxConcurrentCases auto` is derived from rank capacity.  An explicit value
  caps the number of running cases.
- `availableCores` is the local-mode budget; `auto` uses the same physical
  detector.  Distributed capacity comes from each node’s `cores`.
- Before each launch the scheduler samples actual CPU idle on the target node.
  A node with fewer than `processors + nodeLoadMargin` free cores is skipped
  until capacity appears, so a machine that is already busy with someone
  else’s work is not oversubscribed.
- Tag affinity (`system/tagNodes.conf`) is applied in the picker; with
  fallback enabled the scheduler stays work-conserving.
- Every case report shows live counters, for example
  `[running 2, queued 5]`, and the `Running [n]` / `Queue [m]` lines give the
  same numbers.
- Cleanup only removes the current suite’s containers and jobs when another
  suite is running on the same node.  `-x --yes` still removes everything.

Synchronize code and tag templates before a distributed run:

```bash
./copyToNodes /path/to/case
```

`copyToNodes` supports the same `system/nodes.conf` used by the distributed
engine:

- with `ssh` entries, it copies `allParametric`, `core/`, and tag templates to
  each worker’s `tempRoot`;
- with no nodes file, or a nodes file containing only local entries, it falls
  back to the built-in legacy node list and copies the engine tree to
  `$HOME/AM24D038/DAFoam/parametricStudy` on each listed node.

It also accepts the legacy node format:

```text
user host [port] [remote_dir]
```

Use `--nodes-file <file>` to choose a specific list, `--dry-run` to preview, and
`--yes` for non-interactive operation.  Result folders, work/log/status folders,
backup folders, processor folders, and `.git` are excluded.

Distributed case lifecycle:

1. The master creates a job and copies the reusable tag base into an isolated
   job directory on the worker.
2. The worker runs the case detached with `setsid`/`nohup`.
3. On success, the worker writes `PULL_COMPLETE` only after the archive,
   status, logs, and metadata are complete.
4. The master pulls the result into a staging directory and verifies the suite
   ID, job ID, tag, case, and archive before moving it into place.
5. Only then is the central status updated to `DONE`.
6. A failed worker writes a `FAILED` marker with the reason and exit code.
   The master marks the case failed and does **not** pull a partial archive.
7. Failed cases are never retried automatically.  Failed remote work
   directories are kept for debugging.
8. If a node becomes unreachable, its running cases are marked failed and the
   remaining nodes continue with the global queue.

Successful remote job directories are removed after the pull.  The reusable
tag base remains on the worker for the next case.  `--clean` removes local
results and also cleans remote job/base folders for the selected scope.

Verify the complete distributed path, including SSH launch, detached workers,
result pull, and node metadata, with a throwaway copy of `testCase/openfoam`:

```bash
./testMultiNode --nodes-file /path/to/nodes.conf
```

The test uses a lightweight `AllrunSimple` that records the executing node and
does not run the solver.  It checks that every case completed, every
`PULL_COMPLETE` marker exists, the merged table and archives contain the node
metadata, and multiple configured nodes were used when enough cases exist.
Use `--keep` to keep the temporary test directory.

Each case runs on one worker node.  This verifies master-to-worker communication
and result transfer; it does not run a single MPI job across multiple nodes.

Distributed metadata stored per case:

| Column | Meaning |
|---|---|
| `nodeAlias` | Scheduler node name |
| `transport` | `local` or `ssh` |
| `suiteId` | Suite run identifier |
| `jobId` | Per-case job identifier |
| `node` | Execution identity (`user@ip`) |
| `user`, `ip` | Execution user and machine IP |

The suite case table and `parametricSuite/cases.csv` show the assigned node:

```text
Tag          Case           State        Node           Parameters
coarse       c0R6v1         DONE         localA         M=10 T=30
fine         c0R6v3         RUNNING      localB         M=10 T=30
```

## 7. Output layout

```text
testCase/openfoam/
├── paramDatabase/
│   ├── caseMatrix.csv             # authoritative case parameter values
│   ├── paramTable.csv             # metadata + case parameters + script constants
│   ├── status.txt                 # final static status board
│   └── run.log                    # completion events with end times
├── parametricStudy/
│   └── <caseName>/                # archived case
│       ├── 0/
│       ├── constant/
│       ├── system/
│       ├── Mesh/
│       ├── <time directories>/
│       ├── calculationScript
│       ├── log.Allrun.full           # full command output
│       └── log.Allrun.<caseName>      # compact run summary
├── parametricHistory.txt           # plain-text run/tag/delete/clean history
└── coreScalingLogs/                # core-screening runs
```

### 7.1 Run history

Every command that changes results prepends a plain-text entry to
`parametricHistory.txt` in the main case directory.  The newest entry is at the
top.  The file is created on the first change and is not removed by `--delete`,
`--clean`, or `--merge-tags`, so it keeps the whole story of a multi-tag study.

Each entry records:

- the date and time in the configured `logTimeZone`;
- who ran it (`By: user@host`) and the **command line as typed**;
- the action (run, append, delete, clean, merge, rerun, renumber, or case
  deletion);
- the tag names and case names involved;
- the main `runTag`, `runComment`, and `authorNote`;
- what was removed, backed up, finalized, or merged;
- for a renumbering, every `old -> new` case name, and for a deletion the cases
  or tags with their `runTag`, `runComment` and `authorNote`;
- for a run or resume, the cases per tag, the per-tag results, the failed cases
  with their reason, and the elapsed time;
- for a stop, which cases finished, were stopped or never started, and where the
  partial files were recovered to.

`allParametric -H [N]` prints the newest N entries.  Read-only commands, dry
runs and refused or cancelled deletions are not recorded.

Example:

```text
Parametric Study History
Case directory: /path/to/case
======================================================================

2026-12-11 10:25:00 IST
Case deleted
  Tag: coarse
  Case: c0R6v1
  Reason: user request
----------------------------------------------------------------------

2026-12-11 10:20:15 IST
Tags merged
  Tags: coarse fine
  Merged cases: 6
  Main cases: 6
----------------------------------------------------------------------

2026-12-11 10:20:10 IST
Tag finalized
  Tag: coarse
  Cases: 3
  Failed: 0
----------------------------------------------------------------------

2026-12-11 10:15:32 IST
Suite run started
  Mode: --append
  Tags: coarse fine
  Run tag: new revision
  Comment: Check
  Note: Sweeping data
----------------------------------------------------------------------
```

Nested tag cleanups and reruns write to the same main history file, so the
entries stay in one place even when the engine works inside `tags/<tag>`.

`paramTable.csv` columns are:

```text
caseName, tag, studyType, runTag, runComment, authorNote,
node, nodeAlias, user, ip, sshIp, identitySource,
transport, suiteId, jobId,
startTime, endTime, elapsedTime (s), status, reason, exitCode,
<paramDict parameters>,
<resolved calculationScript values excluding paramDict parameters>
```

In tagged mode, the `tag` column records the source tag in every per-tag table.
After a merge, the same column in the main table keeps the tag for filtering.

The per-case transport-property `.txt` dumps are no longer produced.

`<time directories>` depends on `storeAllTime`:

- `no` (default) keeps the existing behaviour: the archive contains the time
  folders the case script left.  A parallel OpenFOAM `AllrunSimple` normally
  reconstructs only the latest time, so usually `0` plus the last write.
- `yes` runs, after the solver and before archiving:

  ```bash
  reconstructPar -time '0:' -noZero -newTimes
  ```

  so every write time present in `processor*` is reconstructed and archived.
  The solver's `writeControl`/`writeInterval` still decides which times exist;
  `storeAllTime` cannot create times that were never written.

Serial cases and DAFoam cases write time folders directly; the archive copies
all of them that are present.  Set the key in the main `paramDict` for
standalone runs and in each tag's `paramDict` for suite runs.

`status` is `DONE`, `FAILED`, `SKIPPED`, or `UNKNOWN`.  `reason` contains the
failure description, and `exitCode` keeps the exact process exit code.  Common
codes are shown in the failure footnote at the end of a run.

`runTag`, `runComment`, `authorNote`, and the execution identity are stored per
case.  When a case is archived, its `system/paramDict` keeps the metadata used at
run time, and `paramTable.csv` reads those values for the row.  Appending a new
batch therefore does not rewrite the metadata of earlier cases.

The execution identity is derived automatically, so there is no `node` entry to
mistype in `paramDict`:

| Column | Meaning |
|---|---|
| `node` | `user@ip` of the execution machine |
| `nodeAlias` | Scheduler node name from `system/nodes.conf` |
| `transport` | `local` or `ssh` |
| `suiteId` | Suite run identifier |
| `jobId` | Per-case job identifier |
| `user` | user that ran the case |
| `ip` | IP of the machine that actually executed the case |
| `sshIp` | IP of the machine the user connected from; empty for a local run |
| `identitySource` | `local`, `host-env`, or `container` |

`identitySource` is the source category, while `nodeAlias` is the scheduler
node name.  Pass `PARAMETRIC_HOST_NODE` to set the execution node name
explicitly.  `sshIp` is the connection origin, while `node` is the machine that
actually executed the case.  Only the IP is recorded; no username or reverse lookup is
used.

These values are written into each case workspace before the run, archived with
the case, and then copied into `paramTable.csv`.  A run aborts with a clear error
if the user or execution IP cannot be determined.  Unusual environments can
override the detection:

```bash
# Host identity passed into a container
export PARAMETRIC_HOST_USER=...
export PARAMETRIC_HOST_IP=...
export PARAMETRIC_HOST_NODE=...

# Override detected values on the current machine
export PARAMETRIC_USER=...
export PARAMETRIC_NODE_IP=...
export PARAMETRIC_SSH_IP=...
export PARAMETRIC_NODE=...        # alias for PARAMETRIC_HOST_NODE

# Scheduler metadata normally set by the suite controller
export PARAMETRIC_NODE_ALIAS=...
export PARAMETRIC_TRANSPORT=local # local | ssh
export PARAMETRIC_SUITE_ID=...
export PARAMETRIC_JOB_ID=...
```

### Running inside Docker

A container cannot see the host login name or LAN IP by default.  It would
otherwise record something like `dafoamuser@172.17.0.2` instead of
`taylor@10.21.153.233`.

Evaluate the host identity before starting the container:

```bash
docker run --rm -it \
    -e PARAMETRIC_HOST_USER="$(id -un)" \
    -e PARAMETRIC_HOST_IP="$(hostname -I | awk '{print $1}')" \
    -e PARAMETRIC_HOST_NODE="$(hostname)" \
    -e SSH_CONNECTION="$SSH_CONNECTION" \
    -e SSH_CLIENT="$SSH_CLIENT" \
    -v "$PWD":"$PWD" -w "$PWD" \
    <image>
```

These variables are evaluated on the host, not inside the container, so the
result table records the host identity with `identitySource=host-env`.  If you
SSH into `taylor` from `poisson`, the result is:

```text
User             taylor
Node             taylor
IP               10.21.153.233
SSH from         10.21.154.47
Identity source  host-env
```

`Node` is the machine that ran the case.  `SSH from` is the IP of the machine
you connected from.  Outside Docker, `SSH_CONNECTION` is already present in the
shell and is read automatically.

Only the IP is recorded; the origin username and host name are not stored.  Use
the IP to identify the connection origin when needed.

This is deliberately the only container mapping mechanism: it is explicit and
unambiguous.  A CSV table keyed by the container user cannot distinguish hosts
when every container runs as `dafoamuser`.

If the host identity is not passed, `allParametric` warns and records the
container identity with `identitySource=container`, so the run is not silently
mislabelled as the host.

The scheduler `Node` column and the `nodeAlias` metadata prefer
`PARAMETRIC_HOST_NODE`, then the host user when running inside a container, and
only fall back to `hostname` when no host identity is available.  This prevents
the random Docker container ID from appearing as the node name.

Older tables without these columns remain readable.  Their identity fields stay
blank rather than being guessed; newly appended cases get the automatic values.

This also allows several batches with different comments or execution nodes to
live in one case directory:

```bash
# batch 1
allParametric --delete
# edit runComment/runTag in system/paramDict
# batch 2
allParametric --append
```

### Command-line options

```text
allParametric [caseDir] [options]       -h lists everything; short forms in brackets

Run modes        -b --backup (default)   -d --delete   -a --append
                 -T --tag T...
Look             -m --metadata   -l --status   -c --case NAME   -H --history [N]
Finish           -r --resume     -R --rerun C...
Edit cases       -D --delete-cases C...
Edit tags        -t --delete-tags T...  (results only; --unlist, --purge)
                 --renumber-tags T...   -S --start N   -M --merge-tags
Clean            -x --clean
Safety           -n --dry-run   -y --yes
Setup            -e --export   --completion   -V --version   -h --help
```

Memory aid: lower-case letters are the everyday commands (`m`etadata, `l`ist
status, `r`esume, `t`ags, `x` clean); capital letters act on named things
(`R`erun, `D`elete cases, `N`umber, `T`ag filter, `S`tart, `M`erge).  Short
flags can be bundled (`-yn`) and `--name=value` works.  A flag in the middle of
a list does not end it (`-t a -n b` deletes `a` and `b`).

Old names still work: `--rerun-unfinished`, `--suite-status`, `--run-info`,
`--tags`, `--renumber-cases`, `--remove-tag-dirs`.

Combinations are checked before anything runs: two commands together
(`-x -m`), a run mode with a command (`-a -x`), `-d` with `-a`, or a modifier the
command does not use (`-S` with `-x`, `-n` with `-m`) are rejected with a message.
`-N` with `-t` is the one allowed pair.  Section 13 has the full table.

### Inspect a case

For a case that is **running on another node** (distributed run), `-c` from the
main directory shows the details (node, started, elapsed, comment, parameters)
and the node's live log over ssh (last 20 lines, followed; Ctrl-C stops).  Without
a terminal it prints the last 20 lines.

```bash
allParametric --case h0R20v8
# or
allParametric -c h0R20v8
```

The case view prints the stored `runTag`, `runComment`, and `authorNote` when
they are available.  To print the metadata for the whole study without opening
a case, use:

```bash
allParametric -m
# or
allParametric --metadata
```

In a tagged suite this prints:

- the main `system/paramDict` details, including solver, study type, prefix,
  parameters, tag settings, distributed/container settings, and run metadata;
- the suite summary table;
- an **All tags** table listing every tag directory under `tags/`, including
  tags that are not listed in `tagCases`.  It shows `Listed` (yes/no), case
  counts, status, and the tag's `runTag`, `runComment`, and `authorNote`, with
  long details wrapped inside the table.

`-m` prints compact tables: a two-column settings block, one row per tag (cases,
done, fail, status, run tag, comment, note) and one row per **case group**.  Long
comments wrap inside their column instead of being cut.  Cases in a group share
the same tag, run tag, comment and note:

```text
  Cases   Tag    State    Run tag       Comment        Note
  ------- ------ -------- ------------- -------------- ----------
  c1-4    alpha  DONE 4   runtag-alpha  comment-alpha  note-alpha
  c5-6 *  beta   DONE 2   runtag-beta   first batch    note-beta
  * the case ran with metadata that differs from the tag's current paramDict
```

The comment of a case is the one it ran with (read from the archived case), so
a change of `runComment` in a tag's `paramDict` between batches is visible and
flagged.  The command is read-only: it takes no lock, touches no file and writes
no history entry.  The report stops after the **Case groups** section.  The same metadata block is printed at the end of
every suite run.  Missing tag directories or `system/paramDict` files are shown
in the table instead of aborting the report, so you can still inspect every tag
under `tags/`.  Use this view to decide which tags or cases to delete, clean,
merge, or renumber.

### Failed cases

If cases fail, the suite finishes the other cases, then writes the database of every
tag as usual: the failed cases are rows marked `FAILED` (with `reason` and
`exitCode`) in `paramTable.csv`, and the run exits with status 1.  Nothing is asked,
so automated runs never wait for input.  The workspace of a failed case is kept for
debugging.

Rerun exactly the failed cases afterwards:

```bash
allParametric -r -n      # the failed cases are listed with action "rerun"
allParametric -r -y
```

(`-s` / `--save-on-failure` of earlier versions is accepted and ignored: this is now
the only behaviour.)  A tag that still has `FAILED` rows is not merged into the main
tree (`-M`, `tagMerge`) until they are rerun.

At the end of a failed run, a footnote explains the common exit codes and points
to the per-case log.

### Clean generated data

```bash
allParametric --clean
# or
allParametric -x
allParametric -x -n        # first: what would go, per tag, with the number of finished cases
allParametric -x -T beta   # only the named tags
```

Without `-T` the whole study folder is cleaned: every tag folder under `tags/` that holds
results, including tags that are not in `tagCases` (the plan marks them).  With `-T` only the
named tags are touched.  The model in `paramTimings/` (history, curves, node ranking) is never
removed by `-x`.

`--clean` removes:

- `parametricWork/`
- `parametricLogs/`
- `parametricStatus/`
- `coreScalingLogs/`
- `calculationScript.backup`
- leftover `<prefix><number>.txt` files

It asks a simple arithmetic question before deleting:

- `parametricStudy/`
- `paramDatabase/`
- generated work, log, status, scaling folders, and temporary files

An empty or wrong answer cancels that part of the cleanup.  Use
`--clean --yes` for non-interactive cleanup.

In tagged mode, `--clean` asks for a cleanup scope:

```text
1) whole suite: remove all tag results and merged main results
2) individual tag: clean each selected tag and its merged main cases
```

Whole-suite cleanup removes `parametricStudy/`, `paramDatabase/`,
`parametricWork/`, `parametricLogs/`, `parametricStatus/`, and
`coreScalingLogs/` for every selected tag and for the merged main result tree.
It also removes `parametricSuite/` once no cases remain. Tag `system/`, `Mesh/`,
scripts, and other configuration files are kept.

`--clean --yes` uses whole-suite cleanup non-interactively. With `--tag` or
`--tags`, only the selected tags and their merged main cases are removed; other
tags remain and `parametricSuite/` is kept.

Both cleanup scopes print the main and per-tag `runTag`, `runComment`, and
`authorNote` before asking the safety question, so a destructive command shows
which study it is about to remove.  `--yes` skips the question.

`-l` (`--status`) reads the results on disk and works at any time; the
`parametricSuite/` index files it also uses are recreated by the next suite
run after a cleanup.  `-x -n` prints what a cleanup would remove.

This works for running and finished cases and shows:

- state, start/finish time, and elapsed time
- a `Show log? [Y/n]` prompt, defaulting to yes
- for running cases, the last 20 log lines followed live (`Ctrl-C` to stop)
- after the log ends or is interrupted with `Ctrl-C`, the case values and details
  are printed
- `paramDict` values from `caseMatrix.csv`
- resolved `calculationScript` values
- archive/work directory
- full log, summary log, worker log paths
- the last 20 log lines

### Rerun selected cases

`caseMatrix.csv` is the reliable input source for reruns:

```text
caseName,M,T
h0R20v8,49,0
h0R20v9,49,20
```

Rerun one or more cases from the base case:

```bash
cd /path/to/case
allParametric --rerun h0R20v8 h0R20v9
# or
allParametric -r h0R20v8 h0R20v9
```

The rerun:

- reads the original values from `caseMatrix.csv`
- runs only those cases, from the base case
- replaces `parametricStudy/<case>`
- updates that case's row in `paramTable.csv`
- leaves all other cases untouched

For existing studies without `caseMatrix.csv`, the engine tries to create it from
`paramTable.csv`. This works when every parameter name appears as a column in the
old table.

### Resume: finish only what is unfinished

After an interruption (Ctrl-C), a master crash, a node loss or failed cases:

```bash
cd /path/to/case

allParametric -r -n          # show the plan only (--resume --dry-run)
allParametric -r -y          # do it
allParametric -r -T coarse   # only one tag
```

A case is **complete** when its status is `DONE`, its archive exists (in the tag
or in the merged main tree) and its row exists in the tag or merged
`paramTable.csv`.  The plan table gives every other case one of three actions:

| Action | When | What happens |
|---|---|---|
| `rerun` | `FAILED`, stale `RUNNING`, `QUEUED`, no archive | restarted from the base case through the normal scheduler |
| `finalize` | `DONE` with an archive, only the tag database is missing | **not rerun**; the tag database is written |
| `blocked` | the case matrix is missing | skipped and reported; restore the matrix from a backup |

`finalize` is the common result when one case of a tag failed: the other cases of
the tag finished but the tag was never written.  Older versions reran them.

- The same case names and numbers are used; the parameter values come from the
  tag's `caseMatrix.csv` (so edit the matrix, not the `paramDict`, to change the
  values of a failed case).
- Old files of a case that is rerun (archive, workspace, status, logs) are
  removed first, so old and new results cannot mix.
- Every finished case is reported (`Completed tag/case ... on node`); the
  summary and `cases.csv` are rebuilt, and `tagMerge` runs if enabled.
- Cases that failed are `FAILED` rows in the already written tag database; a resume rewrites the rows of the cases it reruns.
- For a plain (untagged) study `-r` works too: it reruns the cases that lack a
  `DONE` row and finalizes the finished ones.
- Do **not** use `-d`, `-a` or `-x` to recover: `-d` deletes the results, `-a`
  creates new numbers, `-x` removes the state.
- If the master was killed (not stopped with Ctrl-C), stop orphaned worker
  processes/containers before resuming.
- Reruns always start from time `0`.  OpenFOAM's `latestTime` restart remains a
  manual procedure.

### Stopping a run and recovering files from the nodes

`Ctrl-C` (or `SIGTERM`) ends the run with exit status `130` and:

1. stops the local workers and, on every node, the jobs (containers for
   `workerRuntime container`);
2. **copies the partial files of every running case back to the master**, into
   `tags/<tag>/parametricWork/<case>/` (time directories, `processor*`, logs) and
   the logs into `tags/<tag>/parametricLogs/`, the same place a locally stopped
   case leaves its files; a case that finished a moment earlier is pulled
   normally;
3. only then removes the work areas on the nodes;
4. marks the stopped cases `FAILED` with the reason
   `interrupted by user; partial files in tags/<tag>/parametricWork/<case>`;
5. writes a history entry (finished, stopped, never started, recovered paths).

Press Ctrl-C again to skip a slow recovery.  Failed (not stopped) remote cases
are archived on the master too, so their output can be inspected exactly as for a
local failure.  Continue with `allParametric -r`.

---

## 8. Console UI module

`core/ui.sh` provides consistent console formatting:

| Helper | Purpose |
|---|---|
| `ui_banner` | Title banner with optional subtitle |
| `ui_section` | Section heading with rule |
| `ui_info` | Informational message |
| `ui_ok` | Success message |
| `ui_warn` | Warning message |
| `ui_error` | Failure message |
| `ui_kv` | Aligned key/value line |
| `ui_case` | Aligned case-matrix line |
| `ui_fit` | Truncate text to a column width |
| `ui_debug` | Debug message, only when `DEBUG=1` |

Colours are enabled only for interactive terminals and can be disabled with:

```bash
NO_COLOR=1 ./allParametric testCase/openfoam
```

The rule width is detected from the terminal and can be overridden with:

```bash
UI_WIDTH=100 ./allParametric testCase/openfoam
```

---

## 9. Case status dashboard

Every case has a status file:

```text
parametricStatus/<caseName>.status
```

The file contains:

```text
state=QUEUED|RUNNING|DONE|FAILED
start=<epoch>
end=<epoch>
elapsed=<seconds>
rc=<exit code>
reason=<failure reason>
node=<scheduler node>
```

A status snapshot is written to:

```text
parametricStatus/dashboard.txt
```

It is written once at the end of the study as plain text without ANSI colour
codes, then appended to `paramDatabase/status.txt` and the temporary status
directory is removed.  Existing entries are kept, so the file accumulates the
history of runs; each new snapshot is preceded by a separator and an appended
timestamp.  The file starts with a settings summary from
`system/paramDict`, including `continueFromPrevious`, solver, study type, case
prefix, parameters, cores, execution mode, and `logTimeZone`.  Wall-clock log
times default to `Asia/Kolkata` (IST) and can be changed with `logTimeZone` in
`paramDict` or `LOG_TIMEZONE` in the environment.

The final table shows parameters, cores per case, state, and elapsed time:

```text
  Case           Parameters   State     Elapsed   Finished
  ----------------------------------------------------------------
  c0R6v1         M=10 T=30    DONE      00:00:49  05:32:29
  c0R6v2         M=20 T=100   DONE      00:01:03  05:32:43
  c0R6v3         M=30 T=3     SKIPPED   --        --
  ----------------------------------------------------------------
  Summary        Done: 2   Running: 0   Failed: 0
                 Queued: 0   Skipped: 1
  Total elapsed  00:01:52
```

There is no live percentage, progress bar, or ETA.  A case prints
an update when each case completes, including the wall-clock end time, the
currently running cases, and the queued cases:

```text
[ OK ] Completed h0R19v1 at 2026-11-13 12:34:56  (00:05:32)
  Running              h0R19v2
  Queue                h0R19v3, h0R19v4
```

The same update is appended to `parametricLogs/run.log` and preserved as
`paramDatabase/run.log`.  Failed cases also record the failing step, for example
`reconstruct (rc=1)`.

The final summary adds:

- passed / failed counts;
- wall time;
- aggregate case time;
- core utilization percentage;
- fastest and slowest cases.

After completion, the final board is preserved as:

```text
paramDatabase/status.txt
```

Each run appends its snapshot instead of replacing the file, so earlier run
status boards remain available.  `allParametric --case` reads the latest
snapshot for a case.

## 10. Reproducing the changes

### 10.1 Restore a clean test case

```bash
cd "$FOAM_SRC/solutionMonitoring/parametricStudy/testCase/openfoam"

rm -rf constant/fluid \
       parametricStudy paramDatabase \
       parametricLogs parametricStatus parametricWork \
       coreScalingLogs parametricSuite \
       \[backup*\]* \
       c0R6v*.txt calculationScript.backup

rm -rf tags/*/parametricStudy tags/*/paramDatabase \
       tags/*/parametricLogs tags/*/parametricStatus \
       tags/*/parametricWork tags/*/coreScalingLogs \
       tags/*/\[backup*\]*

git checkout -- 0/alphat 0/p Mesh/c0R6_OF.msh
```

### 10.2 Verify syntax

```bash
cd "$FOAM_SRC/solutionMonitoring/parametricStudy"

for f in allParametric copyToNodes testMultiNode core/*.sh \
         testCase/openfoam/Allrun testCase/openfoam/AllrunSimple \
         testCase/openfoam/tags/*/Allrun testCase/openfoam/tags/*/AllrunSimple \
         testCase/container/Allrun testCase/container/AllrunSimple \
         testCase/container/preProcessing testCase/container/updateRunScript; do
    bash -n "$f" || echo "FAIL $f"
done

cd "$FOAM_SRC/solutionMonitoring"
git diff --check -- parametricStudy
```

### 10.3 Tagged suite smoke test

`testCase/openfoam` has `tag true`, so it runs the `coarse` and `fine` examples.
The `--delete` commands below ask the deletion safety question; add `--yes` when
running them non-interactively.

```bash
rm -rf /tmp/opencode/testCase-run
cp -a "$FOAM_SRC/solutionMonitoring/parametricStudy/testCase/openfoam" /tmp/opencode/testCase-run

cd "$FOAM_SRC/solutionMonitoring/parametricStudy"
./allParametric /tmp/opencode/testCase-run --delete
```

Check the per-tag databases and suite summary:

```bash
cat /tmp/opencode/testCase-run/parametricSuite/summary.csv
cat /tmp/opencode/testCase-run/parametricSuite/cases.csv
cat /tmp/opencode/testCase-run/tags/coarse/paramDatabase/paramTable.csv
cat /tmp/opencode/testCase-run/tags/fine/paramDatabase/paramTable.csv
```

Test the merge, status, and cleanup paths:

```bash
./allParametric /tmp/opencode/testCase-run --merge-tags
cat /tmp/opencode/testCase-run/paramDatabase/paramTable.csv
./allParametric /tmp/opencode/testCase-run --status
./allParametric /tmp/opencode/testCase-run --clean --yes
```

After cleanup, the tag configuration remains, while the generated result
folders and `parametricSuite/` are removed.

### 10.4 Single-study smoke test

Use one tag directory as a normal, non-tagged case:

```bash
rm -rf /tmp/opencode/single-run
cp -a "$FOAM_SRC/solutionMonitoring/parametricStudy/testCase/openfoam/tags/coarse" \
      /tmp/opencode/single-run

cd "$FOAM_SRC/solutionMonitoring/parametricStudy"
./allParametric /tmp/opencode/single-run --delete
cat /tmp/opencode/single-run/paramDatabase/paramTable.csv
```

This database has the same columns, with every row tagged `untagged`.

### 10.5 Distributed local smoke test

This tests the node scheduler without needing SSH.  Use two local nodes with one
slot each:

```bash
cp -a "$FOAM_SRC/solutionMonitoring/parametricStudy/testCase/openfoam" \
      /tmp/opencode/distributed-run

cat > /tmp/opencode/distributed-run/system/nodes.conf <<'EOF'
localA local 0 1 auto
localB local 1 1 auto
EOF

# Set distributed true and tagMerge true in system/paramDict, and use
# processors 1 in the main and tag paramDict files.

cd "$FOAM_SRC/solutionMonitoring/parametricStudy"
./allParametric /tmp/opencode/distributed-run --delete
cat /tmp/opencode/distributed-run/parametricSuite/cases.csv
cat /tmp/opencode/distributed-run/paramDatabase/paramTable.csv
```

Expect the cases to alternate between `localA` and `localB` in the `Node`
column.  For a real cluster test, replace the local entries with passwordless
SSH aliases:

```text
master local 0 auto auto
node1 ssh 1 auto auto
node2 ssh 2 auto auto
node3 ssh 3 auto auto
```

Then run:

```bash
./copyToNodes /tmp/opencode/distributed-run
./allParametric /tmp/opencode/distributed-run --delete
```

### 10.6 Container example smoke test

Run inside `daFoamContainer` from the engine copy under the mounted DAFoam
source:

```bash
cd /home/dafoamuser/mount/parametricStudy
./allParametric testCase/container --delete
```

This example uses the reduced `h0R20` DAFoam case with a 20 × 40 mesh and
`nContinuation = 5`.  It runs six T cases inside the local container and merges
them into `testCase/container/paramDatabase/`.

The first run compiles the mounted DAFoam source because
`containerAllmakeLocal true` and `containerAllmake true` are set.  This can take
a couple of minutes.

To add a remote container worker, edit:

```text
testCase/container/system/nodes.conf
```

and uncomment the `taylor ...` line.  The remote host must have Docker, the
`dafoam-stable:v6` image, the shared group, and passwordless SSH.


---

## 11. Notes

- Local scheduling uses `availableCores` as the core budget.  Distributed
  scheduling uses the per-node `cores`/`nproc` values in `system/nodes.conf`
  and `maxConcurrentCases` as the global cap.
- Distributed nodes are filled by rank priority.  The master is normally rank 0;
  lower rank numbers are used first.
- Distributed mode requires passwordless SSH and either `rsync` or `tar`.
  The reusable tag bases and detached workers are described under
  [Distributed execution](#distributed-execution); the full setup and
  troubleshooting guide is
  [section 12](#12-distributed-and-container-troubleshooting).
- `availableCores` is the local rank budget.  Set an explicit value, or use
  `auto` to detect physical cores (clamped by affinity/quota).  `auto` also
  works in standalone and `--rerun`/`--rerun-unfinished` runs, not only in
  tagged suites.
- `processors` is the number of MPI ranks per case and may differ per tag.
  The largest tag value must fit `availableCores` (local) or at least one node
  (distributed).
- If `maxConcurrentCases` is `auto`, the scheduler uses as many cases as the
  core budget allows.
- For OpenMPI, concurrent cases use:

  ```bash
  OMPI_MCA_hwloc_base_binding_policy=none
  ```

  so that MPI ranks can be distributed over all available cores.  Other MPI
  implementations ignore this variable.
- Old results are never deleted implicitly in `--backup` mode.  They are moved to
  `[backupN]paramDatabase` and `[backupN]parametricStudy`.
- `--delete` now asks whether to delete those `[backup*]` result folders too.
  The default answer is `Y`.
- `--append` continues the case numbering from the highest existing
  `<prefix><number>` directory, including cases already merged into the main
  result tree.
- `reconstructPar` is skipped when the solver has not written any non-zero time
  directory, avoiding a false “No times selected” failure.
- Scientific-notation time directories such as `1e-4` are archived correctly.
- Tag `paramDict` files must not contain `tag` or `tagCases`, and all selected
  tags must use the same `prefix`.  `processors` may differ per tag.
- `tagMerge` is incremental.  It replaces a main row only when the same case was
  rerun in its tag; otherwise it appends new cases.
- A merge never deletes tag results if a tag still has unfinished or failed
  cases.  The failed work directory is kept for debugging.
- `--case`, `--rerun`, and `--delete-cases` resolve cases from the main result
  tree after a merge, so the tag result folders do not need to be kept.
- `--clean --yes` removes merged main results and all tag results.  Add
  `--tag <name>` to clean only one tag and its main rows.
- `--status` reads the results on disk; `parametricSuite/` is removed by cleanup
  only when no cases remain and is recreated by the next suite run.

---

## 12. Distributed and container troubleshooting

This is the runbook for running one case on several machines.  It covers the
SSH chain, the `daFoamContainer` wrapper, host environment scripts, worker
containers, temporary directories, and the errors that actually happen in
practice.

The examples use the lab layout:

```text
master host / master container : taylor
slaves                         : pascal, navier, node1 ... node5
DAFoam source                  : $HOME/AM24D038/DAFoam
container user                 : dafoamuser
shared group                   : daFoamReadWrite
image                          : dafoam-stable:v6
```

Replace the names with your own.  Every command below can be copied as-is.

If you are setting up a new machine, follow sections 12.3 → 12.4 → 12.5 → 12.6
in order, then use the checklist in 12.12.

### 12.1 How the pieces fit

```text
master host (taylor)
  └── daFoamContainer (master container)
        ├── runs allParametric
        ├── owns the queue, numbering, databases, and merge
        ├── SSHes to each slave host
        └── starts one daFoam container per slave host

slave host (pascal)
  └── daFoam container (worker)
        └── runs one case from the mounted DAFoam source
```

What each machine needs:

| Machine | Needs |
|---|---|
| master host | `ssh`, `ssh-keygen`, `ssh-copy-id` (optional), `tar` or `rsync`, network access to slaves |
| master container | `ssh`, SSH config/key/known_hosts installed in `/home/dafoamuser/.ssh`, `tar` or `rsync`, network access |
| slave host | `sshd`, Docker, the `dafoam-stable:v6` image, the DAFoam source, group `daFoamReadWrite`, Docker permission for the SSH user |
| worker container | `containerEnvScript` (`loadDAFoam.sh`), the solver built by `./Allmake`, the mounted source |

Rules that prevent most problems:

- Only the **master container** needs SSH keys.  Worker containers never SSH
  back to the master.
- SSH always logs in as the **host user** in `~/.ssh/config` (`user`,
  `taylor`, `navier`, ...).  It never logs in as `dafoamuser`.
- Worker containers always run as `dafoamuser` (UID 1002 inside the image).
  This UID mismatch is the source of most permission problems.
- The master must keep the authoritative copy of the case.  Slaves only get
  copies under their temp root.
- One master per case directory at a time.  The suite lock (`flock`) enforces
  this per case directory, not across machines.

### 12.2 The node list

Path: `system/nodes.conf`, or the value of `nodesFile` in `system/paramDict`.

Format:

```text
name transport rank cores tempRoot [envScript]
```

| Field | Values | Meaning |
|---|---|---|
| `name` | host alias | Must resolve through `~/.ssh/config` on the master.  `local` is special: it is the machine running `allParametric`. |
| `transport` | `local` or `ssh` | `local` runs in the master container; `ssh` runs through SSH. |
| `rank` | integer | Priority.  Lower rank is filled first.  The master is normally rank 0. |
| `cores` | integer or `auto` | CPU budget.  `auto` detects physical cores (`lscpu` unique socket/core pairs), clamped by affinity and cgroup quota. |
| `tempRoot` | `auto` or absolute path | Work directory.  See the resolution table below. |
| `envScript` | absolute path or `none` | Script sourced before a host worker starts.  Optional. |

`tempRoot` resolution:

| Node | Runtime | `auto` becomes |
|---|---|---|
| `local` | any | `<caseDir>/parametricSuite/jobs` (local work always lives here) |
| `ssh` | `openfoam` | `<slave $HOME>/.parametricStudy` |
| `ssh` | `container` | `<containerSource>/parametricStudy/.parametricWork` |

`containerSource auto` becomes `<slave $HOME>/AM24D038/DAFoam`.

Example: local OpenFOAM only.

```text
local local 0 auto auto
```

Example: host OpenFOAM workers (no containers).

```text
local  local 0 auto auto
taylor ssh   1 auto auto /home/taylor/.parametricStudy.env
pascal ssh   2 auto auto /home/user/.parametricStudy.env
```

Example: container workers (the `testCase/container` example).

```text
local  local 0 auto auto
pascal ssh   1 auto auto                    none
navier ssh   2 auto /home/navier/AM24D038/DAFoam/.parametricWork none
```

Rules:

- `local` appears at most once.  It is normally rank 0.  If it is omitted,
  every case runs on an SSH node.
- Names must be unique and must not contain spaces.
- For `workerRuntime container`, an explicit `tempRoot` must be inside
  `containerSource`; otherwise the run stops with
  `tempRoot must be inside containerSource`.
- For `workerRuntime openfoam`, `tempRoot` can be any absolute path.
- `tempRoot` is ignored for `local`; local jobs always run under the case
  directory and are removed with `parametricSuite`.
- `envScript` is used by workers that run directly in a shell (the `local`
  node and `workerRuntime openfoam` SSH nodes).  Container workers use
  `containerEnvScript` instead.  For a `local` node the script must exist in
  the environment where the master runs, including inside the master container.
- `cores` is a CPU budget, not MPI ranks.  Ranks per case come from
  `processors` in each tag's `paramDict`.
- The safe rank budget is `floor(cores * utilizationTarget)`; a single case may
  still use up to `cores` ranks.
- Optional tag placement uses `system/tagNodes.conf` (positional, one line per
  `tagCases` entry, node names only).  See
  [Tag affinity](#tag-affinity).

Copy the engine and node list to the slaves when you change only the engine:

```bash
cd /path/to/case
./copyToNodes --yes
```

`copyToNodes` reads `system/nodes.conf` from the current case directory.  It
needs `rsync` on the master.  A normal suite run re-syncs the engine and tag
bases itself, so `copyToNodes` is only needed to pre-stage nodes or to pre-build
the solver.

### 12.3 Passwordless SSH from the master host

This is the first link in the chain:

```text
master host ──ssh──> slave host
```

Do this on the **master host** (taylor), as the user that starts
`daFoamContainer`.  Do not do it inside a container.

#### 12.3.1 Create the key

Check what exists first:

```bash
ls -l ~/.ssh
```

If there is no key, create one without a passphrase (required for
non-interactive `ssh -o BatchMode=yes`):

```bash
ssh-keygen -t ed25519 -a 100 \
    -C "$(id -un)@$(hostname -s)" \
    -f "$HOME/.ssh/id_ed25519"
```

Press Enter twice for an empty passphrase.

Correct permissions:

```bash
chmod 700 ~/.ssh
chmod 600 ~/.ssh/id_ed25519
chmod 644 ~/.ssh/id_ed25519.pub
chmod 600 ~/.ssh/config
chmod 600 ~/.ssh/known_hosts 2>/dev/null || true
```

A key with a passphrase works for interactive use but **not** for the engine.
If you must use a passphrase, load the key into an agent before starting the
suite (`ssh-add ~/.ssh/id_ed25519`), and note that the container does not share
your host agent by default.

#### 12.3.2 Host aliases in `~/.ssh/config`

Use one block per slave.  The alias is what goes into `nodes.conf`.

```text
Host pascal
    HostName 10.21.155.232
    User user
    Port 22
    IdentityFile ~/.ssh/id_ed25519
    IdentitiesOnly yes
    StrictHostKeyChecking accept-new

Host navier
    HostName 10.21.153.51
    User navier
    Port 22
    IdentityFile ~/.ssh/id_ed25519
    IdentitiesOnly yes
    StrictHostKeyChecking accept-new

Host node1
    HostName 10.24.6.188
    User user
    Port 22
    IdentityFile ~/.ssh/id_ed25519
    IdentitiesOnly yes
    StrictHostKeyChecking accept-new
```

Notes:

- `HostName` can be an IP.  Using an IP avoids DNS problems inside containers.
- `User` is the Linux account on the slave, not `dafoamuser`.
- `IdentitiesOnly yes` prevents SSH from offering the wrong keys first.
- `StrictHostKeyChecking accept-new` accepts a new host key once and then keeps
  it in `known_hosts`.
- If `~/.ssh/config` is missing, create it and `chmod 600`.

Confirm what SSH actually resolves:

```bash
ssh -G pascal | grep -E '^(hostname|user|port|identityfile) '
```

Expected:

```text
user user
hostname 10.21.155.232
port 22
identityfile ~/.ssh/id_ed25519
```

#### 12.3.3 Install the key with ssh-copy-id

Normal case:

```bash
ssh-copy-id -i ~/.ssh/id_ed25519.pub pascal
```

It asks for the slave password once, then appends the public key to
`~/.ssh/authorized_keys` on the slave.

Non-standard port or user:

```bash
ssh-copy-id -i ~/.ssh/id_ed25519.pub -p 2222 user@10.21.155.232
```

If `ssh-copy-id` is not installed, use the manual fallback in 12.3.6.

#### 12.3.4 Verify the key

The engine always uses batch mode (no prompts).  Test the same way:

```bash
ssh -o BatchMode=yes -o ConnectTimeout=10 pascal \
    'hostname; id -un; nproc; echo HOME=$HOME'
```

Expected:

```text
pascal
user
32
HOME=/home/user
```

If this prints without asking for a password, the host link works.

Also check every node at once:

```bash
for n in pascal navier node1 node2 node3 node4; do
    printf '%-8s ' "$n"
    ssh -o BatchMode=yes -o ConnectTimeout=8 "$n" \
        'printf "%s %s %s\n" "$(hostname)" "$(id -un)" "$(nproc)"' \
        2>&1 | head -1
done
```

Expected one line per node.  Any `Permission denied` or `Could not resolve`
line is the node that will fail the suite.

#### 12.3.5 When SSH still asks for a password

First decide which link is broken:

```text
ssh from the master host
   ├── fails  -> host key or network      -> this section (12.3)
   └── works
        └── ssh from the master container
               ├── fails  -> .ssh-dafoam / wrapper -> section 12.4
               └── works  -> environment or case   -> sections 12.5, 12.6
```

Work from the master to the slave.  First see which stage fails:

```bash
ssh -vvv -o BatchMode=yes pascal true 2>&1 | \
    grep -E 'Connecting|Offering|Server accepts|Authentications|Permission|denied'
```

Typical outputs:

| Output | Meaning |
|---|---|
| `Offering public key: ... id_ed25519` then `Server accepts key` then `Authentication succeeded` | Key is working |
| `Offering public key` then `Authentications that can continue: password` | The slave rejected the key |
| `no such identity` | `IdentityFile` path is wrong |
| `Could not resolve hostname` | `HostName`/DNS problem |
| `Connection timed out` / `Connection refused` | Network, firewall, or wrong port |
| `Permission denied (publickey,password)` and still asks for password | Key not authorized, or sshd rejects the file/permissions |

Now check the slave side.  On the slave:

```bash
ls -ld ~ ~/.ssh ~/.ssh/authorized_keys
namei -l ~/.ssh/authorized_keys
```

Correct modes:

| Path | Mode | Notes |
|---|---|---|
| `~` | `755` or `750` | Must not be group/world writable |
| `~/.ssh` | `700` | Owned by the login user |
| `~/.ssh/authorized_keys` | `600` | Owned by the login user |

Fix them:

```bash
chmod 700 ~/.ssh
chmod 600 ~/.ssh/authorized_keys
chmod go-w ~
```

Confirm the key that the master offers is actually in the file.  On the master:

```bash
ssh-keygen -lf ~/.ssh/id_ed25519.pub
```

On the slave:

```bash
while read -r line; do echo "$line" | ssh-keygen -lf -; done < ~/.ssh/authorized_keys
```

The fingerprints must match.

Causes and fixes:

| Symptom | Cause | Fix |
|---|---|---|
| Key is in `authorized_keys` but rejected | `~/.ssh` or `authorized_keys` writable by group/other | `chmod 700 ~/.ssh`, `chmod 600 ~/.ssh/authorized_keys` |
| Key is in `authorized_keys` but rejected | Home directory is group/world writable | `chmod go-w ~` on the slave |
| Key is in `authorized_keys` but rejected | Wrong user in `~/.ssh/config` (key is in another user's home) | Set `User` correctly, or copy the key to that user |
| `Permission denied (publickey)` | `PubkeyAuthentication no` on the slave | Set `PubkeyAuthentication yes` in `/etc/ssh/sshd_config`, then `sudo systemctl restart ssh` |
| `Permission denied` | `AllowUsers`, `DenyUsers`, `AllowGroups`, or `DenyGroups` blocks the user | Check `sshd_config` and `sshd -T` |
| `Permission denied` | Non-default `AuthorizedKeysFile` | Check `sudo sshd -T \| grep authorizedkeysfile` |
| `Permission denied` | Key comment/line broken by a Windows newline | `sed -i 's/\r$//' ~/.ssh/authorized_keys` |
| Asks for a passphrase | Key has a passphrase and no agent | Create a passphrase-less key for the engine, or use `ssh-agent`/`ssh-add` |
| Key rejected only for `ed25519` | Very old sshd without Ed25519 | Use an RSA key: `ssh-keygen -t rsa -b 4096` |
| Works for `root` but not your user | Key installed in the wrong home | Install it as the login user, not with `sudo` |
| Works on the host but not in the container | Container has no user key | Do section 12.4 (`.ssh-dafoam`) |

Read the slave log while reproducing the failure:

```bash
sudo tail -n 50 /var/log/auth.log     # Debian/Ubuntu
sudo journalctl -u ssh -n 50          # systemd
```

Useful sshd checks on the slave:

```bash
sudo sshd -T | grep -Ei 'pubkeyauth|authorizedkeysfile|allowusers|allowgroups|passwordauth|port'
```

Test the network path:

```bash
nc -vz 10.21.155.232 22
```

If SELinux is enforcing on the slave, restore the context:

```bash
restorecon -Rv ~/.ssh
```

#### 12.3.6 Manual `authorized_keys` fallback

If `ssh-copy-id` is unavailable or fails, do it by hand.

On the master, print the public key:

```bash
cat ~/.ssh/id_ed25519.pub
```

On the slave, as the login user:

```bash
mkdir -p ~/.ssh
chmod 700 ~/.ssh
echo 'ssh-ed25519 AAAA...your-key... user@master' >> ~/.ssh/authorized_keys
chmod 600 ~/.ssh/authorized_keys
```

Do not use `sudo` unless the login user is `root`.

Then verify from the master again:

```bash
ssh -o BatchMode=yes -o ConnectTimeout=10 pascal 'hostname; id -un'
```

### 12.4 SSH from inside the master container

This is the second link in the chain:

```text
master host ──docker──> master container ──ssh──> slave host
```

The container works only because the host key and config are copied into it.
The engine itself does nothing special; the `daFoamContainer` wrapper must do
it.

#### 12.4.1 Why not mount the host `~/.ssh`

The host user (for example UID 1000) and the container user (`dafoamuser`,
UID 1002) are different.  SSH refuses files whose owner does not match:

```text
Bad owner or permissions on /home/dafoamuser/.ssh/config
```

Read-only bind mounts do not help: the owner is still the host UID.  Mounting
is also risky because the container could rewrite host keys if it were
writable.

Use a **copy** through a group-readable staging directory instead.

#### 12.4.2 Stage the credentials

On the master host:

```bash
mkdir -p "$HOME/.ssh-dafoam"

cp "$HOME/.ssh/config"       "$HOME/.ssh-dafoam/" 2>/dev/null || true
cp "$HOME/.ssh/known_hosts"  "$HOME/.ssh-dafoam/" 2>/dev/null || true
cp "$HOME/.ssh/id_ed25519"   "$HOME/.ssh-dafoam/"
cp "$HOME/.ssh/id_ed25519.pub" "$HOME/.ssh-dafoam/"

chgrp -R daFoamReadWrite "$HOME/.ssh-dafoam"
chmod 750 "$HOME/.ssh-dafoam"
chmod 640 "$HOME/.ssh-dafoam"/*
chmod 644 "$HOME/.ssh-dafoam/id_ed25519.pub"
```

Expected:

```text
drwxr-x---  taylor daFoamReadWrite  .ssh-dafoam
-rw-r-----  taylor daFoamReadWrite  config
-rw-r-----  taylor daFoamReadWrite  id_ed25519
-rw-r--r--  taylor daFoamReadWrite  id_ed25519.pub
-rw-r-----  taylor daFoamReadWrite  known_hosts
```

The group is required because the container user is added to it with
`--group-add`.  The directory is not world-readable.

Every time you change `~/.ssh/config`, add a node, or learn a new host key,
repeat the copy and **restart the container** (12.4.4).  The cache is read
when `daFoamContainer` starts.

#### 12.4.3 The `daFoamContainer` wrapper template

The wrapper lives at:

```text
$HOME/AM24D038/DAFoam/fixPermissions/dafoam.bashrc
```

and is normally sourced from `~/.bashrc`.

The parts that matter for distributed runs:

1. resolve the image, source, and shared group
2. mount the source at `/home/dafoamuser/mount`
3. mount `~/.ssh-dafoam` read-only at `/home/dafoamuser/.ssh-host`
4. copy that directory to `/home/dafoamuser/.ssh` at startup and fix modes
5. pass `PARAMETRIC_HOST_USER`, `PARAMETRIC_HOST_IP`, and
   `PARAMETRIC_HOST_NODE` so results record the host, not the container

Minimal working skeleton (adapt the paths and keep any permission/version
checks you already have):

```bash
daFoamContainer()
{
    local image="${DAFOAM_IMAGE:-dafoam-stable:v6}"
    local src="${DAFOAM_SRC:-$HOME/AM24D038/DAFoam}"
    local group="${DAFOAM_GROUP:-daFoamReadWrite}"
    local gid hostUser hostNode hostIp
    local sshCache="$HOME/.ssh-dafoam"
    local -a sshMount=()

    gid=$(getent group "$group" 2>/dev/null | cut -d: -f3)
    if [ -z "$gid" ]; then
        echo "ERROR: group '$group' does not exist" >&2
        return 1
    fi
    if [ ! -d "$src" ]; then
        echo "ERROR: DAFoam source not found: $src" >&2
        return 1
    fi

    hostUser=${DAFOAM_HOST_USER:-$(id -un)}
    hostNode=${DAFOAM_HOST_NODE:-$(hostname -s 2>/dev/null || hostname)}
    hostIp=${DAFOAM_HOST_IP:-$(hostname -I 2>/dev/null | awk '{print $1}')}

    # Stage SSH files so the container user can read them.
    if [ -f "$HOME/.ssh/id_ed25519" ]; then
        mkdir -p "$sshCache"
        cp -f "$HOME/.ssh/id_ed25519"     "$sshCache/" 2>/dev/null || true
        cp -f "$HOME/.ssh/id_ed25519.pub" "$sshCache/" 2>/dev/null || true
        cp -f "$HOME/.ssh/config"         "$sshCache/" 2>/dev/null || true
        cp -f "$HOME/.ssh/known_hosts"    "$sshCache/" 2>/dev/null || true
        chgrp -R "$gid" "$sshCache" 2>/dev/null || true
        chmod 750 "$sshCache"       2>/dev/null || true
        chmod 640 "$sshCache"/*     2>/dev/null || true
        chmod 644 "$sshCache"/*.pub 2>/dev/null || true
        sshMount=(
            --mount "type=bind,src=${sshCache},target=/home/dafoamuser/.ssh-host,readonly"
        )
    fi

    docker run \
        -it --rm \
        -e PARAMETRIC_HOST_USER="$hostUser" \
        -e PARAMETRIC_HOST_IP="$hostIp" \
        -e PARAMETRIC_HOST_NODE="$hostNode" \
        --group-add "$gid" \
        -u dafoamuser \
        --mount "type=bind,src=${src},target=/home/dafoamuser/mount" \
        "${sshMount[@]}" \
        -w /home/dafoamuser/mount \
        "$image" bash -c '
            if [ -d /home/dafoamuser/.ssh-host ]; then
                mkdir -p /home/dafoamuser/.ssh
                cp -a /home/dafoamuser/.ssh-host/. /home/dafoamuser/.ssh/
                chmod 700 /home/dafoamuser/.ssh
                chmod 600 /home/dafoamuser/.ssh/config \
                          /home/dafoamuser/.ssh/id_ed25519 \
                          /home/dafoamuser/.ssh/known_hosts 2>/dev/null || true
                chmod 644 /home/dafoamuser/.ssh/id_ed25519.pub 2>/dev/null || true
            fi
            exec bash
        '
}
```

What each part does:

| Part | Why |
|---|---|
| `--group-add "$gid"` | Lets `dafoamuser` read the group-owned staging files and write the shared source |
| `-u dafoamuser` | Matches the image's working user; avoids root-owned results |
| source bind mount | The engine and cases must live under `/home/dafoamuser/mount` |
| `ssh-host` bind mount | Read-only copy; the container cannot damage host keys |
| `cp -a .../.ssh-host/. ~/.ssh/` | Copies into a UID-1002-owned directory, fixing the owner problem |
| `chmod 700/600/644` | SSH refuses overly open files |
| `PARAMETRIC_HOST_NODE` | Makes the database and console show `taylor`, not the random container hostname |

Do **not** add `-v "$HOME/.ssh":...` directly.  Do not make the container run as
root.

#### 12.4.4 Reload and restart

Editing `dafoam.bashrc` does **not** change a container that is already
running.  The mount and copy happen only at container startup.

```bash
exit                       # leave the old container

source ~/.bashrc           # or: source ~/AM24D038/DAFoam/fixPermissions/dafoam.bashrc
declare -f daFoamContainer | grep -n 'ssh-host'   # must print the mount lines

daFoamContainer            # new container with the credentials
```

If `declare -f` prints nothing, the patched function is not loaded: check which
file `~/.bashrc` sources.

#### 12.4.5 Verify inside the container

Inside the new container:

```bash
ls -la /home/dafoamuser/.ssh-host
ls -la /home/dafoamuser/.ssh
cat /home/dafoamuser/.ssh/config
```

Then test the exact non-interactive path:

```bash
ssh -o BatchMode=yes -o ConnectTimeout=10 pascal \
    'hostname; id -un; nproc'
```

Expected:

```text
pascal
user
32
```

Test every node from the container:

```bash
for n in pascal navier node1 node2 node3 node4; do
    printf '%-8s ' "$n"
    ssh -o BatchMode=yes -o ConnectTimeout=8 "$n" \
        'printf "%s %s %s\n" "$(hostname)" "$(id -un)" "$(nproc)"' \
        2>&1 | head -1
done
```

Also confirm that the engine sees the host identity:

```bash
env | grep PARAMETRIC_HOST_
```

Expected:

```text
PARAMETRIC_HOST_USER=taylor
PARAMETRIC_HOST_IP=10.21.153.233
PARAMETRIC_HOST_NODE=taylor
```

#### 12.4.6 Common container SSH errors

| Error inside the container | Cause | Fix |
|---|---|---|
| `Could not resolve hostname pascal` | `~/.ssh/config` was not copied into the container, or `HostName` is a DNS name that does not resolve | Check `ls ~/.ssh/config` and `cat ~/.ssh/config`; use an IP in `HostName` |
| `Permission denied (publickey,password)` | The container has no private key, or a different key than the host | Stage `.ssh-dafoam`; restart the container; compare fingerprints |
| `Bad owner or permissions on /home/dafoamuser/.ssh/config` | Files are host-owned (UID 1000), or modes are too open | Do not mount host `~/.ssh`; use the copy + `chmod 700/600` in the wrapper |
| `/home/dafoamuser/.ssh-host: No such file or directory` | Container started before the wrapper was patched | Exit, `source ~/.bashrc`, restart `daFoamContainer` |
| `Host key verification failed` | New slave not in `known_hosts`, but strict checking is on | On the host: `ssh pascal true` once, re-copy `.ssh-dafoam`, restart |
| `Connection timed out` / `Network is unreachable` | Container has no route to the slave LAN, or DNS fails | Check `ip route` and `getent hosts pascal` inside the container; use an IP in `HostName` |
| `ssh: command not found` | Image has no SSH client | Use an image with OpenSSH, or install it |
| Works on the host, fails in the container after adding a node | `.ssh-dafoam` still has the old config | Re-copy and restart |

Quick check of the chain:

```bash
# on the master host
ssh -o BatchMode=yes pascal 'hostname'

# in the master container
ssh -o BatchMode=yes pascal 'hostname'
```

If the first works and the second does not, the problem is the wrapper, not the
network or the slave.

#### 12.4.7 Add a new slave

On the master host:

1. Add the `Host` block to `~/.ssh/config`.
2. Install the key: `ssh-copy-id -i ~/.ssh/id_ed25519.pub newnode`.
3. Test from the host: `ssh -o BatchMode=yes newnode 'hostname; id -un; nproc'`.
4. Re-stage and restart the container:

```bash
cp ~/.ssh/config ~/.ssh/known_hosts ~/.ssh-dafoam/
chgrp -R daFoamReadWrite ~/.ssh-dafoam
chmod 640 ~/.ssh-dafoam/*
chmod 644 ~/.ssh-dafoam/*.pub
# exit and start a new daFoamContainer
```

5. Test from inside the container.
6. Add the node to `system/nodes.conf`.
7. Run `./testMultiNode --nodes-file ...` (12.12).

### 12.5 Environment scripts for host workers

#### 12.5.1 Why an env script is required

The engine starts host workers with a non-interactive command:

```bash
ssh node1 'cd <jobDir>; . <envScript>; ... allParametric <case>'
```

A non-interactive shell does **not** read `~/.bashrc` in the way you expect.
Most distributions start `~/.bashrc` with:

```bash
case $- in
    *i*) ;;
      *) return;;
esac
```

so the OpenFOAM environment, modules, and aliases are skipped.  Without an
explicit script the worker fails with:

```text
foamDictionary: command not found
mpirun: command not found
```

#### 12.5.2 Create the script

Put it in the home directory of the **SSH user** on each slave.  The path is
arbitrary but must be absolute; this convention is used everywhere:

```text
/home/<ssh-user>/.parametricStudy.env
```

Create it on each host worker:

```bash
cat > "$HOME/.parametricStudy.env" <<'EOF'
# Environment for non-interactive parametric workers.
source /usr/lib/openfoam/openfoam2406/etc/bashrc
EOF
chmod 644 "$HOME/.parametricStudy.env"
```

Use the OpenFOAM version that matches the case.  On taylor the example uses
`openfoam2412`; on pascal `openfoam2406`.

Module-based machines:

```bash
cat > "$HOME/.parametricStudy.env" <<'EOF'
module load openfoam/2412
EOF
chmod 644 "$HOME/.parametricStudy.env"
```

If the solver or Python environment also needs setup:

```bash
cat > "$HOME/.parametricStudy.env" <<'EOF'
source /usr/lib/openfoam/openfoam2406/etc/bashrc
export PYTHONPATH="$HOME/dafoam:$PYTHONPATH"
EOF
```

Rules:

- It is **sourced**, not executed, so it does not need the execute bit.
- Keep it non-interactive: no prompts, no `read`, no `conda activate` that
  needs a TTY (use `source .../activate` instead).
- It runs as the SSH user, so all paths must be readable by that user.

#### 12.5.3 Reference it in `nodes.conf`

The sixth field:

```text
taylor ssh 1 auto auto /home/taylor/.parametricStudy.env
pascal ssh 2 auto auto /home/user/.parametricStudy.env
```

If the node does not need extra setup (for example a container node), use
`none` or omit the field.

#### 12.5.4 Test it exactly as the engine does

```bash
ssh -o BatchMode=yes node1 \
    '. /home/user/.parametricStudy.env; command -v foamDictionary; command -v mpirun'
```

Expected two paths:

```text
/usr/lib/openfoam/openfoam2406/platforms/linux64GccDPInt32Opt/bin/foamDictionary
/usr/bin/mpirun
```

For the DAFoam container example, also check the solver after `Allmake`:

```bash
ssh -o BatchMode=yes pascal \
    '. /home/user/.parametricStudy.env; command -v ehdFoam_b4R11'
```

If this works but the suite still fails, look at the worker log:

```text
<slaveTemp>/jobs/<suiteId>/<tag>/<jobId>/worker.log
```

#### 12.5.5 Environment errors

| Error in the worker log | Cause | Fix |
|---|---|---|
| `foamDictionary: command not found` | No `envScript`, or the script does not source OpenFOAM | Create the script; test with the exact `ssh` command above |
| `mpirun: command not found` | MPI is not on `PATH` in a non-interactive shell | Add the OpenFOAM/MPI setup to the script |
| `solver: command not found` | Custom solver not built or not on `PATH` | Build it (`./Allmake` for DAFoam) or add its directory to `PATH` |
| `module: command not found` | `module` is a shell function from `/etc/profile.d` | Source the module init script first, for example `. /etc/profile.d/modules.sh` |
| Works interactively, fails in the suite | `~/.bashrc` is not read non-interactively | Always use `envScript` |
| Wrong OpenFOAM version | `envScript` sources a different bashrc than the case expects | Point it at the correct version and rerun |

### 12.6 Container workers

#### 12.6.1 Required parameters

In the main `system/paramDict`:

| Key | Example | Meaning |
|---|---|---|
| `workerRuntime` | `container` | Use worker containers instead of host OpenFOAM |
| `containerImage` | `dafoam-stable:v6` | Image on every slave |
| `containerUser` | `dafoamuser` | User inside the worker |
| `containerSource` | `auto` | Host path shared with the worker; `auto` = `$HOME/AM24D038/DAFoam` |
| `containerMount` | `/home/dafoamuser/mount` | Container path for `containerSource` |
| `containerEnvScript` | `/home/dafoamuser/dafoam/loadDAFoam.sh` | Sourced before each case |
| `containerGroup` | `daFoamReadWrite` | Group added with `--group-add` |
| `containerShmSize` | `4g` | `--shm-size` for MPI |
| `containerAllmake` | `true` | Run `./Allmake` once per worker container |
| `containerAllmakeLocal` | `true` | Also run `./Allmake` in the master container |
| `containerAllmakeTimeout` | `900` | Seconds allowed for `./Allmake` |
| `containerKeepOnFailure` | `true` | Keep failed jobs/containers for debugging |

The GID is looked up on the slave (`getent group daFoamReadWrite`), so the group
must exist there and have the same role as on the master.  The engine adds that
GID with `--group-add`.

#### 12.6.2 Source and mount

The worker sees only `containerSource`, mounted at `containerMount`.

```text
host   : /home/user/AM24D038/DAFoam
container: /home/dafoamuser/mount
```

Therefore:

- the engine and case must live **under** the source
- `tempRoot` for container nodes must be under the source
- when the master itself is a container, its paths are already container paths
  (`/home/dafoamuser/mount/...`)

The engine translates host paths to container paths using the mount:

```text
host temp     : <containerSource>/parametricStudy/.parametricWork
container temp: /home/dafoamuser/mount/parametricStudy/.parametricWork
```

#### 12.6.3 Container environment

Every worker case starts with:

```bash
. /home/dafoamuser/dafoam/loadDAFoam.sh
```

This script is inside the image, not on the host.  Check it with:

```bash
ssh pascal 'docker run --rm --entrypoint /bin/sh dafoam-stable:v6 \
    -c "test -f /home/dafoamuser/dafoam/loadDAFoam.sh && echo env-ok"'
```

If your DAFoam environment is loaded from another path, set
`containerEnvScript` in `paramDict`.

#### 12.6.4 Allmake

`containerAllmake true` runs, once per worker container:

```bash
cd /home/dafoamuser/mount
./Allmake
```

`containerAllmakeLocal true` runs the same command in the master container at
`containerMount`.

Logs:

```text
parametricSuite/logs/allmake.local.log
parametricSuite/logs/allmake.<node>.log
```

Notes:

- The first distributed run is slow (one compile per slave).
- For a quick test, set `containerAllmake false` and
  `containerAllmakeLocal false`, but only if the solver is already built in the
  image or source.
- The solver must be visible after `Allmake`.  For the `h0R20` example it is
  `ehdFoam_b4R11`.  Check inside `daFoamContainer`:

```bash
. /home/dafoamuser/dafoam/loadDAFoam.sh
command -v ehdFoam_b4R11
```

- If the local node is used (`local local 0 auto auto`) and
  `containerAllmakeLocal true`, the master must be inside `daFoamContainer`;
  otherwise the run stops with
  `containerAllmakeLocal is enabled but /home/dafoamuser/mount is not mounted`.

#### 12.6.5 Verify a container node

From the master host or master container:

```bash
# Docker and image
ssh pascal 'docker info >/dev/null 2>&1 && echo docker-ok'
ssh pascal 'docker image inspect dafoam-stable:v6 >/dev/null 2>&1 && echo image-ok'

# Source, writable
ssh pascal 'test -d "$HOME/AM24D038/DAFoam" && echo source-ok'
ssh pascal 'test -w "$HOME/AM24D038/DAFoam" && echo source-writable'

# Shared group
ssh pascal 'getent group daFoamReadWrite'

# Mount and env inside a throwaway container
ssh pascal 'docker run --rm --group-add "$(getent group daFoamReadWrite | cut -d: -f3)" \
    -u dafoamuser --mount type=bind,src="$HOME/AM24D038/DAFoam",target=/home/dafoamuser/mount \
    dafoam-stable:v6 bash -c "test -w /home/dafoamuser/mount && echo mount-writable; test -f /home/dafoamuser/dafoam/loadDAFoam.sh && echo env-ok"'
```

All lines should print `ok` / `gid`.

### 12.7 Temporary paths and cleanup

#### 12.7.1 Where the work goes

| Node | Runtime | Work directory |
|---|---|---|
| `local` | any | `<caseDir>/parametricSuite/jobs/<suiteId>/<tag>/<jobId>` |
| `ssh` | `openfoam` | `<slaveHome>/.parametricStudy/jobs/<suiteId>/<tag>/<jobId>` |
| `ssh` | `container` | `<containerSource>/parametricStudy/.parametricWork/jobs/...` or the explicit `tempRoot` |

For the container test case (`testCase/container`) with the master on taylor and
the slave pascal:

```text
slave host      : /home/user/AM24D038/DAFoam/parametricStudy/.parametricWork
slave container : /home/dafoamuser/mount/parametricStudy/.parametricWork
```

For the `Numerical_Cases` example with an explicit `tempRoot`:

```text
slave host      : /home/user/AM24D038/DAFoam/.parametricWork
slave container : /home/dafoamuser/mount/.parametricWork
```

The path is exactly what `nodes.conf` or `auto` resolves to; the engine never
uses a different location.

#### 12.7.2 What is created

```text
.parametricWork/
├── engine/                    # allParametric + core, synced every suite
├── bases/
│   └── <tag>/                 # reusable tag template
└── jobs/
    └── <suiteId>/
        └── <tag>/
            └── <jobId>/
                ├── case/        # working copy for this case
                ├── job.env      # node, tag, case, parameters
                ├── worker.log
                ├── job.pid
                ├── PULL_COMPLETE
                └── FAILED       # only on failure
```

`PULL_COMPLETE` is written only after the archive, status, and metadata are
ready.  The master pulls the job, then deletes the job directory.

#### 12.7.3 When it is removed

| Event | What happens |
|---|---|
| Case completes and is pulled | that case's `jobs/...` directory is deleted |
| Suite completes successfully | the whole temp tree is removed on every SSH node; worker containers are removed |
| `-d` / `--delete` run starts | stale temp trees are removed before syncing |
| `allParametric -x --yes` | tag results, merged results, `parametricSuite`, and the whole temp tree on every node |
| `Ctrl-C` / abort | remote temp is removed; local `parametricSuite/jobs` is kept for inspection |
| Failure, `containerKeepOnFailure true` | failed job directory and worker containers are kept for debugging |
| Failure, `containerKeepOnFailure false` | temp and containers are removed like a successful run |

Every cleanup also removes **orphaned** worker containers (`parametric-*`) from
earlier interrupted suites.  A container that is still running would otherwise
recreate `.parametricWork` right after it is deleted.

`testMultiNode` verifies that every SSH node's temp root is gone after the run
and fails if one remains.

#### 12.7.4 Permissions and umask

Worker launch scripts run with:

```bash
umask 0002
```

so directories created by the solver are:

```text
drwxrwsr-x 2775 dafoamuser daFoamReadWrite
-rw-rw-r--  664
```

This lets the host user (UID 1000) delete files created by `dafoamuser`
(UID 1002); both are in `daFoamReadWrite`.

If the host `rm` still fails, cleanup deletes through container root:

```bash
docker exec -u 0 <worker> rm -rf <containerPath>
# or, with no worker running:
docker run --rm --entrypoint /bin/sh -u 0 \
    --mount type=bind,src=<source>,target=<mount> \
    <image> -c 'rm -rf <containerPath>'
```

then verifies the path is gone.

Check a node:

```bash
ssh pascal 'stat -c "%A %a %U %G %n" \
    "$HOME/AM24D038/DAFoam/parametricStudy/.parametricWork" 2>/dev/null'
```

A healthy directory is `drwxrwsr-x` (2775) with group `daFoamReadWrite`.

#### 12.7.5 Checking a node

```bash
# is there work left?
ssh pascal 'ls -la "$HOME/AM24D038/DAFoam/parametricStudy/.parametricWork" 2>/dev/null || echo clean'

# are worker containers left?
ssh pascal 'docker ps -a --filter name=parametric-'

# are solver processes left?
ssh pascal 'pgrep -af "python[ ]runScript|mpirun|ehdFoam" || echo none'
```

#### 12.7.6 Throwaway test directories

`testMultiNode` copies `testCase/openfoam` to:

```text
/tmp/parametricMultiNode.<random>/
```

or `$TMPDIR/parametricMultiNode.<random>/`.  It is deleted when the test
passes; use `--keep` to inspect it.  The remote temp roots used by the test are
still derived from the node list, so the test also checks remote cleanup.

### 12.8 Cleaning leftovers by hand

Normally nothing is needed.  If a slave was unreachable, or Docker permission
changed during the run, cleanup reports:

```text
[WARN] Node pascal: remote cleanup failed: /home/user/.../.parametricWork still exists
[WARN] Node pascal: worker containers still present after cleanup
```

Run the same steps by hand.

Whole tree and containers:

```bash
ssh pascal 'docker ps -aq --filter name=parametric- | xargs -r docker rm -f'
ssh pascal 'rm -rf "$HOME/AM24D038/DAFoam/parametricStudy/.parametricWork"'
```

If `rm` reports `Permission denied`, delete through a root container:

```bash
ssh pascal 'docker run --rm --entrypoint /bin/sh -u 0 \
    --mount type=bind,src="$HOME/AM24D038/DAFoam",target=/home/dafoamuser/mount \
    dafoam-stable:v6 -c \
    "rm -rf /home/dafoamuser/mount/parametricStudy/.parametricWork"'
```

One tag only:

```bash
ssh pascal 'rm -rf "$HOME/AM24D038/DAFoam/parametricStudy/.parametricWork/bases/h0R20"'
ssh pascal 'rm -rf "$HOME/AM24D038/DAFoam/parametricStudy/.parametricWork/jobs"/*/h0R20'
```

Kill a specific orphaned worker and its processes:

```bash
ssh pascal 'docker ps -a --filter name=parametric- --format "{{.Names}}"'
ssh pascal 'docker rm -f <container-name>'
```

Verify:

```bash
ssh pascal 'docker ps -a --filter name=parametric-'
ssh pascal 'ls -ld "$HOME/AM24D038/DAFoam/parametricStudy/.parametricWork"'
```

Notes:

- A missing temp directory is not an error; `rm -rf` is idempotent.
- A leftover `parametricSuite/suite.lock` file is harmless.  It uses `flock`,
  which is released when the process exits, so the next run is not blocked.
- If worker processes survive `docker rm -f`, check
  `pgrep -af runScript` on the host outside Docker; they should be gone because
  the container PID namespace is removed with it.

### 12.9 Common errors and fixes

SSH from the master host:

| Error | Cause | Fix |
|---|---|---|
| `Could not resolve hostname` | Missing `Host` block, or a DNS name that does not resolve | Add the alias to `~/.ssh/config`; use an IP for `HostName` |
| `Permission denied (publickey,password)` | Key not in `authorized_keys`, wrong user, or bad permissions | Sections 12.3.3–12.3.5 |
| Still asks for a password | Key has a passphrase, or is not offered | Use a passphrase-less key, or `ssh-add`; check `IdentitiesOnly`/`IdentityFile` |
| `Connection refused` | Wrong port, sshd down | `nc -vz host 22`; check `Port` in config |
| `Connection timed out` | Firewall or wrong IP | `ping`, `nc -vz`, check the slave IP |

SSH from the master container:

| Error | Cause | Fix |
|---|---|---|
| `Could not resolve hostname` | Container has no `~/.ssh/config` | Stage `.ssh-dafoam`, restart the container |
| `Permission denied (publickey,password)` | Container has no key, or a different key | Re-copy `.ssh-dafoam`, restart |
| `Bad owner or permissions on ~/.ssh/config` | Host `~/.ssh` was mounted directly | Use the copy through `.ssh-dafoam` |
| `.ssh-host: No such file or directory` | Container started before the wrapper update | `exit`, source `dafoam.bashrc`, relaunch |
| `Host key verification failed` | New slave not in `known_hosts` | `ssh pascal true` on the host, re-copy, restart |

Environment and paths:

| Error | Cause | Fix |
|---|---|---|
| `foamDictionary: command not found` | No `envScript` (host) or `loadDAFoam.sh` not sourced (container) | Section 12.5 / 12.6 |
| `tempRoot must be inside containerSource` | Container temp root outside the mounted source | Use `auto` or a path under `containerSource` |
| `containerSource is missing or not writable` | Wrong slave path or permissions | `test -d`, `test -w`; fix ownership/group |
| `containerAllmakeLocal is enabled but /home/dafoamuser/mount is not mounted` | Running the container example outside `daFoamContainer` | Run inside the container from the mounted source |
| `Processors / case 1` | Tag `paramDict` still has `processors 1` | Set it in **both** the main and tag `paramDict` |
| Solver not found | `./Allmake` not run, or wrong environment | Check `parametricSuite/logs/allmake.*.log`; `command -v <solver>` |

Containers and cleanup:

| Error | Cause | Fix |
|---|---|---|
| `./Allmake failed` | Compile error or source not writable | Read `parametricSuite/logs/allmake.<node>.log` |
| `docker cleanup failed: <id>` and `<id>: command not found` | Old code passed a multi-line ID list | Update the engine; current code collapses the list |
| `worker containers still present after cleanup` | Docker could not remove a container | `ssh node 'docker ps -a --filter name=parametric-'`, remove by name |
| `.parametricWork` reappears after cleanup | An orphaned worker is still running and writing into it | Current `-x --yes` removes all `parametric-*` containers; check `docker ps` |
| `rm: cannot remove ... Permission denied` | Old container-created directories are not group-writable | Current code uses `umask 0002` and a root-container fallback |
| `remote cleanup failed` | Slave offline or Docker permission changed | Run the manual commands in 12.8 |
| `[INFO] Waiting for capacity ...` | No allowed node has enough free ranks or idle cores for the next case | Expected on a busy machine. Wait, use another node, or set `nodeLoadGuard false` |
| Solver/`runScript` timestamps show UTC but suite times are local | `TZ` was not exported to child processes, or the container has no tzdata | Current code exports `TZ` from `logTimeZone` and falls back to a fixed offset; check `logTimeZone` |
| `another suite is running; keeping its temp` | Another suite owns the same temp root on that node | Informational. Only the current suite’s jobs/containers are removed |

Suite and configuration:

| Error | Cause | Fix |
|---|---|---|
| `Another suite operation is running` | Another `allParametric` is holding `flock` on the same case directory | Wait, or check `ps -ef \| grep allParametric`.  A dead process releases the lock automatically |
| `No nodes configured` | Empty or commented `nodes.conf` | Add at least `local local 0 auto auto` |
| `Node X: cannot connect or run nproc` | SSH preflight failed | Test `ssh -o BatchMode=yes X 'nproc'` |
| `Node X: docker and tar are required` | Missing Docker or `tar` on the slave | Install both; `tar` is the fallback when `rsync` is absent |
| `rsync is required` | Old engine on a master without `rsync` | Update the engine; current code falls back to `tar` |
| `Invalid nodes.conf line` | Too many fields (a common mistake: `auto` plus a path) | Format is exactly `name transport rank cores tempRoot [envScript]` |

### 12.10 Aborting a run

`Ctrl-C` (or `SIGTERM`) now:

- stops local worker process trees, including Python and MPI children
- stops the jobs on every node and remote worker containers
- **recovers the partial case files from every node into
  `tags/<tag>/parametricWork/<case>/` before anything is deleted**
- then removes the remote `.parametricWork` tree on each slave
- does not finalize or merge partial results
- marks the stopped cases `FAILED (interrupted by user)`

Continue with `allParametric -r` (preview with `-r -n`).  To remove everything
instead, use the normal cleanup:

```bash
allParametric -x -y
```

`-x` also deletes results, so run it only when you do not need the output.

### 12.11 Copy-paste diagnostics

Run on the **master host**:

```bash
NODES="pascal navier node1 node2 node3 node4"

echo "== host identity"
hostname; id -un

echo "== ssh config"
ssh -G pascal | grep -E '^(hostname|user|port|identityfile) '

for n in $NODES; do
    echo "== $n"
    ssh -o BatchMode=yes -o ConnectTimeout=8 "$n" \
        'printf "host=%s user=%s cores=%s home=%s\n" "$(hostname)" "$(id -un)" "$(nproc)" "$HOME"' \
        2>&1 | head -2
    ssh -o BatchMode=yes -o ConnectTimeout=8 "$n" \
        'docker image inspect dafoam-stable:v6 >/dev/null 2>&1 && echo image=ok || echo image=missing; \
         getent group daFoamReadWrite | cut -d: -f3 | sed "s/^/gid=/"; \
         test -w "$HOME/AM24D038/DAFoam" && echo source=ok || echo source=missing' \
        2>&1 | head -5
done
```

Run **inside `daFoamContainer`**:

```bash
NODES="pascal navier node1 node2 node3 node4"

echo "== container ssh files"
ls -la /home/dafoamuser/.ssh
head -20 /home/dafoamuser/.ssh/config

echo "== host identity passed in"
env | grep PARAMETRIC_HOST_

for n in $NODES; do
    printf '%-8s ' "$n"
    ssh -o BatchMode=yes -o ConnectTimeout=8 "$n" \
        'printf "%s %s %s\n" "$(hostname)" "$(id -un)" "$(nproc)"' \
        2>&1 | head -1
done
```

Run on a **slave** when SSH fails:

```bash
ls -ld ~ ~/.ssh ~/.ssh/authorized_keys
namei -l ~/.ssh/authorized_keys
sudo sshd -T | grep -Ei 'pubkeyauth|authorizedkeysfile|allowusers|allowgroups|port'
sudo tail -n 30 /var/log/auth.log
```

### 12.12 New slave checklist

```text
[ ] SSH alias exists in ~/.ssh/config on the master host
[ ] ssh-copy-id installed the public key
[ ] ssh -o BatchMode=yes works from the master host
[ ] ~/.ssh-dafoam updated on the master host
[ ] daFoamContainer mounts and installs ~/.ssh-dafoam
[ ] ssh -o BatchMode=yes works from inside the master container
[ ] slave has Docker; the SSH user can run it
[ ] slave has dafoam-stable:v6
[ ] slave has the DAFoam source at $HOME/AM24D038/DAFoam
[ ] slave has group daFoamReadWrite, and the source/temp are writable
[ ] ./Allmake exists in the source (for the container example)
[ ] env script exists for openfoam workers, or containerEnvScript is valid
[ ] system/nodes.conf contains the alias with the right transport/rank/cores
[ ] processors is set in both the main and tag paramDict
[ ] ./testMultiNode --nodes-file system/nodes.conf passes
[ ] after the run: no parametric-* containers and no temp root remain
```

The last check can be done by hand:

```bash
ssh pascal 'docker ps -a --filter name=parametric-'
ssh pascal 'ls -ld "$HOME/AM24D038/DAFoam/parametricStudy/.parametricWork"'
```

---
---

## 13. CLI reference

Every option below is the one implemented by `allParametric --help`.  The first
positional argument is the case directory; if it is omitted, the current
directory is used.

```bash
allParametric [caseDir] [command or option ...]
```

Options may be given in any order.  Single-letter flags can be bundled
(`-yn`), `--name=value` works, and a list option (`-t`, `-R`, `-D`, `-T`,
`--renumber-tags`) takes words until the next option.  A flag inside a list does
not end it; a value option (`-S 3`, `-c NAME`) does.  A word that is a
directory containing `system/paramDict` is taken as the case directory even
after a list.

### 13.1 Option table

| Short | Long | Meaning |
|---|---|---|
| `-m` | `--metadata` | Settings, tag comments, case groups, status (read-only) |
| `-l` | `--status` | Tag status table and next case number (read-only) |
| `-r` | `--resume` | Rerun or finalize every unfinished case |
| `-R C...` | `--rerun` | Rerun named cases from the base case (`case` or `tag/case`) |
| `-c NAME` | `--case` | Show one case; follows the live log while running |
| `-D C...` | `--delete-cases` | Delete cases, logs and database rows |
| `-X C...` | `--terminate` | Stop running case(s) on purpose; keeps the files, counts as finished |
| `-W text` | `--reason` | Why (with `-X`, `--stop-node`, `--start-node`; asked for when missing) |
|  | `--stop-node N...` | Running suite only: nothing new goes to these nodes (asks for a comment) |
|  | `--terminate` | With `--stop-node`: stop the cases running there at once (FAILED); alone it is `-X` |
|  | `--start-node N...` | Give stopped nodes back to the running suite |
| `-t T...` | `--delete-tags` | Delete the results of tags (they stay configured) |
|  | `--unlist` | With `-t`: also remove the tags from `tagCases` and `tagNodes.conf` |
|  | `--renumber-tags T...` | Renumber the cases of tags, in the order given |
| `-S N` | `--start` | First number for `--renumber-tags` (default 1) |
|  | `--purge` | With `-t`: `--unlist` and delete the tag folder |
| `-M` | `--merge-tags` | Copy tag results into the main result tree |
|  | `--append-from DIR` | Add the cases of another study folder to this one (next numbers, tables, logs, history, model); see "Adding the cases of another study" |
|  | `--on-duplicate keep\|skip` | With `--append-from`: what to do with a case that exists here already |
|  | `--prefer-model existing\|incoming` | With `--append-from`: which value to keep when both models have the entry |
| `-x` | `--clean` | Remove generated results (the model is kept) |
|  | `--model` | With `-x`: also remove the study's model (`paramTimings/`); with `--default` also the default model of this PC |
| `-b` | `--backup` | Run mode (default): back up previous results |
| `-d` | `--delete` | Run mode: delete previous results first |
| `-a` | `--append` | Run mode: keep results, add new case numbers |
| `-T T...` | `--tag` | Limit a run, `-x`, `-r` or `-M` to these tags |
| `-n` | `--dry-run` | Show the plan; change nothing |
| `-y` | `--yes` | Skip safety questions (required without a terminal) |
| `-e` | `--export` | Add the engine to PATH and enable tab completion |
| `-H [N]` | `--history` | Show the newest N history entries (default 10) |
| `-V` | `--version` | Version |
| `-h` | `--help` | Help |
|  | `--completion` | Print the bash completion script |
| `-k` | `--check` | Report problems before a run (parameters, keys, nodes, disk); changes nothing |
| `-P` | `--plan` | Which case would run where and when; starts nothing, works during a run |
| `-C` | `--calibrate [C...]` | Measure the nodes with the benchmark case(s) `C` (names as `-P` shows them; default: the cheapest finished case of every tag): the case alone (node speed) and 1, 2, 3 ... copies at once up to the safe ranks (slowdown under load); full ladder, hours |
|  | `--node N...` | With `--calibrate`: only these nodes (a new node); the others keep their data; with `--forget-timings`: forget these nodes |
|  | `--repeat N` | With `--calibrate`: runs per level (1 to 9, default 2) |
|  | `--default` | With `--calibrate`: store the result in the default model of this PC; with `--forget-timings` / `-x --model`: clear it |
|  | `--schedule MODE` | `auto` (default), `fifo`, `longestFirst`, `shortestFirst` for this run |
|  | `--show-timings` | History, estimate accuracy per tag, effective node ranking |
|  | `--forget-timings [T...]` | Clear the study's model: all, the history of some tags, or (`--node N...`) what it knows about some nodes; with `--default` the default model of this PC |

Removed or renamed (old spellings keep working unless noted):

| Old | Now | Why |
|---|---|---|
| `-r <cases>` (rerun) | `-R <cases>`; `-r` is `--resume` | resume is used far more often than rerun |
| `-R` (reset-sequence) | removed | the next number is recomputed from disk on every command; `--reset-sequence` prints a notice and `-l` shows the next case |
| `--suite-status` | `--status`, `-l` | shorter |
| `--rerun-unfinished` | `--resume`, `-r` | shorter |
| `--run-info` | `--metadata`, `-m` | duplicate of `--metadata` |
| `--tags` | `--tag`, `-T` | duplicate |
| `--renumber-cases` | `--renumber`, `-N` | shorter |
| `--remove-tag-dirs` | `--purge` | shorter |
| `-N A-B` (`--renumber`), `-f` (`--force`) | removed | use `-t <tags>` then `--renumber-tags <tag> -S 1`; two plain steps are easier to check |
| `-s` (`--save-on-failure`) | accepted, ignored | partial results are always written |
| `-t` also removed the tag from `tagCases` | now results only | `--unlist` removes the tag from the lists |
| bare word `rerun` | removed | collided with a case directory named `rerun`; use `-R` |

### 13.2 Which options combine

| Command | Needs | Valid modifiers |
|---|---|---|
| run (no command) | | `-a -b -d` (one), `-T`, `-y` |
| `-m` `-l` `-c` `-H` `-V` `-h` | | `-y` only (read-only) |
| `-r` | | `-T`, `-n`, `-y` |
| `-R C...` | at least one case | `-n`, `-y` |
| `-D C...` | at least one case | `-n`, `-y` |
| `-t T...` | at least one tag | `--unlist`, `--purge`, `-n`, `-y` |
| `--renumber-tags T...` | at least one tag | `-S`, `-n`, `-y` |
| `-M` | | `-T`, `-y` |
| `--append-from DIR` | the folder | `--tag` (one), `--on-duplicate`, `--prefer-model`, `-n`, `-y` |
| `-x` | | `-T`, `--model` (and with it `--default`), `-n`, `-y` |
| `-k` | | `-T`, `-y` |
| `--stop-node N...` | at least one node | `--terminate`, `-W`, `-n`, `-y` |
| `--start-node N...` | at least one node | `-W`, `-n`, `-y` |
| `-P` | | `-T`, `--schedule`, `-a` `-b` `-d` (the numbers of that run), `-y` |
| `-C [C...]` | benchmark cases (optional) | `--node`, `--repeat`, `--default`, `-T`, `-n`, `-y` |
| `--show-timings` | | `-y` only (read-only) |
| `--forget-timings [T...]` | | `--node`, `--default` (not together with tags), `-n`, `-y` |
| run, `-r` | | also `--schedule` |
| `-e` `--completion` | | none |

Anything else is rejected before any file is read: two commands (`-x -m`), a run
mode next to a command (`-a -x`), two run modes (`-a -d`), a modifier the command
does not use (`-S` with `-x`, `-n` with `-m`, `-T` with `-t`), a missing value
(`-S`, `-c`), a bad start number, an unknown option.  The case
directory must exist, contain `system/paramDict` and contain no space (OpenFOAM
tools cannot read such paths).

### 13.3 Safety

Every command that removes data (`-d`, `-D`, `-t`, `-N`, `--renumber-tags`, `-M`,
`-x`) shows what is about to be lost and asks for a captcha:

```text
   CONFIRM  Delete these tags and all of their results (no backup is made)?
  About to delete: beta gamma
  This cannot be undone.  Press Enter alone to cancel.

      Captcha:   w | 3 | Q | 2 | t | w

  Type the 6 characters without spaces or bars (upper/lower case matters):
```

Type `w3Q2tw`.  The code is six random letters and digits, new every time, so
there is nothing to copy and nothing to type on reflex.  Upper and lower case
letters are different; the look-alikes `0 O o 1 l I` are never used, so every
character can be read without doubt.  Typing it with the bars and spaces as shown
is accepted too.

Enter alone, a wrong code, or no terminal without `-y` cancels with exit status 1
and changes nothing.  `PARAMETRIC_CONFIRM=math` asks an arithmetic question
instead.  `-r` asks `[y/N]`; `-X` asks for the reason.

### 13.3a Colours

`[INFO]` cyan, `[ OK ]` green, `[WARN]` yellow, `[FAIL]` red; states (`DONE`
`FAILED` `RUNNING` `QUEUED`) are coloured in every table.  Shades are chosen for
the terminal background: `COLORFGBG` is read, `PARAMETRIC_THEME=light|dark`
overrides it.  `NO_COLOR=1` or a pipe turns colours off; `PARAMETRIC_COLOR=always`
forces them (for `less -R`).

Deleting and renumbering create **no backups**.  `-b` is the only command that
keeps old results (it moves them to `[backupN]` folders).  What happened is
recorded in `parametricHistory.txt`.

### 13.4 Setup

| Command | Effect |
|---|---|
| `-e` | Writes a managed block (`# >>> allParametric >>>` ... `<<<`) into `~/.bashrc` (`~/.zshrc` for zsh: PATH only), replacing an older block or entry; prints the `source` line to run |
| `source ./allParametric -e` | Same, and updates the current shell and loads completion at once |
| `--completion` | Prints the completion script (`eval "$(allParametric --completion)"`) |

Tab completion offers options, tag names (after `-t`, `-T`, `--renumber-tags`),
case names (after `-R`, `-D`, `-c`) and case directories.

### 13.6 Common workflows

First run:

```bash
allParametric /path/to/case -d
```

Append a new parameter batch:

```bash
allParametric /path/to/case -a
```

Rerun one case after changing a script:

```bash
allParametric /path/to/case -R h0R20v8
```

Recover after a stop, a crash or a node loss:

```bash
cd /path/to/case
allParametric -l              # how far did it get?
allParametric -r -n           # what would be rerun / finalized?
allParametric -r -y
```

Decide what to delete, then delete and renumber:

```bash
allParametric -m                           # comments of every tag and case group
allParametric -t coarse -n                 # preview
allParametric -t coarse -y                 # delete (no backup)
allParametric --renumber-tags fine -S 1 -y # close the gap
allParametric -H 3                         # what the history recorded
```

Tagged suite:

```bash
allParametric -T coarse -d
allParametric -l
allParametric -M
```

Distributed:

```bash
# system/paramDict: distributed true; nodesFile system/nodes.conf;
allParametric /path/to/case -d
```

Container workers:

```bash
# system/paramDict: workerRuntime container; containerAllmake true; ...
# run from inside daFoamContainer
allParametric /path/to/case -d
```

Clean:

```bash
allParametric /path/to/case -x -y
```

### 13.7 ParamDict keys that change CLI behaviour

| Key | Effect |
|---|---|
| `tag`, `tagCases`, `tagMerge` | Enable suite mode; select tags; merge after runs |
| `distributed`, `nodesFile` | Use the node scheduler |
| `availableCores` | Local rank budget; `auto` detects physical cores |
| `utilizationTarget` | Safe rank budget = `floor(cores × target)` |
| `maxConcurrentCases` | Global case cap; `auto` follows capacity |
| `nodeLoadGuard`, `nodeLoadMargin`, `nodeLoadInterval` | Runtime CPU admission control |
| `tagNodesFile`, `tagAffinityFallback` | Positional tag placement and overflow |
| `storeAllTime` | `yes` reconstructs and archives every written time |
| `scheduling`, `smokeCases`, `smokeWait`, `smokeFailFast`, `minSamples`, `timingHalfLife` | History-driven scheduling ([5.1](#51-scheduling-by-history)) |
| `workerRuntime`, `container*` | Container worker execution |

Detailed descriptions are in
[section 3](#3-systemparamdict-reference),
[section 6](#6-tagged-studies--suite-mode), and
[section 12](#12-distributed-and-container-troubleshooting).

### 13.8 Companion commands

| Command | Purpose |
|---|---|
| `copyToNodes [caseDir] [--nodes-file FILE] [--yes] [--dry-run]` | Copy the engine and tag bases to worker temp roots (needs `rsync`) |
| `testMultiNode [--nodes-file FILE] [--runtime openfoam\|container] [--case-source DIR] [--image IMG] [--no-allmake] [--keep]` | Throwaway multi-node verification |

### 13.9 Exit status

- `0`: the requested operation completed; for a suite, every tag is `DONE`.
- `1`: an error, a refused or cancelled command, a failed case, or a failed tag
  finalization.
- `130`: the run or resume was stopped with Ctrl-C / SIGTERM.

Use `-l` to inspect the recorded state and `-c <name>` to inspect one case
without rerunning anything.
