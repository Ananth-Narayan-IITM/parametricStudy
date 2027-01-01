"""@file test_metadata.py
@brief ``-m`` lists every case (existing and planned), unlisted tag folders and the renumbering options."""

import re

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


def test_metadata_shows_every_tag_folder_also_those_not_in_tagcases(run, tmp_path):
    root = make_suite(tmp_path / "s", tags=("a", "b"), m="1 2", t="1")
    assert run(root, "-y")[0] == 0  # cases c1-c4: a has c1-c2, b has c3-c4
    main = root / "system" / "paramDict"
    main.write_text(re.sub(r"tagCases\s*\([^)]*\)", "tagCases (a)", main.read_text()))
    rc, out = run(root, "-m")
    assert rc == 0, out
    tags = out.split("All cases")[0]
    assert re.search(r"│ a\s+│ yes", tags) and re.search(r"│ b\s+│ no", tags), tags
    cases = out.split("All cases")[1]
    for c in ("c1", "c2", "c3", "c4"):
        assert c in cases, "cases of the tag that is not listed are shown too"
    assert "tags not in tagCases: b" in out
    assert "no gap" in out, "the numbers of b are used, so there is no gap when all tags are counted"


def test_append_continues_after_the_numbers_of_a_tag_that_is_not_listed(run, tmp_path):
    """A tag taken out of tagCases still owns its case numbers: -a must not start again at 1."""
    root = make_suite(tmp_path / "s", tags=("a", "b"), m="1 2", t="1")
    assert run(root, "-y")[0] == 0
    names = sorted(p.name for p in (root / "tags" / "b" / "parametricStudy").iterdir())
    assert names == ["c3", "c4"], names
    pd = root / "system" / "paramDict"
    pd.write_text(pd.read_text().replace("tagCases (a b);", "tagCases (a);"))
    tpd = root / "tags" / "a" / "system" / "paramDict"
    tpd.write_text(tpd.read_text().replace("M (1 2);", "M (1 2 3);"))
    rc, out = run(root, "-a", "-y")
    assert rc == 0, out
    new = sorted(p.name for p in (root / "tags" / "a" / "parametricStudy").iterdir())
    assert new == ["c1", "c2", "c5"], new
