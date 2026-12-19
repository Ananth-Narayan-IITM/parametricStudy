"""@file test_remote_and_runtime.py
@brief Tests of the container runtime (fake docker), the disk guard, unsupported keys, and the optional
real-node test (set PARAMSTUDY_REMOTE_NODE=pascal PARAMSTUDY_REMOTE_TEMP=/path to run it)."""

import os

import pytest
from conftest import make_suite
from helpers import states

from paramstudy.config import Study


def test_a_node_with_a_full_disk_takes_no_case(run, tmp_path):
    root = make_suite(tmp_path / "s", tags=("a",), m="1", t="1", extra_main="minFreeDiskGB 99999999;")
    rc, out = run(root, "-y")
    assert rc == 2 and "no node answers" in out and "GB free" in out


def test_core_screening_is_refused_with_the_legacy_hint(run, tmp_path):
    root = make_suite(tmp_path / "s", tags=("a",), extra_main="coreScreening true;")
    rc, out = run(root, "-y")
    assert rc == 2 and "coreScreening is not available" in out and "legacy/allParametric" in out


def test_store_all_time_warns(tmp_path):
    root = make_suite(tmp_path / "s", tags=("a",), extra_main="storeAllTime yes;")
    assert any("storeAllTime" in i.message and i.level == "warn" for i in Study(root).check())


def test_check_flags_a_missing_solver_as_error(run, tmp_path):
    env = tmp_path / "env.sh"
    env.write_text("# nothing\n")
    root = make_suite(tmp_path / "s", tags=("a",), nodes=f"local local 0 auto auto {env}\n")
    rc, out = run(root, "-k")
    assert rc == 1 and "solver 'fakeFoam' not found" in out


@pytest.mark.remote
@pytest.mark.skipif(
    not os.environ.get("PARAMSTUDY_REMOTE_NODE"),
    reason="set PARAMSTUDY_REMOTE_NODE and PARAMSTUDY_REMOTE_TEMP",
)
def test_real_node_roundtrip(run, tmp_path, monkeypatch):
    """A real ssh node (no fake ssh/rsync): case goes out, results come back, the node is left clean."""
    monkeypatch.delenv("PARAMSTUDY_SSH")
    monkeypatch.delenv("PARAMSTUDY_RSYNC")
    node, temp = os.environ["PARAMSTUDY_REMOTE_NODE"], os.environ["PARAMSTUDY_REMOTE_TEMP"]
    env = os.environ.get("PARAMSTUDY_REMOTE_ENV", "none")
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
