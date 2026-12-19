# allParametric tests

```bash
tests/run_tests.sh              # all tests (~10 min)
tests/run_tests.sh -q           # skip the slow ones (test_slow_*)
tests/run_tests.sh -v           # print every passed assertion
tests/run_tests.sh -k delete    # only tests whose name contains "delete"
tests/run_tests.sh tests/cli.test.sh tests/tags.test.sh
```

Requirements: bash, OpenFOAM's `foamDictionary` on `PATH`, `python3`, `rsync`,
`flock`.  Nothing is installed or written outside a temporary directory, no MPI,
solver or second machine is needed.

## How it works

* `lib.sh` builds a small tagged suite (`alpha beta gamma`, 4 cases each) with a
  **fake solver** (`Allrun` that writes a time directory; it fails when `M` is
  99 and sleeps `FAKE_SLEEP` seconds).  The finished suites are built once per
  run (`golden_ok`, `golden_failed`, `golden_single`) and copied for every test.
* `tests/bin/ssh`, `scp`, `rsync` are test doubles that run the "remote" command
  on this machine, so the whole SSH scheduling, pull and recovery path is
  exercised (`make_distributed ssh`).  `FAKE_SSH_DOWN=<node>` makes a node refuse
  connections.
* `tests/bin/interrupt_run.py` starts the engine, waits for a file to appear,
  and sends Ctrl-C (SIGINT) or SIGTERM.
* `tests/bin/answer_prompt.py` runs the engine on a pseudo terminal and answers
  the arithmetic safety question or `[y/N]` prompts (right, wrong, empty, text).
* `PARAMETRIC_PARSE_ONLY=1` stops the engine after the command line is parsed;
  `combos.test.sh` uses it to try every command with every modifier.

## Files

| File | Covers |
|---|---|
| `cli.test.sh` | help, version, every option and alias, bundles, `--x=y`, conflicts, missing/invalid values, misplaced modifiers, case directory handling, static `bash -n` |
| `combos.test.sh` | every command x every modifier, every pair of commands, run-mode exclusivity, list/flag/value parsing |
| `tags.test.sh` | `-t`: one, several, **last**, all tags; no backup; `--purge`; unknown/duplicate names; `tagCases` formats; positional `tagNodes.conf`; unlisted folders; locks; merged results; history |
| `append.test.sh` | `--append-from`: numbering after the highest, tags and `--tag`, duplicates (keep/skip/ask), model conflicts (ask, `--prefer-model`), history rows, tables merged by column (mawk/gawk), flat and merged layouts, dry run, bad input, locks, path traversal, crash rollback |
| `renumber.test.sh` | `--renumber-tags` and `-N`: two-phase rename, overlaps, cross-tag collisions, running cases, logs/status/work/mesh files, rollback, `--force`, history mapping |
| `resume.test.sh` | `-r`: regression for the swallowed completion messages and needless reruns, finalize-only, stale files, `-s`, `-T`, plain studies, `-R` |
| `interrupt.test.sh` | Ctrl-C / SIGTERM, recovery of partial files (local and SSH nodes), SSH runs, failed remote cases, unreachable node |
| `info.test.sh` | `-m` (sections, edited comments, unlisted/missing tags, read-only), `-l`, `-c`, history entries and `-H` |
| `cases.test.sh` | `-D`, `-x`, `-M`, confirmation behaviour |
| `modes.test.sh` | `-b -d -a`, `-T`, `-s`, plain studies, merged results with a tag filter |
| `prompts.test.sh` | the interactive safety question and `[y/N]` prompts on a pseudo terminal |
| `setup.test.sh` | `-e` (bashrc, zsh, idempotence, sourcing) and the completion function |

Add a test by writing a `test_<name>` function in a `*.test.sh` file; use
`new_suite ok|failed|single|empty`, then `eng <args>` (sets `OUT` and `RC`) and
the `assert_*` helpers.  Name slow tests `test_slow_*`.
