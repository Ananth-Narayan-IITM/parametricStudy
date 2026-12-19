"""@file test_confirm_and_counters.py
@brief The code that confirms big deletions on a terminal, and the ``[running n, queued m]`` counters."""

import re

import pytest
from conftest import make_suite
from helpers import states

from parametricStudy.ui import UI


def tty(monkeypatch, answer):
    """@brief Pretend to be on a terminal; the person types ``answer`` (a function of the shown prompt)."""
    shown = {}

    def fake_input(prompt=""):
        shown["prompt"] = prompt
        return answer(prompt)

    monkeypatch.setattr("sys.stdin.isatty", lambda: True)
    monkeypatch.setattr("builtins.input", fake_input)
    return shown


def code_of(prompt):
    return re.search(r"Type\s+(\S+)\s+to confirm", prompt).group(1)


def test_the_right_code_confirms_even_with_yes(monkeypatch):
    tty(monkeypatch, lambda p: code_of(p))
    assert UI(color=False).confirm_destructive("delete x?", assume_yes=True) is True


@pytest.mark.parametrize("reply", ["", "y", "yes", "WRONG"])
def test_anything_else_cancels(monkeypatch, reply):
    tty(monkeypatch, lambda p: reply)
    assert UI(color=False).confirm_destructive("delete x?", assume_yes=True) is False


def test_the_code_is_random_and_readable(monkeypatch):
    seen = set()
    for _ in range(20):
        shown = tty(monkeypatch, lambda p: "")
        UI(color=False).confirm_destructive("q", False)
        seen.add(code_of(shown["prompt"]))
    assert len(seen) > 10 and all(len(c) == 5 and not set(c) & set("01OI") for c in seen)


def test_without_a_terminal_yes_confirms_and_no_yes_refuses(monkeypatch):
    monkeypatch.setattr("sys.stdin.isatty", lambda: False)
    assert UI(color=False).confirm_destructive("q", True) is True
    assert UI(color=False).confirm_destructive("q", False) is False


def test_delete_run_needs_the_code_on_a_terminal(run, tmp_path, monkeypatch):
    root = make_suite(tmp_path / "s", tags=("a",), m="1", t="1")
    assert run(root, "-y")[0] == 0
    tty(monkeypatch, lambda p: "nope")
    rc, out = run(root, "-d", "-y")
    assert rc != 0 and "nothing was deleted" in out
    assert states(root) == {"c1": "DONE"}, "the results are still there"
    tty(monkeypatch, lambda p: code_of(p))
    rc, out = run(root, "-d", "-y")
    assert rc == 0, out
    assert states(root) == {"c1": "DONE"}


def test_clean_and_case_delete_need_the_code(run, tmp_path, monkeypatch):
    root = make_suite(tmp_path / "s", tags=("a",), m="1 2", t="1")
    assert run(root, "-y")[0] == 0
    tty(monkeypatch, lambda p: "")
    rc, out = run(root, "-x", "-y")
    assert rc != 0 and "aborted" in out
    rc, out = run(root, "-D", "c1", "-y")
    assert rc != 0 and states(root) == {"c1": "DONE", "c2": "DONE"}
    tty(monkeypatch, lambda p: code_of(p))
    rc, out = run(root, "-D", "c1", "-y")
    assert rc == 0, out
    assert set(states(root)) == {"c2"}


def test_lines_show_running_and_queued_counts_and_no_periodic_progress(run, tmp_path):
    root = make_suite(tmp_path / "s", tags=("a",), m="1 2 3 4", t="1", extra_main="maxConcurrentCases 2;")
    rc, out = run(root, "-y")
    assert rc == 0, out
    starts = [ln for ln in out.splitlines() if "START" in ln]
    assert len(starts) == 4 and all(re.search(r"\[running \d+, queued \d+\]", ln) for ln in starts)
    assert "[running 1, queued 3]" in starts[0]
    assert "[running 2, queued 2]" in starts[1]
    dones = [ln for ln in out.splitlines() if " DONE " in ln]
    assert all("[running" in ln for ln in dones) and "[running 0, queued 0]" in dones[-1]
    assert "progress:" not in out
