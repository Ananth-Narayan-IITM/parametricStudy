"""@file test_crash_points.py
@brief The master's metadata is right at every moment of a case's life, so a power cut loses nothing.

``PARAMETRIC_TEST_CRASH_POINT`` kills the master (``SIGKILL``) at a named point of a case:

* ``registered``  the job is in ``jobs.json``, nothing has been started on the node yet
* ``launched``    the worker runs on the node (the status file has not been written)
* ``pulled``      the results are on the master (still in the staging folder)
* ``archived``    the results are in the study folder and synced to disk
* ``recorded``    the status is ``DONE``/``FAILED`` (the node still has its copy)
* ``cleaned``     the node's copy is removed, the registry entry too

After each of them ``-r`` must finish every case, run every case exactly once, and leave nothing behind.
"""

import json

import pytest
from helpers import states
from test_nodes import dist_suite, run_async, wait_for
from test_power_cut import alive, only_node

POINTS = ["registered", "launched", "pulled", "archived", "recorded", "cleaned"]


def runs(log):
    """@brief ``M=.. T=..`` line to number of executions of the fake solver."""
    out: dict[str, int] = {}
    if log.is_file():
        for line in log.read_text().splitlines():
            out[line] = out.get(line, 0) + 1
    return out


def study(tmp_path, t="1 2"):
    """@brief A study with one ssh node only."""
    root = dist_suite(
        tmp_path,
        "nodeA",
        m="1",
        t=t,
        extra_main="tagAffinityFallback false; smokeCases 0; maxConcurrentCases 4;",
    )
    only_node(root, "nodeA")
    return root


@pytest.mark.parametrize("point", POINTS)
def test_power_cut_at_each_point_of_a_cases_life_is_recovered_without_rerun_or_loss(tmp_path, point):
    root = study(tmp_path)
    log = tmp_path / "runs.log"
    env = {"FAKE_SLEEP": "1", "FAKE_RUNLOG": str(log), "PARAMETRIC_TEST_CRASH_POINT": point}
    p = run_async(root, "-y", env=env)
    p.communicate(timeout=120)
    assert p.returncode == -9, f"the run was not cut at {point}"
    reg_file = root / "parametricSuite" / "jobs.json"
    reg = json.loads(reg_file.read_text()) if reg_file.is_file() else {}
    st = states(root)
    # the metadata is consistent at the moment of the cut: a case is final, or listed, or never started
    for c, s in st.items():
        assert s in ("DONE", "FAILED", "TERMINATED", "PENDING") or f"alpha/{c}" in reg, (
            point,
            c,
            s,
            list(reg),
        )
    if point in ("registered", "launched"):
        assert reg, "the job was written down before it started"
    if point in ("pulled", "archived"):
        assert reg, "the case is still listed: its status was not written yet"
    q = run_async(root, "-r", "-y", env={"FAKE_SLEEP": "1", "FAKE_RUNLOG": str(log)})
    out, _ = q.communicate(timeout=180)
    assert q.returncode == 0, f"{point}\n{out}"
    assert set(states(root).values()) == {"DONE"}, f"{point}: {states(root)}"
    counts = runs(log)
    assert sum(counts.values()) == 2 and set(counts.values()) == {1}, (
        f"{point}: a case ran twice or never: {counts}"
    )
    assert not list((tmp_path / "work_nodeA" / "jobs").glob("*/*/*")), (
        f"{point}: job folders left on the node"
    )
    assert not json.loads(reg_file.read_text()), f"{point}: registry entries left"
    for c in ("c1", "c2"):
        assert (root / "tags" / "alpha" / "parametricStudy" / c / "1" / "result").is_file(), (
            f"{point}: no result of {c}"
        )
    assert wait_for(lambda: alive(str(tmp_path / "work_nodeA")) == 0, timeout=20)


def test_a_second_power_cut_during_the_recovery_is_recovered_too(tmp_path):
    root = study(tmp_path)
    log = tmp_path / "runs.log"
    base = {"FAKE_SLEEP": "1", "FAKE_RUNLOG": str(log)}
    for point in ("launched", "archived"):  # the master dies, restarts, and dies again
        p = run_async(
            root, "-r" if point == "archived" else "-y", env={**base, "PARAMETRIC_TEST_CRASH_POINT": point}
        )
        p.communicate(timeout=120)
        assert p.returncode == -9
    q = run_async(root, "-r", "-y", env=base)
    out, _ = q.communicate(timeout=180)
    assert q.returncode == 0, out
    assert set(states(root).values()) == {"DONE"}
    assert set(runs(log).values()) == {1}


def test_results_of_an_unreachable_node_are_fetched_when_it_answers_again(tmp_path):
    root = study(tmp_path, t="1")
    log = tmp_path / "runs.log"
    down = tmp_path / "down"
    env = {
        "FAKE_SLEEP": "9",
        "FAKE_RUNLOG": str(log),
        "FAKE_SSH_DOWN_FILE": str(down),
        "PARAMETRICSTUDY_UNREACHABLE_GRACE": "3",
    }
    p = run_async(root, "-y", env=env)
    assert wait_for(lambda: states(root).get("c1") == "RUNNING", timeout=60)
    down.write_text("nodeA\n")  # the node cannot be reached, but it keeps computing
    out, _ = p.communicate(timeout=180)
    assert p.returncode == 1 and "unreachable" in out, out
    assert states(root) == {"c1": "FAILED"}
    reg = json.loads((root / "parametricSuite" / "jobs.json").read_text())
    assert reg["alpha/c1"]["lost"], "the entry stays: the results are still on the node"
    reason = (root / "tags" / "alpha" / "parametricStatus" / "c1.status").read_text()
    assert "results may still be on nodeA" in reason
    # the node answers again: the job finished there meanwhile, so it is fetched, not computed again
    assert wait_for(lambda: alive(str(tmp_path / "work_nodeA")) == 0, timeout=60)
    down.unlink()
    r = run_async(root, "-r", "-y", env={"FAKE_SLEEP": "0", "FAKE_RUNLOG": str(log)})
    out, _ = r.communicate(timeout=180)
    assert r.returncode == 0, out
    assert "taking over alpha/c1" in out
    assert states(root) == {"c1": "DONE"}
    assert sum(runs(log).values()) == 1, "the result was fetched from the node, not recomputed"
    assert not list((tmp_path / "work_nodeA" / "jobs").glob("*/*/*"))
    assert not json.loads((root / "parametricSuite" / "jobs.json").read_text())
