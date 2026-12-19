# 03 Append, number gaps and --close-gaps

Cases are numbered 1,2,3,... over all tags.  Deleting cases leaves gaps.  `-a` (append) and `-k` warn about them and name the fix `--close-gaps`; `strictNumbering true` would make `-a` stop instead.

Run it:

```bash
bash testCase/examples/03_append_and_gaps/run.sh
```

It works in a temporary copy (the repo stays clean) and uses a stand-in solver, so no OpenFOAM is needed.

What it runs:

- run, then delete `ex2` and `ex3` (`-D`) => gap 2-3
- add a value to tag `a`, `-a` warns about the gap
- `-k` also warns
- `--close-gaps -n` previews, `--close-gaps -y` renumbers from 1 (results, tables and the timing history follow)
