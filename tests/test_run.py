"""@file test_run.py
@brief Integration tests: whole runs with a fake solver on this PC (local node)."""

import csv

from conftest import make_suite
from helpers import matrix_names, states, status

from parametricStudy.config import Study
from parametricStudy.store import Store


def table(root, tag):
    with open(root / "tags" / tag / "paramDatabase" / "paramTable.csv") as fh:
        return list(csv.DictReader(fh))


def test_fresh_run_creates_results_tables_logs_history(run, suite):
    rc, out = run(suite, "-y")
    assert rc == 0, out
    assert set(states(suite).values()) == {"DONE"} and len(states(suite)) == 8
    assert matrix_names(suite, "alpha") == ["c1", "c2", "c3", "c4"]
    assert matrix_names(suite, "beta") == ["c5", "c6", "c7", "c8"]
    case = suite / "tags" / "alpha" / "parametricStudy" / "c1"
    assert (case / "1" / "result").read_text().strip() == "M=1"
    assert not list(case.glob("processor*")), "decomposed folders are not pulled back"
    assert (case / "log.Allrun.full").is_file() and (
        suite / "tags" / "alpha" / "parametricLogs" / "c1.log"
    ).is_file()
    assert (suite / "parametricStudy.xlsx").is_file()
    rows = table(suite, "alpha")
    assert [r["caseName"] for r in rows] == ["c1", "c2", "c3", "c4"]
    assert (
        rows[0]["status"] == "DONE"
        and rows[0]["node"] == "local"
        and rows[0]["M"] == "1"
        and rows[0]["runComment"] == "comment-alpha"
    )
    assert "parametricHistory.txt" in {p.name for p in suite.iterdir()}
    assert (suite / "paramTimings" / "observations.csv").is_file()


def test_parameters_are_written_into_the_case(run, suite):
    run(suite, "-y")
    calc = (suite / "tags" / "beta" / "parametricStudy" / "c8" / "calculationScript").read_text()
    assert "M 2;" in calc and "T 2;" in calc
    base = (suite / "tags" / "beta" / "calculationScript").read_text()
    assert "M 1;" in base, "the base case is never modified"


def test_failed_case_is_reported_and_resume_reruns_only_it(run, tmp_path):
    root = make_suite(tmp_path / "s", tags=("a",), m="1 99", t="1")
    rc, out = run(root, "-y")
    assert rc == 1 and "FAILED" in out
    assert states(root) == {"c1": "DONE", "c2": "FAILED"}
    assert "exit code 1" in status(root, "a", "c2")["reason"]
    assert "fake solver failure" in (root / "tags" / "a" / "parametricLogs" / "c2.log").read_text()
    # the failed case reruns with its stored values (and fails again); the DONE case is not started
    rc, out = run(root, "-r", "-y")
    assert rc == 1 and "START  a/c2" in out and "START  a/c1" not in out
    assert states(root) == {"c1": "DONE", "c2": "FAILED"}


def test_resume_with_nothing_to_do(run, suite):
    run(suite, "-y")
    rc, out = run(suite, "-r")
    assert rc == 0 and "nothing to resume" in out


def test_resume_after_a_crash_finishes_stale_running_cases(run, suite):
    run(suite, "-y")
    s = Study(suite)
    st = Store(s, s.tag("alpha"))
    st.update("c2", state="RUNNING")  # the master died while c2 ran
    st.update("c3", state="PENDING")
    rc, out = run(suite, "-r", "-y")
    assert rc == 0, out
    assert set(states(suite).values()) == {"DONE"}


def test_resume_tag_filter_and_dry_run(run, suite):
    run(suite, "-y")
    s = Study(suite)
    Store(s, s.tag("beta")).update("c6", state="FAILED")
    rc, out = run(suite, "-r", "-T", "beta", "-n")
    assert rc == 0 and "c6" in out and states(suite)["c6"] == "FAILED"
    rc, out = run(suite, "-r", "-T", "alpha")
    assert "nothing to resume" in out


def test_default_mode_keeps_old_results_as_backup(run, suite):
    run(suite, "-y")
    rc, out = run(suite, "-y")
    assert rc == 0
    assert (suite / "tags" / "alpha" / "[backup1]parametricStudy" / "c1").is_dir()
    assert states(suite)["c1"] == "DONE"


def test_delete_mode_leaves_no_backup(run, suite):
    run(suite, "-y")
    rc, out = run(suite, "-d", "-y")
    assert rc == 0 and not list((suite / "tags" / "alpha").glob("[[]backup*"))


def test_delete_mode_without_yes_and_no_terminal_refuses(run, suite):
    run(suite, "-y")
    rc, out = run(suite, "-d")
    assert rc == 2 and "aborted" in out and (suite / "tags" / "alpha" / "parametricStudy" / "c1").is_dir()


def test_dry_run_changes_nothing(run, suite):
    rc, out = run(suite, "-y", "-n")
    assert rc == 0 and "Dry run" in out and "8 case(s) would be created" in out
    assert not (suite / "tags" / "alpha" / "paramDatabase").exists()


def test_append_adds_only_new_combinations_with_next_numbers(run, suite):
    run(suite, "-y")
    p = suite / "tags" / "alpha" / "system" / "paramDict"
    p.write_text(p.read_text().replace("M (1 2);", "M (1 2 3);"))
    rc, out = run(suite, "-a", "-y")
    assert rc == 0, out
    assert matrix_names(suite, "alpha") == ["c1", "c2", "c3", "c4", "c9", "c10"]
    assert (suite / "tags" / "alpha" / "parametricStudy" / "c1").is_dir(), "earlier results are kept"
    rc, out = run(suite, "-a", "-y")
    assert "nothing to append" in out


def test_append_warns_about_gaps_and_names_the_fix(run, suite):
    run(suite, "-y")
    run(suite, "-D", "c2", "c3", "-y")
    p = suite / "tags" / "alpha" / "system" / "paramDict"
    p.write_text(p.read_text().replace("M (1 2);", "M (1 2 3);"))
    rc, out = run(suite, "-a", "-y")
    assert rc == 0
    assert "gaps before appending: missing 2-3" in out and "--close-gaps" in out
    assert "c9" in matrix_names(suite, "alpha")


def test_strict_numbering_stops_append_on_a_gap(run, tmp_path):
    root = make_suite(tmp_path / "s", extra_main="strictNumbering true;")
    run(root, "-y")
    run(root, "-D", "c2", "-y")
    p = root / "tags" / "alpha" / "system" / "paramDict"
    p.write_text(p.read_text().replace("M (1 2);", "M (1 2 3);"))
    rc, out = run(root, "-a", "-y")
    assert rc == 2 and "strictNumbering" in out and "--close-gaps" in out


def test_check_reports_gap_and_exits_ok(run, suite):
    run(suite, "-y")
    run(suite, "-D", "c1", "-y")
    rc, out = run(suite, "-k")
    assert rc == 0 and "gaps" in out and "missing 1" in out and "--close-gaps" in out


def test_close_gaps_dry_then_real(run, suite):
    run(suite, "-y")
    run(suite, "-D", "c2", "c3", "-y")
    rc, out = run(suite, "--close-gaps", "-n")
    assert rc == 0 and "c4" in out and states(suite).get("c4") == "DONE"
    rc, out = run(suite, "--close-gaps", "-y")
    assert rc == 0, out
    assert sorted(states(suite), key=lambda c: int(c[1:])) == [f"c{i}" for i in range(1, 7)]
    assert (suite / "tags" / "beta" / "parametricStudy" / "c6" / "1" / "result").is_file()
    rc, out = run(suite, "--close-gaps", "-y")
    assert "already continuous" in out
    rc, out = run(suite, "-l")
    assert "gaps" not in out and "next case number  7" in out


def test_close_gaps_keeps_the_timing_history_consistent(run, suite):
    run(suite, "-y")
    run(suite, "-D", "c1", "-y")
    run(suite, "--close-gaps", "-y")
    with open(suite / "paramTimings" / "observations.csv") as fh:
        cases = {r["case"] for r in csv.DictReader(fh)}
    assert {"c1", "c7"} <= cases and "c8" not in cases  # the history follows the renumbering (c8 became c7)


def test_renumber_tags_from_a_start(run, suite):
    run(suite, "-y")
    rc, out = run(suite, "--renumber-tags", "beta", "-S", "20", "-y")
    assert rc == 0, out
    assert matrix_names(suite, "beta") == ["c20", "c21", "c22", "c23"]
    assert (suite / "tags" / "beta" / "parametricStudy" / "c20").is_dir()


def test_renumber_refuses_to_collide_with_another_tag(run, suite):
    run(suite, "-y")
    rc, out = run(suite, "--renumber-tags", "beta", "-S", "1", "-y")
    assert rc == 0 and "nothing to renumber" in out
    assert set(matrix_names(suite, "beta")).isdisjoint(set(matrix_names(suite, "alpha")))


def test_delete_tag_results_keep_tag_configured(run, suite):
    run(suite, "-y")
    rc, out = run(suite, "-t", "beta", "-y")
    assert rc == 0 and matrix_names(suite, "beta") == []
    assert "beta" in Study(suite).tag_names


def test_delete_tag_unlist_and_purge(run, suite):
    run(suite, "-y")
    (suite / "system" / "tagNodes.conf").write_text("all\nall\n")
    rc, out = run(suite, "-t", "beta", "--unlist", "-y")
    assert rc == 0 and Study(suite).tag_names == ["alpha"]
    assert (suite / "tags" / "beta").is_dir()
    assert (suite / "system" / "tagNodes.conf").read_text().split() == ["all"]


def test_purge_removes_the_tag_folder(run, tmp_path):
    root = make_suite(tmp_path / "s", tags=("a", "b", "c"))
    run(root, "-y")
    rc, out = run(root, "-t", "b", "--purge", "-y")
    assert rc == 0 and not (root / "tags" / "b").exists() and Study(root).tag_names == ["a", "c"]


def test_delete_tags_asks_and_refuses_without_terminal(run, suite):
    run(suite, "-y")
    rc, out = run(suite, "-t", "beta")
    assert rc == 2 and "no terminal" in out and len(matrix_names(suite, "beta")) == 4


def test_unknown_tag_gets_a_suggestion(run, suite):
    rc, out = run(suite, "-t", "alpa", "-y")
    assert rc == 2 and "did you mean 'alpha'" in out
    rc, out = run(suite, "-r", "-T", "gamma")
    assert rc == 2 and "unknown tag" in out


def test_delete_cases_and_unknown_case(run, suite):
    run(suite, "-y")
    rc, out = run(suite, "-D", "c2", "beta/c6", "-y")
    assert rc == 0 and "c2" not in states(suite) and "c6" not in states(suite)
    assert not (suite / "tags" / "alpha" / "parametricStudy" / "c2").exists()
    rc, out = run(suite, "-D", "c99", "-y")
    assert rc == 2 and "not found" in out
    rc, out = run(suite, "-D", "c11", "-y")
    assert rc == 2


def test_rerun_named_cases(run, suite):
    run(suite, "-y")
    marker = suite / "tags" / "alpha" / "parametricStudy" / "c1" / "marker"
    marker.write_text("old")
    rc, out = run(suite, "-R", "c1", "-y")
    assert rc == 0 and not marker.exists() and states(suite)["c1"] == "DONE"


def test_status_metadata_history_case_views(run, suite):
    run(suite, "-y")
    rc, out = run(suite, "-l")
    assert rc == 0 and "alpha" in out and "next case number  9" in out
    rc, out = run(suite, "-l", "-v")
    assert "M=1 T=2" in out
    rc, out = run(suite, "-m")
    assert "comment-alpha" in out and "runtag-beta" in out
    rc, out = run(suite, "-H")
    assert "result: 8 done" in out and "-y" in out
    rc, out = run(suite, "-c", "c3")
    assert "DONE" in out and "solver iteration" in out
    rc, out = run(suite, "-c", "c33")
    assert rc == 2


def test_clean_keeps_model_unless_asked(run, suite):
    run(suite, "-y")
    rc, out = run(suite, "-x", "-y")
    assert rc == 0 and not (suite / "tags" / "alpha" / "parametricStudy").exists()
    assert (suite / "paramTimings" / "observations.csv").is_file()
    rc, out = run(suite, "-x", "--model", "-y")
    assert not (suite / "paramTimings").exists()


def test_cross_tag_duplicates_need_confirmation(run, suite):
    rc, out = run(suite)
    assert rc == 2 and "need a decision and there is no terminal" in out
    assert not (suite / "tags" / "alpha" / "paramDatabase").exists(), "nothing may start before the abort"


def test_configuration_error_stops_before_starting(run, tmp_path):
    root = make_suite(tmp_path / "s", tags=("a",))
    (root / "tags" / "a" / "calculationScript").write_text("M 1;\n")
    rc, out = run(root, "-y")
    assert rc == 2 and "parameter 'T' not in calculationScript" in out
    assert not (root / "tags" / "a" / "paramDatabase").exists()


def test_geo_parameters_change_the_geo_file(run, tmp_path):
    root = make_suite(tmp_path / "s", tags=("a",), m="1", t="1")
    pd = root / "tags" / "a" / "system" / "paramDict"
    pd.write_text(
        pd.read_text()
        .replace("parameters (M T);", "parameters (M Nx);\ngeoParameters (Nx);")
        .replace("T (1);", "Nx (50 75);")
    )
    rc, out = run(root, "-y")
    assert rc == 0, out
    geo = (root / "tags" / "a" / "parametricStudy" / "c2" / "Mesh" / "x.geo").read_text()
    assert "Nx = 75;" in geo
    assert "Nx = 10;" in (root / "tags" / "a" / "Mesh" / "x.geo").read_text()


def test_excel_report_content(run, suite):
    run(suite, "-y")
    from openpyxl import load_workbook

    wb = load_workbook(suite / "parametricStudy.xlsx")
    assert {"Summary", "Cases", "alpha", "beta", "Timings", "Nodes"} <= set(wb.sheetnames)
    ws = wb["Cases"]
    assert ws.freeze_panes == "A2" and ws.auto_filter.ref
    assert ws.max_row == 9
    assert ws["A1"].fill.fgColor.rgb.endswith("1F4E78")
    rc, out = run(suite, "--excel", suite / "out" / "r.xlsx")
    assert rc == 0 and (suite / "out" / "r.xlsx").is_file()


def test_model_learns_and_next_run_uses_history(run, tmp_path):
    root = make_suite(tmp_path / "s", tags=("a",), m="1 2 3 4 5 6", t="1 2", extra_main="minSamples 3;")
    run(root, "-y")
    rc, out = run(root, "--show-timings")
    assert rc == 0 and "local" in out and "Case cost per tag" in out
    rc, out = run(root, "-P", "-d")
    assert rc == 0 and "Plan" in out and "predicted lead time" in out
    rc, out = run(root, "-d", "-y")
    assert "scheduler:" in out
    assert Study(root).tag_names == ["a"]


def test_plan_starts_nothing_and_shows_numbers_of_the_mode(run, suite):
    rc, out = run(suite, "-P")
    assert rc == 0 and "Plan" in out and "c1" in out and "c8" in out
    assert not (suite / "tags" / "alpha" / "paramDatabase").exists()
    run(suite, "-y")
    rc, out = run(suite, "-P")
    assert "nothing to plan: every case is DONE" in out
    rc, out = run(suite, "-P", "-d")
    assert "Plan" in out and "c8" in out


def test_second_instance_is_refused(run, suite):
    from parametricStudy.util import file_lock

    with file_lock(suite / "parametricSuite" / "study.lock") as got:
        assert got
        rc, out = run(suite, "-y")
    assert rc == 2 and "another run or edit is using this study" in out


def test_matrix_helper_matches_store(suite, run):
    run(suite, "-y")
    s = Study(suite)
    assert dict(Store(s, s.tag("alpha")).matrix())["c4"] == ["2", "2"]


def _env_dump_solver(root, tag="a"):
    f = root / "tags" / tag / "Allrun"
    f.write_text(
        '#!/bin/bash\ncd "$(dirname "$0")"\nenv | grep -E "^(NP|OMP_NUM_THREADS|OPENBLAS_NUM_THREADS|OMPI_MCA_hwloc_base_binding_policy|I_MPI_PIN)=" > env.txt\nmkdir -p 1\n'
    )
    f.chmod(0o755)


def test_case_gets_one_thread_per_rank_and_no_mpi_pinning(run, tmp_path):
    """Open MPI pins every job to cores 0,1,..: concurrent cases would share cores (8 cases at 12 % each)."""
    root = make_suite(tmp_path / "s", tags=("a",), m="1", t="1", procs=1)
    _env_dump_solver(root)
    assert run(root, "-y")[0] == 0
    got = dict(ln.split("=", 1) for ln in (root / "tags/a/parametricStudy/c1/env.txt").read_text().split())
    assert got["NP"] == "1" and got["OMP_NUM_THREADS"] == "1" and got["OPENBLAS_NUM_THREADS"] == "1"
    assert got["OMPI_MCA_hwloc_base_binding_policy"] == "none" and got["I_MPI_PIN"] == "off"


def test_threads_and_binding_can_be_changed_or_left_alone(run, tmp_path):
    root = make_suite(
        tmp_path / "s", tags=("a",), m="1", t="1", extra_main="ompNumThreads 4;\nmpiBinding core;\n"
    )
    _env_dump_solver(root)
    assert run(root, "-y")[0] == 0
    text = (root / "tags/a/parametricStudy/c1/env.txt").read_text()
    assert "OMP_NUM_THREADS=4" in text and "binding_policy=core" in text
    root2 = make_suite(tmp_path / "s2", tags=("a",), m="1", t="1", extra_main="mpiBinding keep;\n")
    _env_dump_solver(root2)
    assert run(root2, "-y")[0] == 0
    assert "binding_policy" not in (root2 / "tags/a/parametricStudy/c1/env.txt").read_text()


def _hold_lock(suite, seconds):
    """Hold the study lock in a thread for ``seconds`` and return the thread (started once the lock is held)."""
    import threading
    import time

    from parametricStudy.util import file_lock

    held = threading.Event()

    def work():
        with file_lock(suite / "parametricSuite" / "study.lock") as got:
            assert got
            held.set()
            time.sleep(seconds)

    th = threading.Thread(target=work)
    th.start()
    assert held.wait(10)
    return th


def test_wait_retries_until_the_study_is_free_and_then_runs(run, suite):
    th = _hold_lock(suite, 1.5)
    rc, out = run(suite, "--wait", "0.3", "-y")
    th.join()
    assert rc == 0, out
    assert "trying again every 0.3 s" in out and "the study is free after" in out, out
    assert "[FAIL]" not in out, out
    assert all(v == "DONE" for v in states(suite).values()), states(suite)


def test_lockwait_in_paramdict_is_the_default_and_wait_zero_stops(run, suite):
    pd = suite / "system" / "paramDict"
    pd.write_text(pd.read_text() + "\nlockWait 0.3;\n")
    th = _hold_lock(suite, 1.2)
    rc, out = run(suite, "-y")
    th.join()
    assert rc == 0 and "the study is free after" in out, out
    th = _hold_lock(suite, 1.2)
    rc, out = run(suite, "--wait", "0", "-y")
    th.join()
    assert rc == 2 and "another run or edit is using this study" in out and "--wait" in out, out


def test_wait_without_a_value_is_a_minute(run, suite):
    from parametricStudy.cli import build_parser

    assert build_parser().parse_args(["--wait"]).wait == 60.0
    assert build_parser().parse_args(["--wait", "5"]).wait == 5.0
