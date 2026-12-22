"""@file test_metadata.py
@brief ``-m`` lists every case (existing and planned), unlisted tag folders and the renumbering options."""

from conftest import make_suite


def test_metadata_lists_planned_cases_before_any_run(run, tmp_path):
    root = make_suite(tmp_path / "s", tags=("a", "b"), m="1 2", t="1")
    rc, out = run(root, "-m")
    assert rc == 0 and "planned" in out and "c4" in out, out
    assert "continuous" not in out or "no gap" in out


def test_metadata_suggests_renumbering_on_gaps(run, tmp_path):
    root = make_suite(tmp_path / "s", tags=("a", "b"), m="1 2", t="1")
    assert run(root, "-y")[0] == 0
    assert (
        run(root, "--renumber-tags", "a", "-S", "10", "-y")[0] == 0
    )  # a: 10-11, b: 3-4, so 1-2 and 5-9 are free
    rc, out = run(root, "-m")
    assert rc == 0 and "All cases" in out, out
    assert "missing 1-2, 5-9" in out and "--close-gaps --by-tag" in out and "--renumber-tags" in out, out


def test_metadata_without_gap_says_so(run, tmp_path):
    root = make_suite(tmp_path / "s", tags=("a",), m="1 2", t="1")
    rc, out = run(root, "-m")
    assert rc == 0 and "no gap" in out, out
