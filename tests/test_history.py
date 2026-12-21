"""@file test_history.py
@brief The history is one short block per command, and ``-x`` / ``--clear-history`` decide what is deleted."""

import json

import pytest
from conftest import make_suite
from helpers import states

from parametricStudy import history


@pytest.fixture
def done(run, tmp_path):
    root = make_suite(tmp_path / "s", tags=("alpha",), m="1 2", t="1 2")
    rc, out = run(root, "-y")
    assert rc == 0, out
    return root


def text(root):
    return (root / "parametricHistory.txt").read_text()


def test_one_run_is_one_block_with_the_options_and_the_outcome(done):
    t = text(done)
    head, *blocks = t.strip("\n").split("\n\n")
    assert head.startswith("Parametric study history:") and "Times are" in head
    assert len(blocks) == 1, "the start and the end of the run share one block"
    lines = blocks[0].splitlines()
    assert lines[0].endswith("-y") and "@" in lines[0], "when, who and the options as typed"
    assert lines[1].strip().startswith("new run: 4 case(s) c1 .. c4")
    assert lines[2].strip().startswith("result: 4 done, 0 failed, 0 terminated in ")
    for noise in ("Command", "By:", "parametricStudy -y", str(done)):
        assert noise not in blocks[0], noise


def test_the_study_folder_is_not_repeated_in_every_block(done, run):
    run(done, "-l")  # does not write
    run(done, "-R", "c1", "-y")
    first = [x for x in text(done).splitlines() if x.startswith("20")]
    assert len(first) == 2 and first[1].endswith("-R c1 -y"), first
    assert str(done) not in "\n".join(first)


def test_two_runs_in_one_process_are_two_blocks(done, run):
    run(done, "-r", "-y")
    run(done, "-R", "c2", "-y")
    assert sum(1 for x in text(done).splitlines() if x.startswith("20")) == 2


def test_what_happened_is_not_a_copy_of_the_options(done, run):
    run(done, "-D", "c4", "-y")
    block = text(done).strip().split("\n\n")[-1].splitlines()
    assert block[0].endswith("-D c4 -y") and block[1].strip() == "deleted: c4"


def test_the_history_command_prints_the_blocks(done, run):
    rc, out = run(done, "-H", "3")
    assert rc == 0 and "result: 4 done" in out and "Parametric study history" not in out


def test_an_old_format_file_is_still_shown(done, run):
    (done / "parametricHistory.txt").write_text(
        "Parametric Study History\nCase directory: /x\n"
        + "=" * 70
        + "\n\n2026-01-01 10:00:00 UTC\nCommand\n  By: a@b\n  Command: parametricStudy -y\n"
    )
    rc, out = run(done, "-H")
    assert rc == 0 and "Command: parametricStudy -y" in out


# -x and the triggers -----------------------------------------------------


def test_clean_keeps_the_model_and_the_history_by_default(done, run):
    rc, out = run(done, "-x", "-y")
    assert rc == 0 and "keeps:" in out and "--clear-history" in out, out
    assert not (done / "parametricSuite").exists()
    assert (done / "paramTimings" / "observations.csv").is_file()
    assert "result: 4 done" in text(done), "the history of the earlier runs is still there"


def test_clean_model_removes_the_timing_model_only(done, run):
    rc, out = run(done, "-x", "--model", "-y")
    assert rc == 0 and not (done / "paramTimings").exists()
    assert "result: 4 done" in text(done)


def test_clean_clear_history_starts_a_new_history(done, run):
    rc, out = run(done, "-x", "--clear-history", "-y")
    assert rc == 0, out
    t = text(done)
    assert "result: 4 done" not in t, "the earlier entries are gone"
    assert t.count("\n20") == 1 and "the earlier history" in t, "one block: this clean"
    assert (done / "paramTimings").is_dir()


def test_clean_all_removes_suite_model_and_history(done, run):
    rc, out = run(done, "-x", "--all", "-y")
    assert rc == 0 and not (done / "parametricSuite").exists() and not (done / "paramTimings").exists()
    assert "result: 4 done" not in text(done)
    assert not (done / "tags" / "alpha" / "parametricStudy").exists()


def test_clear_history_alone_touches_nothing_else(done, run):
    rc, out = run(done, "--clear-history", "-y")
    assert rc == 0, out
    assert "result: 4 done" not in text(done) and "the earlier history was deleted" in text(done)
    assert set(states(done).values()) == {"DONE"} and (done / "paramTimings").is_dir()


def test_clear_history_asks_and_without_a_terminal_keeps_it(done, run):
    before = text(done)
    rc, out = run(done, "--clear-history")
    assert rc != 0 and text(done) == before


def test_dry_run_deletes_nothing(done, run):
    before = text(done)
    rc, out = run(done, "-x", "--all", "-n")
    assert rc == 0 and text(done) == before and (done / "parametricSuite").exists()
    rc, out = run(done, "--clear-history", "-n")
    assert rc == 0 and text(done) == before


def test_the_new_options_are_refused_where_they_make_no_sense(run, done):
    assert run(done, "--all", "-m")[0] == 2
    assert run(done, "--clear-history", "-m")[0] == 2
    assert run(done, "--clear-history", "-a")[0] == 2


def test_clean_is_refused_while_jobs_are_registered(done, run):
    (done / "parametricSuite" / "jobs.json").write_text(json.dumps({"alpha/c1": {"node": "local"}}))
    rc, out = run(done, "-x", "--all", "-y")
    assert rc == 2 and "still registered" in out and "-r" in out, out
    assert (done / "parametricSuite").exists() and (done / "paramTimings").exists()
    assert "result: 4 done" in text(done)


def test_history_helpers(tmp_path):
    assert history.blocks(tmp_path) == [] and history.clear(tmp_path) == 0
    history.add(tmp_path, "UTC", "-a", ["x"], run_id=1)
    history.add(tmp_path, "UTC", "-a", ["y"], run_id=1)
    history.add(tmp_path, "UTC", "-b", ["z"], run_id=2)
    assert len(history.blocks(tmp_path)) == 2 and history.clear(tmp_path) == 2
