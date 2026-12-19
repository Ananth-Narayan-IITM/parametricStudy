# Changelog

## 2026-12-19 — `--append-from`; `-P` numbers; estimates during the run; realistic planned times

- **`--append-from <folder>`** adds the cases of another study folder (other PC, HPC) to this one: next free
  numbers (c1..c8 after c64 become c65..c72), result folders, logs, caseMatrix/paramTable rows, timing
  history and the learned model, merged by column name.  `--tag T` names the target tag; duplicates (same tag
  and parameter values) are kept under new numbers or skipped (`--on-duplicate`, else asked); contradicting
  model entries are shown and one side is chosen (`--prefer-model`, else asked).  The folder is only read; the
  plan is shown first (`-n` stops there); replaced tables are backed up, a failure rolls back, a crash is
  rolled back by the next import.  Names that could leave the folder are ignored.
- **`-P` numbers like the run.**  `No.` is the case number, `Order` the place in the plan; `-P -a` shows the
  numbers of an appending run.
- **Estimates during the run.**  When cases finish, the estimates of the waiting cases are made again (at most
  every 30 s): a tag that reaches 5 finished cases gets estimates, a model-only run switches to planning by
  history, running cases get an estimate, the live factor restarts.  Nothing waits for it.
- **Planned times count later arrivals.**  After the plan, every node is replayed over time with the slowdown
  curves; `-P` shows the replay's times and the estimate recorded at launch comes from it.  Decisions are
  unchanged.  (The learned penalties, which had absorbed the optimism, settle back over the next runs.)
- **`--show-timings`** applies the node speeds, so the typical error is no longer inflated by slow nodes.

## 2026-12-18 — No times without history; one wait message; nothing in the study with `--default`

- **Model mode shows no times.**  A study without history (fewer than 5 finished cases per tag) is placed by
  the model of the nodes; the times it showed came from a single placeholder and were misleading.  `-P` now
  lists node and "starts at once / when a slot is free" (no estimate, start, end, predicted end or load),
  the launch lines carry no `est`, and a line says how many finished cases each tag has.  Placement is
  unchanged.
- **The wait message is printed once per held case** ("Holding <case> for <node>: it finishes earliest there
  ..."), not every minute while the hold lasts.
- **`--calibrate ... --default` leaves nothing in the study**: no `calibration.csv`, no `paramTimings/`, no
  `parametricSuite/`, no history entry (dry runs neither).  The default model keeps its own `model.log`
  (git ignores it, `copyToNodes` and the worker staging leave it alone).
- Tests: the estimates of a study come from `observations.csv`, not from the results.

## 2026-12-18 — One calibration command, and the model schedules a study without history

- **`allParametric --calibrate [cases] [--node N...] [--repeat N] [--default]`** replaces
  `--calibrate --case` and `--calibrate --load`: one run per node gives both the node speed (from the
  alone runs) and the slowdown under load (from the 2, 3 ... copies), always the full ladder, also with
  `--node` (the fastest node with a stored speed runs the case alone as the yardstick).  The names are the
  ones `-P` shows; no case has to be run first.  `--case C` is again only "show one case"; `--load` is gone.
  The results of the calibration cases are not kept.
- **A study without history is scheduled by the model of the nodes.**  With no estimates yet (fewer than 5
  finished cases per tag) but speeds or curves for the nodes (yours, calibrated, or the default model of
  this PC) the planner places the cases by the node speeds and slowdown curves, in queue order, with the smoke
  test.  Every case is assumed to take as long as the calibration benchmark (`~` in the launch lines); one
  global factor corrects that time scale while the first cases finish.  Without any model it is first come,
  first served as before; `scheduling fifo` / `--schedule fifo` switch it off.

## 2026-12-17 — The default model belongs to the PC, not to the engine

- **The engine ships without node data.**  `core/model/` holds only a README; `core/model/*.csv`
  is ignored by git, not copied or deleted by `copyToNodes`, and not staged on the workers.
- **`--calibrate ... --default`** stores the result in `core/model/` of this PC (a node's row is
  replaced or added; `--node N...` measures only some nodes).  Every study on this PC starts from it;
  a study's own `paramTimings/` and `system/nodeSpeed.conf` win (in that order of weakness).
  Without `--default` the result stays in the study.  `PARAMETRIC_MODEL_DIR` moves the folder.
- **Deleting, one pattern**: results commands (`-d -a -b -r -D -t -x`) never touch a model.
  `-x --model` also removes the study's model (`paramTimings/`), `-x --model --default` also the default
  model.  `--forget-timings` clears the study's model (all, some tags, or `--node N...`); with `--default`
  the default model (all nodes or `--node N...`).  All support `-n` and ask for the code.
- The redirect messages for `--calibrate-case` / `--calibrate-load` are gone (they are plain unknown options).

## 2026-12-17 — One calibrate command, `--node`, a base model in the engine

- **New API.**  `allParametric --calibrate --case <cases>` (node speed) and
  `--calibrate --load <cases>` (slowdown under load), with `--node N...` (only these
  nodes: a new node) and `--repeat N` (1 to 9, default 2).  `--calibrate` alone asks for
  one of them.  `--calibrate-case` and `--calibrate-load` are gone (their error message
  names the new form).  `--case` alone still shows one case; with `--calibrate` it is the
  benchmark list.
- **No earlier run needed**: benchmark cases may be named as the paramDict would name them.
- **Several benchmark cases** for the speed (geometric mean); with `--node` the new node is
  measured together with the fastest node that has a stored speed and gets its speed relative
  to that one, so the others keep their ranking.  `--load --node` keeps the rows of the other nodes.
- **Base model in the engine** (`core/model/nodeSpeed.csv`, `contention.csv`; copied to the
  nodes by `copyToNodes`): the speeds and curves of the calibrated nodes are the starting point of
  every study.  Precedence: `system/nodeSpeed.conf`, the study's own calibration, the base model,
  what the history taught, 1.0; the history keeps refining the speeds.
- **Estimates at launch** use the planned duration (which knows the cases that will share the node
  later), so a case that starts first on an empty node is no longer estimated far too short; this
  raises the "Estimate error" of runs with load curves back to its real size.

## 2026-12-16 — `-x` cleans every tag folder

- `-x` (without `-T`) removed `parametricSuite/` and the merged results but only the tags listed in
  `tagCases`; the results of a tag folder that was not listed stayed behind as orphans.  It now cleans
  every tag folder that has generated data; the clean plan (`-x -n`) lists them as "not in tagCases"
  and shows the number of finished cases per tag, the history names them.  `-x -T tag` still touches
  only the named tags.

## 2026-12-16 — Load of the nodes: history column and `--calibrate-load`

- **Every finished case records its load** (`load` column of `paramTimings/observations.csv`):
  the mean number of ranks of the other cases of the run on the same node while it ran
  (0 = alone).  This also works with `scheduling fifo`.
- **`--calibrate-load [cases...] [--repeats N]`**: runs 1, 2, 3 ... copies of the named
  finished cases at the same time on every node (up to the safe ranks, never more; one
  case on a node that is as small as the case), compares them with the case alone and
  stores the slowdown of each node as a curve in `paramTimings/contention.csv`.  Several
  benchmarks (4-rank and 8-rank cases, or 16) are measured per node, plus a mix.  A level
  waits for free CPUs (load guard).  The report gives slowdown, throughput and the number
  of copies that give the best throughput per node.
- **Estimates and plans use the curves**: the recorded walls are corrected to "alone",
  the planner multiplies by the slowdown of the node at the planned load (so it no longer
  packs one node until it crawls) and `-P`/the launch messages show durations that include
  it.  Without `contention.csv` everything behaves as before.  `--show-timings` lists the
  curves.
- Verified on real DAFoam containers (this PC + taylor): taylor slows a 4-rank case by
  1.05x with one other case, 1.57x with two, 1.73x with three, 1.94x with four.

## 2026-12-16 — Fixes from the first real multi-node planned run

- **Planner no longer waits for ever on a slow node.**  A running case that took longer
  than estimated was treated as "about to finish" (15% of its estimate left), so the
  planner kept reserving the busy node while other nodes were idle.  The scheduler now
  learns a slowdown factor per node during the run (finished cases and overrunning
  cases), applies it to the node speed and to the remaining time, and assumes a case
  that overruns needs a quarter more of its elapsed time.
- **`--calibrate` run 2 failed on remote container nodes.**  Run 2 switched
  `containerAllmake` off to compile once, but a remote worker compiles inside its own
  container, which is gone after run 1.  Only the local compile is skipped now.  The
  log of a failed calibration run is kept in `paramTimings/calibration.logs/`.
- **Smoke test:** a smoke case whose planned node has no free CPUs goes to another node.

## 2026-12-16 — Real tests on taylor (host OpenFOAM and DAFoam container)

- `--plan` numbered the cases after the existing results, but a normal run backs
  them up first and numbers from 1; the plan now shows the names the run will use.
- Verified with the real solvers (`ehdFoam_b2R4` on the host, `ehdFoam_b4R11` in the
  DAFoam container) on this PC + taylor: first-come run, `--calibrate`, planned run
  (smoke test, estimates), `-X` through ABORT, `--stop-node --terminate`,
  `--start-node`, Ctrl-C and `-r`; nothing was left on the nodes.
- `testCase/container/system/paramDict` lists `terminateWait`.
- The random-scenario test prints the scenario output when it fails.

## 2026-12-16 — --stop-node / --start-node

- `--stop-node N...` takes nodes away from a RUNNING suite: nothing new is started
  there and the scheduler plans the waiting cases without them; the running cases
  finish.  `--terminate` stops those cases at once and counts them FAILED (`-r` runs
  them again).  `--start-node N...` gives the nodes back.  A comment is asked for
  (or `-W`) and written to the history.  The state exists only for the running
  suite; the next run uses `system/nodes.conf`.
- `--terminate` next to `--stop-node` is a modifier; alone it is still `-X`.

## 2026-12-16 — Hardening after tests on a second real node (cavitation)

- A failed launch on a node is repeated up to three times before the node is given
  up (one ssh hiccup used to remove the node for the whole run).
- Cases that were not started (smoke test failed, no capacity) are FAILED with exit
  code 125, "not started".
- Node speed values must be between 0.001 and 1000; anything else is ignored and
  reported by `-k`.  An estimate is never printed as 0.000.
- If the planner itself fails, the study continues in queue order with a warning.
- The result table says "Cases ran for" (first start to last end) next to the suite
  duration.
- New tests: random inputs for the estimator and planner (mawk and gawk must agree),
  damaged history files, unwritable history, a broken planner, failed launches, and
  `tests/bin/soak_sched.sh` for random whole-suite scenarios.

## 2026-12-16 — Times in the suite plan and summary; -X uses the file ABORT

- The suite plan and the resume plan show the **start time**; the summary shows start
  time, end time and duration.  `Started`, `Finished` and `Elapsed` are written to the
  history entry of every completed, failed or interrupted run.
- `-X/--terminate` no longer sends a signal.  It creates the empty file `ABORT` in the
  working folder of the case; the controlDict of the case makes OpenFOAM write its
  data and stop (a kill lost the data of the current write time).  It waits up to
  `terminateWait` seconds (default 120) and never kills; a solver that is still
  writing is recorded as terminated when it ends.  `TERMINATED.txt` says that the
  solver stopped through the file ABORT.

## 2026-12-15 — Scheduling by history, node ranking, smoke test

- The engine records how long every finished case took (`paramTimings/`, kept by
  `-d`, `-t`, `-x`; earlier tag tables are imported at the first run).  With at
  least 5 finished cases per tag it estimates new cases from their parameters and
  starts the longest first, each on the node where it finishes earliest, with the
  ranks of a node reserved for the whole run (backfilling).  Without history the
  order is unchanged.  `scheduling fifo` / `--schedule fifo` switches it off.
- Smoke test: the 2 cheapest cases start first on different nodes; the rest follows
  when one of them has finished fine, or after 120 s.  If every smoke case fails nothing else is started;
  the rest is marked FAILED and `-r` runs it after the fix.
- New: `-P/--plan` (what would run where and when; read-only), `-C/--calibrate`
  (same case on every node, no time limit, ranks the nodes),
  `--calibrate-case`, `--show-timings`, `--forget-timings`, `--schedule`.
- `system/nodeSpeed.conf` is your own node ranking and always wins; checked by `-k`.
- New keys: `scheduling`, `smokeCases`, `smokeWait`, `smokeFailFast`, `minSamples`,
  `timingHalfLife`.
- A planned run ends with the utilization of each node and the estimate error; the
  history entry records them.  Peak memory per case is sampled on the nodes.
- Fixed (single-machine runs): a run with tags of different rank counts could stop
  with "No local capacity" when a case with more ranks was waiting for a case with
  fewer ranks to end.  The scheduler now looks once more before giving up, and cases
  that really cannot start are marked FAILED ("not started: no local capacity") so
  `-r` runs them.
- `--plan` creates no folders on the nodes (it skips the writable-folder check).
- `tests/run_tests.sh -j auto` uses half of the CPUs (more made timing tests flaky).
- Version 2.2.0.

## 2026-12-13 — Fixes found by testing local + taylor, host and container mode

- `-k` no longer asks the local node of a container study for docker and the
  image: it is the master container itself and is checked for OpenFOAM only
  (sync this engine version to the master; older copies still report 2 errors).
- Inside a container the engine now uses `umask 0002`, so everything it creates
  (results, recovered files, suite folders) stays writable for the host user of
  the shared group; before, folders were mode 755 and could not be deleted from
  the host without root.
- Worker containers kept after a failure (`containerKeepOnFailure`) are
  remembered in `parametricSuite/kept.suites`; the next run of the same case
  directory (`-r`) removes them and their temp folder when it finishes cleanly,
  instead of treating them as another suite's.
- `tests/run_tests.sh -j N` runs the tests in parallel (full suite about 2 min).

## 2026-12-13 — Results-only tag deletion, repeat decisions, partial results by default

- `-t` now deletes only the **results** of a tag; the tag stays in `tagCases`,
  `tagNodes.conf` and on disk, so it can be rerun at once.  `--unlist` also removes
  it from `tagCases` and `tagNodes.conf`; `--purge` additionally deletes the folder.
- Removed `-N` / `--renumber` and `-f` / `--force`: use `-t <tags>` then
  `--renumber-tags <tag> -S 1`.  The old spellings print where to go.
- Removed `-s` / `--save-on-failure` from the help: partial results are always
  written (failed cases are `FAILED` rows), nothing is asked at the end of a run, so
  `-r` can rerun exactly those.  `-s` is still accepted and ignored.  A tag with
  failed rows is not merged until they are rerun.
- Cases whose parameter values already exist in any tag are shown with the comments of
  both cases before anything runs; per case: run again / skip / abort (R / S for all).
  Without a terminal the run aborts and explains how to proceed.  Replaces the warning.
- Recovered-file size is printed as `29 MB copied`; no "Distributed execution failed"
  message after Ctrl-C.

## 2026-12-13 — Study type derived from geoParameters; parameter summary

- `studyType` is no longer needed: no `geoParameters` = `parametricStudy`; all
  parameters geo = `gridIndependence`; a mix = `gridIndependence+parametricStudy`.
  The old `meshParameters` form still works and is flagged by `-k`.
- Mixed studies work: geo parameters go to the `.geo`, the others to
  `calculationScript`, in one run.
- New **Parameter summary** before every run (study type, where each parameter is
  changed, its values, case count / sets rows) followed by the combination table.

## 2026-12-13 — Captcha confirmation

- Deletions, renumbering, merging and cleaning now show what is lost and ask for a
  random 6-character captcha (`w | 3 | Q | 2 | t | w` -> type `w3Q2tw`): letters of
  both cases and digits, never `0 O o 1 l I`, always at least one capital, one
  small letter and one digit.  Replaces typing the tag/case name.
  `PARAMETRIC_CONFIRM=math` keeps the arithmetic question.
- Tests: `tests/captcha.test.sh` (shape, no look-alikes, randomness, display) and
  the prompt tests on a pseudo terminal.

## 2026-12-13 — Terminate a running case on purpose

- `-X` / `--terminate <case...>` with `-W` / `--reason "text"` stops the solver of
  one running case (local, on a node, in a container) while the suite continues.
  The reason is asked for when missing and is required.
- The case counts as finished (DONE, "terminated manually by <user>: <reason>"):
  its files are archived (latest time reconstructed, or `processor*` kept) and pulled
  back to `tags/<tag>/parametricStudy/<case>`, with `TERMINATED.txt`.  The reason is
  in the status, result table, history, `-c`, `-l`, `-m`.
- Tests: `tests/terminate.test.sh`.

## 2026-12-13 — geoParameters, --check and guards

- `geoParameters (Nx Ny);` declares parameters that are variables of the `.geo`
  file; they are changed with `sed` in the case's copy of `meshFile` (indentation
  and trailing comments kept).  Works in `parametricStudy`; `gridIndependence`
  keeps using `meshParameters`.
- A run, rerun or resume now stops before starting when a parameter cannot be
  changed (not in `calculationScript`, not in the `.geo`, `#calc`, no value list,
  bad `sets` rows) and prints the line to add.  `replace_param` no longer
  succeeds silently when nothing matched.
- `-k` / `--check`: full pre-run report (keys, tags, parameters, case counts,
  positional `tagNodes.conf`, disk, cores, every node over ssh).
- Unknown paramDict keys are warned about with a suggestion.
- `-a` warns about new cases that repeat existing values; `-r` warns when the
  stored matrix values are no longer in the paramDict lists.

## 2026-12-13 — Power-cut safety

- A renumbering is journalled; if the machine dies half way, the next command
  that takes the suite lock rolls it back (`parametricSuite/renumber.journal`).
- Running jobs are recorded in `parametricSuite/running/`.  After a master power
  cut or kill, `-r` (or a new run) finds them: finished jobs are pulled, running
  ones are stopped and their partial files copied to
  `tags/<tag>/parametricWork/<case>`, node work folders are removed.
- Partial files of a case that is rerun move to `tags/<tag>/parametricRecovered/`
  instead of being deleted; `-x` and `-t` clean that folder.
- Local workers no longer inherit the suite lock; the lock waits up to 3 s for a
  just-killed master's children.
- After Ctrl-C, cases the local workers marked as generic failures are relabelled
  "interrupted by user".
- `tests/crash.test.sh`: master kill with live workers, finished-meanwhile jobs,
  slave power loss, renumbering cut at every step.

## 2026-12-13 — UX: colours, compact metadata, remote -c, type-to-confirm

- Colours adapt to light/dark terminals (`COLORFGBG`, `PARAMETRIC_THEME`);
  `[INFO] [ OK ] [WARN] [FAIL]` and every state word are coloured in all tables.
- `--metadata` is compact: two-column settings, one row per tag and per case
  group, wrapped cells, `*` marks cases whose comment differs from the tag's.
- `-c <case>` for a case running on another node shows its details and the
  node's live log (ssh or local worker).  `parametricSuite/running/` records
  where each running case lives.
- Deletions ask you to type what is lost (tag names, `delete N`, folder name);
  `PARAMETRIC_CONFIRM=math` restores arithmetic questions everywhere.  Prompts
  are redesigned.

## 2026-12-13 — CLI redesign, resume and recovery fixes, test suite

### Options (see README section 13)

- New short forms for the common commands: `-m` metadata, `-l` status, `-r`
  resume, `-t` delete tags, `-N` renumber, `-S` start, `-f` force, `-M` merge,
  `-T` tag filter, `-n` dry run, `-H` history, `-V` version.  Short flags can be
  bundled (`-yn`), `--name=value` works, and a flag inside a list option no
  longer ends the list.
- `-r` now means `--resume` (was `--rerun`); rerunning named cases is `-R`.
  Renamed: `--suite-status` -> `--status`, `--rerun-unfinished` -> `--resume`,
  `--renumber-cases` -> `--renumber`, `--remove-tag-dirs` -> `--purge`.  The old
  long names still work.
- Removed: `-R` as reset-sequence and `--reset-sequence` (the next number was
  always recomputed from disk; the command only wrote an unused file; it now
  prints a notice), `--run-info` and `--tags` as documented options (aliases are
  still accepted), and the bare word `rerun`.
- Invalid combinations are rejected before anything runs: two commands, a run
  mode with a command, `-a` with `-d`, and modifiers a command does not use.
  Missing values, bad ranges and start numbers, and case directories that
  contain a space (foamDictionary cannot read them) get clear messages.
- Case directory may follow a list option; `-r` with case names points to `-R`.
- The banner shows the command instead of `Mode --backup` for non-run commands.
- `-e` writes a managed block (PATH + tab completion) to `~/.bashrc`, is
  idempotent, migrates the old entry, and tells you to `source ~/.bashrc`.  `source allParametric -e` applies it to the current shell.  Sourcing
  anything else is refused without closing the shell.
- New `core/completion.bash`: completes options, tag names, case names and case
  directories.  `--completion` prints it.
- New `-H [N]` shows the newest history entries; `--version`.
- New `--dry-run` for `-x`, `-R`, `-r`.

### Bug fixes

- `--delete-tags` on the last remaining tag failed with "Cannot delete every
  tag".  Any tag, including the last one, can now be deleted.  No backup is made
  by `--delete-tags` or by renumbering any more.  `tagCases` is edited in place
  (multi-line lists, comments kept).  The positional `tagNodes.conf` lines of
  deleted tags are removed so the remaining tags keep their nodes.  Tag folders
  that are no longer listed can be removed with `--purge`.  A damaged tag no
  longer blocks deleting a healthy one.
- `--rerun-unfinished` only reported the first finished case and showed the wrong
  node: `SUITE_REPORTED` / `SUITE_CASE_NODE` were not associative arrays in that
  command.  Fixed.
- `--rerun-unfinished` reran cases that were already DONE and archived when the
  tag database had not been written.  They are now only finalized.  Stale
  archives/workspaces of rerun cases are removed first.  Works for plain
  (untagged) studies too.  Needs `-y` without a terminal (was silently
  cancelled).
- Stopping a distributed run deleted the partial files on the worker nodes
  before they could be copied.  Ctrl-C now stops the jobs, copies the workspace
  of every running case to `tags/<tag>/parametricWork/<case>`, and only then
  removes the node work areas.  Failed remote cases are archived on the master
  like local failures.  rsync recovery uses `BatchMode` and `ConnectTimeout`.
  Stopped cases are marked `FAILED (interrupted by user)`; exit status `130`.
- Renumbering: a new name that exists in **another tag** was not detected; the
  rename is now two-phase (so overlapping ranges work), undone on failure, and
  also renames `<case>_mesh.txt`.
- `--delete-cases` with the same case twice, and `--status` for plain studies.

### History and metadata

- Every history entry records `By: user@host` and the command line as typed.
  Deleted cases and tags are recorded with their run tag, comment and note;
  renumbering lists every `old -> new` name; runs and resumes list cases per tag,
  per-tag results, failed cases with reasons and the elapsed time; stops list
  finished / stopped / never-started cases and recovered paths.  One entry per
  command instead of one per case.
- `--metadata` adds **Case groups**: cases in ranges that share tag, run tag,
  comment and note, with states, flagged when a case ran with a comment that
  differs from the tag's current `paramDict`.  It is read-only.
- `--status` is a live table (done / failed / running / queued, range, next
  case).

### Tests and examples

- `tests/run_tests.sh`: ~900 assertions (CLI parsing, every command x every
  modifier, every command pair, delete tags, renumbering, resume, interrupt and
  recovery over an SSH test double, prompts on a pseudo terminal, history,
  metadata, export and completion).  `-q` skips the slow runs.
- `testCase/openfoam/system/paramDict` lists every key with defaults, allowed
  values and where it applies.

## 2026-12-12 — Per-tag renumbering and custom start number

- Added `--renumber-tags <tag...>` to renumber the cases of selected tags
  without deleting the tags.
- Added `--start N` to `--renumber-cases` and `--renumber-tags`.  The default is
  1; when omitted in an interactive shell, the command asks for the start
  number.
- Case names are global across the suite, so multiple tags in one command
  continue the sequence.  Run the command once per tag with different `--start`
  values to give each tag its own starting number.

## 2026-12-12 — Expanded metadata report

- `--metadata` now prints all non-empty main `paramDict` details, the suite
  summary, and an All tags table with per-tag comments and case counts/status.
  It is the single place to inspect solver, parameters, tag settings,
  distributed/container settings, run metadata, and tag progress before
  deciding what to delete, clean, merge, or renumber.
- Values are normalized for readability (paths, time zones, and lists).
- Added an **All tags** table that lists every tag directory under `tags/`,
  including tags not listed in `tagCases`, with wrapped run tag/comment/note
  details and case counts/status.
- `--metadata` no longer aborts when a tag in `tagCases` is missing its
  directory or `system/paramDict`; it shows the missing tag in the table and
  continues.
- `--metadata` now stops after the **All tags** table; detailed per-tag
  sections are no longer printed.

## 2026-12-12 — Case renumbering, tag deletion, and plain-text history

- Added `--renumber-cases START-END` to delete selected tags and compact the
  remaining cases into a new global sequence starting at 1.  It rewrites
  archives, status files, work directories, case-specific logs,
  `caseMatrix.csv`, `paramTable.csv`, and `jobId`, rebuilds suite metadata, and
  creates a metadata backup.
- Added `--delete-tags <tag...>` to remove one or more tags from `tagCases` and
  delete their results, including merged main rows and archives.  Tag
  directories are kept unless `--remove-tag-dirs` is given.
- `--tag` and `--tags` now accept multiple tags without quoting.
- `--renumber-cases` aborts if a tag to delete contains a kept case; use
  `--force` to override.
- Changed the history file to plain-text `parametricHistory.txt` with the newest
  entries at the top.  Existing `.md` history is migrated and removed.
- Rewrote `allParametric --help` to be concise and point to `testCase/` for
  complete configuration examples.
- Expanded `testCase/openfoam` and `testCase/container` `paramDict` files to list
  all engine options and defaults.

## 2026-12-11 — Run history and varied safety questions

- Added the run history file in the main case directory.  It records suite
  runs, appends, deletes, cleanups, merges, reruns, tag finalization, and case
  deletions with timestamps, tag names, case names, and run metadata.
- The history file survives `--delete`, `--clean`, and `--merge-tags`.  Nested
  tag cleanups and reruns write to the same main history file.
- Deletion safety questions now randomly use addition, subtraction,
  multiplication, or division instead of only addition.
- Existing cases without a history file are unaffected; the file is created on
  the first change.

## 2026-12-10 — Deletion safety questions

- `-d` / `--delete` now asks for confirmation before removing previous results.
  An empty or wrong answer exits without deleting anything.
- `--delete-cases`, `--merge-tags`, and `--clean` now ask a simple arithmetic
  question instead of a y/N prompt.  `--yes` skips the question for automation.
- `--clean` now also asks before removing generated work, log, status, scaling
  folders, and temporary files.
- Non-interactive deletion without `--yes` is refused.
- Existing database and archive formats are unchanged.  Old tables without a
  `tag` column are still accepted and are upgraded during the next merge.
- `--delete-cases` on a merged case now removes the matrix and table rows
  directly, so it also works when a later tag batch added parameters that the
  main `paramDict` does not list.
- `--clean --yes` now skips the interactive scope question and uses whole-suite
  cleanup as documented.

## 2026-12-10 — Run metadata, safer deletes, and second-batch tag merge

- Added `--metadata` (alias `--run-info`) to print the main `runTag`,
  `runComment`, and `authorNote`, followed by each tag's values.
- `--case` now shows the stored `runTag`, `runComment`, and `authorNote`, and
  every suite run prints the same metadata block at the end.
- `--delete-cases` and both `--clean` scopes now print the affected case/tag
  metadata before asking for confirmation.
- Fixed merging a second batch of tags after an earlier merge.  The main
  `caseMatrix.csv` and `paramTable.csv` are now expanded by column name, so new
  parameters or `calculationScript` keys from later tags no longer cause a
  layout-mismatch failure; existing rows receive empty values for new columns.
- `system/tagNodes.conf` now allows fewer lines than `tagCases`: a missing line
  defaults to `all` and prints a warning.  Extra lines are still rejected.

## 2026-11-28 — Test case split and container example

- Split `testCase` into `testCase/openfoam` and `testCase/container`.
- Added `testCase/container`, a reduced DAFoam `h0R20` example with a 20 × 40
  mesh, `nContinuation = 5`, six T cases, `workerRuntime container`, and
  `tagMerge true`.
- Added a top-level `testCase/README.md` describing both examples.
- Made whole-suite `--clean --yes` remove `parametricSuite` unconditionally once
  all tag and merged results are cleaned.
- Sanitized commas in all CSV metadata fields, so run tags/comments such as
  `1e-7, Primal tolerance` no longer shift result-table columns.
- Fixed container worker launch/status handling and host permissions for
  mounted source files, including `./Allmake` logs and `PULL_COMPLETE`.
- Updated `testMultiNode` to default to `testCase/openfoam` and accept
  `--case-source`.
- Fixed SSH from inside `daFoamContainer` by staging host SSH config/keys in a
  group-readable `.ssh-dafoam` directory and installing them into the container
  at startup, avoiding UID/ownership and name-resolution failures.
- Expanded README with a distributed/container troubleshooting runbook:
  master/slave responsibilities, `ssh-copy-id`, `.ssh-dafoam`, `envScript`,
  container `loadDAFoam.sh`, processor-count checks, temporary paths, cleanup,
  and common errors.
- Improved remote cleanup diagnostics and container removal so empty nodes do
  not report misleading cleanup failures.
- Added interrupt cleanup so `Ctrl-C` kills local solver process trees and stops
  active remote container workers instead of leaving Python/MPI processes behind.
- Remote `.parametricWork` cleanup is now automatic: removed after a successful
  suite, before a `--delete` run, and by whole-suite `-x --yes` cleanup.
- Fixed remote `.parametricWork` leftovers caused by container-created
  directories that were not group-writable: workers now run with `umask 0002`,
  cleanup removes the tree before stopping worker containers, and falls back to
  `docker exec -u 0` or a one-shot root container when the SSH user lacks
  permission.
- `testMultiNode` now verifies that every slave temp root is removed.
- Fixed removal of multiple worker containers per node: Docker returns one
  ID per line, and passing that list unquoted made the remote shell treat every
  ID after the first as a command.  The IDs are now collapsed to one line, and
  cleanup verifies that no worker container is left running.  Orphaned workers
  from earlier interrupted suites no longer keep writing into `.parametricWork`
  and recreating it after cleanup.
- Added tar fallbacks for local worker preparation and the `testMultiNode` copy
  path so a master running inside a container without `rsync` can launch both
  local and remote container workers.
- Rewrote and expanded the distributed/container documentation into a complete
  runbook: full host and container SSH setup (`ssh-copy-id`, `~/.ssh/config`,
  `.ssh-dafoam`, a complete `daFoamContainer` template), `envScript` creation
  and testing, container parameters and `Allmake`, temporary paths and their
  full cleanup lifecycle, abort behaviour, copy-paste diagnostics, and a much
  larger error table.
- The local distributed node now reports `<caseDir>/parametricSuite/jobs` as
  its temp root and no longer creates an unused `~/.parametricStudy`.
- Added live case counters to launch, completion, and progress lines, for
  example `[running 2, queued 5]`, plus `Running [n]` / `Queue [m]` labels.
- Added load-aware distributed admission control: the scheduler samples
  `/proc/stat` on each node and skips a node with fewer than
  `processors + nodeLoadMargin` free cores.  The Nodes table shows `Free`
  cores, and the suite prints a rate-limited `Waiting for free cores` message
  instead of oversubscribing a busy machine.  `nodeLoadGuard false` disables
  the check.
- Cleanup now treats other suites on the same node as protected: it removes
  only the current suite's containers and job directory when another suite
  shares the temp root, and only removes its own containers when foreign
  workers are running.
- `cores auto` now resolves to **physical** cores (unique socket/core pairs
  from `lscpu`, clamped by CPU affinity and cgroup quota) instead of `nproc`.
  The safe rank budget is `floor(cores * utilizationTarget)` (default 0.9), so
  the scheduler no longer fills every hyperthread.
- Tags may use different `processors` values.  The scheduler tracks active
  ranks per node instead of case slots, and the suite plan shows the per-tag
  rank counts.
- Added positional `system/tagNodes.conf` for tag placement: line N maps to the
  Nth `tagCases` entry, node names only, `all` for every node.  The scheduler
  tries preferred nodes first and overflows to any node with capacity when
  `tagAffinityFallback true` (default), keeping the cluster work-conserving.
- The Nodes table now shows budget cores, physical cores, safe ranks, free
  CPUs, and active ranks; capacity messages report ranks and safe targets.
- Added `storeAllTime yes|no` (default `no`).  With `yes`, a parallel case is
  reconstructed for all written times (`reconstructPar -time '0:' -noZero
  -newTimes`) before archiving, so every numbered transient folder is kept under
  `parametricStudy/<case>/`.  `no` preserves the existing archive behaviour.
- Added `--rerun-unfinished` (alias `--resume`) for tagged suites.  It scans the
  case index and reruns every case that is not `DONE` with an archive and a
  parameter-table row, reusing the original case names and numbers.  `--dry-run`,
  `--yes`, and `--tag` are supported; missing case matrices are reported instead
  of rerunning with the wrong parameters.
- `availableCores auto` now resolves in the normal (non-tagged) engine path and
  in `--rerun`/`--rerun-unfinished` tag engines, not only in tagged suites.  This
  fixes reruns failing with `availableCores must be a positive integer` after
  the test cases switched to `availableCores auto`.
- `--rerun-unfinished` now builds a resume queue and runs it through the normal
  scheduler (local parallel or distributed, with per-tag processors, affinity,
  load guard, and `maxConcurrentCases`) instead of rerunning cases one by one on
  the master.  Only unfinished cases are queued; case numbers are preserved and
  affected tags are finalized/merged afterwards.
- Fixed CPU sampling for nodes with large `/proc/stat` jiffy counters.  `awk`
  printed values such as `2.52973e+10` in scientific notation, which caused
  `integer expression expected` errors and empty or incorrect free-core counts.
  The sampler now emits plain integers with `printf "%.0f"`.
- Free-core totals are now scaled by the node's effective CPU capacity and
  clamped to its configured `cores` budget, so a container-quota node no longer
  reports more free CPUs than it can use.
- Capacity-wait messages are now suppressed while the suite has active cases.
  They appear only when the suite has nothing running and still cannot launch
  (external load or another job/suite), and can be disabled with
  `capacityWaitReport false`.
- `Ctrl-C` now stops the scheduler fill loop immediately instead of launching
  another batch of cases before the interrupt is noticed.
  Added a complete CLI reference to the README and refreshed `--help`: run
  modes, case commands, recovery, tagged-suite options, cleanup, an
  availability matrix, workflows, paramDict keys that change CLI behaviour,
  companion commands, and exit status.
- Documented and finalized the example test cases for the current model:
  `availableCores auto`, `utilizationTarget`, per-tag `processors`,
  positional `system/tagNodes.conf`, `storeAllTime`, and
  `--rerun-unfinished`.
- Fixed the load-guard message: it now appears only when a free slot exists but
  the node has fewer than `processors + nodeLoadMargin` free cores, and it
  reports free cores instead of busy cores.  Saturated slots no longer produce
  a misleading "Waiting for free cores" message.
- Fixed free-core accounting when a node's configured `cores` budget is smaller
  than `nproc`: the idle fraction is now scaled by `nproc`, not by the budget,
  so external CPU load is detected correctly.
- `logTimeZone` is now exported as `TZ` for the whole case process tree, so
  solver and `runScript.py` timestamps are local time as well.  Known zones
  fall back to a fixed offset when the container has no zoneinfo database.

## 2026-11-28 — Container worker runtime

- Added `workerRuntime openfoam|container` to choose host OpenFOAM or daFoam
  container execution.
- Added container configuration: `containerImage`, `containerUser`,
  `containerSource`, `containerMount`, `containerEnvScript`,
  `containerGroup`, `containerShmSize`, `containerAllmake`,
  `containerAllmakeLocal`, `containerAllmakeTimeout`, and
  `containerKeepOnFailure`.
- Container workers use one persistent container per node, compile once with
  `./Allmake`, and run each case through `docker exec`.
- Added tar-stream fallbacks for code/template sync and result pulls when the
  master runs inside a container without `rsync`.
- Container temp roots are required to be inside `containerSource`; container
  paths are translated through `containerMount`.
- Added automatic container cleanup and optional retention on failure.
- Documented container runtime setup, Docker mounts, SSH credentials, and
  `testMultiNode --runtime container`.

## 2026-11-28 — Distributed tagged-suite execution

- Added optional distributed execution controlled by `distributed` and
  `nodesFile` in the main `system/paramDict`.
- Added `system/nodes.conf` with one entry per node:
  `name transport rank cores tempRoot`.
- Added automatic `nproc` discovery and per-node slot calculation.
- Added balanced scheduling across all configured nodes, with node rank as the
  tie-breaker, while preserving the global tag queue and global case numbering.
- Added passwordless SSH preflight, detached `setsid`/`nohup` workers, reusable
  per-tag base directories, and isolated per-case job directories.
- Added `PULL_COMPLETE`: the master pulls a result only after the worker has
  written the archive, status, logs, and metadata.  Pulls use a staging
  directory and atomic move; partial archives are never accepted.
- Added failure markers and no automatic retry.  Node loss marks affected cases
  failed while remaining nodes continue.
- Added `nodeAlias`, `transport`, `suiteId`, and `jobId` metadata to
  `paramTable.csv`; `cases.csv` now records node and failure reason.
- Suite output now shows `Tag`, case, state, node, and parameters.
- Suite progress now follows the untagged display: `Launching ...`, and on
  completion `Completed/Failed ... at <time> on <node>`, followed by the
  currently running and queued `tag/case@node` lists.
- Node labels now prefer the host identity (`PARAMETRIC_HOST_NODE`, then host
  user in a container) instead of the random Docker container hostname.
- Suite case and summary tables now auto-size their columns to the terminal
  width, preventing long tag names from colliding with adjacent columns.
- Added remote job/base cleanup for whole-suite and filtered cleanup.
- Added `copyToNodes` synchronization of engine code and tag templates using the
  same `system/nodes.conf`.
- Restored the legacy `copyToNodes` workflow: `user host [port] [remote_dir]`
  entries and the built-in node list are supported again.  A missing nodes file,
  or a nodes file with only local entries, falls back to that legacy list so the
  engine can be synchronized to the existing worker nodes.
- Added `testMultiNode`, a throwaway-case verification that runs the distributed
  suite, checks `PULL_COMPLETE` markers, validates node metadata in the merged
  table and archives, and confirms that multiple configured nodes were used.
- Improved SSH preflight errors with the failing `ssh` output and actionable
  hints, and documented passwordless SSH, Docker host networking, and the
  `local` versus `ssh` node distinction.
- Added an optional per-node `envScript` field so remote workers can source the
  OpenFOAM environment before running.  This fixes non-interactive SSH failures
  where `foamDictionary`, the solver, or `mpirun` are not in `PATH`.
- Updated `allParametric --help` and README with node configuration, scheduling,
  synchronization, pull, failure, and metadata behavior.

## 2026-11-28 — Documentation pass

- Reworked `allParametric --help` into run, case, tagged-suite, and cleanup
  groups, with explicit tagged examples.
- Expanded the README with an end-to-end tagged workflow, suite file reference,
  merged/append/cleanup behavior, updated module and output layout, and revised
  tagged and single-study smoke tests.
- Documented the `tag` column, `tagMerge`, `--merge-tags`, `--suite-status`,
  whole-suite cleanup, filtered cleanup, and merged-case `--case`/`--rerun`
  behavior.
- Documented that `parametricSuite/` is kept for status reporting and removed
  when cleanup leaves no cases.

## 2026-11-28 — Tagged study suite

- Added tagged studies controlled by `tag` and `tagCases` in the main
  `system/paramDict` (replacing the earlier `tagedStudy`/`tagedStudies` names).
- Added a suite case table showing tag, case name, state, and parameter values.
  The table is printed before the run and again at the end, with live
  `RUNNING`/`DONE`/`FAILED` transition lines while cases run.
- Added `caseList` to the suite summary and `parametricSuite/cases.csv`.
- The suite summary now prints per-tag counts, state, and the list of cases that
  belong to each tag.
- Added a `tag` column to `paramTable.csv` and `caseMatrix.csv` in merged main
  databases; per-tag tables also record their tag.
- Added optional `tagMerge`: collect all tag results into the main
  `parametricStudy/` and `paramDatabase/` and delete tag result folders after a
  successful merge.
- Added `--merge-tags` for an explicit incremental merge. Existing main cases
  are kept, new cases are added, and rerun cases replace their older main rows.
- `--case`, `--rerun`, and `--delete-cases` work for cases already merged into
  the main result tree.
- Added a configuration `Tag` line in normal and tagged runs.
- `--clean` in tagged mode asks for whole-suite or individual-tag cleanup.
  Whole-suite cleanup removes generated result folders for all selected tags,
  removes the merged main result tree, and deletes `parametricSuite/` once no
  cases remain. Filtered cleanup removes only the selected tags and their merged
  main cases.
- Appending after a merge updates the suite index/summary with both merged and
  new cases.
- Empty generated folders left by a merge, such as an empty `parametricLogs/`,
  are removed.
- Each selected tag keeps independent `parametricStudy`, `paramDatabase`,
  logs, work and status directories.
- Added one global case queue across tags, with a shared processor budget and
  round-robin tag scheduling.
- Case numbering is global: next case = highest existing case across all tags
  and merged main cases, plus one. `--reset-sequence` is the explicit form of
  this default.
- Added `--delete-cases` for arbitrary case removal, including per-tag database
  and table rebuilds.
- Added `--tag`, `--tags`, `--suite-status`, and a suite lock under
  `parametricSuite/suite.lock`.
- Updated `allParametric --help` with the new commands.
- Added tagged examples under `testCase/tags`.
- `-d` now asks whether to delete `[backup*]` result folders; default is yes.

## 2026-11-28 — Failure reporting and optional partial database

- Added `status`, `reason`, and `exitCode` columns to `paramTable.csv`, so a
  failed case is visible in the database, not only in the console/status files.
- Failure reasons are more descriptive (`simulation failed with exit code 1`,
  `step "Case run" failed with exit code 1`, etc.).
- Added a failure footnote with human-readable descriptions for common exit
  codes: 1, 130, 137, 143, and others.
- On failure, the run now asks whether to write partial results to
  `paramDatabase` and clean temporary work/log/status directories.  The default
  answer is `N`.
- Added `--save-on-failure` / `-s` for non-interactive jobs, which writes the
  partial database automatically and removes the temporary work directories.
- If the answer is `N`, `parametricWork` is kept for debugging.

## 2026-11-23 — Record SSH origin IP only

- `paramTable.csv` now records only `sshIp` for the connection origin.  The
  origin username (`sshUser`) and reverse-resolved host (`sshHost`) columns were
  removed.
- `SSH from` in the console, `status.txt`, run logs, and `--case` shows the IP
  only.
- `PARAMETRIC_SSH_USER` and `PARAMETRIC_SSH_HOST` are no longer used.
  `SSH_CONNECTION` / `SSH_CLIENT` still provide `sshIp`, and
  `PARAMETRIC_SSH_IP` can override it.
- Legacy tables containing `sshHost`/`sshUser` remain readable; those extra
  columns are ignored.

## 2026-11-23 — Docker identity via environment only

- Removed `core/nodeMap.csv` and the container-to-host table lookup.  A table
  keyed by the container user cannot distinguish hosts when every container
  runs as the same user.
- Host identity is now passed explicitly from the host wrapper:
  - `PARAMETRIC_HOST_USER`
  - `PARAMETRIC_HOST_IP`
  - `PARAMETRIC_HOST_NODE` (optional node label; `PARAMETRIC_NODE` is an alias)
- `identitySource` is `host-env` when the host values are passed, `local`
  outside a container, and `container` otherwise.
- Added `sshUser`, `sshHost`, and `sshIp` so the SSH origin is recorded by
  username, host name, and IP:
  - `sshIp` comes from `SSH_CONNECTION`/`SSH_CLIENT`;
  - `sshHost` is reverse-resolved from `sshIp`, or set with
    `PARAMETRIC_SSH_HOST`;
  - `sshUser` is set with `PARAMETRIC_SSH_USER`, because SSH does not transmit
    the client's local username.
  Pass `SSH_CONNECTION`/`SSH_CLIENT` into Docker to keep the origin visible
  inside the container.
- If host identity is not passed in a container, the run warns and records the
  container identity.

## 2026-11-22 — Docker host identity mapping

- Detect when `allParametric` runs inside a container.
- Host identity can be passed from the host wrapper with
  `PARAMETRIC_HOST_USER` and `PARAMETRIC_HOST_IP`; these take precedence over
  the container identity.
- Added `core/nodeMap.csv` to map a container identity to a host identity.
  Matching keys are `containerUser`, `containerIp`, `hostname`, and
  `workspaceUid`.
- Added `identitySource` to `paramTable.csv` and archived case metadata:
  `local`, `host-env`, `host-map`, or `container`.
- Inside a container with no host mapping, the run warns and records the
  container identity instead of silently claiming it is the host.
- Duplicate keys in `core/nodeMap.csv` are reported; only the first matching row
  can ever be selected.
- The console label is now `Identity source`, making clear that values such as
  `host-map` describe where the identity came from, not the node name.
- Identity remains per case, so appending or rerunning does not rewrite earlier
  rows.

## 2026-11-22 — Automatic execution identity

- `node` is no longer read from `paramDict`.  The run now derives the execution
  identity automatically:
  - `user` — user that ran the case;
  - `ip` — IP of the machine that executed the case;
  - `sshIp` — IP of the machine the user connected from, empty for a local run;
  - `node` — `user@ip`.
- `paramTable.csv` now has `node,user,ip,sshIp` columns.
- The run aborts with a clear error if the user or execution IP cannot be
  determined.  `PARAMETRIC_USER`, `PARAMETRIC_NODE_IP`, `PARAMETRIC_SSH_IP`, and
  `PARAMETRIC_NODE` can override the detection.
- Identity values are written into each case workspace, archived with the case,
  and preserved per case when appending.
- The identity is shown in the configuration summary, `status.txt`, the run log
  header, and `allParametric --case`.
- Older tables remain readable; unknown identity fields stay blank instead of
  being guessed.

## 2026-11-22 — Execution node tracking

- Added an optional `node` entry to `paramDict`.  It labels the machine or
  cluster that ran a case and defaults to the local host name.
- The node is written into each case workspace before the run, archived with
  the case, and shown in `paramTable.csv` as the `node` column.
- `node` is preserved per case, like `runTag` and `runComment`, so appending on
  another machine does not rewrite earlier rows.
- Added the node to the configuration and status summary, the run log header,
  and `allParametric --case`.
- Legacy result tables without a `node` column remain readable; their node
  stays blank instead of being guessed.

## 2026-11-22 — Status history

- `paramDatabase/status.txt` is now appended instead of overwritten.  Each run
  adds its status board after a separator with the append timestamp, so earlier
  runs remain available.
- `allParametric --case` now reads the latest snapshot for a case, which matters
  when the same case appears in several appended runs (for example after a
  rerun).

## 2026-11-20 — Per-case run metadata

- Fixed `paramTable.csv` losing earlier run metadata on `--append`.  Rows are
  now built from each case's archived `system/paramDict`, so `runTag`,
  `runComment`, and `authorNote` keep the values used when that case ran.
  Older rows are no longer overwritten with the current configuration.
- Fallback order for metadata: archived case `paramDict`, previous table row,
  current `paramDict`.  This repairs tables that were already overwritten.
- Allows multiple append batches with different comments in one case
  directory, for example three sets of ten cases with different `runComment`.

## 2026-11-17 — Case matrix and rerun

- Added `allParametric --clean` / `-x` to remove generated parametric data.
  It asks for confirmation before deleting `parametricStudy` and
  `paramDatabase`; `--yes` skips the prompts.
- Added `allParametric --help` and short aliases `-d`, `-a`, `-b`, `-r`, `-c`, `-x`.
- Added `allParametric --case <caseName>` / `-c` to inspect a running or finished
  case: state, times, matrix values, resolved calculationScript values, log
  paths, and the last log lines.  Running cases follow the log live with
  `tail -F` and can be stopped with `Ctrl-C`.
- `-c` now asks `Show log? [Y/n]` (default yes).  Case values and details are
  printed after the log ends or is interrupted.
- Added `allParametric --export` to add the real `parametricStudy` directory to
  `~/.bashrc` (or `~/.zshrc`).
- Added `paramDatabase/caseMatrix.csv` as the authoritative source of submitted
  parameter values.
- Refactored `paramTable.csv` to contain:
  - case metadata and timing;
  - `paramDict` parameter values;
  - resolved `calculationScript` values from `foamDictionary calculationScript`,
    excluding `paramDict` parameters.
- Removed transport-property `.txt` dumps from `paramDatabase`.
- Added:
  ```bash
  allParametric rerun <case1> <case2> ...
  ```
  Rerun reads values from `caseMatrix.csv`, starts from the base case, replaces
  the selected archives, and updates the result table.
- `--append` synchronizes `caseMatrix.csv` with the directories present in
  `parametricStudy/`, then appends new cases.  Deleting a case directory allows
  that case name to be reused.
- Added script start time to the execution plan and final summary.
- Removed the `foamDictionary constant/transportProperties` call from each case,
  avoiding unnecessary code-stream compilation in the controller.

## 2026-10-25 — Elapsed-time-only status

- Removed live percentage, progress bars, and ETA from the case status table.
- Removed the per-second live refresh loop and `statusRefresh` setting.
- The status table is printed once at the end of the study.
- The status snapshot is written once at the end of the study.
- `dashboard.txt` and `paramDatabase/status.txt` are written without ANSI
  colour codes, so they are readable in a plain text editor.
- `status.txt` starts with a `paramDict` settings summary, including
  `continueFromPrevious`, solver, study type, prefix, parameters, cores,
  execution mode, and the log time zone.
- Human-readable timestamps default to `Asia/Kolkata` (IST).  The zone is set by
  `logTimeZone` in `paramDict` (or `LOG_TIMEZONE` in the environment).
- Full command output is now written outside the case directory during a
  parametric run, so case `Allclean` scripts cannot delete it.  It is archived
  as `log.Allrun.full`.
- `allParametric` can be invoked from inside a case directory:
  `allParametric --delete`.  It resolves symlinks so a case-local symlink also
  works.
- Per-case elapsed time is shown only after the case finishes.
- Added completion updates with wall-clock end time, currently running cases,
  and queued cases.  The same lines are saved to `parametricLogs/run.log`
  and `paramDatabase/run.log`.
- The final batch of running cases is now monitored with `wait -n`, so each
  completion is reported as it happens instead of only after the last job ends.
- Added a `Finished` wall-clock column to the final status table.  It shows the
  full date/time on wide terminals and `HH:MM:SS` on narrow terminals.
- Failed cases now record the failing step in the status file, for example
  `reason=reconstruct (rc=1)`, and show it in the status table and summary.
- The final summary keeps wall time, aggregate case time, core-utilization
  percentage, and fastest/slowest cases.  It has no progress percentage or ETA.

## 2026-10-24 — UI and efficiency improvements

### UI

- Status table now shows:
  - parameters per case;
  - cores per case;
  - `QUEUED`, `RUNNING`, `DONE`, or `FAILED` state with colour;
  - elapsed time and per-case progress;
  - overall progress, ETA, and total elapsed time.
- `run_all_cases` now prints a `Current / Staged / Ran` plan and a final
  `Sweep summary` with wall time, aggregate case time, core utilization, and
  fastest/slowest cases.
- Terminal width is detected automatically and the table collapses the cores
  column on narrow terminals.
- Added `ui_bar` and `ui_fit` helpers.
- Live refresh now prints a compact status line by default.  This avoids leaving
  an old `QUEUED` table behind when the terminal cannot redraw in place.
- `STATUS_REDRAW=1` switches live refresh back to the full table.
- ANSI colour and cursor handling are only enabled when `tput colors` reports a
  colour terminal.

### Chained/hysteresis cases

- Added `continueFromPrevious` to `system/paramDict` (default `false`).
- When true:
  - duplicate detection is disabled, so hysteresis paths can revisit values;
  - execution is forced to one case at a time;
  - each case starts from the previous archived case;
  - the previous latest time directory becomes the new `0`, with `uniform`
    removed;
  - the mesh is kept from the previous case;
  - a failed case stops the chain and marks the remaining cases `SKIPPED`.
- Added `SKIPPED` state handling to the status dashboard and final summary.
- Added `ui_break_status_line` so `[INFO]`/`[OK]`/`[WARN]`/`[FAIL]` messages
  start on a new line after the live status line.
- `render_status_line` now writes `parametricStatus/dashboard.txt` on every
  refresh, so the live dashboard is available during a run.
- Chained cases now run in the background one at a time, so the live status line
  and dashboard continue updating during each chained simulation.
- `archive_case` now copies all run scripts (`Allrun`, `AllrunSimple`, `Allclean`,
  `preProcessing`, `updateRunScript`, `postProcess`, `runScript*.py`) and
  `0.orig`, so an archived case can seed the next chained case.
- Chained workspace preparation copies any missing run scripts from the base case
  when using an older archive.
- Chained workspace preparation replaces `0.orig` with the seeded `0`.  This
  lets the normal `preProcessing`/`Allclean`/`restore0Dir` sequence run without
  wiping the previous solution.  Removing `0.orig` alone is not sufficient because
  `Allclean` removes `0` first.

### Case-run structure

- `Allrun` now sources `AllrunSimple` and `core/runDetails.sh`, then calls
  `run_detailed_case`.
- `AllrunSimple` contains one clearly marked `OPENFOAM COMMANDS` block with all
  plain mesh/decompose/solve/reconstruct commands and can be run directly to check
  a case before a parametric study.
- `core/runDetails.sh` contains all timing, log diversion, progress, and summary
  code.
- `allParametric` exports `PARAMETRIC_CORE_DIR` so `Allrun` can find
  `core/runDetails.sh` both in the base case and inside worker directories.
- The case commands are no longer duplicated between the checking path and the
  parametric-study path.

### Efficiency

- Status files are read once per case per refresh instead of once per field.
- Per-case progress is estimated from the latest time directory relative to
  `startTime` and `endTime`.
- Duplicate parameter combinations are skipped before a case is registered.
- Worker copies use `cp --reflink=auto` when available.
- `constant/polyMesh` and `Mesh/*.msh` are not copied into worker directories,
  because the mesh is rebuilt from the `.geo` source.
- `finalize_database` uses `nullglob` instead of noisy glob expansion.
- `coreScreening` now accepts `true`, `1`, `yes`, or `on`.
- `allParametric` no longer calls `./Allclean` after a run, so
  `parametricStudy/` and `paramDatabase/` are preserved.

### Fixes

- `testCase/Allrun` reads `processors` from `system/paramDict` when `NP` is not
  exported, so standalone `./Allrun` runs with the requested core count.
- `core/cases.sh` uses `$PARAM_DICT` instead of a hard-coded path.
- `testCase/Allclean` no longer prints errors for missing globs.

## 2026-10-24 — Parallel case execution and console UI

### Summary

The parametric engine previously generated and ran every case sequentially.
`core/parallel.sh` existed but was not sourced or called.  This change wires the
parallel scheduler into the main controller, separates case generation from case
execution, fixes result archiving paths, and adds a consistent console UI.

### File-by-file changes

#### `allParametric`

- Resolves `CASE_DIR` to an absolute path before `cd`.
- Sources `core/ui.sh` and `core/parallel.sh`.
- Defines:

  ```bash
  PARAMETRIC_STUDY_DIR="$CASE_DIR/parametricStudy"
  PARAMETRIC_WORK_DIR="$CASE_DIR/parametricWork"
  PARAMETRIC_LOG_DIR="$CASE_DIR/parametricLogs"
  PARAMETRIC_STATUS_DIR="$CASE_DIR/parametricStatus"
  ```

- Calls `validate_core_budget` after loading `paramDict`.
- Calls `run_all_cases` after `generate_cases`.
- Removes the temporary `calculationScript.backup` after `./Allclean`.
- Uses `ui_banner`, `ui_section`, `ui_kv`, and `ui_ok` for console output.

#### `core/config.sh`

- Reads `availableCores` and `maxConcurrentCases` from `paramDict`.
- Defaults:

  ```bash
  availableCores=${availableCores:-$(nproc)}
  maxConcurrentCases=${maxConcurrentCases:-auto}
  ```

- Moves `paramNames` parsing before the configuration printout.
- Prints the configuration through `ui_kv`.

#### `core/cases.sh`

- `generate_cases` now only builds the case matrix.
- Removed all per-case `run_simulation` and `archive_case` calls from the
  generator.
- Added `register_case` to validate the parameter count and append to:

  ```bash
  CASE_NAMES
  CASE_VALUES
  ```

- Supports both user-defined `sets` and full Cartesian combinations.
- Uses `ui_info` and `ui_case` for output.

#### `core/parallel.sh`

- Clears stale work, log, and status directories before a run.
- Validates `availableCores`, `processors`, `coreList`, and
  `maxConcurrentCases`.
- Computes the maximum number of concurrent cases:

  ```bash
  maxParallel = min(totalCases, availableCores / processors)
  ```

- Respects an explicit `maxConcurrentCases`.
- Copies the base case into an isolated `parametricWork/<caseName>` directory.
- Removes stale `constant/polyMesh` before running.
- Replaces parameters in the worker `calculationScript`.
- Writes derived properties into the base `paramDatabase`.
- Runs `Allrun` with `NP=processors`.
- Copies timing metadata back to the base `parametricLogs`.
- Archives into the base `parametricStudy`.
- Removes the worker directory on success.
- Keeps the worker directory on failure.
- Copies failed worker logs into the archived case directory.
- Excludes `parametricStatus` from worker copies.
- Uses `ui_section`, `ui_kv`, `ui_info`, `ui_ok`, and `ui_error`.

#### `core/solver.sh`

- Captures the real `Allrun` exit code.
- Returns that code to the scheduler, so failed cases are recorded correctly.
- Prints success or failure through `ui_ok` / `ui_error`.

#### `core/archive.sh`

- Archives into `PARAMETRIC_STUDY_DIR` instead of the worker-local
  `parametricStudy` directory.
- Copies `runScript.py` only when it exists.
- Fixed the time-directory regex.  The old regex:

  ```bash
  ^[0-9]+([.eE+-][0-9]+)*$
  ```

  did not match scientific-notation directories such as `1e-4`.  The new regex:

  ```bash
  ^[0-9]+([.][0-9]*)?([eE][+-]?[0-9]+)?$
  ```

  matches `1e-4`, `1e+4`, `1.5e-3`, and `1.0e-05`.
- Uses `ui_info`, `ui_debug`, and `ui_warn`.

#### `core/database.sh`

- Removes the temporary `parametricStatus` directory after consolidation.
- Removes the redundant `rm -f parametricLogs/*_time.txt`.
- Uses `ui_info`, `ui_ok`, and `ui_debug`.

#### `core/utils.sh`

- Uses `ui_info`, `ui_debug`, `ui_error`, and `ui_kv`.
- Keeps append-index detection and core-count handling unchanged.

#### `core/coreScreening.sh`

- Uses `ui_section`, `ui_info`, `ui_kv`, and `ui_ok`.
- Formats the core-scaling table with aligned columns.

#### `core/mesh.sh`

- Returns a failure when the mesh source is missing.
- Uses `ui_error`.

#### `core/physics.sh`

- Returns a failure instead of exiting when a parameter is defined with
  `#calc`.
- Uses `ui_error`.

#### `core/ui.sh` — new

- Added colour-aware console helpers.
- Colours are enabled only for interactive terminals.
- `NO_COLOR=1` disables colours.
- `UI_WIDTH` controls the rule width.
- Added `ui_banner`, `ui_section`, `ui_info`, `ui_ok`, `ui_warn`,
  `ui_error`, `ui_kv`, `ui_case`, and `ui_debug`.

#### `testCase/Allrun`

- Propagates failures from mesh generation, decomposition, `mpirun`, and the
  serial solver.
- Skips `reconstructPar` when there are no non-zero processor time directories.
  This avoids a false failure with `reconstructPar`’s “No times selected” warning.
- Uses ASCII arrows in messages for log portability.

#### `testCase/system/paramDict`

- Removed the stray `parallelEnabled` entry.
- Added:

  ```foam
  availableCores      24;
  maxConcurrentCases  auto;
  ```

- Documented `processors` as “cores per case”.

#### `testCase/constant/fluid`

- Removed the stale unused mesh copy.  `Allrun` generates
  `constant/polyMesh`, which is what the solver reads.

### Case status dashboard

- Added `core/status.sh` with:
  - per-case status files in `parametricStatus/<caseName>.status`;
  - `QUEUED`, `RUNNING`, `DONE`, and `FAILED` states;
  - start, end, elapsed, and return-code tracking;
  - `fmt_duration` for elapsed-time formatting;
  - a plain-text dashboard written to `parametricStatus/dashboard.txt`.
- Updated `core/parallel.sh` to:
  - initialise every case as `QUEUED`;
  - mark a case `RUNNING` before its workspace is prepared;
  - mark it `DONE` or `FAILED` when the worker exits;
  - refresh the dashboard while jobs are running on a TTY;
  - print the final dashboard after the queue drains.
- The dashboard shows only elapsed time.  It does not display an ETA.
- The TTY refresh moves the cursor back over the previous table, clears each
  line, and rewrites it.  There is no full-screen clear, so the display does not
  flicker.
- Live refresh can be disabled with `STATUS_LIVE=0`.
- In-place redraw can be disabled with `STATUS_REDRAW=0`.
- Updated `core/database.sh` to preserve the final dashboard as
  `paramDatabase/status.txt` before removing `parametricStatus`.
- Updated `core/config.sh` to read:

  ```foam
  statusRefresh     1;
  ```

- Updated `allParametric` to source `core/status.sh`.
- Updated `testCase/system/paramDict` with the refresh entry.

### Verification

```bash
cd "$FOAM_SRC/solutionMonitoring/parametricStudy/allParametric"

for f in allParametric core/*.sh; do
    bash -n "$f" || echo "FAIL $f"
done

cd "$FOAM_SRC/solutionMonitoring"
git diff --check -- parametricStudy
```

A full run on a throwaway copy produced:

```text
Total cases       : 2
Cores per case    : 8
Available cores   : 24
Concurrent cases  : 2
Core budget used  : 16 / 24
```

Both cases completed, were archived, and were written to `paramTable.csv`.
Cartesian mode, append mode, and invalid core-budget rejection were also tested.

The status dashboard was tested with:

- queued cases at start-up;
- running cases with live elapsed time;
- completed cases with final elapsed time;
- failed cases with `FAILED` state;
- final snapshot preserved as `paramDatabase/status.txt`;
- smooth in-place TTY refresh and `STATUS_LIVE=0` / `STATUS_REDRAW=0` controls.

### Compatibility notes

- `availableCores` should be set for the target machine.
- `processors` must be less than or equal to `availableCores`.
- `maxConcurrentCases auto` is the recommended setting.
- The real solver must be available in `PATH` or in `FOAM_USER_APPBIN`.
