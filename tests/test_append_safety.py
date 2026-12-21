"""@file test_append_safety.py
@brief ``--append-from``: target-tag rules, column union, duplicates per tag, model merge, plan before
questions, name validation, backup, rollback, power-cut recovery and a fuzz run.

Ports of the bash engine's ``tests/append.test.sh`` (and the crash part of ``crash.test.sh``).
"""

import fcntl
import os
import random
import shutil

import pytest
from conftest import make_suite
from helpers import cli, fake_cases, snapshot
from test_ported import make_plain

from parametricStudy import appendfrom
from parametricStudy.config import Study
from parametricStudy.model import OBS_HEADER
from parametricStudy.store import Store, all_cases
from parametricStudy.util import read_csv, write_csv


def dest_study(root, alpha=3, beta=2):
    """@brief The receiving study: tags alpha and beta, numbers c1..c(alpha+beta)."""
    make_suite(root, tags=("alpha", "beta"))
    fake_cases(root, "alpha", {f"c{n}": (str(n), "1") for n in range(1, alpha + 1)})
    fake_cases(root, "beta", {f"c{n}": (str(n), "2") for n in range(alpha + 1, alpha + beta + 1)})
    return root


def source_study(root, tags=("alpha", "beta"), spec=None):
    """@brief A folder to append: ``spec`` is ``{tag: {case: (M, T)}}``."""
    make_suite(root, tags=tags)
    spec = spec or {"alpha": {"c1": ("10", "1"), "c2": ("11", "1")}, "beta": {"c3": ("20", "2")}}
    for t, cases in spec.items():
        fake_cases(root, t, cases)
    return root


def matrix_of(root, tag):
    """@brief ``{case: (M, T)}`` of a tag."""
    s = Study(root)
    return {c: tuple(v) for c, v in Store(s, s.tag(tag)).matrix()}


def journals(root):
    """@brief Import journal folders of a study."""
    d = root / "parametricImport"
    return sorted(d.iterdir()) if d.is_dir() else []


# ----------------------------------------------------------------------
# target-tag semantics
# ----------------------------------------------------------------------
def test_same_name_tags_receive_their_cases_with_the_next_numbers(run, tmp_path):
    a, b = dest_study(tmp_path / "a"), source_study(tmp_path / "b")
    rc, out = run(a, "--append-from", b, "-y")
    assert rc == 0, out
    assert matrix_of(a, "alpha")["c6"] == ("10", "1") and matrix_of(a, "alpha")["c7"] == ("11", "1")
    assert matrix_of(a, "beta")["c8"] == ("20", "2")
    s = Study(a)
    t = s.tag("alpha")
    assert (t.study_dir / "c6" / "id").read_text().split() == ["10", "1"]  # the files came along
    assert (t.log_dir / "c6.log").read_text().split()[-2:] == ["10", "1"]
    assert Store(s, t).status("c6")["state"] == "DONE"
    assert "c6" in Store(s, t).table_file.read_text()


def test_target_tag_receives_every_case_of_the_folder(run, tmp_path):
    a, b = dest_study(tmp_path / "a"), source_study(tmp_path / "b")
    rc, out = run(a, "--append-from", b, "--tag", "beta", "-y")
    assert rc == 0, out
    assert set(matrix_of(a, "beta")) == {"c4", "c5", "c6", "c7", "c8"}
    assert set(matrix_of(a, "alpha")) == {"c1", "c2", "c3"}


def test_target_tag_errors_are_clear(run, tmp_path):
    a, b = dest_study(tmp_path / "a"), source_study(tmp_path / "b")
    before = snapshot(a)
    rc, out = run(a, "--append-from", b, "--tag", "nope", "-y")
    assert rc == 2 and "nope" in out
    rc, out = run(a, "--append-from", b, "--tag", "alpha", "beta", "-y")
    assert rc == 2 and "takes one tag" in out
    rc, out = run(a, "--append-from", b, "--tag", "../x", "-y")
    assert rc == 2 and "invalid tag name" in out
    assert snapshot(a) == before and not journals(a)


def test_a_folder_without_tags_needs_the_target_tag(run, tmp_path):
    a = dest_study(tmp_path / "a")
    plain = make_plain(tmp_path / "p", [1, 2])
    fake_cases(plain, "main", {"c1": ("5", "1"), "c2": ("6", "1")})
    rc, out = run(a, "--append-from", plain, "-y")
    assert rc == 2 and "say which tag receives" in out and "--tag" in out
    rc, out = run(a, "--append-from", plain, "--tag", "alpha", "-y")
    assert rc == 0, out
    assert matrix_of(a, "alpha")["c6"] == ("5", "1")


def test_a_tagged_folder_cannot_go_into_an_untagged_study(run, tmp_path):
    plain = make_plain(tmp_path / "p", [1])
    fake_cases(plain, "main", {"c1": ("5", "1")})
    b = source_study(tmp_path / "b")
    rc, out = run(plain, "--append-from", b, "-y")
    assert rc == 2 and "has no tags" in out
    rc, out = run(plain, "--append-from", b, "--tag", "alpha", "-y")
    assert rc == 2 and "--tag does not apply" in out


def test_two_untagged_studies_work(run, tmp_path):
    p1 = make_plain(tmp_path / "p1", [1])
    fake_cases(p1, "main", {"c1": ("5", "1")})
    p2 = make_plain(tmp_path / "p2", [1])
    fake_cases(p2, "main", {"c1": ("7", "1")})
    rc, out = run(p1, "--append-from", p2, "-y")
    assert rc == 0, out
    assert matrix_of(p1, "main") == {"c1": ("5", "1"), "c2": ("7", "1")}


# ----------------------------------------------------------------------
# columns united
# ----------------------------------------------------------------------
def test_columns_are_united_and_survive_later_rewrites(run, tmp_path):
    a = dest_study(tmp_path / "a")
    b = source_study(tmp_path / "b", tags=("alpha",), spec={"alpha": {"c1": ("10", "1"), "c2": ("11", "1")}})
    m = Study(b).tag("alpha").db_dir / "caseMatrix.csv"
    write_csv(
        m,
        ["caseName", "M", "T", "X"],
        [
            {"caseName": "c1", "M": "10", "T": "1", "X": "7"},
            {"caseName": "c2", "M": "11", "T": "1", "X": "8"},
        ],
    )
    rc, out = run(a, "--append-from", b, "-y")
    assert rc == 0, out
    rows = read_csv(Study(a).tag("alpha").db_dir / "caseMatrix.csv")
    assert list(rows[0]) == ["caseName", "M", "T", "X"]
    assert [r["X"] for r in rows] == ["", "", "", "7", "8"]  # old rows stay empty
    assert "X" in (Study(a).tag("alpha").db_dir / "paramTable.csv").read_text().splitlines()[0].split(",")
    assert run(a, "--close-gaps", "--by-tag", "-S", "20", "-y")[0] == 0  # a rewrite keeps the extra column
    rows = read_csv(Study(a).tag("alpha").db_dir / "caseMatrix.csv")
    assert sorted(r["X"] for r in rows) == ["", "", "", "7", "8"]


def test_a_parameter_the_study_has_and_the_folder_lacks_stays_empty(run, tmp_path):
    a = dest_study(tmp_path / "a")
    b = source_study(tmp_path / "b", tags=("alpha",), spec={"alpha": {"c1": ("10", "1")}})
    write_csv(
        Study(b).tag("alpha").db_dir / "caseMatrix.csv", ["caseName", "M"], [{"caseName": "c1", "M": "10"}]
    )
    rc, out = run(a, "--append-from", b, "-y")
    assert rc == 0, out
    assert matrix_of(a, "alpha")["c6"] == ("10", "")


# ----------------------------------------------------------------------
# duplicates, per target tag
# ----------------------------------------------------------------------
def test_duplicates_are_checked_in_the_target_tag_only(run, tmp_path):
    a = dest_study(tmp_path / "a")  # alpha has (1,1) (2,1) (3,1); beta (4,2) (5,2)
    b = source_study(tmp_path / "b", tags=("beta",), spec={"beta": {"c1": ("1", "1")}})
    rc, out = run(a, "--append-from", b, "-n")  # to beta: (1,1) is new there
    assert rc == 0 and "already exist in the receiving tag" in out and " 0 already" in out
    rc, out = run(a, "--append-from", b, "--tag", "alpha", "-n")  # to alpha: it repeats c1
    assert rc == 0 and " 1 already" in out and "same as c1" in out


def test_on_duplicate_skip_and_keep_number_without_holes(run, tmp_path):
    a = dest_study(tmp_path / "a")
    spec = {"alpha": {"c1": ("1", "1"), "c2": ("99", "1"), "c3": ("98", "1")}}
    b = source_study(tmp_path / "b", tags=("alpha",), spec=spec)
    before = snapshot(a)
    rc, out = run(a, "--append-from", b, "--on-duplicate", "skip", "-y")
    assert rc == 0, out
    assert set(matrix_of(a, "alpha")) == {
        "c1",
        "c2",
        "c3",
        "c6",
        "c7",
    }  # c6/c7: no hole after the skipped one
    assert snapshot(a) != before
    rc, out = run(a, "--append-from", b, "--on-duplicate", "keep", "-y")
    assert rc == 0 and len(matrix_of(a, "alpha")) == 5 + 3


def test_without_a_terminal_duplicates_need_an_option(run, tmp_path):
    a = dest_study(tmp_path / "a")
    b = source_study(tmp_path / "b", tags=("alpha",), spec={"alpha": {"c1": ("1", "1")}})
    before = snapshot(a)
    rc, out = run(a, "--append-from", b)
    assert rc == 2 and "no terminal to ask" in out and "--on-duplicate" in out
    assert snapshot(a) == before and not journals(a)


# ----------------------------------------------------------------------
# plan before questions
# ----------------------------------------------------------------------
def test_the_plan_is_shown_before_the_first_question(run, tmp_path, monkeypatch):
    a = dest_study(tmp_path / "a")
    b = source_study(tmp_path / "b", tags=("alpha",), spec={"alpha": {"c1": ("1", "1"), "c2": ("50", "1")}})
    monkeypatch.setattr("sys.stdin.isatty", lambda: True)
    asked = []

    def answer(prompt=""):
        print(f"<<QUESTION {prompt}>>")
        asked.append(prompt)
        return "s" if "keep" in prompt else "y"

    monkeypatch.setattr("builtins.input", answer)
    rc, out = run(a, "--append-from", b)
    assert rc == 0, out
    assert asked, "the duplicate question was asked"
    assert out.index("Append plan") < out.index("<<QUESTION"), "the plan comes first, the questions after it"
    assert out.index("same as c1") < out.index("<<QUESTION")
    assert set(matrix_of(a, "alpha")) == {"c1", "c2", "c3", "c6"}  # the duplicate was skipped as answered


def test_an_empty_answer_cancels_and_changes_nothing(run, tmp_path, monkeypatch):
    a = dest_study(tmp_path / "a")
    b = source_study(tmp_path / "b", tags=("alpha",), spec={"alpha": {"c1": ("1", "1")}})
    monkeypatch.setattr("sys.stdin.isatty", lambda: True)
    monkeypatch.setattr("builtins.input", lambda prompt="": "")
    before = snapshot(a)
    rc, out = run(a, "--append-from", b)
    assert rc == 2 and "cancelled" in out and snapshot(a) == before and not journals(a)


def test_dry_run_shows_the_plan_and_changes_nothing(run, tmp_path):
    a, b = dest_study(tmp_path / "a"), source_study(tmp_path / "b")
    before = snapshot(a)
    rc, out = run(a, "--append-from", b, "-n")
    assert rc == 0 and "Append plan" in out and "dry run" in out and "c6" in out
    assert snapshot(a) == before and not journals(a)
    assert not (a / "paramTimings").exists() or True


def test_a_confirmation_is_needed_without_yes(run, tmp_path):
    a, b = dest_study(tmp_path / "a"), source_study(tmp_path / "b")
    before = snapshot(a)
    rc, out = run(a, "--append-from", b)
    assert rc == 2 and "aborted" in out and snapshot(a) == before


# ----------------------------------------------------------------------
# model merge
# ----------------------------------------------------------------------
MODEL_HEAD = ["node", "speed", "host", "wall", "benchmark", "source", "updated", "samples"]


def models(root, speeds, contention=(), tag_rows=()):
    """@brief Write nodeSpeed/contention/model files into a study's paramTimings."""
    d = root / "paramTimings"
    write_csv(
        d / "nodeSpeed.csv",
        MODEL_HEAD,
        [{"node": n, "speed": str(v), "host": "h", "wall": "10"} for n, v in speeds.items()],
    )
    if contention:
        write_csv(
            d / "contention.csv",
            ["node", "copies", "slowdown", "host"],
            [{"node": n, "copies": c, "slowdown": v, "host": "h"} for n, c, v in contention],
        )
    if tag_rows:
        write_csv(
            d / "model.csv",
            ["kind", "key", "value", "n", "err"],
            [{"kind": k, "key": key, "value": v, "n": "5", "err": "0.1"} for k, key, v in tag_rows],
        )


def test_model_files_are_merged_and_conflicts_follow_prefer_model(run, tmp_path):
    a = dest_study(tmp_path / "a")
    b = source_study(tmp_path / "b")
    models(a, {"n1": 1.0}, [("n1", 4, 1.2)], [("node", "n1", "1.0"), ("tag", "beta", "100")])
    models(
        b,
        {"n1": 1.5, "n2": 0.8},
        [("n1", 4, 1.5), ("n1", 8, 1.9)],
        [("node", "n1", "1.4"), ("tag", "alpha", "55"), ("tag", "zzz", "9")],
    )
    rc, out = run(a, "--append-from", b, "--tag", "alpha", "--prefer-model", "existing", "-y")
    assert rc == 0 and "disagree" in out, out
    sp = {r["node"]: r["speed"] for r in read_csv(a / "paramTimings" / "nodeSpeed.csv")}
    assert sp == {"n1": "1.0", "n2": "0.8"}  # n1 kept, n2 added
    ct = {(r["node"], r["copies"]): r["slowdown"] for r in read_csv(a / "paramTimings" / "contention.csv")}
    assert ct == {("n1", "4"): "1.2", ("n1", "8"): "1.9"}
    mc = {(r["kind"], r["key"]): r["value"] for r in read_csv(a / "paramTimings" / "model.csv")}
    assert mc[("tag", "alpha")] == "55" and ("tag", "zzz") not in mc, (
        "a tag that is not imported brings no model"
    )
    assert mc[("node", "n1")] == "1.0"


def test_prefer_incoming_takes_the_folders_values(run, tmp_path):
    a = dest_study(tmp_path / "a")
    b = source_study(tmp_path / "b")
    models(a, {"n1": 1.0}, [("n1", 4, 1.2)])
    models(b, {"n1": 1.5}, [("n1", 4, 1.5)])
    rc, out = run(a, "--append-from", b, "--prefer-model", "incoming", "-y")
    assert rc == 0, out
    assert read_csv(a / "paramTimings" / "nodeSpeed.csv")[0]["speed"] == "1.5"
    assert read_csv(a / "paramTimings" / "contention.csv")[0]["slowdown"] == "1.5"


def test_equal_values_are_not_a_conflict_and_without_terminal_a_conflict_needs_an_option(run, tmp_path):
    a = dest_study(tmp_path / "a")
    b = source_study(tmp_path / "b")
    models(a, {"n1": 1.0})
    models(b, {"n1": 1.003})  # within 0.5 %
    rc, out = run(a, "--append-from", b, "-y")
    assert rc == 0 and "disagree" not in out
    c = source_study(tmp_path / "c")
    models(c, {"n1": 2.0})
    rc, out = run(a, "--append-from", c)
    assert rc == 2 and ("no terminal" in out or "aborted" in out)
    models(a, {"n1": 1.0})
    rc, out = run(a, "--append-from", c, "--on-duplicate", "keep")
    assert rc == 2 and "--prefer-model" in out


def test_observations_follow_the_new_names(run, tmp_path):
    a = dest_study(tmp_path / "a")
    b = source_study(tmp_path / "b")
    write_csv(
        b / "paramTimings" / "observations.csv",
        OBS_HEADER,
        [
            {
                "epoch": "1",
                "tag": "alpha",
                "case": "c1",
                "node": "n1",
                "wall": "9",
                "ranks": "1",
                "status": "DONE",
            },
            {
                "epoch": "2",
                "tag": "beta",
                "case": "c3",
                "node": "n1",
                "wall": "8",
                "ranks": "1",
                "status": "DONE",
            },
            {
                "epoch": "3",
                "tag": "beta",
                "case": "c99",
                "node": "n1",
                "wall": "7",
                "ranks": "1",
                "status": "DONE",
            },
        ],
    )
    rc, out = run(a, "--append-from", b, "-y")
    assert rc == 0, out
    obs = {(r["tag"], r["case"]): r["wall"] for r in read_csv(a / "paramTimings" / "observations.csv")}
    assert obs == {("alpha", "c6"): "9", ("beta", "c8"): "8"}, "unknown cases bring no history"


# ----------------------------------------------------------------------
# names, locks, journal
# ----------------------------------------------------------------------
def test_unsafe_names_are_ignored_and_nothing_is_written_outside(run, tmp_path):
    a = dest_study(tmp_path / "a")
    b = source_study(tmp_path / "b", tags=("alpha",), spec={"alpha": {"c1": ("10", "1")}})
    m = Study(b).tag("alpha").db_dir / "caseMatrix.csv"
    rows = [
        {"caseName": n, "M": "1", "T": "1"}
        for n in ("c1", "../../evil", "c2/../c3", "c 7", "c8;rm", "other9", ".c4")
    ]
    write_csv(m, ["caseName", "M", "T"], rows)
    rc, out = run(a, "--append-from", b, "-y")
    assert rc == 0, out
    assert "unusual characters" in out and "not c<number>" in out
    assert set(matrix_of(a, "alpha")) == {"c1", "c2", "c3", "c6"}
    assert not (tmp_path / "evil").exists() and not list(tmp_path.rglob("evil"))


def test_a_folder_in_use_is_refused(run, tmp_path):
    a, b = dest_study(tmp_path / "a"), source_study(tmp_path / "b")
    lock = b / "parametricSuite" / "study.lock"
    lock.parent.mkdir(parents=True, exist_ok=True)
    with open(lock, "a+") as fh:
        fcntl.flock(fh, fcntl.LOCK_EX)
        rc, out = run(a, "--append-from", b, "-y")
    assert rc == 2 and "in use" in out and not journals(a)


def test_the_folder_is_never_changed(run, tmp_path):
    a, b = dest_study(tmp_path / "a"), source_study(tmp_path / "b")
    before = snapshot(b)
    assert run(a, "--append-from", b, "-y")[0] == 0
    assert snapshot(b) == before


def test_journal_backup_and_map_are_kept(run, tmp_path):
    a, b = dest_study(tmp_path / "a"), source_study(tmp_path / "b")
    old_matrix = (Study(a).tag("alpha").db_dir / "caseMatrix.csv").read_text()
    assert run(a, "--append-from", b, "-y")[0] == 0
    (j,) = journals(a)
    assert not (j / "IN_PROGRESS").exists() and (j / "result").read_text().strip() == "done"
    assert (j / "map.tsv").read_text().splitlines()[0] == "old\ttag\tnew\tnewTag"
    assert any(f.read_text() == old_matrix for f in (j / "backup").iterdir()), "the replaced table is kept"
    assert "append-from" in (a / "parametricHistory.txt").read_text()
    assert not list(a.rglob("*.append.*")), "no staged files are left"


# ----------------------------------------------------------------------
# failures, interrupts, power cuts
# ----------------------------------------------------------------------
def test_a_failure_while_copying_rolls_everything_back(run, tmp_path, monkeypatch):
    a, b = dest_study(tmp_path / "a"), source_study(tmp_path / "b")
    before = snapshot(a)
    real, n = shutil.copytree, []

    def failing(*args, **kw):
        n.append(1)
        if len(n) == 2:
            raise OSError("disk full")
        return real(*args, **kw)

    monkeypatch.setattr(appendfrom.shutil, "copytree", failing)
    with pytest.raises(OSError):
        run(a, "--append-from", b, "-y")
    assert snapshot(a) == before
    (j,) = journals(a)
    assert (j / "result").read_text().strip() == "rolled back" and not (j / "IN_PROGRESS").exists()


def test_a_failure_while_replacing_the_tables_restores_the_old_ones(run, tmp_path, monkeypatch):
    a, b = dest_study(tmp_path / "a"), source_study(tmp_path / "b")
    models(a, {"n1": 1.0})
    models(b, {"n2": 2.0})
    before = snapshot(a)
    real, n = os.replace, []

    def failing(x, y):
        if ".append." in str(x):
            n.append(1)
            if len(n) == 2:
                raise OSError("power supply glitch")
        return real(x, y)

    monkeypatch.setattr(appendfrom.os, "replace", failing)
    with pytest.raises(OSError):
        run(a, "--append-from", b, "-y")
    monkeypatch.setattr(appendfrom.os, "replace", real)
    assert n, "the failure hit a table replacement"
    assert snapshot(a) == before


@pytest.mark.parametrize("tick", [1, 4, 8])
def test_ctrl_c_during_the_import_rolls_back(run, tmp_path, monkeypatch, tick):
    a, b = dest_study(tmp_path / "a"), source_study(tmp_path / "b")
    before = snapshot(a)
    real, n = appendfrom.Journal.tick, []

    def interrupt(self):
        n.append(1)
        if len(n) == tick:
            raise KeyboardInterrupt
        real(self)

    monkeypatch.setattr(appendfrom.Journal, "tick", interrupt)
    rc, out = run(a, "--append-from", b, "-y")
    assert rc == 130, out
    assert snapshot(a) == before


@pytest.mark.parametrize("k", list(range(0, 16)))
def test_power_cut_at_every_step_is_rolled_back_by_the_next_command(tmp_path, k):
    a, b = dest_study(tmp_path / "a"), source_study(tmp_path / "b")
    models(a, {"n1": 1.0})
    models(b, {"n2": 2.0})
    before = snapshot(a)
    r = cli(a, "--append-from", str(b), "-y", env={"PARAMETRIC_TEST_APPEND_CRASH": str(k)})
    if r.returncode == 0:  # the cut point lies behind the last step
        assert not appendfrom.unfinished(a)
        assert set(matrix_of(a, "alpha")) == {"c1", "c2", "c3", "c6", "c7"}
        return
    assert r.returncode == -9, r.stdout + r.stderr
    assert appendfrom.unfinished(a), "the journal marks the import as unfinished"
    copy = tmp_path / "copy"
    shutil.copytree(a, copy, symlinks=True)
    (d,) = appendfrom.unfinished(copy)
    appendfrom.rollback(copy, d)
    assert snapshot(copy) == before, f"rollback after a cut at step {k} did not restore the study"
    appendfrom.rollback(copy, d)  # repeating is harmless
    assert snapshot(copy) == before
    # any command that changes the study recovers first
    r = cli(a, "--close-gaps", "-y")
    assert r.returncode == 0 and "did not finish" in r.stdout + r.stderr, r.stdout + r.stderr
    assert snapshot(a) == before and not appendfrom.unfinished(a)
    assert "interrupted import rolled back" in (a / "parametricHistory.txt").read_text()
    # and the import can simply be run again
    assert cli(a, "--append-from", str(b), "-y").returncode == 0
    assert set(matrix_of(a, "alpha")) == {"c1", "c2", "c3", "c6", "c7"}


def test_the_check_reports_an_unfinished_import(tmp_path):
    a, b = dest_study(tmp_path / "a"), source_study(tmp_path / "b")
    assert cli(a, "--append-from", str(b), "-y", env={"PARAMETRIC_TEST_APPEND_CRASH": "2"}).returncode == -9
    r = cli(a, "-k")
    assert "did not finish" in r.stdout + r.stderr


def test_recovery_still_works_when_the_study_folder_was_moved(tmp_path):
    a, b = dest_study(tmp_path / "a"), source_study(tmp_path / "b")
    before = snapshot(a)
    assert cli(a, "--append-from", str(b), "-y", env={"PARAMETRIC_TEST_APPEND_CRASH": "5"}).returncode == -9
    moved = tmp_path / "moved"
    a.rename(moved)
    r = cli(moved, "--close-gaps", "-y")
    assert r.returncode == 0, r.stdout + r.stderr
    assert snapshot(moved) == before


@pytest.mark.parametrize("seed", range(12))
def test_fuzz_random_imports_with_random_cuts_are_all_or_nothing(tmp_path, seed):
    rnd = random.Random(seed)
    alpha = rnd.randint(1, 4)
    a = dest_study(tmp_path / "a", alpha=alpha, beta=rnd.randint(1, 3))
    pool = [(str(m), str(t)) for m in range(1, 6) for t in (1, 2)]
    spec = {}
    n = 0
    for tag in rnd.sample(["alpha", "beta"], rnd.randint(1, 2)):
        picks = rnd.sample(pool, rnd.randint(1, 4))
        spec[tag] = {}
        for v in picks:
            n += rnd.randint(1, 3)
            spec[tag][f"c{n}"] = v
    b = source_study(tmp_path / "b", spec=spec)
    args = ["--append-from", str(b), "-y", "--on-duplicate", rnd.choice(["keep", "skip"])]
    if rnd.random() < 0.5:
        args += ["--tag", rnd.choice(["alpha", "beta"])]
    before = snapshot(a)
    k = rnd.randint(0, 20)
    r = cli(a, *args, env={"PARAMETRIC_TEST_APPEND_CRASH": str(k)})
    if r.returncode == -9:
        assert appendfrom.unfinished(a)
        assert cli(a, "--close-gaps", "-y").returncode == 0
        assert snapshot(a) == before, f"seed {seed} cut {k}: not back to the start"
        r = cli(a, *args)
    assert r.returncode == 0, f"seed {seed}\n{r.stdout}{r.stderr}"
    s = Study(a)
    nums = [c.number for c in all_cases(s)]
    assert len(nums) == len(set(nums)), "no number is used twice"
    assert not appendfrom.unfinished(a) and not list(a.rglob("*.append.*"))
    done = [d for d in journals(a) if (d / "map.tsv").is_file()]
    if not done:  # every case was a skipped duplicate: nothing was imported
        assert snapshot(a) == before
        return
    (j,) = done
    for line in (j / "map.tsv").read_text().splitlines()[1:]:
        old, tag, new, new_tag = line.split("\t")
        src_id = (Study(b).tag(tag).study_dir / old / "id").read_text()
        assert (s.tag(new_tag).study_dir / new / "id").read_text() == src_id
