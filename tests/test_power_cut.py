"""@file test_power_cut.py
@brief Power loss of the master and of a slave node during a run (ports of the bash ``crash.test.sh``).

The "nodes" are the fake ssh of ``tests/bin``: it runs the remote command on this PC, so a node can be
"powered off" (``FAKE_SSH_DOWN_FILE``), its processes killed and its disk wiped.
"""

import json
import os
import subprocess
import time
from pathlib import Path

from conftest import make_suite
from helpers import cli, states
from test_nodes import dist_suite, run_async, wait_for


def alive(work: str) -> int:
    """@brief Number of worker processes of the jobs in a node work folder (read from their ``job.pid`` files)."""
    n = 0
    for f in Path(work).glob("jobs/*/*/*/job.pid"):
        pid = f.read_text().strip()
        if pid.isdigit() and Path(f"/proc/{pid}").exists():
            n += 1
    return n


def only_node(root, name):
    """@brief Let the tag use only one node."""
    (root / "system" / "tagNodes.conf").write_text(f"{name}\n")


def master_cut(tmp_path, sleep, m="1", t="1 2"):
    """@brief Start a run on an ssh node and kill the master with SIGKILL while the cases run."""
    root = dist_suite(
        tmp_path,
        "nodeA",
        m=m,
        t=t,
        extra_main="tagAffinityFallback false; smokeCases 0; maxConcurrentCases 4;",
    )
    only_node(root, "nodeA")
    p = run_async(root, "-y", env={"FAKE_SLEEP": str(sleep)})
    total = len(m.split()) * len(t.split())
    assert wait_for(lambda: list(states(root).values()).count("RUNNING") == total)
    assert wait_for(lambda: (root / "parametricSuite" / "jobs.json").is_file())
    p.kill()  # the power cut: no handler runs, nothing is cleaned up
    p.communicate()
    return root


def test_master_power_cut_leaves_state_and_the_remote_workers_running(tmp_path):
    root = master_cut(tmp_path, 12)
    assert set(states(root).values()) == {"RUNNING"}, "the status files are stale RUNNING"
    reg = json.loads((root / "parametricSuite" / "jobs.json").read_text())
    assert len(reg) == 2, "the master remembers where its jobs run"
    assert alive(str(tmp_path / "work_nodeA")) > 0, "the workers on the node keep running"
    table = (root / "tags" / "alpha" / "paramDatabase" / "paramTable.csv").read_text()
    assert "DONE" not in table, "nothing was finalized"
    assert wait_for(lambda: alive(str(tmp_path / "work_nodeA")) == 0, timeout=40)


def test_resume_after_a_master_power_cut_takes_over_the_running_jobs(tmp_path):
    root = master_cut(tmp_path, 6)
    q = run_async(root, "-r", "-y")
    out, _ = q.communicate(timeout=120)
    assert q.returncode == 0, out
    assert "taking over alpha/c1" in out and "Another" not in out
    assert set(states(root).values()) == {"DONE"}
    assert not list((tmp_path / "work_nodeA" / "jobs").glob("*/*/*")), "the node's work folders are gone"
    assert wait_for(lambda: alive(str(tmp_path / "work_nodeA")) == 0, timeout=20)


def test_jobs_that_finished_while_the_master_was_down_are_pulled_not_rerun(tmp_path):
    root = master_cut(tmp_path, 2)
    time.sleep(5)  # the nodes finish while the master is down
    q = run_async(root, "-r", "-y")
    out, _ = q.communicate(timeout=120)
    assert q.returncode == 0, out
    assert set(states(root).values()) == {"DONE"}
    assert "START" not in out, "no case is run again"
    assert (root / "tags" / "alpha" / "paramDatabase" / "paramTable.csv").is_file()


def test_a_new_run_after_a_master_power_cut_does_not_start_the_same_cases_twice(tmp_path):
    root = master_cut(tmp_path, 8)
    q = run_async(root, "-y")
    out, _ = q.communicate(timeout=120)
    assert q.returncode == 0, out
    assert set(states(root).values()) == {"DONE"}
    assert out.count("START   alpha/c1 ") <= 1
    assert wait_for(lambda: alive(str(tmp_path / "work_nodeA")) == 0, timeout=20)


def test_slave_power_cut_fails_its_cases_the_others_finish_and_resume_reruns_only_those(tmp_path):
    root = dist_suite(
        tmp_path,
        "nodeA",
        "nodeB",
        m="1",
        t="1 2 3 4",
        extra_main="tagAffinityFallback false; smokeCases 0; maxConcurrentCases 4;",
    )
    (root / "system" / "tagNodes.conf").write_text("nodeA nodeB\n")
    down = tmp_path / "down"
    env = {
        "FAKE_SLEEP": "7",
        "FAKE_SSH_DOWN_FILE": str(down),
        "PARAMETRICSTUDY_UNREACHABLE_GRACE": "3",
    }
    p = run_async(root, "-y", env=env)
    a, b = tmp_path / "work_nodeA", tmp_path / "work_nodeB"
    assert wait_for(lambda: any(a.glob("jobs/*/*/*")) and any(b.glob("jobs/*/*/*")), timeout=60)
    down.write_text("nodeA\n")  # node A loses power: unreachable, processes die, disk content is lost
    subprocess.run(["pkill", "-9", "-f", str(a)], check=False)
    subprocess.run(["rm", "-rf", str(a)], check=False)
    out, _ = p.communicate(timeout=180)
    assert p.returncode == 1, out
    st = states(root)
    assert "FAILED" in st.values() and "DONE" in st.values(), st
    assert "unreachable" in out
    failed = {c for c, s in st.items() if s == "FAILED"}
    down.unlink()  # node A comes back (empty disk)
    q = run_async(root, "-r", "-y", env={"FAKE_SLEEP": "0"})
    out2, _ = q.communicate(timeout=180)
    assert q.returncode == 0, out2
    assert set(states(root).values()) == {"DONE"}
    for c in failed:
        assert f"alpha/{c}" in out2
    done_before = set(st) - failed
    assert all(f"START   alpha/{c} " not in out2 for c in done_before), "finished cases are not run again"


def test_a_stale_job_registry_entry_of_a_wiped_node_is_given_up_not_waited_for_forever(tmp_path):
    root = master_cut(tmp_path, 30, t="1")
    subprocess.run(["pkill", "-9", "-f", str(tmp_path / "work_nodeA")], check=False)
    subprocess.run(["rm", "-rf", str(tmp_path / "work_nodeA" / "jobs")], check=False)
    q = run_async(root, "-r", "-y", env={"PARAMETRICSTUDY_UNREACHABLE_GRACE": "3", "FAKE_SLEEP": "0"})
    out, _ = q.communicate(timeout=180)
    assert q.returncode == 0, out
    assert set(states(root).values()) == {"DONE"}, "the lost case was rerun"
    assert os.path.isfile(root / "tags" / "alpha" / "parametricStudy" / "c1" / "1" / "result")
    assert make_suite is not None


def test_local_workers_that_outlive_a_dead_master_do_not_hold_its_lock(tmp_path):
    root = make_suite(tmp_path / "s", tags=("alpha",), m="1", t="1")
    p = run_async(root, "-y", env={"FAKE_SLEEP": "8"})
    assert wait_for(lambda: states(root).get("c1") == "RUNNING")
    assert wait_for(lambda: (root / "parametricSuite" / "jobs.json").is_file())
    p.kill()
    p.communicate()
    r = cli(root, "--close-gaps", "-y")  # takes the study lock at once
    assert r.returncode == 0 and "another run or edit" not in r.stdout + r.stderr, r.stdout + r.stderr
    q = run_async(root, "-r", "-y", env={"FAKE_SLEEP": "0"})
    out, _ = q.communicate(timeout=120)
    assert q.returncode == 0, out
    assert states(root) == {"c1": "DONE"}
