# 07 The self-correcting timing model

Every finished case teaches the model: the prediction is compared with the actual time, the error is stored, node speed and case cost are refitted, a lasting bias is corrected, and old observations fade (`timingHalfLife`).  Look at `--show-timings` after each run: the estimate error shrinks.

Run it:

```bash
bash testCase/examples/07_model_feedback/run.sh
```

It works in a temporary copy (the repo stays clean) and uses a stand-in solver, so no OpenFOAM is needed.

What it runs:

- three runs; after each one `--show-timings`
- `paramTimings/observations.csv` holds every observation including the estimate that was made
- `-C` (calibrate) measures node speed and slowdown; `--forget-timings` clears the memory
