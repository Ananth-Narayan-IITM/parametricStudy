# 08 Colour themes

Colours come from a JSON profile: role -> rich style.  Shipped: `default`, `light`, `colorblind`, `mono` (folder `themes/`).  Your own file works with `--theme FILE`, the variable `PARAMETRICSTUDY_THEME`, or `~/.config/parametricStudy/theme.json`.  `--no-color` or `NO_COLOR=1` turns colour off.  Unknown roles or bad styles are reported with the role name.

Run it:

```bash
bash testCase/examples/08_themes/run.sh
```

It works in a temporary copy (the repo stays clean) and uses a stand-in solver, so no OpenFOAM is needed.

What it runs:

- run with each shipped theme and with `mytheme.json`
- a broken theme gives a clear error
