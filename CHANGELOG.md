# Changelog

## 3.0.0 - Python rewrite (branch python-rewrite)

* New: Python master (`paramstudy/`), thin bash workers (`paramstudy/node/`); the bash engine moved to `legacy/`.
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
* Not ported: `coreScreening`, `continueFromPrevious`, `storeAllTime`, persistent worker containers
  (see README, "Differences from the bash engine").
