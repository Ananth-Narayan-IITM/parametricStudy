# Test cases

```text
testCase/
├── examples/    # self-contained scenarios, no OpenFOAM needed: start here
├── openfoam/    # the real EHD OpenFOAM case (tags coarse and fine)
└── container/   # generic cavity study for the container runtime; also the example of notes and PDF
```

## examples/

Eleven runnable scenarios (check, plan, failure and resume, append and number gaps, sets and mesh
parameters, several nodes, schedulers, the self-correcting model, colour themes, foreign load, stopping
a case, calibration).  See [examples/README.md](examples/README.md).  `make examples` runs all of them;
`pytest tests/test_examples.py` does the same with assertions.

## openfoam/

The original EHD case with the tags `coarse` (4 ranks) and `fine` (8 ranks).  `Allrun` just calls
`AllrunSimple`; the worker records time, exit code, memory and the log.

```bash
bin/allParametric testCase/openfoam -k       # check (needs OpenFOAM and gmsh on the nodes)
bin/allParametric testCase/openfoam -P -d    # plan
bin/allParametric testCase/openfoam -d -y    # run
```

`system/nodes.conf` lists `local` and the ssh nodes `taylor` and `pascal`; set `distributed false` in
`system/paramDict` to stay on this PC.  Tested here with `ehdFoam_b2R4` on the local node (two coarse
cases in about one minute) and with the fake-solver suite on `pascal`.

## container/

A generic lid-driven cavity (`icoFoam`, blockMesh; tags `coarse` and `fine`, 8 cases) for `workerRuntime container`: one
container per node, any OpenFOAM image, `tempRoot` inside `containerSource` written with `$HOME`.  `run.sh` (default
`local`, no docker; `run.sh container` for the real runtime) tries nearly every option, including the notes and the
PDF.  See [container/README.md](container/README.md).
