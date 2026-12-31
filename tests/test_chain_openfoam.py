"""@file test_chain_openfoam.py
@brief continueFromPrevious with real OpenFOAM: each step starts from the previous solution AND gets its own boundary
conditions.

The cavity example is run as a chain with the lid speed U = 1, 2, 3, 2 (a hysteresis loop), once with ascii and once
with binary fields.  The lid speed enters the case only as a macro of ``0.orig/U`` (``$U`` from ``calculationScript``),
exactly like ``$enableEHD`` in an EHD case: a written time folder holds only the evaluated number, so a chain that just
copies the last time as ``0`` repeats the first step again and again.
"""

import os
import re
import shutil
from pathlib import Path

import pytest
from helpers import cli, states

SRC = Path(__file__).resolve().parent.parent / "testCase" / "container" / "tags" / "coarse"
HAS_FOAM = all(shutil.which(t) for t in ("blockMesh", "icoFoam", "foamDictionary"))
pytestmark = pytest.mark.skipif(not HAS_FOAM, reason="OpenFOAM tools are not on the PATH")
SPEEDS = [1, 2, 3, 2]


def chain_study(tmp_path: Path, fmt: str, speeds=SPEEDS, name="chain") -> Path:
    """A plain study: the cavity with ``sets`` of lid speeds and ``continueFromPrevious``."""
    root = tmp_path / name
    shutil.copytree(SRC, root, ignore=shutil.ignore_patterns("parametric*", "paramTimings"))
    (root / "system" / "nodes.conf").write_text("local local 0 4 auto\n")
    # the case script of a continuation: the one delivered with the example (PS_CHAIN guards meshing)
    shutil.copy(SRC.parent / "lidFan" / "AllrunSimple", root / "AllrunSimple")
    cd = root / "system" / "controlDict"
    t = cd.read_text()
    t = re.sub(r"^writeFormat\s+\w+;", f"writeFormat {fmt};", t, flags=re.M)
    t = re.sub(r"^endTime\s+[^;]+;", "endTime 0.1;", t, flags=re.M)
    t = re.sub(r"^writeInterval\s+[^;]+;", "writeInterval 0.1;", t, flags=re.M)
    cd.write_text(t)
    pd = root / "system" / "paramDict"
    lines = [x for x in pd.read_text().splitlines() if not re.match(r"^(U|nu|parameters|processors)\b", x)]
    rows = " ".join(f"({v})" for v in speeds)
    pd.write_text(
        "\n".join(lines)
        + f"\nprocessors 1;\nparameters (U);\nsets ({rows});\nprefix cav;\ncontinueFromPrevious true;\n"
        "distributed false;\nlogTimeZone UTC;\npollInterval 0.2;\nsmokeCases 0;\nnodeLoadGuard false;\n"
    )
    return root


def last_time(case: Path) -> Path:
    times = [
        d for d in case.iterdir() if d.is_dir() and re.fullmatch(r"[0-9.]+", d.name) and float(d.name) > 0
    ]
    return max(times, key=lambda d: float(d.name))


def lid_value(path: Path) -> str:
    """The value of the moving wall in a field file (the boundaryField is text also in a binary file)."""
    data = path.read_bytes()
    tail = data[data.rindex(b"\nboundaryField") :].decode("latin-1")
    m = re.search(r"movingWall\s*\{[^}]*?value\s+uniform\s*\(\s*([-0-9.e+]+)\s", tail)
    assert m, tail[:300]
    return m.group(1)


def boundary_offset(path: Path) -> int:
    return path.read_bytes().rindex(b"\nboundaryField") + 1


@pytest.mark.parametrize("fmt", ["ascii", "binary"])
def test_each_step_continues_the_previous_solution_with_its_own_boundary_conditions(tmp_path, fmt):
    root = chain_study(tmp_path, fmt)
    r = cli(root, "-y", timeout=600)
    assert r.returncode == 0, r.stdout[-3000:] + r.stderr[-1500:]
    assert states(root) == {f"cav{i}": "DONE" for i in range(1, 5)}
    arch = root / "parametricStudy"
    for i, speed in enumerate(SPEEDS, 1):
        case = arch / f"cav{i}"
        assert not (case / ".chain").exists(), "the helper folder is removed"
        assert lid_value(last_time(case) / "U") == str(speed), "the solver ran with the lid of this step"
        if i == 1:
            assert "$U" in (case / "0" / "U").read_text(), "step 1 starts from the base case as it is"
            continue
        # the boundary condition of THIS step was applied (evaluated), not the one of the step before
        assert lid_value(case / "0" / "U") == str(speed), f"cav{i}: lid {lid_value(case / '0' / 'U')}"
        assert lid_value(case / "0.orig" / "U") == str(speed)
        # the start is the previous solution: its file up to the boundary is identical to the previous result,
        # byte for byte (ascii or binary), time information removed
        prev = last_time(arch / f"cav{i - 1}") / "U"
        start = case / "0" / "U"
        n = boundary_offset(prev)
        assert start.read_bytes()[:n] == prev.read_bytes()[:n], (
            f"cav{i}: internalField is not the previous result"
        )
        assert not (case / "0" / "uniform").exists()
    # the history matters: the same speed again (cav2 and cav4, U = 2) does not end in the same state
    a = (last_time(arch / "cav2") / "U").read_bytes()
    b = (last_time(arch / "cav4") / "U").read_bytes()
    assert (
        a[boundary_offset(last_time(arch / "cav2") / "U") :]
        == b[boundary_offset(last_time(arch / "cav4") / "U") :]
    )
    assert (
        a[: boundary_offset(last_time(arch / "cav2") / "U")]
        != b[: boundary_offset(last_time(arch / "cav4") / "U")]
    )


def test_the_first_step_starts_from_the_base_case_and_the_second_is_not_a_repeat(tmp_path):
    root = chain_study(tmp_path, "ascii", speeds=[1, 2])
    assert cli(root, "-y", timeout=300).returncode == 0
    arch = root / "parametricStudy"
    first = (arch / "cav1" / "0" / "U").read_text()
    assert "internalField   uniform (0 0 0)" in first, "step 1: the base initial condition"
    second = (arch / "cav2" / "0" / "U").read_text()
    assert "nonuniform" in second.split("boundaryField")[0], "step 2: the solution of step 1"
    # a fresh start with U = 2 gives another state than step 2 of the chain (which came from U = 1)
    fresh = chain_study(tmp_path, "ascii", speeds=[2], name="fresh")
    assert cli(fresh, "-y", timeout=300).returncode == 0
    chained = (last_time(arch / "cav2") / "U").read_text()
    alone = (last_time(fresh / "parametricStudy" / "cav1") / "U").read_text()
    assert (
        chained.split("boundaryField")[0].split("internalField")[1]
        != alone.split("boundaryField")[0].split("internalField")[1]
    )


def test_the_case_script_can_tell_it_is_a_continuation(tmp_path):
    root = chain_study(tmp_path, "ascii", speeds=[1, 2, 3])
    allrun = root / "AllrunSimple"
    allrun.write_text(
        allrun.read_text().replace(
            "rm -rf 0 processor*",
            'echo "chain=${PS_CHAIN:-0} from=${PS_CHAIN_FROM:-none}" > chain.txt\nrm -rf 0 processor*',
            1,
        )
    )
    assert cli(root, "-y", timeout=300).returncode == 0
    got = [(root / "parametricStudy" / f"cav{i}" / "chain.txt").read_text().strip() for i in (1, 2, 3)]
    assert got == ["chain=0 from=none", "chain=1 from=cav1", "chain=1 from=cav2"], got


def test_a_step_that_cannot_apply_its_boundary_conditions_fails_with_the_reason_and_stops_the_chain(
    tmp_path, monkeypatch
):
    root = chain_study(tmp_path, "ascii", speeds=[1, 2, 3])
    # a foamDictionary that works except for -expand (the first case never needs it, the second does)
    fake = tmp_path / "bin"
    fake.mkdir()
    real = shutil.which("foamDictionary")
    (fake / "foamDictionary").write_text(
        f'#!/bin/bash\nfor a in "$@"; do [ "$a" = -expand ] && {{ echo "boom: cannot expand" >&2; exit 1; }}; done\n'
        f'exec {real} "$@"\n'
    )
    (fake / "foamDictionary").chmod(0o755)
    monkeypatch.setenv("PATH", f"{fake}:{os.environ['PATH']}")
    r = cli(root, "-y", timeout=300)
    st = states(root)
    assert st["cav1"] == "DONE" and st["cav2"] == "FAILED" and st["cav3"] == "SKIPPED", st
    text = r.stdout + r.stderr + "".join(f.read_text(errors="replace") for f in root.rglob("cav2.log"))
    assert "cannot expand the boundary conditions" in text and "boom" in text, text[-1500:]


def test_fan_out_children_start_from_the_first_case_with_their_own_boundary_conditions(tmp_path):
    """Lid speed 1 is the parent; 2, 3 and 4 all start from ITS result (not from each other) and run together."""
    root = chain_study(tmp_path, "binary", speeds=[1, 2, 3, 4], name="fan")
    pd = root / "system" / "paramDict"
    pd.write_text(pd.read_text().replace("continueFromPrevious true;", "continueFromPrevious first;"))
    r = cli(root, "-y", timeout=600)
    assert r.returncode == 0, r.stdout[-3000:] + r.stderr[-1500:]
    assert states(root) == {f"cav{i}": "DONE" for i in range(1, 5)}
    arch = root / "parametricStudy"
    parent = last_time(arch / "cav1") / "U"
    n = boundary_offset(parent)
    for i, speed in ((2, 2), (3, 3), (4, 4)):
        case = arch / f"cav{i}"
        start = case / "0" / "U"
        assert start.read_bytes()[:n] == parent.read_bytes()[:n], f"cav{i}: not the result of the parent"
        assert lid_value(start) == str(speed), "the boundary condition of this case, not the parent's"
        assert lid_value(last_time(case) / "U") == str(speed)
        assert not (case / ".chain").exists()
    lines = r.stdout.splitlines()
    pos = lambda s: next(i for i, ln in enumerate(lines) if ln.strip().startswith(s))  # noqa: E731
    assert pos("DONE   main/cav1") < min(pos(f"START  main/cav{i}") for i in (2, 3, 4))
