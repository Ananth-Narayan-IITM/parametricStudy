"""@file test_container_example.py
@brief The delivered container example (a generic cavity): consistent, plannable, and runnable where OpenFOAM exists."""

import shutil
import subprocess
from pathlib import Path

import pytest
from helpers import cli, states

CASE = Path(__file__).resolve().parent.parent / "testCase" / "container"
HAS_FOAM = all(shutil.which(t) for t in ("blockMesh", "icoFoam", "foamDictionary"))


def tracked() -> list[str]:
    r = subprocess.run(["git", "ls-files", "."], capture_output=True, text=True, cwd=CASE)
    return [x for x in r.stdout.split("\n") if x]


def copy(tmp_path, local=True):
    root = tmp_path / "study"
    shutil.copytree(
        CASE, root, ignore=shutil.ignore_patterns("run.sh", "README.md", "parametric*", "paramTimings")
    )
    if local:
        (root / "system" / "nodes.conf").write_text("local local 0 4 auto\n")
        pd = root / "system" / "paramDict"
        pd.write_text(
            pd.read_text().replace("workerRuntime          container;", "workerRuntime          local;")
        )
    return root


def test_the_example_is_generic_and_has_no_generated_files():
    files = tracked()
    assert "system/observationTemplate.json" in files and "run.sh" not in files
    assert not [f for f in files if f.startswith("parametric") or "/log." in f or "polyMesh" in f]
    text = (CASE / "system" / "paramDict").read_text()
    assert "icoFoam" in text and "DAFoam/" not in text.split("containerSource")[0]
    for t in ("coarse", "fine"):
        assert (CASE / "tags" / t / "0.orig" / "U").is_file() and (CASE / "tags" / t / "Allrun").is_file()
    conf = (CASE / "system" / "nodes.conf").read_text()
    assert "/tmp/parametricWork" not in conf and "$HOME/AM24D038/DAFoam/.parametricWork" in conf


def test_the_example_plans_twelve_cases_in_three_tags_and_lists_them_with_comments(tmp_path):
    root = copy(tmp_path)
    r = cli(root, "-P")
    assert r.returncode == 0, r.stdout + r.stderr
    assert all(f"cav{i}" in r.stdout for i in range(1, 13)), r.stdout
    r = cli(root, "-m")
    assert r.returncode == 0 and "coarse" in r.stdout and "fine" in r.stdout and "cavity" in r.stdout, (
        r.stdout
    )


def test_the_container_settings_are_checked_with_the_node_paths(tmp_path):
    root = copy(tmp_path, local=False)
    r = cli(root, "-k")
    assert "must be inside containerSource" not in r.stdout + r.stderr, (
        "the $HOME form of tempRoot is accepted"
    )


def test_the_template_and_a_latex_note_make_a_pdf(tmp_path):
    root = copy(tmp_path)
    assert cli(root, "-o", "Re = $\\frac{U L}{\\nu}$ on the **fine** mesh", "--about", "fine").returncode == 0
    out = tmp_path / "o.pdf"
    r = cli(root, "--pdf", str(out), "--no-open")
    assert r.returncode == 0 and out.is_file() and b"Lid-driven cavity" in out.read_bytes(), (
        r.stdout + r.stderr
    )


@pytest.mark.skipif(not HAS_FOAM, reason="OpenFOAM tools are not on the PATH")
def test_a_coarse_case_really_runs(tmp_path):
    root = copy(tmp_path)
    r = cli(root, "-T", "coarse", "-y", timeout=300)
    assert r.returncode == 0, r.stdout + r.stderr
    done = [c for c, v in states(root).items() if v == "DONE"]
    assert len(done) == 4, states(root)  # the four coarse cases; the fine tag was not asked for


@pytest.mark.skipif(not HAS_FOAM, reason="OpenFOAM tools are not on the PATH")
def test_the_lidfan_tag_runs_a_fan_out_with_real_openfoam(tmp_path):
    root = copy(tmp_path)
    r = cli(root, "-T", "lidFan", "-y", timeout=600)
    assert r.returncode == 0, r.stdout[-2500:] + r.stderr
    assert len([c for c, v in states(root).items() if v == "DONE"]) == 4, states(root)
    assert "continueFromPrevious first" in r.stdout
    arch = root / "tags" / "lidFan" / "parametricStudy"
    cases = sorted(arch.iterdir(), key=lambda p: int(p.name[3:]))
    assert len(cases) == 4
    parent, kids = cases[0], cases[1:]
    for k in kids:
        assert (k / "0" / "U").read_text().split("boundaryField")[0].count("nonuniform") == 1, (
            "starts from the parent"
        )
        assert not list(k.glob("log.blockMesh")), "no new mesh in a continuation"
    assert list(parent.glob("log.blockMesh"))
