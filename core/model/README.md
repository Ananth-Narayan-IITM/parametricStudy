# Base model

These files ship with the engine and are the starting point of every study, so that a
new study does not have to be calibrated first:

| File | Content |
|---|---|
| `nodeSpeed.csv` | speed of every node (1.0 = fastest), from `allParametric --calibrate --case ...` |
| `contention.csv` | slowdown of every node under load, from `allParametric --calibrate --load ...` |

Order of precedence for the speed of a node: your `system/nodeSpeed.conf`, the study's own
`paramTimings/nodeSpeed.csv`, this base model, what was learned from the history, 1.0.
The slowdown curves: the study's `paramTimings/contention.csv`, then this base model.
Whatever the history teaches (estimate errors) is applied on top of the speeds.

A row with a `host` applies only on that master (the node named `local` is the master
itself, so its numbers belong to that machine).

To update the base model after calibrating new nodes, copy the rows of the new nodes from
`paramTimings/nodeSpeed.csv` (columns: node, speed) and `paramTimings/contention.csv` of the
study into these files, then `copyToNodes` as usual.
