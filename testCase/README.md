# Test cases

```text
testCase/
├── examples/    # self-contained scenarios, no OpenFOAM needed: start here
├── openfoam/    # the real OpenFOAM case (backward-facing step: tags tag1 and tag2)
└── container/   # generic cavity study for the container runtime; also the example of notes and PDF
```

## examples/

Runnable scenarios (check, plan, failure and resume, append and number gaps, sets and mesh
parameters, several nodes, schedulers, the self-correcting model, colour themes, foreign load, stopping
a case, core screening, continueFromPrevious as a chain and as a fan-out, storeAllTime, calibration).  See [examples/README.md](examples/README.md).  `make examples` runs all of them;
`pytest tests/test_examples.py` does the same with assertions.

## openfoam/

The backward-facing step with the tags `tag1` (gmsh) and `tag2` (blockMesh).  `Allrun` just calls
`AllrunSimple`; the worker records time, exit code, memory and the log.

```bash
bin/allParametric testCase/openfoam -k       # check (needs OpenFOAM and gmsh on the nodes)
bin/allParametric testCase/openfoam -P -d    # plan
bin/allParametric testCase/openfoam -d -y    # run
```

`system/nodes.conf` lists the nodes; set `distributed false` in
`system/paramDict` to stay on this PC.  Tested here with `ehdFoam_b2R4` on the local node (two coarse
cases in about one minute) and with the fake-solver suite on `pascal`.

## container/

A generic lid-driven cavity (`icoFoam`, blockMesh; tags `coarse` and `fine`, 8 cases, and `lidFan`, 4 cases: the example of `continueFromPrevious first`, where lid speed 1 runs alone and 2, 3, 4 start from it in parallel) for `workerRuntime container`: one
container per node, any OpenFOAM image, `tempRoot` inside `containerSource` written with `$HOME`.  Edit `system/nodes.conf` and the `container*` entries of
`system/paramDict`, then `allParametric -k` and `allParametric`.
