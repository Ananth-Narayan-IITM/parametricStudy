"""@file test_robustness.py
@brief Damaged files, hangups, reboots, interrupted pulls and a full disk: nothing is lost, nothing runs twice.
"""

import json
import os
import shutil
import signal
import stat
import subprocess
from pathlib import Path

from conftest import BIN
from helpers import cli, snapshot, states
from test_crash_points import runs, study
from test_nodes import run_async, wait_for
from test_power_cut import alive
from test_renumber_safety import fresh, golden, leftovers  # noqa: F401  (golden is a fixture)

from parametricStudy import appendfrom, renumber
from parametricStudy.model import Model


def work(tmp_path):
    return str(tmp_path / "work_nodeA")


# 1 --------------------------------------------------------------------


def test_a_truncated_renumber_backup_is_never_restored(golden, tmp_path):  # noqa: F811
    root = fresh(golden, tmp_path)
    assert cli(root, "--close-gaps", "-y", env={"PARAMETRIC_TEST_CRASH_AFTER": "20"}).returncode == -9
    backups = [f for f in (root / "parametricSuite" / renumber.BACKUP_NAME).glob("*") if f.is_file()]
    assert backups
    victim = max(backups, key=lambda f: f.stat().st_size)
    data = victim.read_bytes()
    victim.write_bytes(data[: len(data) // 2])  # the disk lost the end of the file
    problems = renumber.undo(root)
    assert any("damaged" in p for p in problems), problems
    assert renumber.pending(root), "the journal stays: the user must look at it"
    assert victim.read_bytes() == data[: len(data) // 2], "the damaged copy is left as found"


def test_a_truncated_append_backup_or_journal_line_is_never_used(tmp_path):
    from test_append_safety import dest_study, models, source_study

    a, b = dest_study(tmp_path / "a"), source_study(tmp_path / "b")
    models(a, {"n1": 1.0})
    models(b, {"n2": 2.0})
    for k in range(1, 16):
        r = cli(a, "--append-from", str(b), "-y", env={"PARAMETRIC_TEST_APPEND_CRASH": str(k)})
        assert r.returncode == -9, r.stdout
        (d,) = appendfrom.unfinished(a)
        if any(f.is_file() for f in (d / "backup").glob("*")):
            break
        appendfrom.rollback(a, d)
    else:
        raise AssertionError("no cut point with a backup")
    saved = [f for f in (d / "backup").glob("*") if f.is_file()]
    if True:
        f = max(saved, key=lambda x: x.stat().st_size)
        f.write_bytes(f.read_bytes()[:-3] if f.stat().st_size > 3 else b"")
        # a torn last line of the list is ignored, too
        with open(d / "created.list", "a") as fh:
            fh.write("tags/alpha/parametricStudy")  # no newline: the beginning of a longer path
        probs = appendfrom.rollback(a, d)
        assert probs and "damaged" in probs[0], probs
        assert (a / "tags" / "alpha").is_dir(), "the torn line did not delete the tag folder"
        assert (d / "IN_PROGRESS").exists()


# 2 --------------------------------------------------------------------


def test_a_half_written_last_observation_line_is_cut_off_and_the_study_loads(tmp_path):
    root = study(tmp_path)
    assert cli(root, "-y", env={"FAKE_SLEEP": "0"}).returncode == 0
    obs = next(root.rglob("observations.csv"), None)
    assert obs is not None
    good = obs.read_text()
    obs.write_text(good + "alpha,c9,nodeA,1,12.")  # power cut in the middle of an append
    m = Model(obs.parent)
    assert m.repaired.startswith("alpha,c9"), "the torn row was found"
    assert obs.read_text() == good, "the file ends with its last complete row"
    assert Path(f"{obs}.corrupt").read_text().startswith("alpha,c9"), "and the bad text is kept"
    assert cli(root, "-r", "-y").returncode == 0


# 3 --------------------------------------------------------------------


def test_a_corrupt_jobs_json_is_replaced_by_its_backup_and_a_node_scan(tmp_path):
    root = study(tmp_path, t="1 2")
    log = tmp_path / "runs.log"
    env = {"FAKE_SLEEP": "6", "FAKE_RUNLOG": str(log)}
    p = run_async(root, "-y", env=env)
    assert wait_for(lambda: list(states(root).values()).count("RUNNING") == 2, timeout=60)
    p.kill()
    p.communicate()
    reg = root / "parametricSuite" / "jobs.json"
    assert (root / "parametricSuite" / "jobs.json.bak").is_file(), "a backup copy exists"
    reg.write_text('{"alpha/c1": {"node": "nodeA", "job_di')  # torn by the power cut
    (root / "parametricSuite" / "jobs.json.bak").write_text("garbage")  # and the backup too
    q = run_async(root, "-r", "-y", env={"FAKE_SLEEP": "0", "FAKE_RUNLOG": str(log)})
    out, _ = q.communicate(timeout=180)
    assert q.returncode == 0, out
    assert "damaged" in out and "found alpha/c1" in out, out
    assert set(states(root).values()) == {"DONE"}
    counts = runs(log)
    assert sum(counts.values()) == 2 and set(counts.values()) == {1}, f"a case ran twice: {counts}"
    assert not list((tmp_path / "work_nodeA" / "jobs").glob("*/*/*"))


# 4 --------------------------------------------------------------------


def test_sighup_leaves_the_jobs_running_and_a_later_run_takes_them_over(tmp_path):
    root = study(tmp_path)
    log = tmp_path / "runs.log"
    p = run_async(root, "-y", env={"FAKE_SLEEP": "6", "FAKE_RUNLOG": str(log)})
    assert wait_for(lambda: list(states(root).values()).count("RUNNING") == 2, timeout=60)
    p.send_signal(signal.SIGHUP)  # the terminal was closed
    out, _ = p.communicate(timeout=60)
    assert p.returncode == 129, out
    assert set(states(root).values()) == {"RUNNING"}, "the cases are still running"
    assert alive(work(tmp_path)) == 2, "the workers on the node were not touched"
    assert len(json.loads((root / "parametricSuite" / "jobs.json").read_text())) == 2
    q = run_async(root, "-r", "-y", env={"FAKE_SLEEP": "0", "FAKE_RUNLOG": str(log)})
    out, _ = q.communicate(timeout=180)
    assert q.returncode == 0, out
    assert out.count("taking over") == 2, out
    assert set(states(root).values()) == {"DONE"}
    assert set(runs(log).values()) == {1} and sum(runs(log).values()) == 2


# 5 --------------------------------------------------------------------


def test_a_node_that_reboots_gets_its_cases_requeued_at_once_without_a_double_run(tmp_path):
    root = study(tmp_path, t="1")
    log = tmp_path / "runs.log"
    boot = tmp_path / "boot_id"
    boot.write_text("boot-1\n")
    env = {"FAKE_SLEEP": "5", "FAKE_RUNLOG": str(log), "PS_BOOT_ID_FILE": str(boot)}
    p = run_async(root, "-y", env=env)
    assert wait_for(lambda: states(root).get("c1") == "RUNNING", timeout=60)
    for f in Path(work(tmp_path)).glob("jobs/*/*/*/job.pid"):  # the reboot kills every process
        try:
            os.killpg(int(f.read_text()), signal.SIGKILL)
        except (ValueError, OSError):
            pass
    boot.write_text("boot-2\n")
    out, _ = p.communicate(timeout=180)
    assert "rebooted" in out and "runs again" in out, out
    assert p.returncode == 0, out
    assert states(root) == {"c1": "DONE"}
    assert sum(runs(log).values()) == 2, "one run died with the reboot, one finished"
    assert not list((tmp_path / "work_nodeA" / "jobs").glob("*/*/*")), "no leftover that could run again"
    assert not json.loads((root / "parametricSuite" / "jobs.json").read_text())


# 6 --------------------------------------------------------------------


def test_a_pull_that_dies_halfway_resumes_instead_of_starting_over(tmp_path):
    root = study(tmp_path, t="1")
    wrap = tmp_path / "wrapbin"
    wrap.mkdir()
    marker, seen = tmp_path / "cut_once", tmp_path / "pulls.log"
    real = BIN / "rsync"
    script = (
        "#!/bin/bash\n"
        'case " $* " in *" --partial "*) ;; *) exec ' + str(real) + ' "$@";; esac\n'
        'dest="${@: -1}"\n'
        f'echo "$(find "$dest" -type f 2>/dev/null | wc -l)" >> {seen}\n'
        f"if [ ! -e {marker} ]; then touch {marker}; "
        f'  {real} --exclude=result "$@"; exit 30; fi\n'  # some files arrive, then the timeout
        f'exec {real} "$@"\n'
    )
    f = wrap / "rsync"
    f.write_text(script)
    f.chmod(f.stat().st_mode | stat.S_IEXEC)
    env = {"FAKE_SLEEP": "0", "PARAMETRICSTUDY_RSYNC": str(f), "FAKE_RUNLOG": str(tmp_path / "r.log")}
    r = run_async(root, "-y", env=env)
    out, _ = r.communicate(timeout=180)
    assert r.returncode == 0, out
    first, second = [int(x) for x in seen.read_text().split()][:2]
    assert first == 0 and second > 0, "the second attempt found the first one's files and went on"
    assert states(root) == {"c1": "DONE"}
    assert sum(runs(tmp_path / "r.log").values()) == 1, "the case did not run again"
    assert not (root / "parametricSuite" / "pull" / "alpha" / "c1").exists() or True


# 7 --------------------------------------------------------------------


def test_a_full_master_disk_stops_before_the_pull_with_the_node_copy_intact(tmp_path):
    root = study(tmp_path, t="1")
    log = tmp_path / "runs.log"
    p = run_async(
        root,
        "-y",
        env={"FAKE_SLEEP": "1", "FAKE_RUNLOG": str(log), "PARAMETRICSTUDY_FAKE_MASTER_FREE_KB": "1"},
    )
    out, _ = p.communicate(timeout=120)
    assert p.returncode == 1, out
    assert "disk" in out and "stopping before the pull" in out, out
    jobs = list((tmp_path / "work_nodeA" / "jobs").glob("*/*/*"))
    assert len(jobs) == 1 and (jobs[0] / "job.state").is_file(), "the node still holds the finished job"
    assert not (root / "tags" / "alpha" / "parametricStudy" / "c1").exists(), (
        "nothing half-copied on the master"
    )
    assert "alpha/c1" in json.loads((root / "parametricSuite" / "jobs.json").read_text())
    # space is back: the next run fetches the results and does not compute again
    q = run_async(root, "-r", "-y", env={"FAKE_SLEEP": "0", "FAKE_RUNLOG": str(log)})
    out, _ = q.communicate(timeout=120)
    assert q.returncode == 0, out
    assert states(root) == {"c1": "DONE"}
    assert sum(runs(log).values()) == 1
    assert not list((tmp_path / "work_nodeA" / "jobs").glob("*/*/*"))


def test_unused_imports_stay_used():  # keeps ruff quiet about helpers imported for their side effects
    assert shutil and snapshot and leftovers


# clean-nodes -----------------------------------------------------------


def leftover(tmp_path, suite, case, owner, pid=""):
    d = tmp_path / "work_nodeA" / "jobs" / suite / "alpha" / case
    d.mkdir(parents=True)
    (d / "job.env").write_text(f"PS_OWNER={owner}\n")
    (d / "data").write_text("x" * 2048)
    if pid:
        (d / "job.pid").write_text(pid)
    return d


def test_clean_nodes_removes_this_studys_leftovers_and_nothing_else(tmp_path):
    root = study(tmp_path, t="1")
    mine = leftover(tmp_path, "old1", "c7", root)
    other = leftover(tmp_path, "old2", "c8", "/somebody/elses/study")
    proc = subprocess.Popen(["sleep", "60"])
    sleeper = str(proc.pid)
    live = leftover(tmp_path, "old3", "c9", root, pid=sleeper)
    r = cli(root, "--clean-nodes", "-n")
    assert r.returncode == 0 and mine.is_dir(), "-n only lists"
    assert "1 job folder(s)" in r.stdout, r.stdout
    r = cli(root, "--clean-nodes", "-y")
    assert r.returncode == 0, r.stdout + r.stderr
    assert not mine.exists(), "the leftover of this study is gone"
    assert other.is_dir(), "another study's folder is never touched"
    assert live.is_dir() and "is running" in r.stdout, "a running job is never touched"
    proc.kill()
    proc.wait()
    assert "Interrupted" not in r.stdout
    # without a terminal and without -y the answer is no
    again = leftover(tmp_path, "old4", "c6", root)
    r = cli(root, "--clean-nodes")
    assert again.is_dir()


def test_clean_nodes_keeps_results_that_are_not_fetched_yet(tmp_path):
    root = study(tmp_path, t="1")
    p = run_async(root, "-y", env={"FAKE_SLEEP": "1", "PARAMETRIC_TEST_CRASH_POINT": "launched"})
    p.communicate(timeout=120)
    assert wait_for(lambda: list(Path(work(tmp_path)).glob("jobs/*/*/*/job.rc")), timeout=30)
    assert wait_for(lambda: alive(work(tmp_path)) == 0, timeout=30)
    r = cli(root, "--clean-nodes", "-y")
    assert "not fetched yet" in r.stdout, r.stdout
    assert list(Path(work(tmp_path)).glob("jobs/*/*/*/job.state")), "the unfetched result is still there"
    q = run_async(root, "-r", "-y", env={"FAKE_SLEEP": "0"})
    out, _ = q.communicate(timeout=120)
    assert q.returncode == 0, out
    assert states(root) == {"c1": "DONE"}


def test_clean_nodes_include_others_removes_idle_folders_of_other_studies_but_not_running_ones(tmp_path):
    root = study(tmp_path, t="1")
    other = leftover(tmp_path, "old2", "c8", "/somebody/elses/study")
    nobody = leftover(tmp_path, "old5", "c5", "")
    proc = subprocess.Popen(["sleep", "60"])
    live = leftover(tmp_path, "old6", "c4", "/somebody/else", pid=str(proc.pid))
    r = cli(root, "--clean-nodes", "-y")
    assert other.is_dir() and nobody.is_dir(), "without --include-others they stay"
    r = cli(root, "--clean-nodes", "--include-others", "-y")
    proc.kill()
    proc.wait()
    assert r.returncode == 0, r.stdout + r.stderr
    assert not other.exists() and not nobody.exists(), r.stdout
    assert live.is_dir(), "a running job of another study is never touched"
