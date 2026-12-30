# 14 continueFromPrevious first (fan-out)

The first case is the **parent**: it runs alone from the base case.  When it is `DONE` all the other cases start from
**its** result, not from each other, each with the boundary conditions of its own parameters (macros, `#calc`,
`#include`), and run **in parallel**.  Typical use: `T` = 0, 100, 200, 300, 400 where the converged `T` = 0 is a good
start for all the others.  `continueFromPrevious true;` (example 12) is the serial chain.

Mind the physics: `T` = 400 started from `T` = 0 is not the state reached through 100, 200 and 300 when the problem is
path-dependent, and a big jump may converge slowly.

Run it:

```bash
bash testCase/examples/14_continue_fan_out/run.sh
```

It works in a temporary copy and uses a stand-in solver (no OpenFOAM needed).  The real thing, with OpenFOAM, is the tag
`lidFan` of `testCase/container` (cavity, lid speed 1 to 4).

What it runs:

- run: `fan1` alone, then `fan2`, `fan3` and `fan4` together; the counter is 1 for the parent and 2 for every child
  (a chain would give 1 2 3 4), `PS_CHAIN_FROM` is `fan1` for all of them
- `-R fan1` warns that `fan2, fan3, fan4` started from the old result of the parent
- `-R fan3` runs only that child again, from the parent
- a failing parent: the three children are `SKIPPED`
