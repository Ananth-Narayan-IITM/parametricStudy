# Built-in benchmark

`parametricStudy -C` (calibrate) uses this solver-free case when no study case is named (always with `--default`, and
whenever the study has no finished case yet).  `bench/Allrun` is a fixed amount of integer work in `awk` (about 10 s
on a 3 GHz core), so it needs neither OpenFOAM nor a mesh and works on any node, also in the container runtime.
It runs alone on each node (node speed) and then as 1, 2, 3 ... copies at once (slowdown under load).
