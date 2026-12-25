"""@file test_openfoam_case.py
@brief The OpenFOAM test study (``testCase/openfoam``): it is consistent, and gmsh mesh variables reach every case.

The first tests need no OpenFOAM.  The ones that run the solvers are skipped when ``simpleFoam``, ``gmsh``,
``gmshToFoam``, ``blockMesh`` or ``mpirun`` is not on the PATH (source the OpenFOAM bashrc to run them).
"""

import csv
import os
import shutil
import signal
import subprocess
from pathlib import Path

import pytest
from helpers import cli, states

CASE = Path(__file__).resolve().parents[1] / "testCase" / "openfoam"
TOOLS = ["simpleFoam", "gmsh", "gmshToFoam", "blockMesh", "mpirun", "foamDictionary", "checkMesh"]
needs_foam = pytest.mark.skipif(
    any(shutil.which(t) is None for t in TOOLS), reason="OpenFOAM, gmsh and mpirun are not on the PATH"
)


# what a study run or the notes of the user leave in a folder: never part of the delivered study
GENERATED = (
    "parametric*",
    "paramTimings",
    "paramDatabase",
    "paramTimings",
    "*.xlsx",
    "*.pdf",
)


def copy_case(tmp_path):
    root = tmp_path / "study"
    shutil.copytree(CASE, root, ignore=shutil.ignore_patterns("run.sh", "README.md", *GENERATED))
    return root


def set_values(root, tag, **values):
    """@brief Replace the value lists of a tag's paramDict (``Nx="(40 60)"``)."""
    f = root / "tags" / tag / "system" / "paramDict"
    lines = f.read_text().splitlines()
    for i, line in enumerate(lines):
        for k, v in values.items():
            if line.startswith(f"{k} ") and line.rstrip().endswith(";") and "(" in line:
                lines[i] = f"{k} {v};"
    f.write_text("\n".join(lines) + "\n")


def tracked_files() -> list[Path]:
    """@brief The files of the delivered study (the committed ones: a run in this folder adds generated files)."""
    r = subprocess.run(["git", "ls-files", str(CASE)], capture_output=True, text=True, cwd=CASE)
    if r.returncode == 0 and r.stdout.strip():
        return [Path(x) for x in r.stdout.split("\n") if x]
    return [p for p in CASE.rglob("*") if p.is_file() and not any(p.match(g) for g in GENERATED)]


def test_the_study_has_nothing_generated_and_nothing_unwanted():
    names = {p.name for p in CASE.iterdir() if not any(p.match(g) for g in GENERATED)}
    assert names == {"system", "tags", "run.sh", "README.md"}, names
    files = [str(f) for f in tracked_files()]
    assert not [f for f in files if "/log." in f or "polyMesh/" in f], "no log or mesh is delivered"
    for tag in ("tag1", "tag2"):
        t = CASE / "tags" / tag
        assert not (t / "0").exists() and (t / "0.orig" / "U").is_file()
        assert (t / "system" / "paramDict").is_file() and (t / "calculationScript").is_file()
    assert (CASE / "tags" / "tag1" / "Mesh" / "step.geo").is_file()
    assert not (CASE / "tags" / "tag2" / "Mesh").exists(), "tag2 uses blockMesh"


def test_the_check_accepts_the_study_and_knows_the_mesh_variables(tmp_path):
    root = copy_case(tmp_path)
    r = cli(root, "-k")
    assert "[FAIL]" not in r.stdout + r.stderr, r.stdout + r.stderr
    p = cli(root, "-P")
    assert p.returncode == 0, p.stdout + p.stderr
    assert "Nx=400 Ny=200 u=20" in p.stdout, "the geo parameters are part of the case list"
    assert "u=20 nu=2e-5" in p.stdout


def test_a_parameter_that_is_not_in_the_geo_file_is_reported(tmp_path):
    root = copy_case(tmp_path)
    geo = root / "tags" / "tag1" / "Mesh" / "step.geo"
    geo.write_text(geo.read_text().replace("Ny = 100;", "Nz = 100;"))
    r = cli(root, "-k")
    assert r.returncode != 0 and "Ny" in r.stdout + r.stderr, r.stdout + r.stderr


@needs_foam
def test_gmsh_mesh_variables_reach_every_case_and_the_table(tmp_path):
    root = copy_case(tmp_path)
    set_values(root, "tag1", Nx="(40 60)", Ny="(20)", u="(10)")
    r = cli(root, "-y", "-T", "tag1", timeout=300)
    assert r.returncode == 0, r.stdout + r.stderr
    assert states(root) == {"step1": "DONE", "step2": "DONE"}
    out = root / "tags" / "tag1" / "parametricStudy"
    geo = {c: (out / c / "Mesh" / "step.geo").read_text() for c in ("step1", "step2")}
    assert "Nx = 40;" in geo["step1"] and "Nx = 60;" in geo["step2"], "each case keeps its own mesh variables"
    assert "Nx = 200;" in (root / "tags" / "tag1" / "Mesh" / "step.geo").read_text(), (
        "the base case is unchanged"
    )
    cells = {}
    for c in ("step1", "step2"):
        text = (out / c / "log.checkMesh").read_text()
        cells[c] = int(next(x for x in text.splitlines() if "cells:" in x).split()[-1])
    assert cells == {"step1": 900, "step2": 1350}, "the meshes really differ"
    table = root / "tags" / "tag1" / "paramDatabase" / "paramTable.csv"
    rows = list(csv.DictReader(table.open()))
    assert [(x["Nx"], x["Ny"], x["u"]) for x in rows] == [("40", "20", "10"), ("60", "20", "10")]
    assert rows[0]["studyType"] == "gridIndependence+parametricStudy"
    assert "version" not in rows[0] and "object" not in rows[0], "the FoamFile header is not a parameter"


@needs_foam
def test_a_case_stopped_by_abort_is_terminated_not_done(tmp_path):
    root = copy_case(tmp_path)
    set_values(root, "tag2", u="(10)", nu="(1e-5)")
    ctl = root / "tags" / "tag2" / "system" / "controlDict"
    ctl.write_text(ctl.read_text().replace("endTime         500;", "endTime         200000;"))
    calc = (
        root / "tags" / "tag2" / "calculationScript"
    )  # a small mesh: the test is about the abort, not the load
    calc.write_text(
        calc.read_text()
        .replace("nIn    50;", "nIn    10;")
        .replace("nDown  200;", "nDown  40;")
        .replace("nVert  100;", "nVert  10;")
    )
    p = subprocess.Popen(
        [str(Path(__file__).resolve().parents[1] / "bin" / "allParametric"), str(root), "-T", "tag2", "-y"],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
    )
    try:
        from test_nodes import wait_for

        assert wait_for(lambda: states(root).get("step1") == "RUNNING", timeout=60)
        assert wait_for(
            lambda: list(root.glob("parametricSuite/work/jobs/*/tag2/step1/case/log.simpleFoam")), 60
        )
        r = cli(root, "-X", "step1", "-W", "test", timeout=120)
        assert r.returncode == 0, r.stdout + r.stderr
        p.communicate(timeout=120)
    finally:
        if p.poll() is None:
            p.kill()
        for pidfile in root.glob("parametricSuite/work/jobs/*/*/*/job.pid"):  # never leave a solver running
            try:
                os.killpg(int(pidfile.read_text()), signal.SIGKILL)
            except (ValueError, OSError):
                pass
    assert states(root) == {"step1": "TERMINATED"}


@needs_foam
def test_the_run_script_in_quick_mode_finishes(tmp_path):
    env = {**__import__("os").environ, "WORK": str(tmp_path / "work"), "NO_COLOR": "1"}
    r = subprocess.run(
        ["bash", str(CASE / "run.sh"), "quick"], env=env, capture_output=True, text=True, timeout=600
    )
    assert r.returncode == 0, r.stdout[-2000:] + r.stderr[-2000:]
    assert "Quick run finished" in r.stdout and "12" in r.stdout
