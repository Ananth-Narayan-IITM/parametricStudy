# 12 continueFromPrevious (hysteresis chains)

Cases run strictly one after the other.  The latest written time of a case becomes the start (`0` and `0.orig`) of the next, with the boundary conditions of the base case evaluated for the new parameters (`chainseed.sh`; a real OpenFOAM chain is tested in `tests/test_chain_openfoam.py`), the mesh is kept, and parameter values may repeat (a loop up and down).  If a case fails the chain stops and the rest is `SKIPPED`; after the cause is fixed `-r` continues from the failed case.  Per tag (`continueFromPrevious true;` in a tag's paramDict or the main one); not with a changing `geoParameter` or `coreScreening`.  The case script learns it is a continuation from `PS_CHAIN` / `PS_CHAIN_FROM`. Here every case adds 1 to a counter it inherits, so case N ends with step N.

Run it:

```bash
bash testCase/examples/12_continue_from_previous/run.sh
```

It works in a temporary copy and uses a stand-in solver (no OpenFOAM needed).

What it runs:

- run: five cases in order; `10/step` of the last one is 5
- the second run makes case 3 fail: the chain stops, c4 and c5 are SKIPPED
- repair, `-r` finishes the chain

## Variants

- `continueFromPrevious first;` runs the first case alone and then all the others from its result, in parallel: example `14_continue_fan_out`.
- The `paramDict` and `Allrun` of this example carry the explanation (what each case gets, what a real case script
  skips with `PS_CHAIN`); a real OpenFOAM version is the tag `lidFan` of `testCase/container`.
