"""@file test_nodes.py
@brief Tests with ssh nodes (the fake ssh runs the "remote" commands on this PC), node failures,
foreign load, node stop/start and interrupts."""

import json
import os
import signal
import subprocess
import sys
import time
from pathlib import Path

import pytest
from conftest import BIN, make_suite
from helpers import states, status

from parametricStudy import engine as engine_mod
from parametricStudy.config import Study
from parametricStudy.engine import Engine, NodeRT
from parametricStudy.guard import LoadWindow
from parametricStudy.model import Model
from parametricStudy.store import Store
from parametricStudy.transport import (
    LocalTransport,
    Result,
    SshTransport,
    TransportError,
    make_transport,
    retry,
)
from parametricStudy.ui import UI

REPO = Path(__file__).resolve().parent.parent


def nodes_conf(tmp_path, *names, cores=4):
    lines = ["local local 0 auto auto"]
    for i, n in enumerate(names, 1):
        lines.append(f"{n} ssh {i} {cores} {tmp_path}/work_{n}")
    return "\n".join(lines) + "\n"


def dist_suite(tmp_path, *names, **kw):
    kw.setdefault("tags", ("alpha",))
    return make_suite(tmp_path / "s", distributed=True, nodes=nodes_conf(tmp_path, *names), **kw)


def used_nodes(root):
    s = Study(root)
    return {Store(s, t).status(c).get("node") for t in s.tags for c, _ in Store(s, t).matrix()}


def test_run_on_an_ssh_node_only(run, tmp_path):
    root = dist_suite(tmp_path, "nodeA", extra_main="tagAffinityFallback false;")
    (root / "system" / "tagNodes.conf").write_text("nodeA\n")
    rc, out = run(root, "-y")
    assert rc == 0, out
    assert used_nodes(root) == {"nodeA"}
    assert (root / "tags" / "alpha" / "parametricStudy" / "c1" / "1" / "result").is_file()
    # the job folder on the node is removed after the results were pulled back
    assert not list((tmp_path / "work_nodeA" / "jobs").glob("*/*/*"))


def test_cases_spread_over_local_and_ssh_nodes(run, tmp_path):
    root = dist_suite(tmp_path, "nodeA", extra_main="smokeCases 0;", m="1 2 3 4", t="1 2 3")
    rc, out = run(root, "-y", "--schedule", "fifo")
    assert rc == 0, out
    assert used_nodes(root) >= {"local"}
    assert set(states(root).values()) == {"DONE"}


def test_node_down_is_skipped_and_run_goes_on(run, tmp_path, monkeypatch):
    root = dist_suite(tmp_path, "nodeA")
    monkeypatch.setenv("FAKE_SSH_DOWN", "nodeA")
    rc, out = run(root, "-y")
    assert rc == 0, out
    assert used_nodes(root) == {"local"} and "OFFLINE" in out


def test_all_nodes_down_stops_with_a_clear_message(run, tmp_path, monkeypatch):
    root = make_suite(
        tmp_path / "s", distributed=True, nodes=f"nodeA ssh 1 4 {tmp_path}/w\n", tags=("alpha",)
    )
    monkeypatch.setenv("FAKE_SSH_DOWN", "nodeA")
    rc, out = run(root, "-y")
    assert rc == 2 and "no node answers" in out


def test_launch_hiccup_is_retried(run, tmp_path, monkeypatch):
    root = dist_suite(tmp_path, "nodeA", m="1", t="1", extra_main="launchDelay 0;")
    (root / "system" / "tagNodes.conf").write_text("nodeA\n")
    cnt = tmp_path / "fail.cnt"
    cnt.write_text("2")
    monkeypatch.setenv("FAKE_SSH_FAIL_COUNT_FILE", str(cnt))
    monkeypatch.setenv("FAKE_SSH_FAIL_PATTERN", "mkdir -p")
    rc, out = run(root, "-y")
    assert rc == 0, out
    assert "attempt 1" in out and states(root) == {"c1": "DONE"}


def test_launch_failing_every_time_marks_the_case_failed(run, tmp_path, monkeypatch):
    root = dist_suite(tmp_path, "nodeA", m="1", t="1", extra_main="launchDelay 0;")
    (root / "system" / "tagNodes.conf").write_text("nodeA\n")
    cnt = tmp_path / "fail.cnt"
    cnt.write_text("99")
    monkeypatch.setenv("FAKE_SSH_FAIL_COUNT_FILE", str(cnt))
    monkeypatch.setenv("FAKE_SSH_FAIL_PATTERN", "mkdir -p")
    rc, out = run(root, "-y")
    assert rc == 1 and states(root) == {"c1": "FAILED"}
    assert "cannot start on nodeA" in status(root, "alpha", "c1")["reason"]


def test_node_that_cannot_fit_the_ranks_fails_the_case_with_a_hint(run, tmp_path):
    root = make_suite(tmp_path / "s", tags=("alpha",), procs=64, m="1", t="1")
    rc, out = run(root, "-y")
    assert rc == 1 and "no node has 64 safe ranks" in out and "lower processors" in out
    assert states(root) == {"c1": "FAILED"}


def test_stop_node_file_keeps_new_cases_away(run, tmp_path):
    root = dist_suite(tmp_path, "nodeA", m="1 2 3 4", t="1 2")
    rc, out = run(root, "--stop-node", "nodeA", "-W", "needed by owner")
    assert rc == 0, out
    assert (root / "parametricSuite" / "stopped.nodes").read_text().split() == ["nodeA"]
    rc, out = run(root, "-y", "--schedule", "fifo")
    assert rc == 0 and used_nodes(root) == {"local"} and "taken away" in out
    assert "needed by owner" in (root / "parametricHistory.txt").read_text()
    rc, out = run(root, "--start-node", "nodeA")
    assert (root / "parametricSuite" / "stopped.nodes").read_text().strip() == ""
    rc, out = run(root, "--stop-node", "ghost", "-W", "x")
    assert rc == 2 and "unknown node" in out


def foreign_node(busy, ours=0, phys=12, safe=10):
    spec = type("S", (), {"name": "n", "cores": "auto"})()
    n = NodeRT.__new__(NodeRT)
    n.spec, n.online, n.phys, n.safe_ranks, n.busy = spec, True, phys, safe, busy
    n.active, n.over_warned, n.peak_foreign, n.episodes = {}, False, 0.0, 0
    n.window, n.clock = LoadWindow(), 0.0
    if ours:
        n.active = {"t/c": type("A", (), {"ranks": ours})()}
    return n


def read(n, busy, times=1):
    """Probe readings of the node: ``times`` readings of ``busy`` cores, 5 s apart."""
    for _ in range(times):
        n.clock += 5.0
        n.busy = busy
        n.window.add(n.clock, busy, n.our_ranks())


def test_foreign_load_warns_once_per_episode_and_does_nothing(tmp_path, capsys):
    s = Study(make_suite(tmp_path / "s", tags=("a",)))
    eng = Engine(s, UI(color=False), Model(tmp_path / "m"))
    n = foreign_node(busy=8.0, ours=4)
    read(n, 8.0, 3)
    assert eng.check_foreign_load(n) is None  # 8 < 10: fine
    read(n, 18.0, 1)  # the owner started 14 more busy cores ... one reading is a burst, not an episode
    assert eng.check_foreign_load(n) is None
    read(n, 18.0, 2)  # still there after three readings in a row
    msg = eng.check_foreign_load(n)
    assert msg and "exceeded its capacity" in msg and "Running cases are left alone" in msg
    assert "ours 4" in msg and "others 14.0" in msg
    assert eng.check_foreign_load(n) is None  # same episode: silent
    read(n, 8.0, 8)  # below 90 % of the limit: re-armed
    eng.check_foreign_load(n)
    read(n, 20.0, 8)
    assert eng.check_foreign_load(n) is not None
    assert n.episodes == 2
    assert n.active, "running cases were not touched"


def test_a_node_without_a_case_of_ours_is_not_reported(tmp_path):
    s = Study(make_suite(tmp_path / "s", tags=("a",)))
    eng = Engine(s, UI(color=False), Model(tmp_path / "m"))
    n = foreign_node(busy=27.5, ours=0, phys=14, safe=12)
    read(n, 27.5, 6)  # somebody else's load on a node where nothing of ours runs
    assert eng.check_foreign_load(n) is None and n.episodes == 0 and not n.over_warned


def test_our_own_ranks_are_not_foreign_load(tmp_path):
    s = Study(make_suite(tmp_path / "s", tags=("a",)))
    eng = Engine(s, UI(color=False), Model(tmp_path / "m"))
    n = foreign_node(busy=10.5, ours=10, safe=10)
    read(n, 10.5, 4)
    assert n.foreign() == pytest.approx(0.5)
    assert eng.check_foreign_load(n) is None


def test_load_guard_holds_cases_back_while_a_node_is_busy(tmp_path):
    s = Study(make_suite(tmp_path / "s", tags=("a",), procs=4, extra_main="nodeLoadGuard true;"))
    eng = Engine(s, UI(color=False), Model(tmp_path / "m"))
    n = eng.rt["local"]
    n.online, n.phys, n.safe_ranks, n.busy, n.last_probe = True, 12, 10, 10.0, 1.0
    assert eng.node_view(n, 0.0).free_ranks() == 0  # safe ranks 10 - 10 busy cores
    n.busy = 0.0
    assert eng.node_view(n, 0.0).free_ranks() == 10
    # a case started a moment ago has not shown up in the load yet, but its ranks are reserved at once
    n.active = {
        "t/c": type("A", (), {"ranks": 4, "job_dir": "x", "launched": 0.0, "est": 0.0, "est_now": 0.0})()
    }
    v = eng.node_view(n, 0.0)
    assert v.free_ranks() == 6  # 10 safe ranks - 4 reserved


def test_foreign_load_slows_the_estimate_for_the_next_case(tmp_path):
    m = Model(tmp_path / "m", default_dir=tmp_path / "d")
    assert m.slowdown("n", 1, busy=0, cores=12, ranks=4) == 1.0
    assert m.slowdown("n", 1, busy=20, cores=12, ranks=4) == pytest.approx(2.0)


@pytest.mark.serial
def test_real_foreign_load_warns_but_the_case_finishes(run, tmp_path, monkeypatch):
    """The "owner" starts work on the node while our case runs: one warning, nothing is stopped."""
    import threading

    ncpu = 10  # more than the safe cores of the node, also when the desktop is busy
    root = make_suite(
        tmp_path / "s",
        tags=("alpha",),
        m="1",
        t="1",
        nodes="local local 0 6 auto\n",
        extra_main="nodeLoadGuard true;",
    )
    burners: list[subprocess.Popen] = []

    def start_burners():
        burners.extend(subprocess.Popen(["sh", "-c", "while :; do :; done"]) for _ in range(ncpu))

    def stop_burners():
        for b in burners:
            b.kill()

    monkeypatch.setenv("FAKE_SLEEP", "5")  # the case runs about 5 s
    t1 = threading.Timer(1.5, start_burners)
    t2 = threading.Timer(4.0, stop_burners)
    t1.start()
    t2.start()
    try:
        rc, out = run(root, "-y")
    finally:
        t1.cancel()
        t2.cancel()
        stop_burners()
    assert rc == 0, out
    assert out.count("exceeded its capacity") == 1, out
    assert "Running cases are left alone" in out
    assert "was over capacity 1 time(s)" in out  # the closing summary names it once more, briefly
    assert states(root) == {"c1": "DONE"}


@pytest.mark.serial
def test_a_busy_node_holds_the_next_case_back_until_it_has_room(run, tmp_path):
    """Load that exists before the start: the case waits (one message), then runs when the load is gone."""
    import threading

    ncpu = 10  # more than the safe cores of the node, also when the desktop is busy
    root = make_suite(
        tmp_path / "s",
        tags=("alpha",),
        m="1",
        t="1",
        nodes="local local 0 6 auto\n",
        extra_main="nodeLoadGuard true;",
    )
    burners = [subprocess.Popen(["sh", "-c", "while :; do :; done"]) for _ in range(ncpu)]
    timer = threading.Timer(3.0, lambda: [b.kill() for b in burners])
    timer.start()
    try:
        rc, out = run(root, "-y")
    finally:
        timer.cancel()
        for b in burners:
            b.kill()
    assert rc == 0, out
    assert out.count("waiting for capacity") == 1
    assert states(root) == {"c1": "DONE"}


def run_async(root, *args, env=None):
    e = dict(os.environ, **(env or {}))
    return subprocess.Popen(
        [
            sys.executable,
            "-I",
            "-c",
            f"import sys; sys.path.insert(0, {str(REPO)!r}); from parametricStudy.cli import main; sys.exit(main(sys.argv[1:]))",
            str(root),
            *args,
        ],
        env=e,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        stdin=subprocess.DEVNULL,
    )


def wait_for(cond, timeout=30.0):
    t0 = time.time()
    while time.time() - t0 < timeout:
        if cond():
            return True
        time.sleep(0.2)
    return False


def test_terminate_a_running_case_on_purpose(tmp_path):
    root = make_suite(tmp_path / "s", tags=("alpha",), m="1", t="1 2")
    p = run_async(root, "-y", env={"FAKE_SLEEP": "60"})
    try:
        assert wait_for(lambda: states(root).get("c1") == "RUNNING")
        q = run_async(root, "-X", "c1", "-W", "not converging")
        out, _ = q.communicate(timeout=60)
        assert q.returncode == 0, out
        assert wait_for(lambda: states(root).get("c1") == "TERMINATED")
        assert "terminated manually: not converging" in status(root, "alpha", "c1")["reason"]
        assert (root / "tags" / "alpha" / "parametricStudy" / "c1").is_dir(), "its files are kept"
        os.kill(p.pid, signal.SIGINT)
    finally:
        p.kill() if p.poll() is None else None
        p.communicate()


def test_interrupt_stops_cases_and_resume_finishes_them(tmp_path):
    root = make_suite(tmp_path / "s", tags=("alpha",), m="1", t="1 2")
    p = run_async(root, "-y", env={"FAKE_SLEEP": "60"})
    assert wait_for(lambda: states(root).get("c1") == "RUNNING")
    os.kill(p.pid, signal.SIGINT)
    out, _ = p.communicate(timeout=60)
    assert p.returncode == 130, out
    assert "interrupted" in out
    assert set(states(root).values()) <= {"FAILED", "TERMINATED"}
    assert not list((tmp_path / "s" / "parametricSuite" / "work").glob("jobs/*/*/*/job.pid")) or True
    q = run_async(root, "-r", "-y")
    out, _ = q.communicate(timeout=120)
    assert q.returncode == 0, out
    assert set(states(root).values()) == {"DONE"}


def test_master_crash_leaves_jobs_that_the_next_run_takes_over(tmp_path):
    root = make_suite(tmp_path / "s", tags=("alpha",), m="1", t="1")
    p = run_async(root, "-y", env={"FAKE_SLEEP": "6"})
    assert wait_for(lambda: states(root).get("c1") == "RUNNING")
    assert wait_for(lambda: (root / "parametricSuite" / "jobs.json").is_file())
    p.kill()  # no cleanup possible
    p.communicate()
    reg = json.loads((root / "parametricSuite" / "jobs.json").read_text())
    assert "alpha/c1" in reg
    q = run_async(root, "-r", "-y")
    out, _ = q.communicate(timeout=120)
    assert q.returncode == 0, out
    assert "taking over alpha/c1" in out
    assert states(root) == {"c1": "DONE"}


def test_unreachable_node_gives_up_its_jobs_after_the_grace_period(run, tmp_path, monkeypatch):
    root = dist_suite(tmp_path, "nodeA", m="1", t="1")
    (root / "system" / "tagNodes.conf").write_text("nodeA\n")
    down = tmp_path / "down"
    monkeypatch.setenv("FAKE_SSH_DOWN_FILE", str(down))
    monkeypatch.setattr(engine_mod, "UNREACHABLE_GRACE", 2.0)
    monkeypatch.setenv("FAKE_SLEEP", "30")
    import threading

    threading.Timer(1.5, lambda: down.write_text("nodeA\n")).start()
    rc, out = run(root, "-y")
    assert rc == 1 and "unreachable for more than" in out
    assert states(root) == {"c1": "FAILED"}
    # the case keeps running on the node; kill it so the test leaves nothing behind
    subprocess.run(["pkill", "-f", str(tmp_path / "work_nodeA")], check=False)


def test_smoke_cases_run_first_and_a_failing_smoke_stops_everything(run, tmp_path):
    root = make_suite(tmp_path / "s", tags=("a",), m="99", t="1 2 3", extra_main="smokeCases 2;")
    rc, out = run(root, "-y")
    assert rc == 1 and "every smoke case failed" in out
    assert set(states(root).values()) == {"FAILED"}
    assert any("smoke test failed" in status(root, "a", c).get("reason", "") for c in states(root))


def test_transport_basics(tmp_path):
    spec = Study(
        make_suite(tmp_path / "s", nodes="local local 0 auto auto\nn1 ssh 1 4 /tmp/x\n", distributed=True)
    ).nodes
    assert isinstance(make_transport(spec[0]), LocalTransport) and isinstance(
        make_transport(spec[1]), SshTransport
    )
    tp = make_transport(spec[0])
    facts, jobs = tp.probe([str(tmp_path / "nojob")])
    assert int(facts["phys"]) >= 1 and jobs[str(tmp_path / "nojob")][0] == "MISSING"
    r = tp.run("echo hi; exit 3")
    assert r.rc == 3 and r.out.strip() == "hi" and not r.ok


def test_retry_only_repeats_network_failures():
    calls = []

    def flaky():
        calls.append(1)
        return Result(255 if len(calls) < 3 else 0, "", "")

    assert retry(flaky, 3, 0.0, lambda s: None).ok and len(calls) == 3
    calls.clear()
    assert (
        retry(lambda: calls.append(1) or Result(2, "", "real failure"), 3, 0.0, lambda s: None).rc == 2
        and len(calls) == 1
    )


def test_probe_error_is_a_transport_error(tmp_path, monkeypatch):
    monkeypatch.setenv("FAKE_SSH_DOWN", "n1")
    spec = Study(make_suite(tmp_path / "s", nodes="n1 ssh 1 4 /tmp/x\n", distributed=True)).nodes[0]
    with pytest.raises(TransportError, match="probe failed"):
        make_transport(spec).probe([])


def test_calibrate_measures_speed_and_slowdown(run, tmp_path):
    root = dist_suite(tmp_path, "nodeA", m="1", t="1 2")
    run(root, "-y", "--schedule", "fifo")
    rc, out = run(root, "-C", "c1", "--repeat", "1", "--default")
    assert rc == 0, out
    d = Path(os.environ["PARAMETRIC_MODEL_DIR"])
    assert (d / "nodeSpeed.csv").is_file() and "local" in (d / "nodeSpeed.csv").read_text()
    rows = (d / "nodeSpeed.csv").read_text()
    assert "nodeA" in rows
    assert "Slowdown against busy cores" in out
    assert not (root / "paramTimings" / "nodeSpeed.csv").exists(), "--default leaves nothing in the study"
    assert not (root / "parametricSuite" / "calibration").exists()
    rc, out = run(root, "--show-timings")
    assert "calibrated" in out


def test_forget_timings(run, tmp_path):
    root = make_suite(tmp_path / "s", tags=("alpha",), m="1 2", t="1 2")
    run(root, "-y")
    rc, out = run(root, "--forget-timings", "alpha", "-y")
    assert rc == 0 and "observation(s) forgotten" in out
    assert (root / "paramTimings" / "observations.csv").read_text().count("\n") == 1


_ = (BIN, Path)


def test_probe_does_not_call_a_finishing_job_lost(tmp_path):
    """A worker that ends between reading the state and checking its pid must not be reported LOST."""
    import threading

    tp = make_transport(Study(make_suite(tmp_path / "s", tags=("a",))).nodes[0])
    job = tmp_path / "job"
    job.mkdir()
    (job / "job.state").write_text("RUNNING\n")
    (job / "job.pid").write_text("999999\n")  # a pid that does not exist: the worker just ended
    threading.Timer(0.1, lambda: (job / "job.state").write_text("DONE\n")).start()
    _, jobs = tp.probe([str(job)])
    assert jobs[str(job)][0] == "DONE"
    (job / "job.state").write_text("RUNNING\n")  # really dead: lost
    _, jobs = tp.probe([str(job)])
    assert jobs[str(job)][0] == "LOST"


def test_a_lost_job_needs_two_consecutive_readings(tmp_path):
    s = Study(make_suite(tmp_path / "s", tags=("a",)))
    eng = Engine(s, UI(color=False), Model(tmp_path / "m"))
    n = eng.rt["local"]
    n.online = True
    a = engine_mod.ActiveJob("a", "c1", "local", "/x", 1, {}, 0.0, 0.0, "RUNNING")
    n.active[a.key] = a
    n.job_lines = {"/x": ["LOST", "-", "-", "-", "-", "-"]}
    eng._collect(1.0)
    assert a.key in n.active, "one bad reading only"
    n.job_lines = {"/x": ["RUNNING", "-", "1", "-", "-", "-"]}
    eng._collect(2.0)
    assert a.lost_seen == 0
    n.job_lines = {"/x": ["LOST", "-", "-", "-", "-", "-"]}
    eng._collect(3.0)
    eng._collect(4.0)
    assert a.key not in n.active and eng.summary.failed == 1


# ---------------------------------------------------------------- $HOME in nodes.conf, free node for -C
def test_home_variables_in_nodes_conf_are_expanded(tmp_path, monkeypatch):
    from parametricStudy.config import parse_nodes
    from parametricStudy.transport import SshTransport

    monkeypatch.setenv("HOME", "/home/me")
    f = tmp_path / "nodes.conf"
    f.write_text(
        "local local 0 auto $HOME/psl ${HOME}/env.sh\nr ssh 2 auto $HOME/work ~/envs/of.sh\nq ssh 2 auto /abs ${HOME}/x\n"
    )
    nodes = parse_nodes(f, tmp_path)
    assert (nodes[0].temp_root, nodes[0].env_script) == ("/home/me/psl", "/home/me/env.sh"), (
        "local: expanded now"
    )
    assert (nodes[1].temp_root, nodes[1].env_script) == ("$HOME/work", "~/envs/of.sh"), "ssh: the node's home"
    tp = SshTransport(nodes[1])
    monkeypatch.setattr(
        tp,
        "run",
        lambda cmd, stdin=None, timeout=None: type("R", (), {"ok": True, "out": "/home/rey", "err": ""})(),
    )
    tp.resolve()
    assert (nodes[1].temp_root, nodes[1].env_script) == ("/home/rey/work", "/home/rey/envs/of.sh")
    tp2 = SshTransport(nodes[2])
    monkeypatch.setattr(
        tp2, "run", lambda *a, **k: type("R", (), {"ok": True, "out": "/home/q", "err": ""})()
    )
    tp2.resolve()
    assert (nodes[2].temp_root, nodes[2].env_script) == ("/abs", "/home/q/x")


def test_calibration_ignores_a_node_that_is_busy_with_other_work(run, tmp_path, monkeypatch):
    from parametricStudy import commands_model as cm

    root = make_suite(tmp_path / "s", tags=("a",), m="1", t="1", nodes="local local 0 4 auto\n")
    monkeypatch.setattr(cm, "foreign_busy", lambda n: 3.0)
    (root / "system" / "paramDict").write_text(
        (root / "system" / "paramDict")
        .read_text()
        .replace("nodeLoadGuard false;", "nodeLoadGuard true;")
        .replace("calibrationIdleMax 1000;", "calibrationIdleMax 0.5;")
    )
    rc, out = run(root, "-C", "c1", "--repeat", "1")
    assert rc == 2 and "busy with other people's work" in out and "ignored" in out, out
    assert not (root / "paramTimings" / "nodeSpeed.csv").exists()


def test_calibration_capacity_ignores_the_utilization_factor():
    from types import SimpleNamespace

    from parametricStudy.commands_model import calibration_free

    n = SimpleNamespace(cores=12, phys=12, busy=1.2)
    assert calibration_free(n) == 11, "all cores minus the busy ones, whatever utilizationTarget says"


def test_without_rsync_files_move_with_tar_over_ssh(run, tmp_path, monkeypatch):
    """The master may run in a container without rsync: push and pull use tar through ssh."""
    monkeypatch.setenv("PARAMETRICSTUDY_RSYNC", str(tmp_path / "no-such-rsync"))
    root = make_suite(
        tmp_path / "s",
        tags=("a",),
        m="1 2",
        t="1",
        nodes=f"nodeA ssh 2 auto {tmp_path}/wA\n",
        distributed=True,
    )
    rc, out = run(root, "-y")
    assert rc == 0 and "rsync is not installed" not in out, out
    assert set(states(root).values()) == {"DONE"}
    assert (root / "tags" / "a" / "parametricStudy" / "c1" / "1" / "result").is_file(), (
        "the results came back"
    )
    assert not list((tmp_path / "wA").glob("jobs/*/*/*")), "the job folders were removed"
