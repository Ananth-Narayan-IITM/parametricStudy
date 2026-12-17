# Test cases

This directory contains two runnable examples:

```text
testCase/
├── openfoam/   # host OpenFOAM example
└── container/  # daFoamContainer example
```

## Host OpenFOAM example

`testCase/openfoam` is the original EHD OpenFOAM case with `coarse` and `fine`
tags.

```bash
./allParametric testCase/openfoam --delete
```

It is configured for one local node by default.  Add SSH nodes in
`testCase/openfoam/system/nodes.conf` and set `distributed true` in
`testCase/openfoam/system/paramDict` for multi-node host execution.

Both examples set `storeAllTime no`.  Set it to `yes` in the tag
`system/paramDict` (and in the main one for standalone runs) to reconstruct and
archive every written time directory.  This is useful for transient analysis;
the case script's `writeControl`/`writeInterval` still decides which times are
written.

The example demonstrates the current capacity model:

- `cores auto` means **physical** cores, not `nproc`; hyperthreads are not
  counted as scheduling capacity.
- `utilizationTarget 0.9` sets the safe rank budget to
  `floor(physical cores * 0.9)`.
- `availableCores auto` uses the same detector for the local scheduler.
- the two tags use different rank counts: `coarse` = 4, `fine` = 8, read from
  each tag's `system/paramDict`.
- `system/tagNodes.conf` is **positional**: line 1 belongs to `coarse`, line 2
  to `fine`.  Node names only; use `all` for every node.  With
  `tagAffinityFallback true`, work overflows to any free node when the
  preferred nodes are full.

## Container example

`testCase/container` is a reduced DAFoam topology-optimization case based on
`h0R20v58`–`h0R20v63`.

Changes from the original:

- mesh reduced from 90 × 180 to 20 × 40
- `nContinuation` reduced from 100 to 5
- six T cases: `0 20 50 100 300 400`
- `workerRuntime container`
- `tagMerge true`

Run it inside `daFoamContainer` from a copy of the engine under the mounted
DAFoam source, for example:

```bash
cd /home/dafoamuser/mount/parametricStudy
./allParametric testCase/container --delete
```

The engine and case must be inside `/home/dafoamuser/mount`, because that is the
only host directory mounted into the container.

The container runtime compiles the mounted DAFoam source once per worker and once
for the local master container with:

```bash
. /home/dafoamuser/dafoam/loadDAFoam.sh
cd /home/dafoamuser/mount
./Allmake
```

`testCase/container/system/nodes.conf` starts with the local container node and
`pascal` as a remote worker.  `cores auto` uses physical cores and the safe
budget is 90 % of them.  The single tag `h0R20` uses 8 ranks; change the value in
`testCase/container/tags/h0R20/system/paramDict` if the node is smaller.

`testCase/container/system/tagNodes.conf` has one positional line for `h0R20`.
It currently says `all`; replace it with node names to keep that tag on specific
workers.

The case uses the custom DAFoam solver `ehdFoam_b4R11` through `runScript.py`.
That solver must exist after `./Allmake` inside the container.

## Verification helper

To verify the distributed execution path with a lightweight case:

```bash
./testMultiNode --nodes-file testCase/openfoam/system/nodes.conf
```

For container workers:

```bash
./testMultiNode --runtime container \
    --case-source testCase/container \
    --nodes-file testCase/container/system/nodes.conf
```

`testMultiNode` replaces the real solver with a short node-reporting run, so it
does not test the production solver itself.

## Scheduling by history

Both examples record how long each finished case took (`paramTimings/`).  From the
second run on, the longest cases start first and every case goes to the node where
it finishes earliest; the two cheapest cases run first as a smoke test.

```bash
allParametric -P                 # plan: which case runs where and when (starts nothing)
allParametric --calibrate --case c1 -n          # node speed: which nodes, what would run
allParametric --calibrate --case c1             # rank the nodes (the same case on each, twice)
allParametric --calibrate --load c1 c9          # slowdown of a busy node (1, 2, 3 ... copies at once)
allParametric --calibrate --case c1 --node n7   # only a new node
allParametric --show-timings     # what was learned, the node ranking and its source
```

`system/nodeSpeed.conf` (commented in both examples) is where you rank the nodes
yourself; it always wins over the calibration.  `scheduling fifo` in `paramDict`
gives the old first-come order.  Details: README section 5.1.

## Every setting in one place

`testCase/openfoam/system/paramDict` lists **every** key the engine reads, with
its default, the allowed values and where it applies (main file or tag file).
Copy it and delete what you do not need.  The tag files
(`tags/<tag>/system/paramDict`) show the keys a tag may override.

## Managing the suite

```bash
allParametric -m                    # settings, tag comments, case groups (read-only)
allParametric -l                    # status table, next case number
allParametric -t coarse -n          # preview deleting the results of a tag (no backup is ever made)
allParametric -t coarse -y             # delete coarse's results (the tag stays configured)
allParametric --renumber-tags fine -S 10 -n
allParametric -H 5                  # the five newest history entries
```

`parametricHistory.txt` records every change: who ran it, the command line, the
tags and cases involved with their comments, and every `old -> new` case name.

## Recovering unfinished cases

If a case was cancelled, failed, or a node disappeared, do not restart with `-d`.
Instead:

```bash
./allParametric <case> -r -n     # preview (--resume --dry-run)
./allParametric <case> -r -y     # do it
```

This reruns only cases that are not `DONE` with an archive and a table row,
reusing their original case numbers and parameter values.  Cases that finished
and only lack the tag database are finalized, not rerun.  It builds a resume
queue and uses the normal scheduler (parallel locally, or across the configured
nodes), including per-tag `processors`, affinity, and the load guard.
`-T <name>` limits it to one tag.

Ctrl-C copies the partial files of every running case back from the nodes into
`tags/<tag>/parametricWork/<case>/` before the node work areas are removed.

## Tests

```bash
tests/run_tests.sh          # everything (about 10 minutes)
tests/run_tests.sh -q       # skip the slow runs that start real schedulers
tests/run_tests.sh -k renumber tests/renumber.test.sh
```

The tests use a fake solver and a test double for ssh/scp/rsync, so they need
only OpenFOAM's `foamDictionary` and run on one machine.  See `tests/README.md`.

## Failure and scheduling checks

These are the checks used while developing the scheduler.  Run them on a copy,
not on a production case directory.

```bash
# 1. Abort: start, then Ctrl-C (or SIGTERM) while a case is running.
#    No worker process trees or containers may remain.
./allParametric <case> --delete --yes
# press Ctrl-C after the first "Launching" line
pgrep -af 'AllrunSimple|mpirun|python runScript'      # must be empty

# 2. CPU guard: saturate the node, then start a case whose rank count no
#    longer fits.  Expect "Waiting for capacity" and no launch.
#    Free the node and rerun; the case must start.

# 3. Solver failure: make one tag's AllrunSimple exit 1.
#    The suite must mark that tag FAILED and keep the other tags running.
#    Fix the script and rerun only the failed cases:
./allParametric <case> --rerun c0R6v1 c0R6v2

# 4. Positional affinity: a wrong line count must stop the suite and print
#    the line -> tag mapping; an unknown node name must be rejected.

# 5. Affinity fallback: map a tag to one node and run more cases than it can
#    hold.  With tagAffinityFallback true, the extra cases must show
#    "(overflow)" and use another node.
```

The `tagNodes.conf` file is positional.  If `tagCases` is reordered, reorder
this file at the same time.
