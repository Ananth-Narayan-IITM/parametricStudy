# allParametric

Parametric study engine for OpenFOAM and DAFoam.  It creates every case of a parameter sweep, decides
which case runs on which node and when, runs them, copies the results back, keeps tables and an Excel
report, and **learns from every finished case** so the next schedule is better.

* **Python runs only on the master PC.**  It plans, schedules, launches, watches, collects and learns.
* **The nodes get only thin bash.**  `parametricStudy/node/probe.sh` and `worker.sh` are piped over ssh into a
  job folder together with the case; the folder is deleted when the results are back.  Nothing is installed
  or kept on a node, so there is no engine code to update on any node.
* The old bash engine is kept in `legacy/` (with its tests) for comparison.

```text
master PC (Python)                          node (bash only)
------------------                          ----------------
allParametric -y   --ssh/rsync-->   <tempRoot>/jobs/<suite>/<tag>/<case>/
  scheduler, model, tables         case/  worker.sh  job.env
  probe  <-- load, cores, state    worker.sh -> ./Allrun -> job.state
  collect <-- results  --rsync--   (job folder removed)
```

## Install

```bash
make venv          # .venv with rich, openpyxl, numpy, reportlab, markdown-it-py, pytest, ruff
bin/allParametric -h  # or:  make check   (lint + tests + docs)
bin/allParametric -e  # optional: PATH and tab completion (cached in ~/.cache/allParametric.completion: a new shell costs ~3 ms)
```

Requirements: Python >= 3.10, `ssh` and `rsync` on the master (without rsync, e.g. in a container, `tar` over ssh is used); `bash` and `tar` or `rsync` on a node (no Python).  Notes and the PDF need `vim`, `pdflatex` and `pdftocairo` (texlive, poppler-utils) for LaTeX.
`requirements.txt` and `pyproject.toml` list the Python packages.

## Quick start

```bash
bin/allParametric study -k            # check parameters, scripts, nodes, disk, numbering
bin/allParametric study -P            # plan: which case where (times once there is history)
bin/allParametric study -y            # run (earlier results are kept as [backupN]...)
bin/allParametric study -l -v         # status of every case
bin/allParametric study --excel       # Excel report
```

`study/` is a folder with `system/paramDict`, `tags/<tag>/...` and optionally `system/nodes.conf`.  Ready-made
scenarios (no OpenFOAM needed) are in `testCase/examples/`; real OpenFOAM and
DAFoam cases in `testCase/openfoam` (a backward-facing step: gmsh and blockMesh tags) and `testCase/container` (a generic cavity for the container runtime, also the example of notes and PDF).

## Options

Single letters can be bundled (`-yn`) and `--name=value` works.  All options of the bash engine are kept; where a
better name exists the old one stays as an alias.

| Group | Options |
|---|---|
| Run modes | `-b --backup` (default), `-d --delete`, `-a --append`, `-T --tag T...` |
| Run control | `-r --resume`, `-R --rerun C...`, `-X --terminate C...`, `-W --reason`, `-n --dry-run`, `-y --yes` |
| Observations | `-o [TEXT]` add a note (`--about X...`, `--from-file F`; cite `@tag1/c1..c10`, they follow renumbering), `--pdf [FILE]` (renders markdown and LaTeX), `--pdf-template F`, `--pdf-template-init` |
| Inspect | `-l --status` (`-v`), `-m --metadata` (every tag folder of `tags/`, listed in tagCases or not, with comments, all cases and the gap check; the cases are **grouped by the run that ran them**, numbered from the oldest, with a separator line between the runs and the cases not run yet last; `-m -e` also writes `parametricMetadata.md` in the study folder, one markdown table per run, `-m --export-file FILE` chooses the file; `-e` alone still sets up the PATH), `-c --case` (a running case is followed live like `tail -f` until it ends or Ctrl-C; `--no-follow` prints the last lines only), `-H --history [N]` (the last N blocks of `parametricHistory.txt`), `-k --check`, `-P --plan`, `--excel [FILE]` |
| Tags and numbers | `-t --delete-tags` (`--unlist`, `--purge`), `-D --delete-cases`, `--renumber-tags T...` (`-S N`), **`--close-gaps`**, `-M --merge-tags`, `--append-from DIR` (`--on-duplicate`, `--prefer-model`) |
| Nodes | `--stop-node N...` (`--kill-running`), `--start-node N...`, `--clean-nodes`, `--clean-containers` |
| Scheduling and model | `--schedule MODE`, `-C --calibrate [C...]` (`--node`, `--repeat`, `--default`), `--show-timings` (`--model-show`), `--forget-timings` (`--model-forget`) |
| Look | `--theme NAME|FILE`, `--no-color` |
| Setup | `-e --export`, `--completion`, `-V`, `-h` |

`allParametric -h` prints everything with examples.  Senseless combinations are refused with a reason
(`-x -m`, `-d -a`, `-S` without a numbering command ...).  A typo in a tag or case name suggests the right one.

## Parameters: lists, sets, constants, and the guard against a forgotten one

A tag names its varied parameters in its `paramDict` (or the main one): `parameters (Ra Nx L);` with a value list for each
(`Ra (2000 2100);` ... all combinations), or explicit rows in `sets` (then `sets` rules and the lists are not used).
`geoParameters (Nx L);` are the ones that change the mesh file.  A parameter that is **not** named is silently taken from
the template `calculationScript` or the mesh file, which is how an important one is forgotten.  Two entries prevent that:

* `requiredParameters (Ra Nx L Pr M);` - the check (`-k`, and so every run) fails, and no case starts, when a tag does not
  have each of these.  Without the entry nothing is monitored.  It may be in the main `paramDict` or in one tag's.
* **Constants.**  A required name that does not vary needs no place in every row of `sets`: give it one value and leave it
  out of `parameters`:

  ```
  requiredParameters (Ra Nx L Pr M);
  Pr 1e4;
  M  10;
  parameters (Ra Nx L);
  sets ( (2000 115 2) (2100 115 2) (2200 115 2) );
  ```

  `Pr` and `M` are added to every case (also to every row of `sets`), written into the case's `calculationScript` like any
  parameter, and shown in the tables, the history and the notes after the varied ones.  A required name with two or more
  values that is not in `parameters` is an error (put it in `parameters`, or give it one value).

## Chains: `continueFromPrevious` (ramps and hysteresis loops)

For a parameter that is raised step by step (`T` from 0 to 500, then back), each case starts from the result of the one
before.  `continueFromPrevious true;` runs the cases of a **tag** strictly one after the other, in the order of the
numbers; values may repeat.  Put it in the paramDict of one tag to make only that tag a chain (the other tags run in
parallel as usual), or in the main paramDict for all.  A `geoParameter` may be in a chain only with one value (the mesh
must stay the same); `coreScreening` cannot be combined.  If a step fails, the rest of **that** chain is `SKIPPED`.

**Fan-out: `continueFromPrevious first;`.**  When the steps do not have to follow each other (`T` = 0, 100, 200, 300, 400,
all started from the converged `T` = 0), the first case is the **parent**: it runs alone from the base case.  When it
is `DONE`, every other case starts from the parent's result, with its own boundary conditions (the same merge as below,
so `$enableEHD` and `#calc` follow the case's own `T`), and the scheduler runs them **in parallel** like any other
cases (nodes, cores, policy).  `PS_CHAIN_FROM` is the parent for all of them.  If the parent fails or is terminated, all
the children are `SKIPPED`; a failed child does not stop the others.  `-R` of a child runs it again from the parent;
`-R` of the parent warns which children started from its old result.  The values of a fan-out may repeat, the mesh and
the `geoParameters` rules are those of a chain.  Mind the physics: `T` = 400 started from `T` = 0 is not the run reached
through 100, 200 and 300 (hysteresis!), and a big jump may converge slowly.  `continueFromPrevious true;` is the serial chain.

**What the next case gets.**  For every field of the base `0.orig`:

* the **internal field** of the last written time of the previous case (the solution continues, `uniform/` and the other
  time information are dropped, the mesh is kept), and
* the **boundary conditions of the base `0.orig`, evaluated for the values of the new case** (`$enableEHD`,
  `#calc "($T == 0 ? 0.0 : 1.0)"`, `#include "../calculationScript"`, regex patch names ...).

A written time folder only holds evaluated numbers, so copying it as `0` alone would keep the boundary condition of the
step before (`potentialDifference` and `chargeDensity` stay 0 when the first step had `T 0`) and every step would repeat
the first.  The merge runs on the node, before the case script, by `parametricStudy/node/chainseed.sh`: OpenFOAM expands
the base boundary conditions (`foamDictionary -expand`), the previous field file is cut at its `boundaryField` with
`head -c`, so ascii and binary fields both work; `0` and `0.orig` then hold the merged fields, a file that is no field
comes from the previous result, a field only the base has is taken from the base.  The first case starts from the base
case as it is.  Needs `foamDictionary` on the node (the OpenFOAM environment is loaded: `envScript`, or the image).
A step that cannot be prepared **fails with the reason** in its log and the chain stops (the rest is `SKIPPED`; `-r`
continues from the failed case).

**Your case script must not reset the solution, and must reuse the mesh.**  The fields of the previous result are in the cell
order of ITS mesh (after `renumberMesh` that is another order than `gmshToFoam` gives), so the continuation keeps
`constant/polyMesh` of the previous case: no `gmshToFoam`, `blockMesh`, `renumberMesh` or seed in a continuation.  The worker sets `PS_CHAIN=1` and `PS_CHAIN_FROM=<previous case>` from
the second case on.  Commands that make an initial condition (`setFields`, `setExprFields`, `funkySetFields`,
`potentialFoam`, `mapFields`) have to be skipped then:

```bash
cp -r 0.orig 0                              # 0.orig already is the merged start of this step
if [ -z "$PS_CHAIN" ]; then                 # the first case only: mesh, seed, renumbering
    gmsh ...; gmshToFoam ...; setExprFields
fi
./updateRunScript
[ -n "$PS_CHAIN" ] || renumberMesh -overwrite
```

`-k` (and every run) **refuses** a chain or fan-out whose case script (`AllrunSimple`, the run script or `preProcessing`) never
mentions `PS_CHAIN` in a code line (a comment does not count): nothing starts, the error names the mesh and seed commands
it found and points to `testCase/container/tags/lidFan/AllrunSimple`, the example to copy:

```bash
if [ -n "${PS_CHAIN:-}" ]; then
    echo "continuation of $PS_CHAIN_FROM: mesh and fields come from the previous result"
else
    blockMesh          # or gmsh, gmshToFoam, setExprFields ...
fi
```

  `-R` of a case in the middle of a chain says which later cases were computed from its old result.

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
`system/nodeSpeed.conf` (your own ranking) wins over everything.  A run only updates the study's own timings; the
**default model of this PC** in `models/default/` (stored in the repo, see its README) is changed by `-C --default`,
or by every finished run if you set `updateDefaultModel true;` (default: false).

`--show-timings` shows ranking, case costs, error of the predictions and the
estimates of the waiting cases; `-C` measures node speed and the slowdown under load (see below).

## When somebody else uses your node

Every probe reports the busy cores of a node.  Our own ranks are subtracted; the rest is *foreign* load.  When the node
is over its capacity **and our cases are running there**, the engine prints **one warning per episode** (the load must
be over the limit in the last three readings, so one burst is no episode; a node without a case of ours is not
reported, the scheduler still keeps new cases away from it), for example

```text
[WARN] node pascal exceeded its capacity: 21.8 cores busy (limit 21 of 24); ours 3, others 18.8 - somebody
       else started work there. Running cases are left alone; no new case goes to pascal until it has room
```

and does **nothing** to the running cases.  The next cases are planned around it: `nodeLoadGuard` keeps them
off a node without free cores, and the estimates include the slowdown of an over-subscribed node.  The closing
summary names each episode.  `--stop-node` takes a node away explicitly.

## Observations: your notes, in markdown, at any time

Running many tags and looking back later is confusing without the notes of what was seen and done.  Write them as you go:

```
allParametric -o "residuals of tag1 stall after 300 it\n- try a finer mesh"   # append a note (markdown; \n = new line)
allParametric -o --about tag1 step3                        # no text: opens vim with the earlier notes; this one is about tag1/step3
allParametric -o --from-file notes.md                      # or take the markdown from a file ( - = standard input )
allParametric --pdf                                        # parametricObservations.pdf (or --pdf FILE), opened in the viewer
allParametric --pdf --about tag1                           # only the notes about tag1
```

* One file, `parametricObservations.md`, plain markdown: lists, `**bold**`, `` `code` ``, tables, headings.  Notes are
  numbered with time and user; `-x --all` never deletes them.  It works at any
  time, also while a run is going and with several people writing (the file is locked while a note is added).
* The PDF carries the identification in the text (study folder, case prefix, tags, cases and their states, observations
  and their time span, program version, who and when, a short checksum of the notes file) and in the PDF properties
  (title, author, subject, keywords with the tags and the checksum, creator).
* `-o` without text always opens **vim** (no choice of editor; if vim is missing it is installed with the package manager of
  the PC, e.g. `sudo apt-get install -y vim`).  The buffer holds all earlier notes, so you see what you wrote and may correct
  it, and a new empty observation waits at the end with the cursor there.  Save and quit (`:wq`) to keep it; `:q!` throws
  the edit away; an empty new note is dropped.  The version before is kept as `parametricObservations.md.bak`; a note
  somebody else added meanwhile is kept.  `-o "text"` still appends a short note directly.
* There is no separate viewer command: `--pdf` writes the PDF and opens it in the default PDF viewer (`--no-open`: do not
  open); `--about X` limits it to the notes about those tags/cases.
* **LaTeX works in every note, in the tag comments and in the template texts** (rendered by the real `pdflatex`, so all
  packages of the installation work; needs `pdflatex` (texlive) and `pdftocairo` (poppler-utils)):

  | you write | result |
  |---|---|
  | `$Re = \frac{U h}{\nu}$` or `\(...\)` | inline formula, on the baseline of the text |
  | `$$ ... $$`, `\[ ... \]`, `\begin{equation}`, `align`, `gather`, `multline` ... | display equations (numbered ones as in LaTeX) |
  | `\begin{tabular}...`, `array`, `pmatrix`, `table` ... | any environment, compiled as it is (booktabs, multirow, siunitx ... are loaded when installed) |
  | `\begin{itemize}`/`enumerate`, `\textbf \emph \textit \texttt`, `\section` | converted to markdown |

  Code (`` `...` `` and fences) and prices such as `$5 and $6` are left alone.  A formula with a LaTeX error is printed as
  source in red with the first error, the others are rendered; the PDF's identification table says how many.  Own macros
  and packages: template key `latexPreamble` (for example `"\\newcommand{\\Re}{\\mathrm{Re}}"`).
* **Cite tags and cases so the note stays true after a renumbering**: write `@tag1` (the tag), `@tag1/c3` (a case) or
  `@tag1/c1..c10` (the cases from `c1` to `c10` in the order of the tag) in the text, for example
  `@tag1/c1..c10 use Pr=1e4 because the flow was laminar there`.  When the note is saved the cited cases are **pinned**:
  their parameter values go into an invisible `<!-- pin ... -->` line at the end of that note.  The PDF looks the cases up
  again *by those values* and prints the names they have today, e.g. `tag1/c11..c20 (was c1..c10)` after `--close-gaps` or
  `--renumber-tags`, or says that the cases are no longer in the study.  Only names of existing tags are references (an
  e-mail address or a formula is left alone); a case that does not exist when the note is saved is kept as typed and
  reported.  `--about tag1` also finds the notes that cite `@tag1`.  Do not delete the pin comments.
* The PDF uses the colours of the allParametric theme (`--theme`).
* Template: `allParametric --pdf-template-init` writes `system/observationTemplate.json`: `title`, `subtitle`, `header`,
  `footer`, `logo`, `page` (A4/A3/LETTER), `orientation`, `font`, `fontSize`, `margin_mm`, `author`, `colors` (override
  single theme roles, `#rrggbb`), `sections` (`identification`, `tags`, `cases`, `observations`), `intro` and `tagBlock`
  (markdown).  Placeholders: `{study} {prefix} {tags} {ntags} {ncases} {done} {nobs} {user} {date} {program} {version}
  {page} {pages}` and per tag `{TAGNAME.comment}`, `.note`, `.runTag`, `.type`, `.ranks`, `.parameters`, `.cases`,
  `.done` (the comment is `runComment` of the tag's paramDict; inside `tagBlock` the current tag is `{tag.comment}`).
  `--pdf-template FILE` uses another one; an unknown key is reported.

## Repeated parameter values (`-a` and the other run modes)

When a run would create a case whose parameter values already belong to an existing case (the same tag with `-a`, any
other tag in every mode), you see both side by side and decide per case:

```
  Repeat 2 of 8
    NEW      tag coarse   M=1 T=2
             Run tag: demo   Comment: ...   Note: ...
    BEFORE   coarse/ex2   M=1 T=2   (DONE, 1 s)
             Run tag: demo   Comment: ...   Note: ...
  [r] run it again (next free number)   [s] skip it   [a] abort   (R / S = the same for all remaining):
```

* `R` / `S` answer for every remaining repeat; `a` (or Enter) aborts and nothing starts.
* `BEFORE` shows what the earlier case ran with (its own copy of the `paramDict`), `NEW` what the `paramDict` says now:
  change the comment or run tag between batches and the difference is visible.
* `--on-duplicate keep|skip` decides for all without asking.  `-y` skips repeats of the same tag and runs repeats of
  another tag (the old behaviour of both).  `-n` only lists them.
* Without a terminal and without `--on-duplicate` or `-y` nothing starts; the repeats are listed.
* The decision is written to `parametricHistory.txt`.

## Case numbers and gaps


One numbering is shared by all tags.  A tag folder that `tagCases` does not list (you took it out for a while) **keeps its
numbers**: `-a`, `-d` and `--renumber-tags` count them as used, so new cases continue after the highest number of all tag
folders and never reuse a name such as `h0R22v1` that another tag already has.
Cases are numbered `prefix1, prefix2, ...` over all tags.  Deleting cases (`-t`, `-D`) leaves gaps.

* `-a` (append) and `-k` warn: `case numbers have gaps: missing 2-3 ... allParametric --close-gaps`.
* `--close-gaps [-S N]` renumbers **all** cases from 1 in their order, with no gap; results, tables, logs and the
  timing history follow.  `-n` previews it.
* `--close-gaps --by-tag [-S N]` gives **one block of numbers per tag** (tags in study order, the order inside a
  tag kept): `alpha` c1-c8, `beta` c9-c16.  `--close-gaps` alone is the compact layout (tags stay interleaved).
* `strictNumbering true` in paramDict makes `-a` stop on a gap instead of warning.

### Power cuts and crashes

Renumbering renames in two phases.  Before the first rename a **journal** (`parametricSuite/renumber.journal`,
durable, with copies of the tables it rewrites) lists every step.  If the master dies at any point, the next command
that changes the study (it holds the study lock) rolls the renumbering back, logs it in the history and goes on;
`-k` reports a pending journal or `.__renum__N` leftovers.  The journal holds paths relative to the study, so a
moved study is recovered as well.  A final name that is already used on disk by something that is not renamed stops
the renumbering **before** anything moves.

`--append-from DIR` is journalled too (`parametricImport/<time>/`: what was created, copies of the replaced
tables in `backup/`, `map.tsv` old to new, `result`).  An error or Ctrl-C rolls back at once, a power cut is rolled
back by the next command.  Rules of `--append-from`:

* `--tag T` is the tag **of this study** that receives every case of the folder; without it a case goes to the tag
  of the same name; a folder without tags (or with a tag this study lacks) needs `--tag`.
* Tables are merged by column name (**union of columns**): a parameter only one side has stays empty on the other
  side's rows.  Duplicates (same values) are checked **per receiving tag**; `--on-duplicate keep|skip`.
* The learned model is merged (`model.csv`, `nodeSpeed.csv`, `contention.csv`, `speedup.csv`, `scaling.csv`,
  observations); a different value for the same entry is a conflict (`--prefer-model existing|incoming`).
* The plan is shown **before** any question; `-n` shows it and stops.  Tag and case names are validated
  (no `/`, `..`, spaces); the folder must not be in use and is never changed.

Runs: jobs of a dead master are taken over on the next run, once (a case is never started a second time); one that
was lost with the node (power cut, wiped disk) goes back to the queue once instead of ending as FAILED.
* A fresh run of only some tags (`-d -T t`) fills the lowest free numbers first.

## Mistakes and failures: what happens

| Situation | Behaviour |
|---|---|
| Typo in a paramDict key, tag or case | warning/error with "did you mean ...?" |
| Parameter missing in `calculationScript` or `.geo` | `-k` and the run stop before anything starts, with the line to add |
| `containerAllmakeLocal` | ignored (the master does not run in a container) |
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

### Calibration (`-C`): speed and slowdown against busy cores

`-C` measures two things per node.  **A node must be free first**: it is probed before anything runs, and a node on which
other people use more than `calibrationIdleMax` cores (paramDict, default 0.5) is ignored with a warning (the others are
still measured).  The cores a calibration may fill are all cores of the node minus the busy ones: **the utilisation
factor is taken as 1.0** here (`nodeLoadGuard false` switches both checks off).


1. **speed**: the benchmark alone on the node (1 copy) (relative to the fastest node = 1.0);
2. **slowdown against busy cores**: copies run at once (1, 2, 3, 4, then growing steps up to the free cores; a long
   benchmark cannot try every number, the curve is interpolated).  All nodes are measured at the same time, and the
   wall time of each level is divided by the time alone.  Memory bandwidth, caches and clock speed make a core slower
   when its neighbours work; the table `contention.csv` (column `copies` = busy cores) is that curve.

With **no case named** `-C` runs the built-in solver-free benchmark (`benchmark/bench`, a fixed amount of integer work: about 2 to 2.5 minutes per copy;
`--bench-seconds S` rescales it, shorter is less exact): `-C --default` always, and `-C` on a study whose cases have not run yet.  It needs no OpenFOAM, no mesh and no
finished case of your study, runs on every node (also in the container runtime, which is prepared first) and leaves
nothing in the study.  Name one or **several cases** (`-C c1 c5`, any tags) to calibrate with your own solver
instead (they need not have run, the cases the paramDict defines are enough: `-P` lists the names): only those cases run (speed = geometric mean of their times alone, then copies of each up to the free safe
cores); `--default` with names stores that result as the default model; the rank-speedup table is measured only by the
built-in benchmark.  `testCase/openfoam` is built for it.  Before each level the node is
probed: cores that were busy with *somebody else's* work are recorded, the table is shifted by them, and a warning says
that the numbers include that load (repeat on an idle node for the default model).

How the scheduler uses it: for a case that would start on a node the slowdown is
`S(total busy cores) / S(cores of this case alone)`, with `total = other people's busy cores + our ranks (including
this case)`.  So work that other people run on a partly used node slows the estimate down (before, only
over-subscription did), two 8-rank cases and one 16-rank case see the same curve, and the learned cost of a case,
which already contains the contention of its own ranks, is not counted twice.  Beyond the physical cores the factor
grows with `total / cores`.  The feedback bias per node still corrects what the curve misses.

### The node guard: available, full, busy

Every node has **one state**, decided in one place (`parametricStudy/guard.py`) from the same numbers, and the
scheduler obeys it.  The state is in the node table of every run and of `-k`, and in `parametricSuite/load.csv`.

| state | meaning | new cases |
|---|---|---|
| `AVAILABLE` | room for at least one more rank, inside the safe ranks **and** on free physical cores | yes, up to `free` ranks |
| `FULL` | our own cases fill the safe ranks (`cores x utilizationTarget`) | no, until one finishes |
| `BUSY` | other people's work leaves no room | no, until the load has really gone |
| `PREPARING` | container runtime: the container is being made | no |
| `STALE` | the last valid load reading is older than 4 probe intervals (at least 20 s) | no |
| `UNKNOWN` | no valid load reading yet | no |
| `STOPPED` | taken away with `--stop-node` | no |
| `BLOCKED` | a failure that will not go away (container build ...) | no |
| `OFFLINE` | no answer from the node | no |
| `UNUSABLE` | the node answers but has less free disk than `minFreeDiskGB` (default 2) in its temp folder, or cannot write there; the reason is in the problem column | no |

Rules that make it robust:

* **Smoothed.**  The "others" load of the last 30 s (`<= 16` readings) is kept; the planning value is the larger of the
  latest reading and the window mean.  A spike counts at once, a drop only when the window agrees, so a node does not
  flap between `BUSY` and `AVAILABLE`.
* **Our ranks are reserved in full.**  `free = floor(cores - nodeLoadMargin - others - our ranks)`: a case that was
  just started, or is in a serial phase, still holds all its ranks.  (Before, the guess "ranks that have not yet
  shown up" could be wrong in either direction.)
* **Hysteresis.**  `BUSY` starts when others leave no room and ends when others are below 1 core or the total load is
  below 90 % of the safe ranks.
* **Invalid readings are never an idle node.**  A failed reading (`-1`) used to look like 0 busy cores.  Now it is
  dropped, counted, warned about after three in a row, and the node turns `STALE` / `UNKNOWN` until a valid one comes.
* **A node that was away forgets its old readings.**
* **Cores** are the probed physical cores, limited by the node list (`cores` column), so a node you limited to 8 is
  never planned with 24.
* Running cases are **never** touched by any state; the queued cases are planned again every second, so a
  state change takes effect at the next launch decision.  `nodeLoadGuard false` switches the load check off (states
  that do not depend on the load stay).

### Load monitoring

The load is **monitored all the time**, not only at start: every node is probed every `pollInterval` seconds while it
has our cases and every `nodeLoadInterval` seconds (default 5) otherwise; a probe samples the CPU for 1.5 seconds
(`PS_PROBE_SLEEP`) and reports busy cores **in physical cores** (two busy hyperthreads of one core are one core, the unit
of the limit), load average, memory, free disk and the states of our jobs.  A node that does not answer
is re-tried every 10 s.  Every probe feeds the guard and the foreign-load warning; `parametricSuite/load.csv` records
`time,node,state,busy,ours,foreign,free,running_cases` (at most every 30 s per node).  Known limits: *others* is
`busy - our ranks` per reading, so while one of our cases is in a serial phase (meshing, `decomposePar`) it uses fewer
cores than ranks and a little foreign load is hidden; a short burst (a crash handler, a short compile) is still seen
by one reading, so the planning softens it with the 30 s window, and the **warning** needs three readings in a row.
`load.csv` has the readings to judge a node afterwards.

## Waiting for another run (`--wait`)

Commands that change the study (a run, `-a`, `-d`, `-r`, `-R`, `--close-gaps` ...) hold the lock
`parametricSuite/study.lock`, so only one runs at a time.  By default a second one stops with a message.  With
`--wait [SEC]` it waits instead, tries again every SEC seconds (60 without a value) and starts by itself as soon as the
other one is over, like a package manager waiting for the dpkg lock; Ctrl-C gives up.  `lockWait 60;` in paramDict makes
it the default (`--wait 0` stops at once again).  The lock is released by the system when the other command ends, also
after a crash or a power cut, so a waiting command never waits for a dead run.

```bash
allParametric -a -y --wait 120     # queue behind the running study, check every two minutes
```

## History and what is generated (and how to delete it)

`parametricHistory.txt` has **one block per command**, newest at the bottom:

```
2026-12-21 14:20:43  poisson@poisson  -a --on-duplicate skip
    repeated parameter values: 0 run again, 7 skipped
    append: 1 case(s) ex9
    result: 1 done, 0 failed, 0 terminated in 00:00:02
```

The first line is **what was asked** (when, who, the options as typed, without the program name and the study folder).
The lines under it are **what happened**, never a repeat of the options: cases created, decisions about repeats,
the result with its duration, reasons (`-W`).  The start and the end of a run share one block.  Only commands that
change something write to it (not `-l`, `-m`, `-P`, `-n`).

What a study generates and which switch removes it:

| Generated | Holds | Removed by |
|---|---|---|
| `tags/<tag>/parametricStudy`, `paramDatabase`, `parametricLogs`, `parametricStatus`, `[backup..]`, `parametricStudy.xlsx` | results, tables, logs, status | `-x` (a tag only: `-t`; single cases: `-D`) |
| `parametricSuite/` | run state: job list (`jobs.json`), journals of renumber/append, locks, staging | `-x` (it is recreated by the next run) |
| `paramTimings/` | the study's timing model (what the scheduler learned) | `-x --model`, or `--forget-timings` (all, some tags or nodes) |
| `parametricHistory.txt` | the history | `--clear-history` (alone, or with `-x`) |
| everything above | | `-x --all` |

`-x` alone keeps the timing model and the history.  All of them list what goes first, ask for the typed code (`-y`
skips it, no terminal means no), and `-n` shows without deleting.  `-x` refuses while `parametricSuite/jobs.json` still
names jobs (they run, or hold results nobody has fetched): `allParametric -r` finishes them, `--clean-nodes` cleans
the nodes afterwards.  After `--clear-history` the next entry starts a new file.

## Deleting results: the list and the typed code

`-d` (delete earlier results), `-x` (clean), `-t`/`--delete-tags` and `-D` (delete cases) first print a table of **every
case that will be deleted**: tag, case, state, parameters and the comment of the tag from paramDict (`runComment`,
`runTag`, `authorNote`).  The table is printed with `-n` and with `-y` too.

They (and `--forget-timings`) cannot be undone, so without `-y`, on a terminal, a random 5-character code is shown in
bold, in its own colour (theme role `captcha`, default white on red as explicit RGB, so a terminal profile cannot remap it; change it in the theme file), with a bar and a space between the characters, for example
`K | 7 | m | 2 | x`.  It is mixed case (upper and lower), never contains the look-alikes `i I l L o O 0 1`, cannot be copied and pasted, and is case sensitive: read it and type `K7m2x`.  Anything else cancels and nothing is
deleted.  With `-y` there is no question (scripts, cron); without a terminal and without `-y` the answer is no.
Backups (`[backupN]`, the default when starting a run) are not deleted and need no code.

## Colours

Colours come from a JSON profile mapping roles to `rich` styles (`ok warn error title header key value dim pending running
done failed terminated node tag border info captcha`).  The default (`themes/default.json`) is a complete palette of explicit
`#rrggbb` colours for a dark terminal, so a terminal profile cannot remap them: a bright green header bar with dark text,
a white-on-pink captcha, soft green, cyan, amber and red states.  Shipped too: `light`, `colorblind` (Okabe-Ito), `mono`.
Which one is used: `--theme NAME|FILE`, then the variable `PARAMETRICSTUDY_THEME`, then `~/.config/parametricStudy/theme.json`,
then `themes/default.json` (edit this file and the change is used at once).  Only the roles you write need to be in a file;
the others come from the default.  Mistakes in a theme name the role.  `NO_COLOR=1` / `--no-color` switch colour off,
`FORCE_COLOR=1` forces it into a pipe.  The PDF of the notes uses the same colours.

## Output

Every START and result line ends with the counters of the bash engine, e.g.
`START  h0R20/c3 -> node1  (8 ranks)  [running 2, queued 4]`.  The periodic "elapsed" progress line is gone;
look at `-l -v` for the state at any time.

Tables are drawn with `rich`; the Excel workbook (`parametricStudy.xlsx`, also `--excel`) has a Summary sheet,
a sheet with all cases, one sheet per tag (status colours, frozen header, filters, auto widths), the Timings
(observations with their estimate) and the Nodes.  The file is written to a temporary name and renamed, so a
workbook that is open in a viewer is never half-written.

## Differences from the bash engine

Ported: `coreScreening` / `--core-screening` (base case timed with each `coreList` rank count on one node, also in the
container runtime; `--node N`), `continueFromPrevious` (`true` chain or `first` fan-out, see *Chains* above: internal fields of the previous result, boundary conditions of the new case) and `storeAllTime`
(`reconstructPar -time '0:' -noZero -newTimes` on the node).  Not ported: `containerAllmakeLocal` (ignored).

## Container runtime (DAFoam)

`workerRuntime container` keeps the design of the bash engine, driven from the master:

* **One container per node**, named from the node, the source folder and the image
  (`parametricStudy-<node>-<hash>`).  The source tree `containerSource` (`auto` = `$HOME/AM24D038/DAFoam`) is
  bind-mounted at `containerMount`.  `./Allmake` builds **inside** the container (the compiled solver and the
  pip-installed package live in the container's own file system), so the container is what holds the build.
* **Lazy**: a node is prepared only when the scheduler first sends a case there, and a second node only when the
  nodes that are ready or being prepared cannot hold the waiting cases.  Other nodes keep working meanwhile.
  * **New node** (no container): create it, run `./Allmake` once, write a stamp (newest source mtime) inside the
    container, then the case starts.
  * **Old node** (container running, same image, stamp equals the sources): nothing is compiled, the case just solves.
  * **Changed sources** (stamp differs) or `containerAllmake always`: `./Allmake` again in the same container.
    A changed image replaces the container (refused while it is busy with another study).
* The decision and the build run on the node under `flock` on the source folder, so two studies never build the same
  tree at the same time; the second finds the finished build.
* Every case is started with `docker exec` in its job folder below the mount (`tempRoot` of the node must lie
  inside `containerSource`), the results are copied back, the job folder is deleted.
* The container stays after the run (`containerKeep true`, the default) so the next study does not compile;
  `containerKeep false` removes it at the end, `allParametric --clean-containers` removes the kept ones (also the `paramstudy-…` containers of old versions).
* `nodes.conf`: the tempRoot and envScript of a node may start with `$HOME`, `${HOME}` or `~`: it is the home folder
  **of that node** (read once over ssh), so one file works for users with different home folders, e.g.
  `reynolds ssh 4 auto $HOME/.parametricWork $HOME/.parametricStudy.env`.  For `local` the home of this PC.
* Leftovers in the tempRoot of the nodes (OpenFOAM job folders; for DAFoam also the kept containers) of earlier runs, after
  a crash or `kill`: `allParametric --clean-nodes -n` lists them and the size, `--clean-nodes` removes this study's
  (typed code, `-y` skips it).  `--include-others` also removes the not-running folders of other studies or without owner
  in that tempRoot.  Running jobs and results not fetched yet (`-r`) are never touched.
* `allParametric --clean-nodes` cleans every node of this study's leftovers: job folders whose worker is gone and
  whose results are not waiting for a pull, and the kept containers.  Running jobs, results not yet fetched (`-r`
  fetches them), and folders of other studies or users are never touched.  `-n` lists, `-y` skips the captcha.
* `containerAllmake`: `auto` (default, also `true`), `always`, `never` (also `false`).  `-k` tells for every node
  whether the first case will compile.  A failed compile (or timeout, `containerAllmakeTimeout`) blocks only that
  node, the cases go to the others, and the reason is in the log of the failed cases.

* **Image values.**  The defaults are those of the DAFoam image: `containerUser dafoamuser`, `containerMount
  /home/dafoamuser/mount`, `containerEnvScript /home/dafoamuser/dafoam/loadDAFoam.sh` (sourced before every case);
  `containerGroup` is the group that may write the shared tree.  Any other OpenFOAM image works with its own values
  (`testCase/container/system/paramDict` explains both).  `-k` checks that the env script exists in the image: a wrong
  one would stop every case with "foamDictionary: command not found".  `containerAllmake never` is for a stock image
  with nothing to compile; `-k` then says that a container is made at the first case and nothing is compiled.

All cases get `OMP_NUM_THREADS=1` (`ompNumThreads`) and **MPI core binding off** (`mpiBinding none`; `keep` leaves
the MPI default): Open MPI otherwise pins every job to cores 0,1,... so that concurrent cases share the same cores
(measured on `node1`: two cases took 10:37 each instead of 3:20, eight ran at 12 % CPU each).
Peak memory is not recorded in container mode.

### The master inside a container

`allParametric` may itself run in a container with the study mounted from the host:

* The container user must be able to **write** in the study folder (it makes `parametricSuite/`, the history, the results).
  Otherwise a command that changes the study stops at once with the folder, its owner and mode, your uid and groups and
  what to do (`chgrp -R <group> study && chmod -R g+rwX study && chmod g+s study`), instead of a traceback.  Read-only
  commands such as `-m` still work.
* Without `rsync` in that container the files move with `tar` over `ssh` (both ways, automatically); the cases still run on
  the node host or in the node's container and are copied back from the host.
* The model shared by all studies (`models/default`) is only written with `-C --default` or `updateDefaultModel true;`; if
  that folder is not writable the warning says so (use `PARAMETRIC_MODEL_DIR` for a folder the user can write).  A plain
  run never touches it.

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
