"""@file test_observations.py
@brief Observations: append-only markdown notes (``-o``), reading (``-O``), PDF with metadata and template."""

import re
import subprocess

from conftest import make_suite
from helpers import cli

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


def test_showing_filters_and_limits(run, tmp_path):
    root = make_suite(tmp_path / "s", tags=("a", "b"), m="1 2", t="1")
    for txt, about in (("alpha one", ["a"]), ("beta two", ["b"]), ("gamma three", ["a", "c1"])):
        assert run(root, "-o", txt, "--about", *about)[0] == 0
    rc, out = run(root, "-O")
    assert rc == 0 and "alpha one" in out and "beta two" in out and "gamma three" in out
    rc, out = run(root, "-O", "1")
    assert "gamma three" in out and "alpha one" not in out
    rc, out = run(root, "-O", "--about", "b")
    assert "beta two" in out and "alpha one" not in out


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
