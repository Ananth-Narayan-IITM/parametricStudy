"""@file test_containers.py
@brief The container runtime with a stateful fake docker: one persistent container per node, compiled
once, reused by later studies, rebuilt only when the sources or the image change.  Every scenario of the
lazy preparation (new node, old node, failure, concurrency, several nodes) is covered."""

import os
import stat
import subprocess
import threading
import time
from pathlib import Path

from conftest import make_suite
from helpers import states

from parametricStudy.config import Study

FAKE_DOCKER = r"""#!/usr/bin/env python3
# Stateful fake docker.  A container is a file in $FAKE_DOCKER_STATE; 'exec' runs the command on this
# PC with HOME set to a private folder (the stamp inside the container) - the mount is the source itself.
import os, subprocess, sys
st = os.environ["FAKE_DOCKER_STATE"]
os.makedirs(st, exist_ok=True)
with open(os.environ.get("FAKE_DOCKER_LOG", "/dev/null"), "a") as f:
    f.write(" ".join(sys.argv[1:]) + "\n")
a = sys.argv[1:]
img = lambda: open(os.path.join(st, "IMAGE_ID")).read().strip() if os.path.exists(os.path.join(st, "IMAGE_ID")) else "img1"
def names():
    return [n for n in os.listdir(st) if n.startswith("parametricStudy-") and not n.endswith((".home", ".busy"))]
if a[:2] == ["image", "inspect"]:
    print(img()); sys.exit(0)
if a[0] == "inspect":
    n = a[-1]; fmt = a[2] if len(a) > 3 else ""
    if not os.path.exists(os.path.join(st, n)):
        sys.exit(1)
    print("true" if "Running" in fmt else open(os.path.join(st, n)).read().strip()); sys.exit(0)
if a[0] == "run" and "--rm" in a:  # a one-off check inside the image (the env script exists)
    sys.exit(1 if os.environ.get("FAKE_NO_ENVSCRIPT") else 0)
if a[0] == "run":
    n = a[a.index("--name") + 1]
    open(os.path.join(st, n), "w").write(img()); os.makedirs(os.path.join(st, n + ".home"), exist_ok=True)
    print("fakeid"); sys.exit(0)
if a[0] == "rm":
    for n in a[2:]:
        for suffix in ("", ".home", ".busy"):
            p = os.path.join(st, n + suffix)
            if os.path.isdir(p):
                import shutil; shutil.rmtree(p)
            elif os.path.exists(p):
                os.remove(p)
        print(n)
    sys.exit(0)
if a[0] == "ps":
    print("\n".join(names())); sys.exit(0)
if a[0] == "top":
    print("ARGS"); print("bash ./Allrun" if os.path.exists(os.path.join(st, a[1] + ".busy")) else "sleep infinity"); sys.exit(0)
if a[0] == "exec":
    n = a[1]
    env = dict(os.environ, HOME=os.path.join(st, n + ".home"))
    os.makedirs(env["HOME"], exist_ok=True)
    sys.exit(subprocess.call(a[2:], env=env))
sys.exit(0)
"""


def fake_docker(tmp_path) -> Path:
    """A stateful fake docker (containers = files, the mount is the source itself)."""
    d = tmp_path / "fakebin"
    d.mkdir(parents=True, exist_ok=True)
    f = d / "docker"
    f.write_text(FAKE_DOCKER)
    f.chmod(f.stat().st_mode | stat.S_IEXEC)
    return d


class Env:
    """@brief A source tree (shared by studies), a fake docker and helpers to inspect what happened."""

    def __init__(self, tmp_path, monkeypatch):
        d = tmp_path / "fakebin"
        d.mkdir(parents=True, exist_ok=True)
        f = d / "docker"
        f.write_text(FAKE_DOCKER)
        f.chmod(f.stat().st_mode | stat.S_IEXEC)
        monkeypatch.setenv("PATH", f"{d}:{os.environ['PATH']}")
        self.log = tmp_path / "docker.log"
        self.state = tmp_path / "dockerstate"
        monkeypatch.setenv("FAKE_DOCKER_LOG", str(self.log))
        monkeypatch.setenv("FAKE_DOCKER_STATE", str(self.state))
        self.tmp = tmp_path
        self.cores = 2
        self.src = tmp_path / "tree"
        (self.src / "src").mkdir(parents=True)
        (self.src / "src" / "x.C").write_text("x")
        (self.src / "setup.py").write_text("x")
        self.allmake("echo compiled >> built.txt")

    def allmake(self, body: str) -> None:
        f = self.src / "Allmake"
        f.write_text(f"#!/bin/bash\n{body}\n")
        f.chmod(0o755)

    def study(self, name="study", m="1 2", nodes=1, allmake="auto", extra="", timeout=30) -> Path:
        conf = "".join(f"n{i} local {i} {self.cores} {self.src}/.w{name}{i}\n" for i in range(1, nodes + 1))
        text = (
            f"workerRuntime container;\ncontainerImage x:1;\ncontainerSource {self.src};\n"
            f"containerMount {self.src};\ncontainerAllmake {allmake};\ncontainerAllmakeTimeout {timeout};\n{extra}"
        )
        return make_suite(
            self.tmp / name, tags=("a",), m=m, t="1", extra_main=text, nodes=conf, distributed=True
        )

    @property
    def built(self) -> int:
        f = self.src / "built.txt"
        return len(f.read_text().split()) if f.exists() else 0

    def count(self, what: str) -> int:
        return self.log.read_text().count(what) if self.log.exists() else 0

    def containers(self) -> list[str]:
        return (
            sorted(n for n in os.listdir(self.state) if n.startswith("parametricStudy-") and "." not in n)
            if self.state.exists()
            else []
        )

    def touch_sources(self) -> None:
        time.sleep(0.05)
        (self.src / "src" / "x.C").write_text(f"changed {time.time()}")


def go(run, root, *args):
    rc, out = run(root, *args, "-y")
    return rc, out


def test_new_node_compiles_once_before_its_first_case(run, tmp_path, monkeypatch):
    e = Env(tmp_path, monkeypatch)
    root = e.study(m="1 2 3")
    rc, out = go(run, root)
    assert rc == 0, out
    assert e.built == 1, "three cases, one compile"
    assert set(states(root).values()) == {"DONE"}
    assert "solver compiled once (new container)" in out
    assert e.count("run -d --name parametricStudy-n1-") == 1 and len(e.containers()) == 1


def test_old_node_is_not_compiled_again_by_the_next_study(run, tmp_path, monkeypatch):
    e = Env(tmp_path, monkeypatch)
    assert go(run, e.study("first"))[0] == 0
    assert e.built == 1
    rc, out = go(run, e.study("second"))
    assert rc == 0, out
    assert e.built == 1 and "container is current, nothing to compile" in out
    assert e.count("run -d --name") == 1, "the container of the first study is reused"


def test_same_study_again_reuses_the_container(run, tmp_path, monkeypatch):
    e = Env(tmp_path, monkeypatch)
    root = e.study()
    go(run, root)
    rc, out = run(root, "-d", "-y")
    assert rc == 0 and e.built == 1 and e.count("run -d --name") == 1


def test_changed_sources_compile_again_in_the_same_container(run, tmp_path, monkeypatch):
    e = Env(tmp_path, monkeypatch)
    go(run, e.study("first"))
    e.touch_sources()
    rc, out = go(run, e.study("second"))
    assert rc == 0, out
    assert e.built == 2 and "sources changed since the last compile" in out
    assert e.count("run -d --name") == 1, "rebuilt in place, not recreated"


def test_generated_files_do_not_count_as_changed_sources(run, tmp_path, monkeypatch):
    e = Env(tmp_path, monkeypatch)
    go(run, e.study("first"))
    (e.src / "src" / "platforms" / "obj").mkdir(parents=True)
    (e.src / "src" / "platforms" / "obj" / "a.o").write_text("o")
    (e.src / "src" / "lnInclude").mkdir()
    (e.src / "src" / "lnInclude" / "h.H").write_text("h")
    go(run, e.study("second"))
    assert e.built == 1


def test_changed_image_replaces_the_container(run, tmp_path, monkeypatch):
    e = Env(tmp_path, monkeypatch)
    go(run, e.study("first"))
    (e.state / "IMAGE_ID").write_text("img2")
    rc, out = go(run, e.study("second"))
    assert rc == 0, out
    assert e.built == 2 and e.count("run -d --name") == 2


def test_changed_image_is_refused_while_the_container_is_busy(run, tmp_path, monkeypatch):
    e = Env(tmp_path, monkeypatch)
    go(run, e.study("first"))
    (e.state / "IMAGE_ID").write_text("img2")
    (e.state / f"{e.containers()[0]}.busy").write_text("")
    root = e.study("second")
    rc, out = go(run, root)
    assert rc != 0 and "busy with another study" in out
    assert set(states(root).values()) == {"FAILED"}
    assert e.built == 1


def test_always_and_never_modes(run, tmp_path, monkeypatch):
    e = Env(tmp_path, monkeypatch)
    go(run, e.study("a", allmake="always"))
    go(run, e.study("b", allmake="always"))
    assert e.built == 2
    e2 = Env(tmp_path / "n", monkeypatch)
    rc, out = go(run, e2.study(allmake="false"))
    assert rc == 0 and e2.built == 0 and "container ready (containerAllmake never)" in out


def test_keep_false_removes_the_container_at_the_end(run, tmp_path, monkeypatch):
    e = Env(tmp_path, monkeypatch)
    go(run, e.study("a", extra="containerKeep false;\n"))
    assert e.containers() == []
    go(run, e.study("b", extra="containerKeep false;\n"))
    assert e.built == 2, "nothing was kept: compiled again"


def test_clean_containers_removes_the_kept_ones(run, tmp_path, monkeypatch):
    e = Env(tmp_path, monkeypatch)
    root = e.study()
    go(run, root)
    assert len(e.containers()) == 1
    rc, out = run(root, "--clean-containers")
    assert rc == 0 and "1 container(s) removed" in out and e.containers() == []
    go(run, e.study("again"))
    assert e.built == 2


def test_failed_compile_blocks_the_node_and_fails_the_cases_with_the_reason(run, tmp_path, monkeypatch):
    e = Env(tmp_path, monkeypatch)
    e.allmake("echo boom; exit 3")
    root = e.study()
    rc, out = go(run, root)
    assert rc != 0 and "Allmake exit 3" in out and "no usable node" in out
    assert set(states(root).values()) == {"FAILED"}
    # fixed: the next run compiles again (no stamp was written by the failed build)
    e.allmake("echo compiled >> built.txt")
    rc, out = run(root, "-r", "-y")
    assert rc == 0, out
    assert e.built == 1 and set(states(root).values()) == {"DONE"}


def test_compile_timeout_fails_the_node(run, tmp_path, monkeypatch):
    e = Env(tmp_path, monkeypatch)
    e.allmake("sleep 20")
    rc, out = go(run, e.study(timeout=1))
    assert rc != 0 and "exit 124" in out


def test_other_nodes_take_the_cases_when_one_cannot_prepare(run, tmp_path, monkeypatch):
    e = Env(tmp_path, monkeypatch)
    e.allmake("if [ -f first ]; then echo compiled >> built.txt; else touch first; exit 3; fi")
    root = e.study(m="1 2 3 4 5 6 7 8 9 10", nodes=3)
    rc, out = go(run, root)
    assert "Allmake exit 3" in out
    assert list(states(root).values()).count("DONE") == 10, out[-1500:]


def test_a_node_that_gets_no_case_is_not_touched(run, tmp_path, monkeypatch):
    e = Env(tmp_path, monkeypatch)
    rc, out = go(run, e.study(m="1", nodes=2))
    assert rc == 0, out
    assert e.count("run -d --name") == 1, "one case: one node prepared, the other untouched"


def test_cases_spread_over_prepared_nodes(run, tmp_path, monkeypatch):
    e = Env(tmp_path, monkeypatch)
    root = e.study(m="1 2 3 4 5 6 7 8", nodes=3)
    rc, out = go(run, root)
    assert rc == 0, out
    assert set(states(root).values()) == {"DONE"}
    assert e.built >= 1 and e.built <= 3 and e.built == e.count("run -d --name")


def test_two_studies_build_the_shared_tree_only_once_at_a_time(tmp_path, monkeypatch):
    e = Env(tmp_path, monkeypatch)
    e.allmake("sleep 1; echo compiled >> built.txt")
    outs = []
    exe = str(Path(__file__).resolve().parent.parent / "bin" / "allParametric")

    def one(name):
        root = e.study(name)
        p = subprocess.run([exe, str(root), "-y", "--no-color"], capture_output=True, text=True, check=False)
        outs.append((p.returncode, p.stdout + p.stderr))

    t = threading.Thread(target=one, args=("s1",))
    t.start()
    one("s2")
    t.join()
    assert [rc for rc, _ in outs] == [0, 0], outs
    assert e.built == 1, "the second study found the finished build under the lock"


def test_check_reports_what_will_happen(run, tmp_path, monkeypatch):
    e = Env(tmp_path, monkeypatch)
    root = e.study()
    rc, out = run(root, "-k")
    assert "no container yet (first use compiles)" in out and e.built == 0 and e.containers() == []
    go(run, root)
    rc, out = run(root, "-k")
    assert "container is current" in out or "no compile at the first case" in out
    e.touch_sources()
    rc, out = run(root, "-k")
    assert "sources changed since the last compile" in out


def test_check_wants_temp_inside_source_and_a_valid_mode(run, tmp_path, monkeypatch):
    e = Env(tmp_path, monkeypatch)
    root = make_suite(
        tmp_path / "bad",
        tags=("a",),
        nodes=f"n1 local 0 2 {tmp_path}/elsewhere\n",
        distributed=True,
        extra_main=f"workerRuntime container;\ncontainerImage x:1;\ncontainerSource {e.src};\n",
    )
    rc, out = run(root, "-k")
    assert rc == 1 and "must be inside containerSource" in out
    home = tmp_path / "home"
    (home / "src").mkdir(parents=True)
    monkeypatch.setenv("HOME", str(home))
    root3 = make_suite(
        tmp_path / "homeform",
        tags=("a",),
        nodes="n1 local 0 2 $HOME/src/.work\n",
        distributed=True,
        extra_main=f"workerRuntime container;\ncontainerImage x:1;\ncontainerSource {home}/src;\n",
    )
    rc, out = run(root3, "-k")
    assert "must be inside containerSource" not in out, "$HOME/... in tempRoot lies inside containerSource"
    root2 = e.study("modes", allmake="sometimes")
    rc, out = run(root2, "-k")
    assert rc == 1 and "containerAllmake 'sometimes'" in out


def test_the_case_runs_in_the_container_and_results_come_back(run, tmp_path, monkeypatch):
    e = Env(tmp_path, monkeypatch)
    root = e.study(m="1")
    go(run, root)
    assert "exec parametricStudy-n1-" in e.log.read_text()
    assert states(root) == {"c1": "DONE"}
    assert not list((e.src).glob(".wstudy1/jobs/*/*/*")), "the job folder is gone after the results are back"


def test_container_worker_waits_for_the_case():
    """`setsid` without -w returns at once when it is a group leader: the case would count as DONE at start."""
    text = (Path(__file__).resolve().parent.parent / "parametricStudy" / "node" / "worker.sh").read_text()
    assert "setsid -w bash -c" in text


def test_container_options_are_known_to_the_checker(tmp_path):
    e_src = tmp_path / "t"
    root = make_suite(
        tmp_path / "s",
        tags=("a",),
        extra_main=f"workerRuntime container;\ncontainerImage x:1;\ncontainerSource {e_src};\ncontainerKeep false;\n",
    )
    assert not [i for i in Study(root).check() if "containerKeep" in i.message]


def test_a_second_node_is_prepared_only_when_the_first_cannot_hold_the_queue(run, tmp_path, monkeypatch):
    e = Env(tmp_path, monkeypatch)
    e.cores = 4  # 3 safe ranks per node (utilizationTarget 0.9)
    fits = e.study("fits", m="1 2 3", nodes=3)
    assert go(run, fits)[0] == 0
    assert e.count("run -d --name") == 1, "three one-rank cases fit on one node: the others are not compiled"
    e2 = Env(tmp_path / "x", monkeypatch)
    e2.cores = 4
    more = e2.study("more", m="1 2 3 4 5 6 7", nodes=3)
    assert go(run, more)[0] == 0
    assert e2.count("run -d --name") == 3, "seven cases need three nodes"


def test_container_case_gets_threads_and_binding_too(run, tmp_path, monkeypatch):
    e = Env(tmp_path, monkeypatch)
    root = e.study(m="1")
    f = root / "tags" / "a" / "Allrun"
    f.write_text(
        '#!/bin/bash\ncd "$(dirname "$0")"\nenv | grep -E "^(NP|OMP_NUM_THREADS|OMPI_MCA_hwloc_base_binding_policy)=" > env.txt\nmkdir -p 1\n'
    )
    f.chmod(0o755)
    assert go(run, root)[0] == 0
    text = (root / "tags/a/parametricStudy/c1/env.txt").read_text()
    assert "OMP_NUM_THREADS=1" in text and "binding_policy=none" in text and "NP=1" in text


def test_smoke_test_waits_for_the_containers_of_its_nodes(run, tmp_path, monkeypatch):
    """Regression: smokeCases > 0 started cases before any container existed ("container name is empty")."""
    e = Env(tmp_path, monkeypatch)
    root = e.study(m="1 2 3 4", nodes=2, extra="smokeCases 2;\n")
    rc, out = go(run, root)
    assert rc == 0, out
    assert set(states(root).values()) == {"DONE"}
    assert "preparing the container for the smoke test" in out
    assert e.built == 2 and len(e.containers()) == 2


def test_check_finds_an_env_script_that_is_not_in_the_image(run, tmp_path, monkeypatch):
    e = Env(tmp_path, monkeypatch)
    root = e.study("noenv")
    monkeypatch.setenv("FAKE_NO_ENVSCRIPT", "1")
    rc, out = run(root, "-k")
    assert rc == 1 and "containerEnvScript" in out and "foamDictionary: command not found" in out, out
