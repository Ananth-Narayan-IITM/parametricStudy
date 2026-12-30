"""@file test_observations.py
@brief Observations: append-only markdown notes (``-o``), reading (``-O``), PDF with metadata and template."""

import re
import subprocess

import pytest
from conftest import make_suite
from helpers import cli

from parametricStudy import latex

FILE = "parametricObservations.md"


def test_observations_are_appended_numbered_and_never_rewritten(run, tmp_path):
    root = make_suite(tmp_path / "s", tags=("a", "b"), m="1 2", t="1")
    assert run(root, "-o", "first **note**")[0] == 0
    first = (root / FILE).read_text()
    assert run(root, "-o", "second\\n- x\\n- y", "--about", "a", "c1")[0] == 0
    text = (root / FILE).read_text()
    assert text.startswith(first), "a new note only adds at the end"
    assert "## Observation 1 ·" in text and "## Observation 2 ·" in text and "· a c1\n" in text
    assert "- x\n- y" in text, "\\n in the text is a new line"


def test_a_note_can_be_written_while_the_study_is_busy_and_after_clean(run, tmp_path):
    root = make_suite(tmp_path / "s", tags=("a",), m="1 2", t="1")
    assert run(root, "-y")[0] == 0
    assert run(root, "-o", "after the run")[0] == 0
    assert run(root, "-x", "--all", "-y")[0] == 0
    assert "after the run" in (root / FILE).read_text(), "not even -x --all deletes the notes"


def test_pdf_can_be_limited_to_the_notes_about_some_tags(run, tmp_path):
    root = make_suite(tmp_path / "s", tags=("a", "b"), m="1 2", t="1")
    for txt, about in (("alpha one", ["a"]), ("beta two", ["b"]), ("gamma three", ["a", "c1"])):
        assert run(root, "-o", txt, "--about", *about)[0] == 0
    rc, out = run(root, "--pdf", str(tmp_path / "b.pdf"), "--no-open", "--about", "b")
    assert rc == 0 and "1 observation(s)" in out, out
    rc, out = run(root, "--pdf", str(tmp_path / "a.pdf"), "--no-open", "--about", "a")
    assert "2 observation(s)" in out, out
    assert run(root, "-O")[0] == 2, "-O was removed: the PDF is the way to see the notes"


def test_input_from_standard_input_and_from_a_file(tmp_path):
    root = make_suite(tmp_path / "s", tags=("a",), m="1", t="1")
    r = cli(root, "-o", input="typed\n\n* point\n")
    assert r.returncode == 0, r.stderr + r.stdout
    note = tmp_path / "n.md"
    note.write_text("from file `code`\n")
    assert cli(root, "-o", "--from-file", str(note)).returncode == 0
    text = (root / FILE).read_text()
    assert "* point" in text and "from file `code`" in text
    r = cli(root, "-o", input="  \n")
    assert r.returncode == 1 and (root / FILE).read_text() == text, "an empty note is not saved"


def test_dry_run_writes_nothing(run, tmp_path):
    root = make_suite(tmp_path / "s", tags=("a",), m="1", t="1")
    assert run(root, "-o", "text", "-n")[0] == 0
    assert not (root / FILE).exists()


def test_pdf_has_identification_metadata_and_the_notes(run, tmp_path):
    root = make_suite(tmp_path / "s", tags=("a",), m="1 2", t="1")
    assert run(root, "-y")[0] == 0
    assert (
        run(
            root,
            "-o",
            "# Heading\n\nsome **bold** text\n\n| h1 | h2 |\n|---|---|\n| v1 | v2 |",
            "--about",
            "c1",
        )[0]
        == 0
    )
    out = tmp_path / "o.pdf"
    rc, text = run(root, "--pdf", str(out))
    assert rc == 0 and out.is_file(), text
    raw = out.read_bytes()
    assert raw.startswith(b"%PDF")
    for key in (b"/Title", b"/Author", b"/Subject", b"/Keywords", b"/Creator"):
        assert key in raw, key
    assert re.search(rb"sha256:[0-9a-f]{12}", raw) and b"allParametric" in raw
    assert rc == 0 and "PDF written" in text


def test_pdf_template_is_used_and_checked(run, tmp_path):
    root = make_suite(tmp_path / "s", tags=("a",), m="1", t="1")
    assert run(root, "-o", "x")[0] == 0
    assert run(root, "--pdf-template-init")[0] == 0
    tpl = root / "system" / "observationTemplate.json"
    assert tpl.is_file() and run(root, "--pdf-template-init")[0] == 2, (
        "an existing template is never overwritten"
    )
    tpl.write_text(
        '{"title": "My report", "page": "A3", "orientation": "landscape", "sections": ["observations"]}'
    )
    out = tmp_path / "t.pdf"
    assert run(root, "--pdf", str(out))[0] == 0 and b"My report" in out.read_bytes()
    tpl.write_text('{"colour": "red"}')
    rc, text = run(root, "--pdf", str(out))
    assert rc == 2 and "unknown key" in text
    rc, text = run(root, "--pdf", str(out), "--pdf-template", str(tmp_path / "missing.json"))
    assert rc == 2 and "does not exist" in text


def test_the_command_is_called_allparametric(tmp_path):
    root = make_suite(tmp_path / "s", tags=("a",), m="1", t="1")
    r = subprocess.run(
        [
            str(__import__("pathlib").Path(__file__).resolve().parents[1] / "bin" / "allParametric"),
            "--version",
        ],
        capture_output=True,
        text=True,
    )
    assert r.stdout.startswith("allParametric ")
    assert root.exists()


def test_placeholders_give_the_comment_of_a_tag_and_unknown_ones_are_reported(run, tmp_path):
    from parametricStudy import observations as obs

    tags = {"t1": {f: f"<{f}>" for f in obs.TAG_FIELDS}}
    assert obs.fill("{t1.comment}|{tag.note}|{x}", {"x": "X"}, tags, "t1") == "<comment>|<note>|X"
    for bad in ("{t9.comment}", "{t1.bogus}", "{nope}"):
        try:
            obs.fill(bad, {}, tags)
        except ValueError:
            continue
        raise AssertionError(bad)
    root = make_suite(tmp_path / "s", tags=("a",), m="1", t="1")
    (root / "system" / "observationTemplate.json").write_text('{"intro": "{zzz}"}')
    rc, out = run(root, "--pdf", str(tmp_path / "x.pdf"))
    assert rc == 2 and "placeholder" in out


def test_the_pdf_takes_the_colours_of_the_theme():
    from parametricStudy import observations as obs
    from parametricStudy.ui import DEFAULT_THEME

    pal = obs.palette({**DEFAULT_THEME, "border": "#112233"}, {"tag": "#abcdef"})
    assert pal["accent"].lower() == "#112233" and pal["tag"] == "#abcdef"


def fake_vim(tmp_path, script: str):
    """@brief A stand-in for vim: runs ``script`` on the last argument (the file)."""
    f = tmp_path / "fakevim"
    f.write_text(f'#!/bin/bash\nfile="${{@: -1}}"\n{script}\n')
    f.chmod(0o755)
    return str(f)


def test_o_opens_vim_with_the_earlier_notes_and_saves_the_new_one(run, tmp_path, monkeypatch):
    from parametricStudy import observations as obs

    root = make_suite(tmp_path / "s", tags=("a",), m="1 2", t="1")
    assert run(root, "-o", "old note one")[0] == 0
    seen = tmp_path / "seen.txt"
    monkeypatch.setattr(obs, "interactive", lambda: True)
    monkeypatch.setattr(obs, "VIM", fake_vim(tmp_path, f'cp "$file" {seen}; echo "typed in vim" >> "$file"'))
    rc, out = run(root, "-o", "--about", "a")
    assert rc == 0 and "1 added" in out, out
    assert "old note one" in seen.read_text(), "the earlier notes are in the vim buffer"
    text = (root / FILE).read_text()
    assert "typed in vim" in text and "## Observation 2 ·" in text and "· a\n" in text
    assert (root / (FILE + ".bak")).read_text().count("## Observation") == 1, "the version before is kept"


def test_vim_can_correct_an_old_note_and_an_untouched_buffer_changes_nothing(run, tmp_path, monkeypatch):
    from parametricStudy import observations as obs

    root = make_suite(tmp_path / "s", tags=("a",), m="1", t="1")
    assert run(root, "-o", "wrong value")[0] == 0
    monkeypatch.setattr(obs, "interactive", lambda: True)
    monkeypatch.setattr(obs, "VIM", fake_vim(tmp_path, 'sed -i "s/wrong value/right value/" "$file"'))
    rc, out = run(root, "-o")
    assert rc == 0 and "0 added, 1 changed" in out, out
    text = (root / FILE).read_text()
    assert "right value" in text and "wrong value" not in text and text.count("## Observation") == 1
    before = text
    monkeypatch.setattr(obs, "VIM", fake_vim(tmp_path, "true"))
    rc, out = run(root, "-o")
    assert rc == 0 and (root / FILE).read_text() == before


def test_a_note_written_by_somebody_else_while_vim_is_open_is_kept(run, tmp_path, monkeypatch):
    from parametricStudy import observations as obs

    root = make_suite(tmp_path / "s", tags=("a",), m="1", t="1")
    assert run(root, "-o", "first")[0] == 0
    other = obs.compose(root, "UTC", "from a colleague", "a")
    monkeypatch.setattr(obs, "interactive", lambda: True)
    monkeypatch.setattr(
        obs,
        "VIM",
        fake_vim(tmp_path, f'printf "\\n%s" {other!r} >> {root / FILE}; echo "mine" >> "$file"'),
    )
    rc, out = run(root, "-o")
    text = (root / FILE).read_text()
    assert rc == 0 and "from a colleague" in text and "mine" in text, out


def test_a_missing_vim_is_installed_with_the_package_manager(monkeypatch):
    from parametricStudy import observations as obs

    calls = []
    present = {"vim": False}
    monkeypatch.setattr(
        obs.shutil,
        "which",
        lambda n: (
            "/usr/bin/vim"
            if n == "vim" and present["vim"]
            else ("/usr/bin/apt-get" if n == "apt-get" else None)
        ),
    )
    monkeypatch.setattr(obs.os, "geteuid", lambda: 0)

    def fake_run(cmd, check=False):
        calls.append(cmd)
        present["vim"] = True
        return type("R", (), {"returncode": 0})()

    monkeypatch.setattr(obs.subprocess, "run", fake_run)
    assert obs.ensure_vim(lambda m: None) == "/usr/bin/vim"
    assert calls == [["apt-get", "install", "-y", "vim"]]
    present["vim"] = False
    monkeypatch.setattr(obs.subprocess, "run", lambda cmd, check=False: type("R", (), {"returncode": 1})())
    try:
        obs.ensure_vim(lambda m: None)
    except RuntimeError as exc:
        assert "apt-get install -y vim" in str(exc)
    else:
        raise AssertionError("a failed installation must be reported")


def test_pdf_writes_without_opening_a_viewer(run, tmp_path):
    root = make_suite(tmp_path / "s", tags=("a",), m="1", t="1")
    assert run(root, "-o", "shown **bold**")[0] == 0
    rc, out = run(root, "--pdf", str(tmp_path / "v.pdf"), "--no-open")
    assert rc == 0 and (tmp_path / "v.pdf").is_file() and "opened in" not in out


needs_latex = pytest.mark.skipif(not latex.available(), reason="pdflatex and pdftocairo are needed")


def test_latex_is_found_outside_code_and_replaced_by_placeholders():
    c = latex.Cache()
    t = c.prepare(
        "Inline $a^2$ and \\(b\\), cost $5 and $6, `code $x$`.\n\n$$E=mc^2$$\n\n"
        "\\begin{tabular}{l}\nx\n\\end{tabular}\n\n\\begin{itemize}\n\\item one\n\\end{itemize}"
    )
    kinds = sorted((it.kind, it.source) for it in c.items.values())
    assert ("I", "$a^2$") in kinds and ("I", "$b$") in kinds and ("D", "\\[E=mc^2\\]") in kinds
    assert any(k == "D" and "tabular" in s for k, s in kinds)
    assert "`code $x$`" in t and "$5 and $6" in t and "- one" in t
    assert len(c.items) == 4


@needs_latex
def test_equations_tables_and_errors_are_rendered_in_the_pdf(run, tmp_path):
    root = make_suite(tmp_path / "s", tags=("a",), m="1", t="1")
    note = tmp_path / "n.md"
    note.write_text(
        "Reynolds $Re=\\frac{U h}{\\nu}$\n\n$$\\int_0^1 x\\,dx=\\tfrac12$$\n\n"
        "\\begin{align}a&=b\\\\c&=d\\end{align}\n\n"
        "\\begin{tabular}{lr}\\hline x & 1\\\\ \\hline\\end{tabular}\n\n$$\\nosuchmacro$$\n"
    )
    assert run(root, "-o", "--from-file", str(note))[0] == 0
    out_pdf = tmp_path / "m.pdf"
    rc, out = run(root, "--pdf", str(out_pdf), "--no-open")
    assert rc == 0 and out_pdf.is_file(), out
    assert "4 formula(s) rendered by pdflatex, 1 with LaTeX errors" in out, out
    assert out_pdf.read_bytes().count(b"/Subtype /Image") >= 4, "the formulas are images in the PDF"


def test_a_missing_latex_is_reported_and_the_source_is_shown(monkeypatch):
    monkeypatch.setattr(latex.shutil, "which", lambda n: None)
    c = latex.Cache()
    c.prepare("$x$")
    c.compile()
    assert "not found" in c.note and all(it.error for it in c.items.values())


def test_latex_braces_in_template_texts_are_not_placeholders():
    from parametricStudy import observations as obs

    assert (
        obs.fill(r"$L = 1\,\mathrm{m}$ and \frac{a}{b} in {study}", {"study": "S"}, {})
        == r"$L = 1\,\mathrm{m}$ and \frac{a}{b} in S"
    )


def test_references_to_cases_are_pinned_and_follow_a_renumbering(tmp_path):
    from conftest import make_suite
    from helpers import cli

    from parametricStudy import noterefs
    from parametricStudy.config import Study
    from parametricStudy.store import Store

    root = make_suite(tmp_path / "s", tags=("a", "b"), m="1 2", t="1 2")
    assert cli(root, "-y").returncode == 0
    r = cli(
        root, "-o", "Tag @a is slow: @a/c1..c3 use a small M, see @b/c8 and mail me@a.com", "--about", "a"
    )
    assert r.returncode == 0, r.stdout + r.stderr
    text = (root / "parametricObservations.md").read_text()
    assert "<!-- pin @a/c1..c3 @@ c1 M=1 T=1 @@ c2 M=1 T=2 @@ c3 M=2 T=1 -->" in text, text
    assert "<!-- pin @b/c8 @@ c8 M=2 T=2 -->" in text and "pin @a " not in text
    study = Study(root)
    entry = (root / "parametricObservations.md").read_text().split("## Observation 1")[1]
    assert "**a/c1..c3**" in noterefs.render(entry, study) and "**a**" in noterefs.render(entry, study)
    assert "me@a.com" in noterefs.render(entry, study), "an @ that is not a tag stays"
    # renumber: the cases that were c1..c3 are now c11..c13
    mf = Store(study, study.tag("a")).matrix_file
    mf.write_text(
        mf.read_text().replace("\nc3,", "\nc13,").replace("\nc2,", "\nc12,").replace("\nc1,", "\nc11,")
    )
    out = noterefs.render(entry, Study(root))
    assert "**a/c11..c13** (was c1..c3)" in out, out
    assert "<!--" not in out and "pin" not in out
    mf.write_text("caseName,M,T\n")  # the cases are gone altogether
    assert "no longer in the study" in noterefs.render(entry, Study(root))


def test_the_pdf_shows_the_references_with_the_current_names(tmp_path):
    from conftest import make_suite
    from helpers import cli

    root = make_suite(tmp_path / "s", tags=("a",), m="1 2", t="1 2")
    assert cli(root, "-y").returncode == 0
    assert cli(root, "-o", "cases @a/c1..c4 are the whole tag").returncode == 0
    out = tmp_path / "o.pdf"
    r = cli(root, "--pdf", str(out), "--no-open")
    assert r.returncode == 0 and out.is_file(), r.stdout + r.stderr
