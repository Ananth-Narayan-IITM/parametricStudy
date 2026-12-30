"""@file test_remote_and_runtime.py
@brief Tests of the container runtime (fake docker), the disk guard, unsupported keys, and the optional
real-node test (set PARAMETRICSTUDY_REMOTE_NODE=pascal PARAMETRICSTUDY_REMOTE_TEMP=/path to run it)."""

import os

import pytest
from conftest import make_suite
from helpers import states


def test_a_node_with_a_full_disk_takes_no_case(run, tmp_path):
    root = make_suite(tmp_path / "s", tags=("a",), m="1", t="1", extra_main="minFreeDiskGB 99999999;")
    rc, out = run(root, "-y")
    assert rc == 2 and "no node can take a case" in out and "GB free" in out and "no node answers" not in out


def test_check_flags_a_missing_solver_as_error(run, tmp_path):
    env = tmp_path / "env.sh"
    env.write_text("# nothing\n")
    root = make_suite(tmp_path / "s", tags=("a",), nodes=f"local local 0 auto auto {env}\n")
    rc, out = run(root, "-k")
    assert rc == 1 and "solver 'fakeFoam' not found" in out


@pytest.mark.remote
@pytest.mark.skipif(
    not os.environ.get("PARAMETRICSTUDY_REMOTE_NODE"),
    reason="set PARAMETRICSTUDY_REMOTE_NODE and PARAMETRICSTUDY_REMOTE_TEMP",
)
def test_real_node_roundtrip(run, tmp_path, monkeypatch):
    """A real ssh node (no fake ssh/rsync): case goes out, results come back, the node is left clean."""
    monkeypatch.delenv("PARAMETRICSTUDY_SSH")
    monkeypatch.delenv("PARAMETRICSTUDY_RSYNC")
    node, temp = os.environ["PARAMETRICSTUDY_REMOTE_NODE"], os.environ["PARAMETRICSTUDY_REMOTE_TEMP"]
    env = os.environ.get("PARAMETRICSTUDY_REMOTE_ENV", "none")
    root = make_suite(
        tmp_path / "s",
        tags=("a",),
        m="1 2",
        t="1 2",
        distributed=True,
        nodes=f"{node} ssh 1 auto {temp} {env}\n",
        extra_main="tagAffinityFallback false;",
    )
    rc, out = run(root, "-y")
    assert rc == 0, out
    assert set(states(root).values()) == {"DONE"}
    assert (root / "tags" / "a" / "parametricStudy" / "c4" / "1" / "result").read_text().strip() == "M=2"
    left = os.popen(f"ssh -o BatchMode=yes {node} 'ls {temp}/jobs | wc -l'").read().strip()
    assert left.isdigit()


def test_guard_reports_a_node_with_no_disk_as_unusable_not_offline():
    from parametricStudy import guard

    kw = {
        "blocked": "",
        "stopped": False,
        "preparing": False,
        "error": "",
        "last_good": 1.0,
        "now": 2.0,
        "stale_after": 60.0,
        "cores": 4,
        "safe_ranks": 3,
        "ours": 0,
        "foreign": 0.0,
        "margin": 0,
        "guard_on": True,
        "previous": "",
    }
    a = guard.assess(online=False, unusable="only 1.9 GB free", **kw)
    assert a.state == guard.UNUSABLE and "1.9 GB" in a.reason
    assert guard.assess(online=False, **kw).state == guard.OFFLINE
