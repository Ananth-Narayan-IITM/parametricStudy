# Changelog

## 3.0.0 - Python rewrite (branch python-rewrite)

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
* Fix: the smoke test now waits for the containers of its nodes (container name was empty).
* Renamed paramstudy to parametricStudy (command, package, environment variables).
* Ported: `coreScreening` (`--core-screening`), `continueFromPrevious` (state `SKIPPED` for a stopped chain), `storeAllTime`; examples 11-13.
* Not ported: `containerAllmakeLocal` (ignored).
