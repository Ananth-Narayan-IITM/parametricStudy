"""@file test_renumber_safety.py
@brief Renumbering under power cuts: journal, rollback, recovery, ``--by-tag`` layout, fuzz.

The bash engine had the same safety net (``tests/crash.test.sh``, ``renumber.test.sh``); these are its
Python counterparts.  A power cut is a ``SIGKILL`` of the whole process at an exact step
(``PARAMETRIC_TEST_CRASH_AFTER=N``): no ``finally``, no cleanup.
"""

import json
import os
import random
import shutil

import pytest
from conftest import make_suite
from helpers import check_data_follows_names, cli, fake_cases, snapshot

from parametricStudy import renumber
from parametricStudy.config import Study
from parametricStudy.store import Store, all_cases


def gappy(root, alpha=(1, 4, 6), beta=(2, 5, 9)):
    """@brief A two-tag study with gaps in the numbers and interleaved tags."""
    make_suite(root, tags=("alpha", "beta"))
    fake_cases(root, "alpha", {f"c{n}": (str(n), "1") for n in alpha})
    fake_cases(root, "beta", {f"c{n}": (str(n), "2") for n in beta})
    return root


def numbers(root, tag):
    """@brief Sorted case numbers of a tag."""
    return sorted(c.number for c in all_cases(Study(root)) if c.tag == tag)


@pytest.fixture(scope="module")
def golden(tmp_path_factory):
    """@brief A prepared study that every test copies."""
    return gappy(tmp_path_factory.mktemp("golden") / "s")


def fresh(golden, tmp_path):
    """@brief A private copy of the golden study."""
    dst = tmp_path / "s"
    shutil.copytree(golden, dst, symlinks=True)
    return dst


def leftovers(root):
    """@brief Temporary rename leftovers anywhere in the study."""
    return list(root.rglob(".__renum__*"))


def test_close_gaps_renumbers_everything_and_the_data_follows(golden, tmp_path):
    root = fresh(golden, tmp_path)
    r = cli(root, "--close-gaps", "-y")
    assert r.returncode == 0, r.stdout + r.stderr
    assert numbers(root, "alpha") == [1, 3, 5] and numbers(root, "beta") == [2, 4, 6]
    check_data_follows_names(root)
    assert not leftovers(root) and not renumber.pending(root)
    assert not (root / "parametricSuite" / "renumber.backup").exists()


def test_by_tag_gives_one_block_per_tag(golden, tmp_path):
    root = fresh(golden, tmp_path)
    r = cli(root, "--close-gaps", "--by-tag", "-y")
    assert r.returncode == 0, r.stdout + r.stderr
    assert numbers(root, "alpha") == [1, 2, 3] and numbers(root, "beta") == [4, 5, 6]
    check_data_follows_names(root)
    # nothing to do the second time
    r = cli(root, "--close-gaps", "--by-tag", "-y")
    assert "nothing to do" in r.stdout


def test_by_tag_start_number_and_dry_run(golden, tmp_path):
    root = fresh(golden, tmp_path)
    before = snapshot(root)
    r = cli(root, "--close-gaps", "--by-tag", "-S", "10", "-n")
    assert r.returncode == 0 and "would be renamed" in r.stdout and "c10" in r.stdout
    assert snapshot(root) == before, "a dry run changes nothing"
    assert cli(root, "--close-gaps", "--by-tag", "-S", "10", "-y").returncode == 0
    assert numbers(root, "alpha") == [10, 11, 12] and numbers(root, "beta") == [13, 14, 15]
    check_data_follows_names(root)


def test_by_tag_needs_close_gaps_and_is_in_the_help(golden, tmp_path):
    root = fresh(golden, tmp_path)
    r = cli(root, "--by-tag")
    assert r.returncode == 2 and "only with --close-gaps" in r.stdout + r.stderr
    assert "--by-tag" in cli(root, "-h").stdout


def test_stray_file_with_a_final_name_stops_the_renumbering_before_anything_moves(golden, tmp_path):
    root = fresh(golden, tmp_path)
    (root / "tags" / "alpha" / "parametricStudy" / "c3").mkdir()  # not in the matrix, but c4 -> c3
    before = snapshot(root)
    r = cli(root, "--close-gaps", "-y")
    assert r.returncode == 2 and "exists and is not part of the renumbering" in r.stdout + r.stderr
    assert snapshot(root) == before and not renumber.pending(root)


@pytest.mark.parametrize("k", [0, 1, 2, 3, 5, 8, 12, 16, 20, 24, 28, 33, 38, 44, 60])
def test_power_cut_at_every_stage_is_rolled_back_and_the_rerun_finishes(golden, tmp_path, k):
    root = fresh(golden, tmp_path)
    before = snapshot(root)
    r = cli(root, "--close-gaps", "-y", env={"PARAMETRIC_TEST_CRASH_AFTER": str(k)})
    if r.returncode == 0:  # the cut point is behind the last step: the run just finishes
        check_data_follows_names(root)
        assert not renumber.pending(root) and not leftovers(root)
        return
    assert r.returncode == -9, r.stdout + r.stderr
    assert renumber.pending(root), "the journal survives a power cut"
    # (1) the rollback alone restores the exact earlier state, also when it is repeated
    copy = tmp_path / "copy"
    shutil.copytree(root, copy, symlinks=True)
    assert renumber.undo(copy) == []
    assert snapshot(copy) == before, f"rollback after a cut at step {k} did not restore the study"
    assert renumber.undo(copy) == [] and not leftovers(copy)
    # (2) the next command that changes the study rolls back by itself, then does its work
    r = cli(root, "--close-gaps", "-y")
    assert r.returncode == 0, r.stdout + r.stderr
    assert "rolling it back" in r.stdout + r.stderr
    assert numbers(root, "alpha") == [1, 3, 5] and numbers(root, "beta") == [2, 4, 6]
    check_data_follows_names(root)
    assert not leftovers(root) and not renumber.pending(root)
    assert "interrupted renumbering rolled back" in (root / "parametricHistory.txt").read_text()


def test_a_cut_inside_the_rollback_itself_is_repaired_by_the_next_rollback(golden, tmp_path, monkeypatch):
    root = fresh(golden, tmp_path)
    before = snapshot(root)
    assert cli(root, "--close-gaps", "-y", env={"PARAMETRIC_TEST_CRASH_AFTER": "20"}).returncode == -9
    real, calls = os.rename, []

    def dying(a, b):
        calls.append(1)
        if len(calls) > 4:
            raise OSError("power cut inside the rollback")
        real(a, b)

    monkeypatch.setattr(os, "rename", dying)
    assert renumber.undo(root), "the rollback reports that it could not finish"
    assert renumber.pending(root), "the journal stays until everything is back"
    monkeypatch.setattr(os, "rename", real)
    assert renumber.undo(root) == []
    assert snapshot(root) == before


def test_old_leftovers_without_a_journal_are_reported_by_the_check(golden, tmp_path):
    root = fresh(golden, tmp_path)
    (root / "tags" / "alpha" / "parametricStudy" / ".__renum__3").mkdir()
    r = cli(root, "-k")
    assert ".__renum__" in r.stdout + r.stderr


def test_a_failure_in_the_middle_rolls_back_at_once(golden, tmp_path, monkeypatch):
    from parametricStudy import commands_admin

    root = fresh(golden, tmp_path)
    before = snapshot(root)
    s = Study(root)
    plan = {"alpha": {"c1": "c9", "c4": "c1"}}
    calls = []
    real = os.rename

    def failing(a, b):
        calls.append(1)
        if len(calls) == 5:
            raise OSError("disk full")
        real(a, b)

    monkeypatch.setattr(os, "rename", failing)
    with pytest.raises(OSError):
        renumber.apply(s, plan)
    monkeypatch.setattr(os, "rename", real)
    assert snapshot(root) == before and not renumber.pending(root)
    assert commands_admin is not None


def test_journal_is_plain_json_that_names_every_step(golden, tmp_path):
    root = fresh(golden, tmp_path)
    assert cli(root, "--close-gaps", "-y", env={"PARAMETRIC_TEST_CRASH_AFTER": "2"}).returncode == -9
    data = json.loads(renumber.journal_path(root).read_text())
    assert data["steps"] and all(len(s) == 2 for s in data["steps"]) and data["backups"]
    assert any(".__renum__" in b for _, b in data["steps"])


@pytest.mark.parametrize("seed", range(14))
def test_fuzz_random_studies_random_cuts_never_lose_or_mix_a_case(tmp_path, seed):
    rnd = random.Random(seed)
    ntags = rnd.choice([1, 2, 3])
    tags = ("alpha", "beta", "gamma")[:ntags]
    pool = rnd.sample(range(1, 26), rnd.randint(ntags * 2, 14))
    root = tmp_path / "s"
    make_suite(root, tags=tags)
    shares = {t: [] for t in tags}
    for n in pool:
        shares[rnd.choice(tags)].append(n)
    for t, ns in shares.items():
        if ns:
            fake_cases(root, t, {f"c{n}": (str(n), str(i)) for i, n in enumerate(sorted(ns))})
    by_tag = rnd.random() < 0.5
    start = rnd.choice([1, 1, 7, 30])
    args = ["--close-gaps", "-y", "-S", str(start), *(["--by-tag"] if by_tag else [])]
    before = snapshot(root)
    k = rnd.randint(0, 80)
    r = cli(root, *args, env={"PARAMETRIC_TEST_CRASH_AFTER": str(k)})
    if r.returncode == -9:
        copy = tmp_path / "copy"
        shutil.copytree(root, copy, symlinks=True)
        assert renumber.undo(copy) == [] and snapshot(copy) == before, f"seed {seed} cut {k}"
        r = cli(root, *args)
    assert r.returncode == 0, f"seed {seed} cut {k}\n{r.stdout}{r.stderr}"
    check_data_follows_names(root)
    s = Study(root)
    nums = [c.number for c in all_cases(s)]
    assert sorted(nums) == list(range(start, start + len(nums)))
    if by_tag:
        order = [c.tag for c in sorted(all_cases(s), key=lambda c: c.number)]
        want = [t for t in tags for _ in shares[t]]
        assert order == want
    assert not leftovers(root) and not renumber.pending(root)
    for t in s.tags:  # the derived table was rebuilt and matches the matrix
        names = [row.split(",")[0] for row in (Store(s, t).table_file).read_text().splitlines()[1:]]
        assert sorted(names) == sorted(c for c, _ in Store(s, t).matrix())
