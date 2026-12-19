# Test cases

```text
testCase/
├── examples/    # self-contained scenarios, no OpenFOAM needed: start here
├── openfoam/    # the real EHD OpenFOAM case (tags coarse and fine)
└── container/   # reduced DAFoam topology-optimisation case (container runtime)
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
bin/parametricStudy testCase/openfoam -k       # check (needs OpenFOAM and gmsh on the nodes)
bin/parametricStudy testCase/openfoam -P -d    # plan
bin/parametricStudy testCase/openfoam -d -y    # run
```

`system/nodes.conf` lists `local` and the ssh nodes `taylor` and `pascal`; set `distributed false` in
`system/paramDict` to stay on this PC.  Tested here with `ehdFoam_b2R4` on the local node (two coarse
cases in about one minute) and with the fake-solver suite on `pascal`.

## container/

DAFoam case with `workerRuntime container`: one container per node (prepared when the scheduler first sends a case
there), `./Allmake` once for a new container or changed sources, every case with `docker exec` (see the README,
"Container runtime").  `nodes.conf` lists `node1`; its `tempRoot` must lie inside `containerSource`.  Tested for real
on `node1`, `node3` (image `dafoam-stable:v6`): one case with 2 ranks takes 2 min 40 s, two at once 3 min 20 s.
