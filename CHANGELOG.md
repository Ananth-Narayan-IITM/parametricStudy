# Changelog

## 3.0.0 - Python rewrite (branch python-rewrite)

* LaTeX in the notes (and the tag comments / template texts): inline and display math, `align`/`equation`, `tabular` and
  other environments are compiled by `pdflatex` in one run and placed in the PDF as images (`latexPreamble` in the
  template for own macros); errors are shown per formula. `-O` was removed (and `--text`): `--pdf` is the way to see the
  notes. `--pdf --about TAG` limits the notes.
* `-o` without text always opens vim (installed with the package manager when missing; no `$EDITOR`) on all earlier notes
  plus an empty new one: earlier notes can be corrected, the previous version is kept as `.bak`, a note added by somebody
  else meanwhile is kept. `--pdf`
  opens the PDF it wrote (`--no-open` to skip). New PDF look: stat tiles, a stripe and card per tag in tag colours,
  tinted case states, note cards. The PDF is redesigned: the colours come from the
  allParametric theme (`--theme`), a banner, a tag table with the comment and note of every tag, coloured case states and
  cards for the notes. Template placeholders: `{study} {tags} {ncases} {done} {nobs} ...` and `{TAGNAME.comment}`,
  `.note`, `.runTag`, `.type`, `.ranks`, `.parameters`, `.cases`, `.done`; `intro` and `tagBlock` are markdown texts.
  `testCase/openfoam` has a template and note-taking steps in `run.sh`.
* `testCase/openfoam` and `testCase/container` are plain studies again: `run.sh` and the READMEs were removed (the
  options are documented in the main README); `testCase/benchmark` was removed as no longer needed.
* **continueFromPrevious fixed**: a step used to repeat the first one. The previous result was copied as `0` and `0.orig`,
  but a written field holds only evaluated numbers, so macros such as `$enableEHD` (`#calc` from `calculationScript`)
  were lost and the boundary conditions of the new T never applied. Now the node builds `0`/`0.orig` from the
  internal fields of the previous result and the expanded boundary conditions of the base `0.orig` for the new values
  (`node/chainseed.sh`; ascii and binary fields, container runtime too). `PS_CHAIN` / `PS_CHAIN_FROM` tell the case
  script it continues (so it can skip `setExprFields` and the like); `-k` warns when it does not. A failed step
  reports why and stops the chain; `-R` in the middle of a chain names the later cases that are now stale. Tested
  with real OpenFOAM (cavity, U = 1, 2, 3, 2, ascii and binary) in `tests/test_chain_openfoam.py`.
* continueFromPrevious per tag: `continueFromPrevious true;` in the paramDict of a tag makes that tag a chain (one case
  at a time, in order) while the other tags run in parallel; a failed step skips only the rest of its own chain. Before it
  was read only in the main paramDict and refused with tags (a tag-level entry was silently ignored). A geoParameter
  with one value is allowed in a chain. The fields of a previous result belong to the cell order of its mesh, so the
  continuation keeps its `constant/polyMesh`; `-k` warns when a chain script meshes or renumbers without `PS_CHAIN`.
* `continueFromPrevious first;` (fan-out): the first case is the parent and runs alone; the others then start from ITS
  result (internal fields of the parent, boundary conditions of their own values, mesh of the parent) and run in
  parallel under the normal scheduler. A failed parent skips all children, a failed child only itself; `-R` of the
  parent warns about the children. `true` stays the serial chain; an unknown word is an error in `-k`. Tested with real
  OpenFOAM (cavity, binary) and with the fake solver (parallel start, failures, `-R`).
* testCase: example `14_continue_fan_out` (stand-in solver: parent, parallel children, `-R`, failing parent), example 12
  explains the chain in its paramDict and Allrun, and the tag `lidFan` of `testCase/container` is a real OpenFOAM
  fan-out (cavity, lid speed 1 to 4; its `AllrunSimple` skips meshing when `PS_CHAIN` is set).
* continueFromPrevious (`true` and `first`): `-k` and every run now **refuse** a tag whose case script never mentions
  `PS_CHAIN` in a code line (before it only warned, and only for some commands). Such a script meshes and seeds again in
  every continuation: the new mesh is in the original cell order while the previous fields follow the renumbered one, so
  the fields end up on the wrong cells (seen on a real EHD study). The message lists the commands it found and points to
  `testCase/container/tags/lidFan/AllrunSimple`.
* `-m`: the case table is grouped by the run that ran the cases (columns `run` and `started`, oldest run first, a
  separator line between the runs, cases not run yet last). `-m -e` (or `--export-file FILE`) writes the overview as
  markdown (`parametricMetadata.md`): settings, tags and one table per run, to edit or analyse later. `-e` alone is still
  the PATH setup.
* `--wait [SEC]` / `lockWait SEC;`: a command that finds the study in use waits and tries again every SEC seconds
  (60 without a value) instead of stopping with "another run or edit is using this study", and starts when the other one is
  over; Ctrl-C gives up, `--wait 0` restores the old behaviour.
* Case numbering counts the tag folders that `tagCases` does not list: `-a` started again at v1 when the older cases
  belonged to a tag that was taken out of `tagCases`, so two tags had a case of the same name. New cases now continue
  after the highest number of all tag folders (also `-d` and `--renumber-tags`, `-a --from`).
* `-c CASE` follows a RUNNING case live (like `tail -f` of its log on the node, ending with the case or Ctrl-C) when one
  case is named and a terminal is attached; `--no-follow` prints the last 20 lines as before.
* The "exceeded its capacity" warning is printed only for a node where our cases are running, and only when the other
  load stays over the limit in three readings in a row (one burst is not an episode).
* The probe samples 1.5 s instead of 0.5 s and counts busy time in physical cores (the per-cpu load of the hyperthreads
  of a core is summed and capped at one core), the unit the limit of safe ranks is in; before, a half-second burst on
  all 28 threads of a 14-core node read as 27.5 busy cores and 4.4 busy threads of a 4-core node as "over the limit".
* `-k` refuses a tag script that sources `core/runDetails.sh` (written for the old bash engine; the nodes have no `core/`)
  and says what to write instead.
* A permission error on any file names the folder, its owner and mode, the user's ids and the fix.
* Notes can cite tags and cases: `@tag1`, `@tag1/c3`, `@tag1/c1..c10`. The cited cases are pinned to their parameter
  values when the note is saved; the PDF prints the names the cases have after a renumbering (`was c1..c10`) or says
  they are gone. `--about tag1` finds notes that cite `@tag1`. New module `noterefs.py`.
* README brought up to date (parameters section, node states, colours, container image values, master inside a container).
* Constants: a name in `requiredParameters` that is not in `parameters` but has one value in paramDict (`Pr 1e4;`) is
  added to every case and to every row of `sets`, so `sets` only lists what varies and the check is satisfied.
* A node that answers but has too little free disk (`minFreeDiskGB`, default 2) or a temp folder it cannot write is now
  shown as `UNUSABLE` with the reason, no longer as `OFFLINE` (which means: no answer). The stop message when no node
  can take a case says so instead of "no node answers".
* The default theme is a complete explicit-RGB palette for a dark terminal (bright green header bar with dark text, pink
  captcha, soft green/cyan/amber/red states); edit `themes/default.json` to change it.
* `themes/default.json` is now what a run uses when no theme is chosen (before, only `--theme default` read the file and
  otherwise a copy inside the program was used, so edits had no effect). Order: `--theme`, `PARAMETRICSTUDY_THEME`,
  `~/.config/parametricStudy/theme.json`, `themes/default.json`.
* `updateDefaultModel` now defaults to **false**: a run never touches the model shared by every study on the PC; each
  study keeps its own timings (`paramTimings`) and plans from them. Only `-C --default` (or `updateDefaultModel true`)
  changes the shared default model.
* New optional `requiredParameters (A B);` in paramDict (or a tag's paramDict): the check (and so every run) fails when
  one of them is not in the tag's `parameters`, so a value is never taken silently from calculationScript or the mesh
  file. Without the entry nothing is monitored.
* Tab completion is cached: `allParametric -e` now writes lines that generate `~/.cache/allParametric.completion` once
  (rebuilt when the program is newer) and only `source` it, so a new shell costs about 3 ms instead of 0.3 s. Running
  `-e` again replaces an older setup line. The warning "default model not updated" says why (the folder of the shared
  model is not writable for this user), that the study keeps the timings, and what to do.
* `testCase/container`: the container values are those of the DAFoam image (user, mount, `loadDAFoam.sh`); stock-image
  values are in comments. `-k` checks that `containerEnvScript` exists in the image (a wrong one gave "foamDictionary:
  command not found" in every case). `run.sh container-local` runs the whole scenario in the real container on this PC.
  `run.sh` (both examples) copies only the delivered study, not the folders earlier runs left there. `-k` no longer says
  "will be compiled" with `containerAllmake never`.
* Without `rsync` on the machine that runs allParametric (for example inside a container) files are moved with `tar`
  over ssh, automatically; before every case failed with "rsync is not installed". The node side is unchanged: the job
  folder lies on the node host, the results are copied from the host, not from inside the container.
* The captcha colour is now an explicit RGB (white on red; blue in the colorblind theme) instead of `bright_yellow`,
  which terminal profiles remap; change it with the theme role `captcha` (`--theme`, `~/.config/parametricStudy/theme.json`).
* A study folder this user cannot write to (typical: a host folder mounted into a container, owned by another uid) is
  reported at once with owner, mode, the user's uid/groups and what to do, instead of a traceback.
* `testCase/container` is now a generic container example (lid-driven cavity, `icoFoam`, 2 tags, 8 cases, runs in any
  OpenFOAM image) with `run.sh` (local without docker, or container) that tries nearly every option incl. notes and PDF;
  the DAFoam/EHD files were removed. Fixed: LaTeX braces such as `\mathrm{m}` in template texts were taken as placeholders.
* `-C`: a node on which a calibration case fails is left out with the reason and the end of the case's log; the other
  nodes are still measured (before, one bad node stopped everything). `testCase/openfoam` decomposes with `simple`
  (the node builds had no Scotch: `decomposePar` failed with exit code 1 on every node); tag1 needs `gmsh` on the node.
* `-C`: a node is probed first and ignored with a warning when other people use more than `calibrationIdleMax` cores
  (default 0.5; the other nodes are measured); the cores to fill are all cores minus the busy ones (utilisation factor
  1.0, not `utilizationTarget`). `nodes.conf`: `$HOME`, `${HOME}`, `~` in tempRoot/envScript mean the home of that node
  (local: of this PC). `--clean-nodes --include-others` also removes idle job folders of other studies.
* `-C` no longer stores a node speed from cases that failed (a quick failure such as "exit code 127" on a node was
  measured as a 0-second case and gave speed 328): it stops with the node, the exit code and the end of the case's log
  and keeps the old model. `-C --node X` with X in nodes.conf but `distributed false` says so.
* `-m` reads every folder in `tags/`, also those `tagCases` does not list: the tag table has all of them (listed yes/no,
  type, ranks, parameters, cases, done, runTag, comment, note; an unreadable paramDict is reported in the row), the case
  table has the cases of all tags, and the gap check counts all tags (the numbers of an unlisted tag are not free).
* The command is called `allParametric` again (as in the bash engine): `bin/allParametric`, tab completion, help and
  documentation. The python package and the data folders keep the name `parametricStudy`.
* Observations: `-o [TEXT]` appends a markdown note to `parametricObservations.md` at any time (also during a run,
  as often as wanted; `--about TAG/CASE...` says what it is about, `--from-file FILE`, editor or standard input when TEXT
  is left out). `-O [N]` shows them (`--about` filters). `--pdf [FILE]` makes a PDF with the identification of the study
  (folder, tags, cases and states, user, time, checksum of the notes) in the document and in the PDF properties
  (title, author, subject, keywords, creator). `--pdf-template FILE` / `system/observationTemplate.json` (written by
  `--pdf-template-init`) set title, header, footer, logo, page, font, colour and sections. The notes are only ever
  appended; not even `-x --all` removes them (`tests/test_observations.py`).
* `-m` lists every case of every tag (existing and planned by the paramDict, with state and parameters), names tag
  folders that are not in `tagCases`, and on a numbering gap prints the renumbering options (`--close-gaps`,
  `--close-gaps --by-tag`, `--renumber-tags T... -S N`, `-a`) (`tests/test_metadata.py`).
* `-C` with case names no longer needs an earlier run: names are resolved among the study's cases and the cases the
  paramDict defines (numbered as the first run will number them, `tag/case` also works); nothing is created in the study
  (`tests/test_calibrate_cases.py`).
* `-X` writes `ABORT` again every 3 seconds while the case still runs: OpenFOAM's `abort` function object deletes a file
  that is older than itself, so a request sent while the solver was starting was lost and the case ran to the end.
* `testCase/openfoam` is a calibration load: gmsh tag 22 500 to 90 000 cells on 4 ranks, blockMesh tag 45 000 cells on 2
  ranks (cell counts are constants in its `calculationScript`), a fixed 500 iterations (no residual control), so the run
  time depends on the mesh only; `run.sh` and the tests use a small mesh, `run.sh big` runs the study as delivered and
  calibrates with its own cases (`-C step1 step9`).
* History rebuilt for a quick glance: one block per command (when, who, the options without the program name and
  the study folder), the lines below say what happened and never repeat the options; the start and the result of a run
  share a block; the long `Command / By:` layout and the `append-from` listing (now 10 lines) are gone.  Old files are
  still shown by `-H`.
* Deleting what is generated: `-x` (results, tables, logs, `parametricSuite`), `-x --model` (+ timing model),
  `-x --clear-history` (+ history), `-x --all` (all), `--clear-history` alone; `-x` is refused while `jobs.json` still
  names jobs (`tests/test_history.py`).
* Repeated parameter values (from the legacy script): `-a` (and every run mode, for other tags) shows the NEW case
  against the existing ones (parameters, state, run tag, comment, note) and asks per case: run again / skip / abort,
  `R` / `S` for all remaining; `--on-duplicate keep|skip` and `-y` decide without asking; no terminal aborts before
  anything starts (`tests/test_repeats.py`).
* `testCase/openfoam` rebuilt: a backward-facing step (simpleFoam, kOmegaSST) with `tag1` meshed by gmsh (`Nx`, `Ny`
  are `geoParameters` of `Mesh/step.geo`) and `tag2` by blockMesh; `run.sh [quick]` goes through the options;
  `tests/test_openfoam_case.py` (the solver tests are skipped without OpenFOAM on the PATH).
* Fixes found with it: a case stopped with `-X` ended as DONE when the OpenFOAM `abort` function object had deleted
  `ABORT` (`job.aborted` now records the request); the status table no longer gets the `FoamFile` header entries of
  `calculationScript` (`version`, `format`, `class`, `object`) as columns; a local node with `tempRoot none` no longer
  creates a folder named `none` (also fixed in `testCase/benchmark`).
* `--clean-nodes`: removes this study's leftover job folders and kept containers (also the old `paramstudy-…` ones)
  from every node; never touches running jobs, unfetched results or other studies; `-n` lists, `-y` skips the captcha.
* Robustness (`tests/test_robustness.py`): journal copies carry a SHA-256 and a torn journal line is ignored, so a
  truncated backup is never restored; a half-written last line of `observations.csv` is cut off (kept in `.corrupt`);
  a damaged `jobs.json` falls back to `jobs.json.bak` and then to a scan of the nodes (`PS_OWNER` in `job.env`);
  SIGHUP leaves the jobs running (exit 129) and `-r` takes them over; a node whose boot id changed requeues its cases
  at once; pulls use `--partial` into a fixed staging folder and resume; the run stops before a pull when the
  master's disk is too full, leaving the node copy and the registry entry intact.
* Crash-safe case life cycle: the job is written to `jobs.json` BEFORE it starts on the node; on completion the results
  are synced to disk and the status written BEFORE the node's copy is removed and the registry entry dropped;
  `atomic_write` also syncs the folder.  A power cut at any point loses nothing: the next run takes the job over, or
  removes the leftover, or runs it again once (`tests/test_crash_points.py`).
* A job lost to an unreachable node keeps its registry entry (`lost`) and the status names where the results are
  (`node:dir`); when the node answers again the finished job is fetched, not recomputed.
* `-k`: a node with fewer safe ranks than `processors` is a warning; an error only when no node can run the cases.
* Tests of the foreign-load example and node tests no longer depend on an idle desktop.

* Power-cut safe renumbering: write-ahead journal (`renumber.journal`, relative paths, copies of the tables),
  rollback by the next command that changes the study, `-k` reports leftovers; refuses a stray final name first.
* `--close-gaps --by-tag`: one block of numbers per tag.
* `--append-from` rebuilt with the bash safety: `--tag` is the receiving tag, union of columns, duplicates per receiving
  tag, merge of `model.csv`/`nodeSpeed.csv`/`contention.csv`/`speedup.csv`/`scaling.csv`/observations with conflicts
  (`--prefer-model`), plan before questions, name validation, journal + backup + rollback + crash recovery.
* Fixed: a resume after a master power cut started the taken-over cases a second time; a taken-over case lost with
  its node now runs again once instead of ending FAILED.
* New tests: `test_renumber_safety`, `test_append_safety` (power cut at every step, fuzz), `test_power_cut`
  (master and slave node).

* Placement like the bash engine: cores for a case = safe cores - busy cores (ours reserved in full, other people's probed).
* Re-planning: every model correction (and every node state change) refreshes the estimates of waiting and running
  cases and re-resolves `auto`; the duration function uses the same model as the estimates (speed, feedback bias,
  contention at the busy cores the case will see, foreign load included).
* Rank-aware model: the cost of a tag is stated for the ranks it was learned with and converted with the speedup
  (tag scaling from core screening, else node calibration, else `ranks^0.85` flagged as an assumption).
* `-C` measures rank combinations (ranks x copies; 1, powers of two, and the count that fills the safe cores, within
  safe - foreign cores); stores `contention.csv` and the new `speedup.csv`; `--show-timings` lists both.

* New: Python master (`parametricStudy/`), thin bash workers (`parametricStudy/node/`); the bash engine moved to `legacy/`.
* New schedulers: `area`, `bestFit`; `auto` now simulates every scheduler on the learned model and picks the
  shortest predicted lead time; `-P` shows the predicted lead time of each.
* Self-correcting timing model: robust regression on parameters, node multipliers, integral feedback bias,
  time decay and recency weighting, drift flag, prediction error per node; the default model of the PC lives in
  `models/default/` and is refined after each run.
* Foreign load: one warning per episode when the owner of a node loads it; running cases are left alone, later
  cases are planned around it.
* Number gaps: `-a` and `-k` warn and name `--close-gaps`; `strictNumbering`.
* Safer: atomic state files, study lock, job registry for crash recovery, retries with backoff, disk guard,
  double-checked lost jobs, confirmations refuse without a terminal.
* Colour themes (JSON profiles, four shipped), rich tables, styled Excel workbook.
* Container runtime: one persistent container per node, prepared lazily when the scheduler first uses the node,
  `./Allmake` only for a new container or changed sources (under `flock`), cases with `docker exec`;
  `containerKeep`, `containerAllmake auto|always|never`, `--clean-containers`.
* Cases get `OMP_NUM_THREADS=1` and MPI core binding off (`ompNumThreads`, `mpiBinding`): concurrent MPI cases no longer share cores.
* Big deletions (`-d`, `-x`, `-t`, `-D`, `--forget-timings`) list the cases to be deleted with the comments of paramDict and, on a terminal, ask for a typed random code (bold, own colour, mixed case without look-alike characters, shown as `A | b | C | d | E` so it cannot be pasted); `-y` skips the code.
* START/DONE/FAILED lines show `[running n, queued m]` like the bash engine; the 30-second progress line is removed.
* Node guard rebuilt (`guard.py`): one state per node (AVAILABLE, FULL, BUSY, PREPARING, STALE, UNKNOWN, STOPPED, BLOCKED, OFFLINE), smoothed load window, hysteresis, our ranks reserved in full, invalid readings never counted as idle, stale data stops new cases; shown in the node tables, `-k` and `load.csv`.
* Built-in benchmark takes 2+ minutes per copy (`--bench-seconds`), measures levels 1,2,3,4,6,8,12..., all nodes at the same time.
* Tests run in parallel (`pytest -n`, pytest-xdist; `make test`); the tests no longer depend on the load of the PC.
* `-C` / `-C --default` work without any case: built-in solver-free benchmark (`benchmark/`); the node is probed before each level and other people's load is reported.
* Scheduling model: the slowdown is a function of the busy cores in total (ours + other people's), relative to the cores of the case alone; `contention.csv` is indexed by busy cores.
* `parametricSuite/load.csv`: load of every node during a run.
* Old bash option names accepted again: `--run-info --suite-status --rerun-unfinished --tags --nodes --repeats --remove-tag-dirs -s --reset-sequence`; `-f -N --renumber` explain what replaced them.
* Fix: the smoke test now waits for the containers of its nodes (container name was empty).
* Renamed paramstudy to parametricStudy (command, package, environment variables).
* Ported: `coreScreening` (`--core-screening`), `continueFromPrevious` (state `SKIPPED` for a stopped chain), `storeAllTime`; examples 11-13.
* Not ported: `containerAllmakeLocal` (ignored).
