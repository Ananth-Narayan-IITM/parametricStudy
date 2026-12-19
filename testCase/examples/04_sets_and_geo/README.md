# 04 Explicit sets and mesh (.geo) parameters

`sets` replaces the Cartesian product (one row per case).  `Nx` is listed in `geoParameters`, so it is changed in the case's copy of `Mesh/x.geo`; `M` is changed in `calculationScript`.  The base case is never modified.

Run it:

```bash
bash testCase/examples/04_sets_and_geo/run.sh
```

It works in a temporary copy (the repo stays clean) and uses a stand-in solver, so no OpenFOAM is needed.

What it runs:

- `-k` verifies that `Nx = ...;` exists in the .geo file
- run, then look at the `.geo` of one case
