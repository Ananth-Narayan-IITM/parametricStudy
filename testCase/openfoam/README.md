# OpenFOAM test study: backward-facing step

A small, real study (simpleFoam, kOmegaSST, 2-D) to try `parametricStudy` with OpenFOAM, gmsh and mpirun.
One case takes 3 to 10 seconds; the whole study (12 cases) about 25 seconds on a desktop.

| Tag | Mesh | What varies | Study type |
|---|---|---|---|
| `tag1` | **gmsh** (`tags/tag1/Mesh/step.geo`, then `gmshToFoam` and `changeDictionary`) | `Nx`, `Ny` (variables of the `.geo`, `geoParameters`) and `u` | grid independence + parametric |
| `tag2` | **blockMesh** (`system/blockMeshDict`) | `u`, `nu` (entries of `calculationScript`) | parametric |

The mesh variables are plain `Nx = 40;` lines of the `.geo`.  `parametricStudy` rewrites them in every case's own copy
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
bash testCase/openfoam/run.sh quick                   # check, plan, run, status, model, Excel (30 s)
bash testCase/openfoam/run.sh                         # + rerun, delete, append, toggle, renumber, -X, -C, clean (3 min)
```

Both work in a temporary copy (`WORK=/some/folder` to choose it); this folder stays clean.  By hand:

```bash
cp -r testCase/openfoam /tmp/step && bin/parametricStudy /tmp/step -k && bin/parametricStudy /tmp/step -y
```

`tests/test_openfoam_case.py` checks the study (and runs it when the OpenFOAM tools are on the PATH).
