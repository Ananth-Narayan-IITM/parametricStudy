"""@file test_confirm_and_counters.py
@brief The code that confirms big deletions on a terminal, and the ``[running n, queued m]`` counters."""

import json
import re

import pytest
from conftest import make_suite
from helpers import states

from parametricStudy.ui import UI


def tty(monkeypatch, answer):
    """@brief Pretend to be on a terminal; the person types ``answer`` (a function of the prompt)."""
    monkeypatch.setattr("sys.stdin.isatty", lambda: True)
    monkeypatch.setattr("builtins.input", lambda prompt="": answer(prompt))


def fixed_code(monkeypatch, code="AbCdE"):
    """@brief Make the random code predictable."""
    it = iter(code)
    monkeypatch.setattr("parametricStudy.ui.secrets.choice", lambda alphabet: next(it))
    return code


def test_the_right_code_confirms(monkeypatch):
    code = fixed_code(monkeypatch)
    tty(monkeypatch, lambda p: code)
    assert UI(color=False).confirm_destructive("delete x?", assume_yes=False) is True


@pytest.mark.parametrize("reply", ["", "y", "yes", "WRONG", "A | b | C | d | E"])
def test_anything_else_cancels_even_the_pasted_display(monkeypatch, reply):
    fixed_code(monkeypatch)
    tty(monkeypatch, lambda p: reply)
    assert UI(color=False).confirm_destructive("delete x?", assume_yes=False) is False


def test_yes_skips_the_code_even_on_a_terminal(monkeypatch):
    monkeypatch.setattr("sys.stdin.isatty", lambda: True)

    def boom(prompt=""):
        raise AssertionError("must not ask with --yes")

    monkeypatch.setattr("builtins.input", boom)
    assert UI(color=False).confirm_destructive("q", True) is True


def test_the_code_is_shown_bold_in_its_own_colour_with_bars_and_spaces(monkeypatch, capfd):
    from parametricStudy.ui import load_theme

    fixed_code(monkeypatch)
    tty(monkeypatch, lambda p: "")
    UI(load_theme("default"), color=True, width=100).confirm_destructive("delete x?", False)
    out = capfd.readouterr().out
    plain = re.sub(r"\x1b\[[0-9;]*m", "", out)
    assert "A | b | C | d | E" in plain and "AbCdE" not in plain
    assert re.search(r"\x1b\[1;[0-9;]*mA", out) or "\x1b[1" in out, "bold styling is applied"


def test_every_theme_defines_the_captcha_role():
    from parametricStudy.ui import load_theme

    for name in ("default", "light", "colorblind", "mono"):
        assert load_theme(name).get("captcha"), name


def test_the_code_is_random_and_readable(monkeypatch, capfd):
    seen = set()
    tty(monkeypatch, lambda p: "")
    for _ in range(20):
        UI(color=False).confirm_destructive("q", False)
        plain = capfd.readouterr().out
        seen.add(re.search(r"(\S( \| \S){4})", plain).group(1).replace(" | ", ""))
    assert len(seen) > 10
    for c in seen:
        assert len(c) == 5 and not set(c) & set("01iIlLoO"), c
        assert any(x.isupper() for x in c) and any(x.islower() for x in c), c


def test_without_a_terminal_yes_confirms_and_no_yes_refuses(monkeypatch):
    monkeypatch.setattr("sys.stdin.isatty", lambda: False)
    assert UI(color=False).confirm_destructive("q", True) is True
    assert UI(color=False).confirm_destructive("q", False) is False


def test_delete_run_asks_for_the_code_without_yes_and_lists_the_cases(run, tmp_path, monkeypatch):
    root = make_suite(tmp_path / "s", tags=("a",), m="1 2", t="1")
    assert run(root, "-y")[0] == 0
    code = fixed_code(monkeypatch)
    tty(monkeypatch, lambda p: "nope")
    rc, out = run(root, "-d")
    assert rc != 0 and "nothing was deleted" in out
    assert "To be deleted (no backup): 2 case(s)" in out and "c1" in out and "c2" in out
    assert "comment-a" in out, "the runComment of paramDict is shown"
    assert states(root) == {"c1": "DONE", "c2": "DONE"}, "the results are still there"
    fixed_code(monkeypatch, code)
    tty(monkeypatch, lambda p: code)
    rc, out = run(root, "-d")
    assert rc == 0, out


def test_yes_deletes_without_asking_but_still_lists(run, tmp_path, monkeypatch):
    root = make_suite(tmp_path / "s", tags=("a",), m="1 2", t="1")
    assert run(root, "-y")[0] == 0
    monkeypatch.setattr("sys.stdin.isatty", lambda: True)
    monkeypatch.setattr("builtins.input", lambda prompt="": (_ for _ in ()).throw(AssertionError("asked")))
    rc, out = run(root, "-D", "c1", "-y")
    assert rc == 0, out
    assert "To be deleted: 1 case(s)" in out and "comment-a" in out and "M=1" in out
    assert set(states(root)) == {"c2"}


def test_clean_needs_the_code_without_yes(run, tmp_path, monkeypatch):
    root = make_suite(tmp_path / "s", tags=("a",), m="1 2", t="1")
    assert run(root, "-y")[0] == 0
    tty(monkeypatch, lambda p: "")
    rc, out = run(root, "-x")
    assert rc != 0 and "aborted" in out and "c1" in out
    assert states(root) == {"c1": "DONE", "c2": "DONE"}
    rc, out = run(root, "-x", "-y")
    assert rc == 0 and states(root) == {}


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


def test_without_any_choice_the_shipped_default_json_is_read(tmp_path, monkeypatch):
    from parametricStudy import ui

    monkeypatch.setenv("HOME", str(tmp_path))
    monkeypatch.delenv("PARAMETRICSTUDY_THEME", raising=False)
    d = tmp_path / "themes"
    d.mkdir()
    (d / "default.json").write_text(json.dumps({"captcha": "bold #000000 on #00ff00"}))
    monkeypatch.setattr(ui, "THEME_DIR", d)
    assert ui.load_theme(None)["captcha"] == "bold #000000 on #00ff00"
