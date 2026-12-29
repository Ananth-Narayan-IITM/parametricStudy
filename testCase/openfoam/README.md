# OpenFOAM test study: backward-facing step

A small, real study (simpleFoam, kOmegaSST, 2-D) to try `allParametric` with OpenFOAM, gmsh and mpirun.
The study as delivered is a **calibration load**: every case runs a fixed 500 iterations (no residual control), so the
run time depends on the mesh only.  Cases take about 25 s (22 500 cells, 4 ranks) to 100 s (90 000 cells), the blockMesh
cases about 70 s (45 000 cells, 2 ranks); the 12 cases need roughly 10 minutes on a desktop.  `run.sh` and the tests
shrink the mesh to 900 cells (a few seconds per case) so that the tool itself can be tried quickly.

| Tag | Mesh | What varies | Study type |
|---|---|---|---|
| `tag1` | **gmsh** (`tags/tag1/Mesh/step.geo`, then `gmshToFoam` and `changeDictionary`), 4 ranks | `Nx` (200 400), `Ny` (100 200) (variables of the `.geo`, `geoParameters`) and `u` (10 20): 22 500 to 90 000 cells | grid independence + parametric |
| `tag2` | **blockMesh** (`system/blockMeshDict`), 2 ranks, 45 000 cells | `u`, `nu` (entries of `calculationScript`); the cell counts `nIn nDown nVert` are constants there | parametric |

The mesh variables are plain `Nx = 40;` lines of the `.geo`.  `allParametric` rewrites them in every case's own copy
(`tags/tag1/parametricStudy/<case>/Mesh/step.geo`), the base copy keeps its value, and the values are columns of the status
table.  `-k` stops with the line to add when a parameter is neither in the `.geo` nor in `calculationScript`.

## Layout

```
system/paramDict        the suite: prefix, tags, scheduling, load guard
system/nodes.conf       this PC; ssh nodes as commented examples (set distributed true to use them)
tags/<tag>/             one self-contained case per tag
    system/paramDict    solver, processors, parameters, comments (and meshFile/geoParameters for gmsh)
    calculationScript   u and nu: the values that are not mesh variables
    0.orig  constant  system  Allrun  AllrunSimple  Allclean
run.sh                  every option, step by step, in a temporary copy
```

`Allrun` starts `AllrunSimple`: restore `0.orig`, mesh (gmsh when `meshFile` is set, else blockMesh), `checkMesh`, then
the solver, in parallel with `NP` ranks (`decomposePar`, `mpirun`, `reconstructPar`).  `./Allclean` brings a tag back
to its delivered state; nothing generated is kept in this folder.

## Run it

```bash
source /usr/lib/openfoam/openfoam2406/etc/bashrc      # or your OpenFOAM
bash testCase/openfoam/run.sh quick                   # small mesh: check, plan, run, status, model, Excel (30 s)
bash testCase/openfoam/run.sh                         # small mesh: + rerun, delete, append, toggle, renumber, -X, -C, clean (4 min)
bash testCase/openfoam/run.sh big                     # the study as delivered: -C with its own cases first (nothing ran yet), then the run (15 min)
```

Both work in a temporary copy (`WORK=/some/folder` to choose it); this folder stays clean.  By hand:

```bash
cp -r testCase/openfoam /tmp/step && bin/allParametric /tmp/step -k && bin/allParametric /tmp/step -y
```

`tests/test_openfoam_case.py` checks the study (and runs it when the OpenFOAM tools are on the PATH).

## Calibrate the nodes with these cases (not with the built-in benchmark)

```bash
cp -r testCase/openfoam /work/step && cd /work/step         # a copy: the study writes its results into its folder
allParametric -P                                          # lists the case names (step1 ... step12)
allParametric -C step1 step9 --repeat 3                   # several cases are allowed; names of any tag; no earlier run needed
allParametric -C step1 step9 --repeat 3 --default         # the same, stored for every study on this PC (models/default)
allParametric -C step1 --node node3 --repeat 3            # only a new node, measured against the others
```

* `-C` needs **no earlier run**: a name may be a case of the study or a case the paramDict defines (`-P` lists them with
  the numbers the first run will give them: `step1`, `tag2/step9`).  Nothing is created in the study: no case list, no
  results, no status; only `paramTimings` (and the history entry).
* `-C` with case names uses **those cases and nothing else**: each runs alone on every node (that is the node speed; with
  several cases the geometric mean of their times) and then as 2, 4, 5 ... copies at once up to the node's free safe
  cores (that is the slowdown under load).  The rank count of a case is fixed (`tag1` 4, `tag2` 2), so the number of
  copies on a node is `free cores / ranks`: **a case with 1 or 2 ranks gives a finer curve** than one with 4 (on 10
  safe cores: 1, 2, 4, 5 copies of a 2-rank case, only 1 and 2 copies of a 4-rank case).
* The built-in benchmark is used only when **no case is named** (and always for `-C --default` without names).  With
  your own cases the rank-speedup table (`speedup.csv`) is not measured; the scheduler then falls back to the tag's
  scaling or `ranks^0.85`.
* Choose cases that look like the real work: one cheap case of each kind of tag.  A longer case is a better yardstick but
  every level repeats it: the time is about `levels x repeats x case time`.  `-n` lists the levels and the minimum time.
* Run it on idle nodes.  Cores that other people use while it measures are recorded and a warning says that the numbers
  include them; the guard also keeps the measurement from pushing a shared node over its safe cores.
* Nothing from the calibration lands in the study's tables or results; `--show-timings` shows what was learned.

## Notes and the PDF report

Write down what you see while the tags run; looking back is much easier:

```
allParametric -o                                   # opens vim with the earlier notes (installed when missing); type, :wq
allParametric -o "tag1: Ny 200 is slow\n- try Nx 300" --about tag1 step3   # or a short note directly
allParametric --pdf                                # parametricObservations.pdf
```

Notes are markdown (`parametricObservations.md`), written also while a run is going.  `--pdf` prints the
identification of the study, the tags with their comments (markdown and LaTeX: `$Re=\\frac{U h}{\\nu}$`, `align`, `tabular` ...), the cases with coloured states and your notes, in the colours
of the allParametric theme (`--theme`).  `system/observationTemplate.json` is the template: title, header and footer
text, page, font, colours, sections and `intro`/`tagBlock` texts with placeholders such as `{tag1.comment}`,
`{tag2.runTag}`, `{ncases}` (the comments come from `runComment` of each tag's paramDict).

## On other nodes

The tags decompose with `method simple;` (no Scotch library needed: several node builds lack it and `decomposePar` stops
`dummyScotchDecomp ... FOAM exiting` otherwise), plus `gmsh` for tag1.  Check with `allParametric -k` and, if in doubt,
run one case by hand on the node.  A node on which a calibration case fails (missing tool, wrong envScript) is left out with the
reason and the log end, the other nodes are still measured; `--node X` needs `distributed true;` in `system/paramDict`.
`gmsh` (tag1) must be installed on the nodes; tag2 (blockMesh) needs nothing extra: use `-C step9 ...` on nodes without it.
