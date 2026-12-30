# Container example: a lid-driven cavity

A small, **generic** study for the container runtime (`workerRuntime container`): `icoFoam` + `blockMesh`, so it runs
in any OpenFOAM image and on any OpenFOAM version (no gmsh, no Scotch, no custom solver).  It is also the example of
nearly every feature of `allParametric`, including the notes and the PDF.

| tag | mesh | cases | run time |
|---|---|---|---|
| `coarse` | 20 x 20 cells, dt 1e-3 | 4 (`U` 1 2, `nu` 0.01 0.005) | about 2 s |
| `fine` | 100 x 100 cells, dt 2e-4 | 4 (the same values) | about 30 s |

```
testCase/container/
├── system/paramDict                 suite keys + the container keys (image, user, source, mount, env script, Allmake)
├── system/nodes.conf                the nodes; tempRoot inside containerSource, written with $HOME (home of the node)
├── system/observationTemplate.json  PDF template: title, header/footer, colours, {coarse.comment} placeholders, LaTeX
├── tags/coarse, tags/fine           a plain OpenFOAM case each (0.orig, constant, system, calculationScript, Allrun*)
└── run.sh                           tries the options in a throw-away copy
```

## Try it

```bash
bash testCase/container/run.sh              # "local": the same study on this PC, no docker (source OpenFOAM first)
bash testCase/container/run.sh container-local  # the real runtime (docker) on THIS PC only: verify image and env script
bash testCase/container/run.sh container    # the real runtime on the nodes; edit system/nodes.conf and paramDict first
```

`run.sh` does: help, `-k`, `-m` (every tag, case and gap), `-P`, `-n`, calibration with the study's own cases (`-C cav1
cav5`) before anything ran, the run, `-l -v`, `-c`, `-H`, rerun (`-R`), delete a case (number gap) and `--close-gaps`,
append with repeated values (`-a`), notes (`-o`) with markdown and LaTeX, the PDF (`--pdf`), the Excel report, `--clean-nodes
-n`, `--clean-containers -n`, and `-x --model`.

## Make it yours (container mode)

1. **Nodes**: `system/nodes.conf`: one line per node (`name ssh rank cores tempRoot none`).  The tempRoot **must be inside
   `containerSource`** (the container only sees that tree); `$HOME/...` is the home folder of that node.
   Every node needs docker (your user in the `docker` group), ssh without password and the image.  `allParametric -k`
   tells what is missing.
2. **Image and tools**: in `system/paramDict` set `containerImage`, `containerUser`, `containerEnvScript` (the file
   sourced inside the image to get OpenFOAM) and `containerSource`/`containerMount`.
   * Stock OpenFOAM image: `containerAllmake never` (nothing to compile).  
   * Your own solver in a source tree (DAFoam, a library): keep `containerAllmake auto`; `./Allmake` in the tree runs
     once per container, again only when the sources change.
3. **Your own case**: replace `tags/<tag>` by your case.  The rules are the same as for any study: `Allrun` starts the case
   (reads `NP`), `calculationScript` holds the parameters, `system/paramDict` of the tag lists `parameters`, values,
   `runComment`/`runTag`/`authorNote`.  The controlDict needs the `abort` function object for `-X`.

## Running inside a container (permissions)

If you start `allParametric` inside a container with the study mounted from the host, the container user (for example
`dafoamuser`) must be able to **write** in the study folder (it creates `parametricSuite/`, the history, the results).
`-k` only reads, so it passes even then; a run stops with "no write permission ... (owner uid, mode)".  On the host:
`chgrp -R daFoamReadWrite <study> && chmod -R g+rwX <study> && chmod g+s <study>` (use the group the container user is in),
or work in a copy of the study that the container user owns.

## Notes and the PDF

```
allParametric -o                              # vim opens with the earlier notes; write markdown and LaTeX, :wq
allParametric -o "fine needs a smaller dt" --about fine
allParametric --pdf                           # parametricObservations.pdf, opened in the viewer
```

The template `system/observationTemplate.json` shows the placeholders (`{coarse.comment}`, `{coarse.cases}`, `{ncases}`),
`latexPreamble` for own macros and `intro`/`tagBlock` texts.  Notes, history and the PDF are written into the study
folder; they are not part of this delivered example (`.gitignore`).

## Cleaning the nodes

`allParametric --clean-nodes -n` lists what a study left in the tempRoot of the nodes, `--clean-nodes` removes it (running
jobs and unfetched results stay), `--include-others` also idle folders of other studies, `--clean-containers` the kept
containers.
