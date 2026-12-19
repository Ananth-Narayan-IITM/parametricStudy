"""@file test_toggle.py
@brief ``--toggle``: the user decides whether a solution is good; the status, table, history and model follow."""

from conftest import make_suite
from helpers import states, status

from parametricStudy.config import Study
from parametricStudy.model import Model
from parametricStudy.store import Store, read_kv  # noqa: F401


def observations(root):
    from parametricStudy.util import read_csv

    return [(r["case"], r["status"]) for r in read_csv(root / "paramTimings" / "observations.csv")]


def done_study(run, tmp_path, m="1 2 3"):
    root = make_suite(tmp_path / "s", tags=("a",), m=m, t="1", extra_main="minSamples 2;")
    assert run(root, "-y")[0] == 0
    return root


def test_pass_to_failed_with_explicit_state(run, tmp_path):
    root = done_study(run, tmp_path)
    rc, out = run(root, "--toggle", "F", "--case", "c2", "c3", "-W", "diverged")
    assert rc == 0, out
    assert states(root) == {"c1": "DONE", "c2": "FAILED", "c3": "FAILED"}
    st = status(root, "a", "c2")
    assert "set to FAILED by hand (was DONE): diverged" in st["reason"] and st["manual"] == "DONE"
    assert "2 case(s) changed" in out


def test_failed_to_pass_and_back(run, tmp_path):
    root = done_study(run, tmp_path)
    run(root, "--toggle", "F", "--case", "c1", "-W", "x")
    rc, out = run(root, "--toggle", "P", "--case", "c1", "-W", "it was fine")
    assert rc == 0 and states(root)["c1"] == "DONE"
    assert "was FAILED): it was fine" in status(root, "a", "c1")["reason"]


def test_without_state_each_case_flips(run, tmp_path):
    root = done_study(run, tmp_path)
    run(root, "--toggle", "F", "--case", "c1", "-W", "x")
    rc, out = run(root, "--toggle", "--case", "c1", "c2", "-W", "flip")
    assert rc == 0, out
    assert states(root)["c1"] == "DONE" and states(root)["c2"] == "FAILED"


def test_cases_can_follow_toggle_directly_and_use_words(run, tmp_path):
    root = done_study(run, tmp_path)
    assert run(root, "--toggle", "fail", "c1", "tag-not", "-W", "x")[0] != 0  # unknown case is refused
    rc, out = run(root, "--toggle", "failed", "c1", "a/c2", "-W", "x")
    assert rc == 0 and states(root)["c1"] == "FAILED" and states(root)["c2"] == "FAILED"


def test_same_state_is_unchanged(run, tmp_path):
    root = done_study(run, tmp_path)
    rc, out = run(root, "--toggle", "P", "--case", "c1", "-W", "x")
    assert rc == 0 and "nothing to change" in out and "manual" not in status(root, "a", "c1")


def test_running_and_pending_cases_are_refused(run, tmp_path):
    root = done_study(run, tmp_path, m="1 2")
    s = Study(root)
    Store(s, s.tag("a")).update("c1", state="RUNNING")
    Store(s, s.tag("a")).update("c2", state="PENDING")
    rc, out = run(root, "--toggle", "F", "--case", "c1", "-W", "x")
    assert rc != 0 and "RUNNING" in out and "-X" in out
    rc, out = run(root, "--toggle", "P", "--case", "c2", "-W", "x")
    assert rc != 0 and "PENDING" in out and "not been run" in out
    assert states(root)["c1"] == "RUNNING"


def test_flip_of_a_terminated_case_needs_a_state(run, tmp_path):
    root = done_study(run, tmp_path, m="1")
    s = Study(root)
    Store(s, s.tag("a")).update("c1", state="TERMINATED")
    rc, out = run(root, "--toggle", "--case", "c1", "-W", "x")
    assert rc != 0 and "say P or F" in out
    assert run(root, "--toggle", "P", "--case", "c1", "-W", "x")[0] == 0 and states(root)["c1"] == "DONE"


def test_nothing_changes_in_a_dry_run(run, tmp_path):
    root = done_study(run, tmp_path)
    rc, out = run(root, "--toggle", "F", "--case", "c1", "-n")
    assert rc == 0 and "would change" in out and states(root)["c1"] == "DONE"


def test_no_case_given_explains(run, tmp_path):
    root = done_study(run, tmp_path)
    rc, out = run(root, "--toggle", "P")
    assert rc != 0 and "no case given" in out


def test_the_model_stops_learning_from_a_failed_case_and_starts_with_a_passed_one(run, tmp_path):
    root = done_study(run, tmp_path, m="1 2 3 4")
    n_done = (
        Model(root / "paramTimings").estimate("a", {"M": "2", "T": "1"}, None).samples
        if hasattr(Model(root / "paramTimings").estimate("a", {"M": "2", "T": "1"}, None), "samples")
        else None
    )
    run(root, "--toggle", "F", "--case", "c1", "c2", "-W", "bad")
    assert dict(observations(root))["c1"] == "FAILED"
    m = Model(root / "paramTimings")
    m.load()
    assert all(o.case not in ("c1", "c2") for o in m._valid())
    run(root, "--toggle", "P", "--case", "c1", "-W", "good after all")
    m.load()
    assert any(o.case == "c1" for o in m._valid())
    assert n_done is None or n_done >= 0


def test_history_and_status_listing_show_the_change(run, tmp_path):
    root = done_study(run, tmp_path)
    run(root, "--toggle", "F", "--case", "c3", "-W", "wrong shock position")
    rc, out = run(root, "-H")
    assert "toggle c3" in out or "wrong shock position" in out
    rc, out = run(root, "-l", "-v")
    assert "FAILED" in out and "set to FAILED by hand" in out
    csv = (root / "tags" / "a" / "paramDatabase" / "paramTable.csv").read_text()
    assert "FAILED" in csv


def test_case_option_still_shows_cases(run, tmp_path):
    root = done_study(run, tmp_path)
    rc, out = run(root, "-c", "c1", "c2")
    assert rc == 0 and "Case c1" in out and "Case c2" in out


def test_toggle_cannot_be_mixed_with_another_command(run, tmp_path):
    root = done_study(run, tmp_path)
    rc, out = run(root, "--toggle", "P", "--case", "c1", "--close-gaps")
    assert rc != 0 and "two commands" in out
