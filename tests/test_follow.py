"""@file test_follow.py
@brief ``-c`` follows a running case live: the log of the node as it grows, ending with the case."""

import subprocess
import threading
import time

from parametricStudy.config import NodeSpec
from parametricStudy.transport import LocalTransport, SshTransport


def start_job(tmp_path):
    """A 'worker' that appends a line every 0.3 s for about 2 s and then ends; returns the job folder."""
    job = tmp_path / "job"
    job.mkdir()
    (job / "case.log").write_text("".join(f"old line {i}\n" for i in range(30)))
    p = subprocess.Popen(
        [
            "bash",
            "-c",
            f"echo $$ > {job}/job.pid; for i in 1 2 3 4 5 6; do sleep 0.3; echo new line $i >> {job}/case.log; done",
        ],
        start_new_session=True,
    )
    threading.Thread(target=p.wait, daemon=True).start()  # reaped at once, like init does for a real worker
    for _ in range(50):  # the pid file exists before the follower starts
        if (job / "job.pid").exists():
            break
        time.sleep(0.05)
    return job, p


def test_the_log_is_followed_live_and_the_stream_ends_with_the_case(tmp_path, capfd):
    job, p = start_job(tmp_path)
    t0 = time.time()
    rc = LocalTransport(NodeSpec("local", "local", 0, "auto", str(tmp_path))).follow_file(
        str(job / "case.log"), str(job / "job.pid"), lines=5
    )
    p.wait()
    out = capfd.readouterr().out
    assert rc == 0 and time.time() - t0 < 20, "tail stops when the worker ends"
    assert "old line 29" in out and "old line 24" not in out, "the last lines first"
    assert [f"new line {i}" for i in range(1, 7)] == [x for x in out.splitlines() if x.startswith("new line")]


def test_the_ssh_node_streams_the_same_way(tmp_path, capfd, monkeypatch):
    from conftest import BIN

    monkeypatch.setenv("PARAMETRICSTUDY_SSH", str(BIN / "ssh"))
    job, p = start_job(tmp_path)
    rc = SshTransport(NodeSpec("nodeA", "ssh", 1, "auto", str(tmp_path))).follow_file(
        str(job / "case.log"), str(job / "job.pid"), lines=3
    )
    p.wait()
    out = capfd.readouterr().out
    assert rc == 0 and "new line 6" in out and "old line 29" in out


def test_the_probe_counts_busy_in_physical_cores(tmp_path):
    """Two busy hyperthreads of one core are one core: busy never exceeds the physical cores the probe reports."""
    import os
    import shutil

    from parametricStudy.transport import NODE_DIR

    if not shutil.which("lscpu"):
        return
    r = subprocess.run(
        ["bash", str(NODE_DIR / "probe.sh"), str(tmp_path)],
        env={**os.environ, "PS_PROBE_SLEEP": "0.3"},
        capture_output=True,
        text=True,
    )
    facts = dict(x.split("=", 1) for x in r.stdout.splitlines() if "=" in x)
    assert 0 <= float(facts["busy"]) <= int(facts["phys"]) + 0.01, facts
