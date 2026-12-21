"""@file test_foamdict.py
@brief Tests of the OpenFOAM dictionary reader/writer."""

import pytest

from parametricStudy import foamdict as fd


def test_scalars_lists_comments():
    d = fd.parse("""
    FoamFile { version 2.0; }
    // comment
    solver  mySolver;   // trailing
    /* block
       comment */
    processors 8;
    tagCases (coarse fine);
    name "a b";
    """)
    assert d["solver"] == "mySolver"
    assert d["processors"] == "8"
    assert d["tagCases"] == ["coarse", "fine"]
    assert d["name"] == "a b"
    assert "FoamFile" not in d


def test_nested_sets_and_blocks():
    d = fd.parse("sets ( (1 2) (3 4) ); sub { a 1; b (x y); }")
    assert d["sets"] == [["1", "2"], ["3", "4"]]
    assert d["sub"] == {"a": "1", "b": ["x", "y"]}


def test_comment_markers_inside_strings_survive():
    d = fd.parse('meshFile "http://x//y"; a 1;')
    assert d["meshFile"] == "http://x//y"
    assert d["a"] == "1"


def test_calc_entry_kept_as_text():
    d = fd.parse('beta #calc "1.0/$Tref";')
    assert d["beta"] == "#calc 1.0/$Tref"


@pytest.mark.parametrize("bad", ["a (1 2;", "a { b 1;", "x 1; }"])
def test_unbalanced_raises(bad):
    with pytest.raises(fd.FoamParseError):
        fd.parse(bad)


def test_unterminated_comment():
    with pytest.raises(fd.FoamParseError):
        fd.parse("a 1; /* never closed")


def test_as_bool_and_list():
    assert fd.as_bool("yes") and fd.as_bool("True") and not fd.as_bool("off")
    assert fd.as_bool(None, True) and fd.as_bool("maybe", True) is True
    assert fd.as_list(None) == [] and fd.as_list("a b") == ["a", "b"] and fd.as_list(["a", "b"]) == ["a", "b"]


def test_set_entry_keeps_comment_and_indent(tmp_path):
    f = tmp_path / "calc"
    f.write_text("L 2.0;\n  M 20; // mesh\nT 100;\n")
    assert fd.set_entry(f, "M", "30")
    assert f.read_text() == "L 2.0;\n  M 30; // mesh\nT 100;\n"
    assert not fd.set_entry(f, "nothere", "1")


def test_set_entry_does_not_touch_longer_name(tmp_path):
    f = tmp_path / "calc"
    f.write_text("Mx 1;\nM 2;\n")
    fd.set_entry(f, "M", "9")
    assert f.read_text() == "Mx 1;\nM 9;\n"


def test_geo_variable(tmp_path):
    g = tmp_path / "a.geo"
    g.write_text("Nx = 100; // cells\nNy=200;\n")
    assert fd.has_geo_variable(g, "Nx") and fd.has_geo_variable(g, "Ny")
    assert fd.set_geo_variable(g, "Nx", "150") and fd.set_geo_variable(g, "Ny", "7")
    assert g.read_text() == "Nx = 150; // cells\nNy=7;\n"
    assert not fd.has_geo_variable(g, "Nz") and not fd.has_geo_variable(tmp_path / "none", "Nx")


def test_iter_entries_order(tmp_path):
    f = tmp_path / "c"
    f.write_text("FoamFile { a 1; }\nB 2;\n// X 9;\nA 1;\n")
    assert [k for k, _ in fd.iter_entries(f)] == ["B", "A"]


def test_load_names_the_file(tmp_path):
    f = tmp_path / "bad"
    f.write_text("a (1 2;")
    with pytest.raises(fd.FoamParseError, match="bad"):
        fd.load(f)


def test_iter_entries_skips_the_foamfile_header(tmp_path):
    f = tmp_path / "calculationScript"
    f.write_text(
        "FoamFile\n{\n    version 2.0;\n    format ascii;\n    class dictionary;\n    object calculationScript;\n}\n"
        "// the values\nu 10;   // inlet\nnu 1e-5;\n"
    )
    assert list(fd.iter_entries(f)) == [("u", "10"), ("nu", "1e-5")]
