"""@file test_config.py
@brief Tests of study loading, parameter combinations and configuration checks."""

import pytest
from conftest import make_suite

from parametricStudy.config import ConfigError, Study, parse_nodes, parse_speed_conf


def test_cartesian_product_and_tags(suite):
    s = Study(suite)
    assert s.tag_names == ["alpha", "beta"]
    assert s.tag("alpha").combos == [["1", "1"], ["1", "2"], ["2", "1"], ["2", "2"]]
    assert s.prefix == "c"
    assert s.tag("alpha").study_type == "parametricStudy"


def test_sets_replace_product_and_duplicates_are_dropped(tmp_path):
    root = make_suite(tmp_path / "s", tags=("a",), tag_extra="sets ( (1 1) (2 2) (1 1) );")
    t = Study(root).tag("a")
    assert t.combos == [["1", "1"], ["2", "2"]]
    assert t.duplicates == [["1", "1"]]


def test_sets_row_length_is_checked(tmp_path):
    root = make_suite(tmp_path / "s", tags=("a",), tag_extra="sets ( (1 1 1) );")
    with pytest.raises(ConfigError, match="row 1 has 3 values"):
        Study(root)


def test_missing_value_list_has_a_hint(tmp_path):
    root = make_suite(tmp_path / "s", tags=("a",))
    p = root / "tags" / "a" / "system" / "paramDict"
    p.write_text(p.read_text().replace("T (1 2);", ""))
    with pytest.raises(ConfigError, match="parameter 'T' has no value list"):
        Study(root)


def test_missing_paramdict_and_unknown_tag(tmp_path, suite):
    with pytest.raises(ConfigError, match="not found"):
        Study(tmp_path / "nothing")
    with pytest.raises(ConfigError, match="did you mean 'alpha'"):
        Study(suite).tag("alpa")


def test_tag_folder_missing(tmp_path):
    root = make_suite(tmp_path / "s")
    (root / "tags" / "beta" / "system" / "paramDict").unlink()
    with pytest.raises(ConfigError, match="tag 'beta'"):
        Study(root)


def test_prefixes_must_agree(tmp_path):
    root = make_suite(tmp_path / "s")
    p = root / "tags" / "beta" / "system" / "paramDict"
    p.write_text(p.read_text().replace("prefix      c;", "prefix      z;"))
    with pytest.raises(ConfigError, match="same prefix"):
        Study(root)


def test_bad_processors(tmp_path):
    root = make_suite(tmp_path / "s", tags=("a",))
    p = root / "tags" / "a" / "system" / "paramDict"
    p.write_text(p.read_text().replace("processors  1;", "processors  zero;"))
    with pytest.raises(ConfigError, match="processors must be an integer"):
        Study(root)


def test_check_finds_typo_and_missing_parameter(tmp_path):
    root = make_suite(tmp_path / "s", tags=("a",), extra_main="utilisationTarget 0.5;")
    (root / "tags" / "a" / "calculationScript").write_text("M 1;\n")
    msgs = [i.message for i in Study(root).check()]
    assert any("utilisationTarget" in m for m in msgs)
    assert any("parameter 'T' not in calculationScript" in m for m in msgs)


def test_check_invalid_scheduler_and_missing_runner(tmp_path):
    root = make_suite(tmp_path / "s", tags=("a",), extra_main="scheduling zigzag;")
    (root / "tags" / "a" / "Allrun").unlink()
    msgs = [(i.level, i.message) for i in Study(root).check()]
    assert ("error", "scheduling 'zigzag' is not valid") in msgs
    assert any("run script 'Allrun' missing" in m for _, m in msgs)


def test_geo_parameter_must_exist_in_geo_file(tmp_path):
    root = make_suite(tmp_path / "s", tags=("a",), tag_extra="geoParameters (M);")
    msgs = [i.message for i in Study(root).check()]
    assert any("geo parameter 'M'" in m for m in msgs)
    assert Study(root).tag("a").study_type == "gridIndependence+parametricStudy"


def test_untagged_study(tmp_path):
    root = make_suite(tmp_path / "s", tags=("a",))
    (root / "system" / "paramDict").write_text(
        (root / "tags" / "a" / "system" / "paramDict").read_text() + "\ntag false;\n"
    )
    (root / "calculationScript").write_text("M 1;\nT 1;\n")
    (root / "Allrun").write_text("#!/bin/bash\n")
    s = Study(root)
    assert s.tag_names == ["main"] and len(s.tag("main").combos) == 4


def test_nodes_conf_parsing(tmp_path):
    f = tmp_path / "nodes.conf"
    f.write_text("# c\nlocal local 0 auto auto\nnodeA ssh 1 8 /tmp/x /env.sh\n")
    n = parse_nodes(f, tmp_path)
    assert [x.name for x in n] == ["local", "nodeA"]
    assert n[1].cores == "8" and n[1].env_script == "/env.sh"
    assert n[0].temp_root.endswith("parametricSuite/work")


@pytest.mark.parametrize(
    "line,msg",
    [
        ("a ssh 1 auto", "needs an explicit tempRoot"),
        ("a telnet 1 auto /x", "transport must be"),
        ("a ssh x auto /x", "rank must be an integer"),
        ("a ssh 1 zero /x", "cores must be"),
        ("a ssh", "expected"),
    ],
)
def test_nodes_conf_errors(tmp_path, line, msg):
    f = tmp_path / "nodes.conf"
    f.write_text(line + "\n")
    with pytest.raises(ConfigError, match=msg):
        parse_nodes(f, tmp_path)


def test_nodes_conf_duplicate(tmp_path):
    f = tmp_path / "nodes.conf"
    f.write_text("a local 0 auto\na local 0 auto\n")
    with pytest.raises(ConfigError, match="listed twice"):
        parse_nodes(f, tmp_path)


def test_tag_nodes_positional_and_unknown(tmp_path):
    root = make_suite(tmp_path / "s", distributed=True, nodes="local local 0 auto\nn1 ssh 1 4 /tmp/n1\n")
    (root / "system" / "tagNodes.conf").write_text("n1 ghost\nall\n")
    s = Study(root)
    assert s.tag_nodes == {"alpha": ["n1"], "beta": ["local", "n1"]}
    assert any("ghost" in i.message for i in s.issues)


def test_not_distributed_uses_only_the_local_node(tmp_path):
    root = make_suite(tmp_path / "s", nodes="local local 0 auto\nn1 ssh 1 4 /tmp/n1\n")
    assert [n.name for n in Study(root).nodes] == ["local"]


def test_speed_conf(tmp_path):
    f = tmp_path / "s.conf"
    f.write_text("a 1.5 # fast\nb zero\nc -1\n# d 2\n")
    assert parse_speed_conf(f) == {"a": 1.5}


def test_atomic_write_keeps_files_readable_for_others(tmp_path):
    """A case file written atomically must not become 0600 (the container user could not read it)."""
    from parametricStudy.util import atomic_write

    f = tmp_path / "d" / "x.txt"
    atomic_write(f, "a")
    assert f.stat().st_mode & 0o044 == 0o044
    f.chmod(0o640)
    atomic_write(f, "b")
    assert f.stat().st_mode & 0o777 == 0o640 and f.read_text() == "b"


def test_a_local_node_with_none_as_temp_root_uses_the_study_work_folder(tmp_path):
    f = tmp_path / "nodes.conf"
    f.write_text("local local 0 auto none\nother local 1 auto -\n")
    for n in parse_nodes(f, tmp_path):
        assert n.temp_root == str(tmp_path / "parametricSuite" / "work"), (
            "no folder named 'none' is ever made"
        )
