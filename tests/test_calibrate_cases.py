"""@file test_calibrate_cases.py
@brief ``-C`` with named cases does not need an earlier run: the cases the paramDict defines are enough."""

from conftest import make_suite
from helpers import snapshot

STUDY = {"tags": ("a", "b"), "m": "1 2", "t": "1", "nodes": "local local 0 4 auto\n"}


def test_calibration_with_named_cases_needs_no_earlier_run(run, tmp_path):
    root = make_suite(tmp_path / "s", **STUDY)
    assert not (root / "tags" / "a" / "paramDatabase").exists(), "nothing has run"
    before = snapshot(root)
    rc, out = run(root, "-C", "c1", "b/c4", "--repeat", "1")
    assert rc == 0 and "stored in" in out, out
    after = {k: v for k, v in snapshot(root).items() if not k.startswith("paramTimings")}
    assert after == before, "no case list, no results and no status were created"
    assert (root / "paramTimings" / "contention.csv").is_file(), "only the calibration is stored"
    assert "calibrated with a/c1 b/c4" in (root / "parametricHistory.txt").read_text()


def test_the_names_are_the_ones_the_first_run_will_use(run, tmp_path):
    root = make_suite(tmp_path / "s", **STUDY)
    rc, out = run(root, "-P")
    assert "c1" in out and "c4" in out
    rc, out = run(root, "-C", "c4", "--repeat", "1", "-n")
    assert rc == 0 and "runs (ranks x copies)" in out, out
    assert run(root, "-y")[0] == 0
    rc, out = run(root, "-C", "c4", "--repeat", "1")  # and after the run the same name still works
    assert rc == 0, out


def test_an_unknown_case_is_reported_with_a_hint(run, tmp_path):
    root = make_suite(tmp_path / "s", **STUDY)
    rc, out = run(root, "-C", "c9", "-n")
    assert rc == 2 and "neither in the study nor defined by the paramDict" in out, out
    rc, out = run(root, "-C", "zz/c1", "-n")
    assert rc == 2
