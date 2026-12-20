"""@file test_check_nodes.py
@brief ``-k``: a node that is too small for the cases is a warning; a study that no node can run is an error."""

from conftest import make_suite


def test_small_node_is_a_warning_when_another_node_can_take_the_cases(run, tmp_path):
    nodes = "local local 0 8 auto\nsmall local 1 2 auto\n"
    root = make_suite(tmp_path / "s", tags=("a",), procs=4, nodes=nodes, distributed=True, m="1", t="1")
    rc, out = run(root, "-k")
    assert rc == 0, out
    assert "[WARN] small: safe ranks" in out and "[FAIL] small" not in out


def test_no_node_able_to_run_the_cases_is_still_an_error(run, tmp_path):
    root = make_suite(tmp_path / "s", tags=("a",), procs=4, nodes="local local 0 2 auto\n", distributed=True)
    rc, out = run(root, "-k")
    assert rc == 1 and "no node can take a case of 4 ranks" in out
