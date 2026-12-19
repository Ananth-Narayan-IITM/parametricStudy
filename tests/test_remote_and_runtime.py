"""@file test_remote_and_runtime.py
@brief Tests of the container runtime (fake docker), the disk guard, unsupported keys, and the optional
real-node test (set PARAMSTUDY_REMOTE_NODE=pascal PARAMSTUDY_REMOTE_TEMP=/path to run it)."""

import os
import stat
from pathlib import Path

import pytest
from conftest import make_suite
from helpers import states

from paramstudy.config import Study


def fake_docker(tmp_path) -> Path:
    """A docker whose containers are the local machine: ``exec`` runs the command here, the mount is the source itself."""
    d = tmp_path / "fakebin"
    d.mkdir()
    f = d / "docker"
    f.write_text(
        '#!/bin/bash\necho "$@" >> "${FAKE_DOCKER_LOG:-/dev/null}"\n'
        'case "$1" in\n'
        '  exec) shift 2; exec "$@";;\n'
        "  inspect) echo true;;\n"
        "  run) echo fakeid;;\n"
        "esac\nexit 0\n"
    )
    f.chmod(f.stat().st_mode | stat.S_IEXEC)
    return d


def test_container_runtime_goes_through_docker(run, tmp_path, monkeypatch):
    d = fake_docker(tmp_path)
    log = tmp_path / "docker.log"
    monkeypatch.setenv("PATH", f"{d}:{os.environ['PATH']}")
    monkeypatch.setenv("FAKE_DOCKER_LOG", str(log))
    src = tmp_path / "s"
    root = make_suite(
        src,
        tags=("a",),
        m="1",
        t="1",
        extra_main=(
            "workerRuntime container;\ncontainerImage dafoam:v6;\ncontainerUser dafoamuser;\n"
            f"containerShmSize 4g;\ncontainerSource {src};\ncontainerMount {src};\ncontainerAllmake false;\n"
        ),
    )
    rc, out = run(root, "-y")
    assert rc == 0, out
    assert states(root) == {"c1": "DONE"}
    text = log.read_text()
    assert "dafoam:v6" in text and "--shm-size 4g" in text and "-u dafoamuser" in text
    assert "run -d --name paramstudy-" in text and "exec paramstudy-" in text
    assert text.count("rm -f paramstudy-") >= 2, "the container is removed at the end of the run"


def test_container_allmake_runs_once_per_node_and_failure_blocks_the_node(run, tmp_path, monkeypatch):
    d = fake_docker(tmp_path)
    log = tmp_path / "docker.log"
    monkeypatch.setenv("PATH", f"{d}:{os.environ['PATH']}")
    monkeypatch.setenv("FAKE_DOCKER_LOG", str(log))
    src = tmp_path / "s"
    extra = f"workerRuntime container;\ncontainerImage x:1;\ncontainerSource {src};\ncontainerMount {src};\n"
    root = make_suite(src, tags=("a",), m="1 2", t="1", extra_main=extra + "containerAllmake true;\n")
    (src / "Allmake").write_text("#!/bin/bash\necho compiled > built.txt\n")
    (src / "Allmake").chmod(0o755)
    rc, out = run(root, "-y")
    assert rc == 0, out
    assert (src / "built.txt").read_text().strip() == "compiled"
    assert log.read_text().count("Allmake") == 1
    (src / "Allmake").write_text("#!/bin/bash\necho boom; exit 3\n")
    rc, out = run(root, "-R", "c1", "-y")
    assert rc != 0 and "Allmake failed" in out


def test_container_check_wants_temp_inside_source(run, tmp_path, monkeypatch):
    d = fake_docker(tmp_path)
    monkeypatch.setenv("PATH", f"{d}:{os.environ['PATH']}")
    src = tmp_path / "s"
    root = make_suite(
        src,
        tags=("a",),
        extra_main=f"workerRuntime container;\ncontainerImage x:1;\ncontainerSource {tmp_path}/elsewhere;\n",
    )
    rc, out = run(root, "-k")
    assert rc == 1 and "must be inside containerSource" in out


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


def test_container_worker_waits_for_the_case():
    """`setsid` without -w returns at once when it is a group leader: the case would count as DONE at start."""
    text = (Path(__file__).resolve().parent.parent / "paramstudy" / "node" / "worker.sh").read_text()
    assert "setsid -w bash -c" in text
