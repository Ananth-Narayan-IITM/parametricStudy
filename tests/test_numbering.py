"""@file test_numbering.py
@brief Tests of the global case numbering, gap detection and renumbering."""

from conftest import make_suite

from parametricStudy.config import Study
from parametricStudy.store import Store, all_cases, find_gaps, format_gaps, next_number, plan_close_gaps


def fill(study, tag, names):
    st = Store(study, study.tag(tag))
    st.add_cases([(n, ["1", "1"]) for n in names])
    return st


def test_next_number_and_no_gap(suite):
    s = Study(suite)
    assert next_number(s) == 1 and find_gaps(s) == []
    fill(s, "alpha", ["c1", "c2"])
    fill(s, "beta", ["c3"])
    assert next_number(s) == 4 and find_gaps(s) == []


def test_gaps_across_tags(suite):
    s = Study(suite)
    fill(s, "alpha", ["c1", "c2", "c6"])
    fill(s, "beta", ["c4", "c9"])
    assert find_gaps(s) == [(3, 3), (5, 5), (7, 8)]
    assert format_gaps(find_gaps(s)) == "3, 5, 7-8"


def test_gap_at_the_start_counts(suite):
    s = Study(suite)
    fill(s, "alpha", ["c3"])
    assert find_gaps(s) == [(1, 2)]


def test_close_gaps_plan_keeps_order_across_tags(suite):
    s = Study(suite)
    fill(s, "alpha", ["c2", "c7"])
    fill(s, "beta", ["c4", "c9"])
    plan = plan_close_gaps(s)
    assert plan == {"alpha": {"c2": "c1", "c7": "c3"}, "beta": {"c4": "c2", "c9": "c4"}}
    assert plan_close_gaps(s, start=10)["alpha"]["c2"] == "c10"


def test_rename_cases_handles_swaps(suite):
    s = Study(suite)
    st = fill(s, "alpha", ["c1", "c2"])
    for n, text in (("c1", "one"), ("c2", "two")):
        d = st.tag.study_dir / n
        d.mkdir(parents=True)
        (d / "id").write_text(text)
        st.update(n, state="DONE")
    st.rename_cases({"c1": "c2", "c2": "c1"})
    assert (st.tag.study_dir / "c2" / "id").read_text() == "one"
    assert (st.tag.study_dir / "c1" / "id").read_text() == "two"
    assert sorted(st.matrix_names()) == ["c1", "c2"]
    assert st.status("c1")["state"] == "DONE"


def test_other_prefix_names_are_ignored(suite):
    s = Study(suite)
    fill(s, "alpha", ["c1", "xyz", "c2b"])
    assert [c.number for c in all_cases(s)] == [1]


def test_remove_cases_cleans_everything(suite):
    s = Study(suite)
    st = fill(s, "alpha", ["c1", "c2"])
    (st.tag.study_dir / "c1").mkdir(parents=True)
    st.update("c1", state="DONE")
    assert st.remove_cases(["c1", "nope"]) == ["c1"]
    assert st.matrix_names() == ["c2"] and not (st.tag.study_dir / "c1").exists()
    assert not st.status_file("c1").exists()


def test_backup_numbers_increase(suite):
    s = Study(suite)
    st = fill(s, "alpha", ["c1"])
    st.rebuild_table()
    assert st.backup() == 1
    assert (st.tag.root / "[backup1]paramDatabase").is_dir()
    fill(s, "alpha", ["c1"])
    assert st.backup() == 2
    assert st.backup() is None


def test_table_has_parameters_and_status(suite):
    s = Study(suite)
    st = fill(s, "alpha", ["c1"])
    st.update("c1", state="FAILED", reason="exit code 3", rc=3)
    st.rebuild_table()
    head, row = st.table_file.read_text().splitlines()[:2]
    assert head.startswith("caseName,tag,studyType") and ",M,T," in head + ","
    assert "FAILED" in row and "exit code 3" in row


def test_make_suite_helper_gives_two_tags(tmp_path):
    assert Study(make_suite(tmp_path / "x", tags=("a", "b", "c"))).tag_names == ["a", "b", "c"]
