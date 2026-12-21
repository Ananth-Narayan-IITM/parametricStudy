"""@file test_repeats.py
@brief ``-a`` (and the other run modes) with parameter values that already have a case: show both, decide per case.

Taken from the legacy script: the NEW case is shown against the existing ones (parameters, state, run tag, comment, note)
and the answer is run again / skip / abort, or R / S for all that remain.  Without a terminal nothing starts.
"""

import pytest
from conftest import make_suite
from helpers import matrix_names, snapshot, states

STUDY = {"tags": ("alpha",), "m": "1 2", "t": "1 2"}


@pytest.fixture
def done(run, tmp_path):
    root = make_suite(tmp_path / "s", **STUDY)
    rc, out = run(root, "-y")
    assert rc == 0 and set(states(root).values()) == {"DONE"} and len(states(root)) == 4, out
    return root


def ask(monkeypatch, answers):
    """@brief Pretend to be a terminal and answer in turn; the prompts are printed for the test."""
    monkeypatch.setattr("sys.stdin.isatty", lambda: True)
    given = iter(answers)

    def answer(prompt=""):
        print(f"<<ASK {prompt}>>")
        return next(given)

    monkeypatch.setattr("builtins.input", answer)


def test_append_with_yes_skips_repeats_of_the_same_tag(run, done):
    before = snapshot(done)
    rc, out = run(done, "-a", "-y")
    assert rc == 0 and "Repeated parameter values" in out and "nothing to append" in out, out
    assert snapshot(done) == before, "nothing was started or changed"


def test_no_terminal_and_no_decision_aborts_and_lists_the_repeats(run, done):
    before = snapshot(done)
    rc, out = run(done, "-a")
    assert rc == 2 and "need a decision and there is no terminal" in out and "--on-duplicate" in out, out
    assert "M=1 T=2" in out and "alpha/c" in out, "the repeats and the cases they repeat are listed"
    assert snapshot(done) == before


def test_on_duplicate_keep_runs_them_again_under_new_numbers(run, done):
    rc, out = run(done, "-a", "--on-duplicate", "keep", "-y")
    assert rc == 0, out
    assert matrix_names(done, "alpha") == [f"c{i}" for i in range(1, 9)]
    assert set(states(done).values()) == {"DONE"}


def test_on_duplicate_skip_decides_without_asking(run, done, monkeypatch):
    ask(monkeypatch, [])  # a terminal that must not be asked
    rc, out = run(done, "-a", "--on-duplicate", "skip")
    assert rc == 0 and "<<ASK" not in out and len(states(done)) == 4, out


def test_on_duplicate_is_refused_with_an_unrelated_command(run, done):
    rc, out = run(done, "-l", "--on-duplicate", "keep")
    assert rc == 2 and "--on-duplicate is used only" in out


def test_the_terminal_shows_new_against_before_and_asks_per_case(run, done, monkeypatch):
    ask(monkeypatch, ["r", "s", "s", "s"])
    rc, out = run(done, "-a")
    assert rc == 0, out
    assert out.count("<<ASK") == 4 and "Repeat 1 of 4" in out and "Repeat 4 of 4" in out
    first = out[out.index("Repeat 1 of 4") : out.index("<<ASK")]
    assert "NEW" in first and "BEFORE" in first and "M=1 T=1" in first
    assert "(DONE" in first, "the state of the earlier case is shown"
    assert "Run tag: runtag-alpha" in first and "Comment: comment-alpha" in first and "Note:" in first
    assert matrix_names(done, "alpha") == ["c1", "c2", "c3", "c4", "c5"], "only the first repeat ran again"
    assert states(done)["c5"] == "DONE"


def test_the_earlier_cases_own_comment_is_shown_when_it_changed(run, done, monkeypatch):
    pd = done / "tags" / "alpha" / "system" / "paramDict"
    pd.write_text(pd.read_text().replace('"comment-alpha"', '"second batch"'))
    ask(monkeypatch, ["S"])
    rc, out = run(done, "-a")
    assert rc == 0, out
    assert out.count("<<ASK") == 1, "S answers for all the remaining"
    assert "Comment: second batch" in out, "NEW shows the comment now in paramDict"
    assert "Comment: comment-alpha" in out, "BEFORE shows what the case ran with"
    assert len(states(done)) == 4


def test_capital_r_runs_all_the_remaining_again(run, done, monkeypatch):
    ask(monkeypatch, ["R"])
    rc, out = run(done, "-a")
    assert rc == 0 and out.count("<<ASK") == 1, out
    assert len(matrix_names(done, "alpha")) == 8


def test_abort_starts_nothing(run, done, monkeypatch):
    ask(monkeypatch, ["r", "a"])
    before = snapshot(done)
    rc, out = run(done, "-a")
    assert rc == 1 and "nothing was started" in out, out
    assert snapshot(done) == before


def test_an_empty_answer_cancels(run, done, monkeypatch):
    ask(monkeypatch, [""])
    before = snapshot(done)
    rc, out = run(done, "-a")
    assert rc == 1 and snapshot(done) == before


def test_new_values_are_not_repeats_and_run_without_questions(run, done, monkeypatch):
    pd = done / "tags" / "alpha" / "system" / "paramDict"
    pd.write_text(pd.read_text().replace("T (1 2);", "T (1 2 3);"))
    ask(monkeypatch, [])
    rc, out = run(done, "-a", "--on-duplicate", "skip")
    assert rc == 0 and "Repeated parameter values" in out, out
    assert matrix_names(done, "alpha") == [f"c{i}" for i in range(1, 7)], "only the two new combinations"


def test_the_dry_run_lists_the_repeats_and_changes_nothing(run, done):
    before = snapshot(done)
    rc, out = run(done, "-a", "-n")
    assert rc == 0 and "Repeated parameter values" in out and snapshot(done) == before, out


def test_the_decision_goes_into_the_history(run, done, monkeypatch):
    ask(monkeypatch, ["s", "s", "s", "s"])
    run(done, "-a")
    assert "repeated parameter values: 0 run again, 4 skipped" in (done / "parametricHistory.txt").read_text()


def test_another_tag_with_the_same_values_asks_in_a_fresh_run_too(run, tmp_path):
    root = make_suite(tmp_path / "s", tags=("alpha", "beta"), m="1", t="1 2")
    rc, out = run(root)
    assert rc == 2 and "need a decision" in out and "beta" in out
    rc, out = run(root, "-y")  # --yes keeps the repeats of another tag
    assert rc == 0 and len(states(root)) == 4, out
