"""@file test_examples.py
@brief Every example under testCase/examples must run to the end (they are the user's reference)."""

import os
import subprocess
from pathlib import Path

import pytest

EX = Path(__file__).resolve().parent.parent / "testCase" / "examples"
NAMES = sorted(p.name for p in EX.iterdir() if (p / "run.sh").is_file())

EXPECT = {
    "01_basic": ["all cases finished", "Plan (", "Excel report written"],
    "02_failure_resume": ["FAILED", "all cases finished"],
    "03_append_and_gaps": [
        "gaps before appending: missing 2-3",
        "7 case(s) renumbered",
        "next case number  9",
    ],
    "04_sets_and_geo": ["Nx = 150;", "Nx = 10;"],
    "05_nodes": ["-> nodeA", "-> nodeB", "taken away"],
    "06_schedulers": ["Plan (fifo)", "Plan (bestFit)", "all cases finished"],
    "07_model_feedback": ["estimate error per case", "observation(s) forgotten"],
    "08_themes": ["unknown role 'okay'"],
    "09_foreign_load": ["exceeded its capacity", "was over capacity 1 time(s)"],
    "10_terminate_case": ["terminated manually: not converging", "stopped"],
    "11_core_screening": [
        "Core scaling summary",
        "recommended production core",
        "cores,seconds,speedup,efficiency",
    ],
    "12_continue_from_previous": ["step 5", "the chain stops here", "SKIPPED", "all cases finished"],
    "13_store_all_time": ["archived times: 20 40 60"],
    "14_continue_fan_out": [
        "fan2: step 2 from fan1",
        "fan4: step 2 from fan1",
        "started from the old result of fan1",
        "the parent fan1 is FAILED",
    ],
    "benchmark": ["Node speed (1.0 = fastest)", "stored in"],
}


SERIAL = {"09_foreign_load"}  # reacts to the real load of the PC


@pytest.mark.parametrize(
    "name", [pytest.param(n, marks=pytest.mark.serial) if n in SERIAL else n for n in NAMES]
)
def test_example_runs(name, tmp_path):
    env = dict(os.environ, WORK=str(tmp_path / "work"))
    p = subprocess.run(
        ["bash", str(EX / name / "run.sh")], capture_output=True, text=True, env=env, timeout=600, check=False
    )
    out = p.stdout + p.stderr
    assert p.returncode == 0, out[-3000:]
    for needle in EXPECT.get(name, []):
        assert needle in out, f"{name}: missing '{needle}'"


def test_every_example_has_a_readme_and_is_listed():
    index = (EX / "README.md").read_text()
    for n in NAMES:
        assert (EX / n / "README.md").is_file()
        assert n in index
