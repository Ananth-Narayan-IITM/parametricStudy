"""@file test_ported.py
@brief The features of the bash engine that were first left out: storeAllTime, continueFromPrevious and
coreScreening, on a local node and in the container runtime (fake docker)."""

import os
import stat
from pathlib import Path

import pytest
from conftest import make_suite
from helpers import states

from parametricStudy.commands_model import analyse_screening
from parametricStudy.config import Study
from parametricStudy.util import read_csv


def write_allrun(root: Path, body: str, tag: str | None = None) -> None:
    f = (root / "tags" / tag / "Allrun") if tag else (root / "Allrun")
    f.write_text('#!/bin/bash\ncd "$(dirname "$0")"\n' + body)
    f.chmod(0o755)


def fake_tool(tmp_path: Path, name: str, body: str) -> Path:
    d = tmp_path / "tools"
    d.mkdir(exist_ok=True)
    f = d / name
    f.write_text("#!/bin/bash\n" + body)
    f.chmod(f.stat().st_mode | stat.S_IEXEC)
    return d


# ---------------------------------------------------------------- storeAllTime
PARALLEL_CASE = "mkdir -p processor0/0.5 processor0/1 1; echo r > 1/result\n"


def test_store_all_time_reconstructs_every_time(run, tmp_path, monkeypatch):
    d = fake_tool(
        tmp_path, "reconstructPar", 'echo "args: $@" > reconstruct.called; mkdir -p 0.5; echo all > 0.5/all\n'
    )
    monkeypatch.setenv("PATH", f"{d}:{os.environ['PATH']}")
    root = make_suite(tmp_path / "s", tags=("a",), m="1", t="1", extra_main="storeAllTime yes;")
    write_allrun(root, PARALLEL_CASE, "a")
    rc, out = run(root, "-y")
    assert rc == 0, out
    case = root / "tags/a/parametricStudy/c1"
    assert "-time 0: -noZero -newTimes" in (case / "reconstruct.called").read_text()
    assert (case / "0.5" / "all").is_file()
    assert "storeAllTime: reconstructing" in (case / "log.Allrun.full").read_text()
    assert not list(case.glob("processor*")), "the processor folders stay on the node"


def test_store_all_time_off_does_not_call_reconstruct(run, tmp_path, monkeypatch):
    d = fake_tool(tmp_path, "reconstructPar", "touch reconstruct.called\n")
    monkeypatch.setenv("PATH", f"{d}:{os.environ['PATH']}")
    root = make_suite(tmp_path / "s", tags=("a",), m="1", t="1")
    write_allrun(root, PARALLEL_CASE, "a")
    assert run(root, "-y")[0] == 0
    assert not (root / "tags/a/parametricStudy/c1/reconstruct.called").exists()


def test_a_failing_reconstruct_does_not_fail_the_case(run, tmp_path, monkeypatch):
    d = fake_tool(tmp_path, "reconstructPar", "echo broken >&2; exit 3\n")
    monkeypatch.setenv("PATH", f"{d}:{os.environ['PATH']}")
    root = make_suite(tmp_path / "s", tags=("a",), m="1", t="1", extra_main="storeAllTime true;")
    write_allrun(root, PARALLEL_CASE, "a")
    rc, out = run(root, "-y")
    assert rc == 0 and states(root) == {"c1": "DONE"}
    assert "reconstructPar failed" in (root / "tags/a/parametricLogs/c1.log").read_text()


def test_serial_case_without_processor_folders_is_left_alone(run, tmp_path, monkeypatch):
    d = fake_tool(tmp_path, "reconstructPar", "touch reconstruct.called\n")
    monkeypatch.setenv("PATH", f"{d}:{os.environ['PATH']}")
    root = make_suite(tmp_path / "s", tags=("a",), m="1", t="1", extra_main="storeAllTime yes;")
    write_allrun(root, "mkdir -p 1; echo r > 1/result\n", "a")
    assert run(root, "-y")[0] == 0
    assert not (root / "tags/a/parametricStudy/c1/reconstruct.called").exists()


def test_check_no_longer_warns_about_store_all_time(tmp_path):
    root = make_suite(tmp_path / "s", tags=("a",), extra_main="storeAllTime yes;")
    assert not [i for i in Study(root).check() if "storeAllTime" in i.message]


# -------------------------------------------------------- continueFromPrevious
CHAIN_SOLVER = """\
# the mesh is made once; every later case must find it (it is kept along the chain)
if [ -d constant/polyMesh ]; then echo mesh-kept >> mesh.log; else mkdir -p constant/polyMesh; echo pts > constant/polyMesh/points; fi
[ -d 0.orig ] && rm -rf 0 && cp -r 0.orig 0
n=0; [ -f 0/count ] && n=$(cat 0/count)
[ -d 0/uniform ] && echo uniform-present >> uniform.log
M=$(grep -E '^M[[:space:]]' calculationScript | awk '{print $2}' | tr -d ';')
[ "$M" = 99 ] && { echo "fake solver failure" >&2; exit 1; }
mkdir -p 10/uniform; echo $((n + 1)) > 10/count; echo "M=$M" > 10/result
if [ -n "${PS_CHAIN:-}" ]; then :; fi   # the case script knows about continuations (-k insists on it)
"""


def chain_study(tmp_path, m="1 2 3 4", extra="continueFromPrevious true;"):
    root = make_suite(tmp_path / "s", tags=("a",), m=m, t="1", extra_main=extra)
    # a plain study: the tag folder is the study root
    return root


def plain_chain(tmp_path, sets="((1)(2)(3)(4))", extra=""):
    root = make_suite(tmp_path / "p", tags=("a",), m="1", t="1")
    return root, sets, extra


def make_plain(tmp_path, m_values, extra_main="continueFromPrevious true;"):
    """A plain (untagged) study with sets, so values may repeat."""
    import textwrap

    root = tmp_path / "plain"
    (root / "system").mkdir(parents=True)
    rows = "\n".join(f"    ({v} 1)" for v in m_values)
    (root / "system" / "paramDict").write_text(
        textwrap.dedent(f"""\
        FoamFile {{ version 2.0; format ascii; class dictionary; object paramDict; }}
        solver fakeFoam;
        prefix c;
        processors 1;
        meshFile "Mesh/x.geo";
        meshOut "Mesh/x.msh";
        parameters (M T);
        sets
        (
        {rows}
        );
        distributed false;
        logTimeZone UTC;
        pollInterval 0.2;
        smokeCases 0;
        {extra_main}
        """)
    )
    (root / "calculationScript").write_text(
        "FoamFile { version 2.0; object calculationScript; }\nM 1;\nT 1;\n"
    )
    for sub in ("constant", "0", "0.orig", "Mesh"):
        (root / sub).mkdir()
    (root / "0.orig" / "start").write_text("x")
    (root / "Mesh" / "x.geo").write_text("Nx = 10;\n")
    write_allrun(root, CHAIN_SOLVER)
    return root


def test_chain_runs_one_case_at_a_time_each_from_the_previous_result(run, tmp_path):
    root = make_plain(tmp_path, [1, 2, 3, 4])
    rc, out = run(root, "-y")
    assert rc == 0, out
    assert states(root) == {f"c{i}": "DONE" for i in range(1, 5)}
    for i in range(1, 5):
        assert (root / f"parametricStudy/c{i}/10/count").read_text().strip() == str(i), f"case {i} continued"
    assert "continueFromPrevious: one case at a time" in out
    assert (root / "parametricStudy/c3/mesh.log").read_text().count("mesh-kept") == 1
    assert not (root / "parametricStudy/c4/uniform.log").exists(), "uniform/ is removed from the seed"


def test_chain_keeps_values_that_repeat(run, tmp_path):
    root = make_plain(tmp_path, [1, 2, 1, 2])  # a hysteresis loop revisits values
    rc, out = run(root, "-y")
    assert rc == 0, out
    assert len(states(root)) == 4
    assert (root / "parametricStudy/c4/10/count").read_text().strip() == "4"


def test_chain_never_runs_two_cases_at_once(run, tmp_path):
    root = make_plain(tmp_path, [1, 2, 3, 4])
    write_allrun(root, "echo start $(date +%s.%N) >> /dev/null\n" + CHAIN_SOLVER)
    rc, out = run(root, "-y")
    starts = [ln for ln in out.splitlines() if "START" in ln]
    assert len(starts) == 4
    # a START line of the next case may only appear after the DONE line of the previous one
    order = [ln.split()[0] for ln in out.splitlines() if ln.split()[:1] in (["START"], ["DONE"])]
    assert order == ["START", "DONE"] * 4


def test_a_failing_case_stops_the_chain_and_skips_the_rest(run, tmp_path):
    root = make_plain(tmp_path, [1, 2, 99, 4, 5])
    rc, out = run(root, "-y")
    assert rc != 0
    assert states(root) == {"c1": "DONE", "c2": "DONE", "c3": "FAILED", "c4": "SKIPPED", "c5": "SKIPPED"}
    assert "stops here" in out
    s = Study(root)
    from parametricStudy.store import Store

    assert "chain stopped" in Store(s, s.tags[0]).status("c4")["reason"]


def test_resume_continues_the_chain_from_the_failed_case(run, tmp_path):
    root = make_plain(tmp_path, [1, 2, 99, 4])
    run(root, "-y")
    (root / "system" / "paramDict").write_text(
        (root / "system" / "paramDict").read_text().replace("(99 1)", "(3 1)")
    )
    # the stored matrix keeps the value: repair it in the matrix like a user would
    mat = root / "paramDatabase" / "caseMatrix.csv"
    mat.write_text(mat.read_text().replace("99", "3"))
    rc, out = run(root, "-r", "-y")
    assert rc == 0, out
    assert states(root) == {f"c{i}": "DONE" for i in range(1, 5)}
    assert (root / "parametricStudy/c4/10/count").read_text().strip() == "4"


def test_a_case_whose_predecessor_is_not_done_is_refused(run, tmp_path):
    root = make_plain(tmp_path, [1, 2, 3])
    run(root, "-y")
    run(root, "--toggle", "F", "--case", "c1", "-W", "x")
    rc, out = run(root, "-R", "c2", "-y")
    assert rc != 0 and "c1 is FAILED" in out, out


def test_chain_is_refused_with_a_moving_geo_parameter_and_with_screening(run, tmp_path):
    root = make_suite(
        tmp_path / "t",
        tags=("a",),
        m="1 2",
        extra_main="continueFromPrevious true;",
        tag_extra="geoParameters (M);",
    )
    rc, out = run(root, "-k")
    assert rc == 1 and "geoParameters that change (M)" in out, out
    still = make_suite(tmp_path / "t2", tags=("a", "b"), extra_main="continueFromPrevious true;")
    assert "geoParameters that change" not in run(still, "-k")[1], (
        "tags are fine; a constant geo parameter too"
    )
    plain = make_plain(
        tmp_path, [1, 2], extra_main="continueFromPrevious true;\ncoreScreening true;\ncoreList (1 2);"
    )
    rc, out = run(plain, "-k")
    assert rc == 1 and "cannot be combined with coreScreening" in out
    geo = make_plain(tmp_path / "g", [1, 2], extra_main="continueFromPrevious true;\ngeoParameters (M);")
    rc, out = run(geo, "-k")
    assert rc == 1 and "geoParameters" in out


def test_chain_with_no_written_time_explains(run, tmp_path):
    root = make_plain(tmp_path, [1, 2])
    write_allrun(root, 'if [ -n "${PS_CHAIN:-}" ]; then :; fi\nmkdir -p 0.orig; echo ok > result.txt\n')
    rc, out = run(root, "-y")
    assert rc != 0 and "no written time to continue from" in out


# ------------------------------------------------------------- coreScreening
SCALING = (
    'NPV=${NP:-1}; echo "NP=$NPV" > np.txt; grep numberOfSubdomains system/decomposeParDict > dec.txt 2>/dev/null\n'
    "sleep $(awk -v p=$NPV 'BEGIN{printf \"%.2f\", 1.6/p + 0.2}')\nmkdir -p 1; echo r > 1/result\n"
)


def screening_study(tmp_path, cores="(1 2 4)", extra=""):
    root = make_plain(
        tmp_path, [1], extra_main=f"coreScreening true;\ncoreList {cores};\ncoreEffMin 0.5;\n{extra}"
    )
    write_allrun(root, SCALING)
    (root / "system" / "decomposeParDict").write_text("numberOfSubdomains 1;\nmethod scotch;\n")
    return root


def test_core_screening_times_each_count_and_recommends(run, tmp_path):
    root = screening_study(tmp_path)
    rc, out = run(root, "-y")
    assert rc == 0, out
    assert "Core scaling summary" in out and "recommended production core" in out
    rows = read_csv(root / "coreScalingLogs" / "coreScaling.csv")
    assert [r["cores"] for r in rows] == ["1", "2", "4"]
    assert float(rows[0]["seconds"]) > float(rows[2]["seconds"]), "more ranks: shorter time"
    assert (root / "coreScalingLogs" / "coreScaling.dat").read_text().split()[0] == "1"
    assert states(root) == {} or all(v == "PENDING" for v in states(root).values()), "no case was created"
    assert not list((root / "parametricStudy").glob("*")), "no result folder"
    assert not (root / "parametricSuite" / "screening").exists(), "scratch results are removed"


def test_screening_passes_the_rank_count_to_the_case(run, tmp_path):
    root = screening_study(tmp_path, cores="(1 3)")
    out_dir = tmp_path / "seen"
    out_dir.mkdir()
    keep = root / "Allrun"
    keep.write_text(keep.read_text() + f"cat np.txt dec.txt > {out_dir}/seen_$NP.txt\n")
    rc, out = run(root, "-y")
    assert rc == 0, out
    seen = (out_dir / "seen_3.txt").read_text()
    assert "NP=3" in seen and "numberOfSubdomains 3" in seen
    assert "numberOfSubdomains 1;" in (out_dir / "seen_1.txt").read_text()
    assert "numberOfSubdomains 1;" in (root / "system" / "decomposeParDict").read_text(), (
        "the base case is untouched"
    )


def test_core_screening_option_without_the_key(run, tmp_path):
    root = make_plain(tmp_path, [1], extra_main="coreList (1 2);\ncoreEffMin 0.5;")
    write_allrun(root, SCALING)
    rc, out = run(root, "--core-screening", "-y")
    assert rc == 0 and "Core scaling summary" in out


def test_core_screening_dry_run_runs_nothing(run, tmp_path):
    root = screening_study(tmp_path)
    rc, out = run(root, "-n")
    assert rc == 0 and "1 2 4 rank" in out and not (root / "coreScalingLogs").exists()


def test_core_list_must_start_with_one_and_fit_the_node(run, tmp_path):
    bad = screening_study(tmp_path / "a", cores="(2 4)")
    rc, out = run(bad, "-k")
    assert rc == 1 and "must start with 1" in out or "not valid" in out
    empty = make_plain(tmp_path / "b", [1], extra_main="coreScreening true;")
    rc, out = run(empty, "-k")
    assert rc == 1 and "coreList is empty" in out
    big = screening_study(tmp_path / "c", cores="(1 9999)")
    rc, out = run(big, "-y")
    assert rc != 0 and "allows" in out


def test_a_failing_screening_run_is_reported(run, tmp_path):
    root = screening_study(tmp_path, cores="(1 2)")
    write_allrun(root, 'NPV=${NP:-1}; [ "$NPV" = 2 ] && { echo boom >&2; exit 1; }\nmkdir -p 1\n')
    rc, out = run(root, "-y")
    assert rc != 0 and "run with 2 core(s) failed" in out


def test_analysis_numbers():
    res = analyse_screening([(1, 100.0), (2, 55.0), (4, 40.0), (8, 39.0)], eff_min=0.6)
    rows = {p: (sp, ef, g) for p, _, sp, ef, g in res["rows"]}
    assert round(rows[2][0], 2) == 1.82 and round(rows[2][1], 2) == 0.91 and rows[2][2]
    assert (
        rows[4][2] is True and rows[8][2] is False
    )  # 100/40/4 = 0.625 is good at 0.6; 100/39/8 = 0.32 is not
    assert res["fastest"] == 8


def test_analysis_recommends_the_fewest_ranks_within_five_percent_of_the_fastest():
    res = analyse_screening([(1, 100.0), (2, 52.0), (4, 30.0), (8, 29.5)], eff_min=0.9)
    assert res["recommended"] == 4 and res["fastest"] == 8 and res["highest_acceptable"] == 2


# ------------------------------------------------------------- container runtime
def test_screening_and_store_all_time_in_the_container_runtime(run, tmp_path, monkeypatch):
    from test_containers import Env

    e = Env(tmp_path, monkeypatch)
    e.cores = 8
    d = fake_tool(tmp_path, "reconstructPar", "touch reconstruct.called\n")
    monkeypatch.setenv("PATH", f"{d}:{os.environ['PATH']}")
    root = e.study(m="1", extra="storeAllTime yes;\n")
    write_allrun(root, PARALLEL_CASE, "a")
    rc, out = run(root, "-y")
    assert rc == 0, out
    assert (root / "tags/a/parametricStudy/c1/reconstruct.called").exists()
    root2 = e.study("scr", m="1", extra="coreScreening true;\ncoreList (1 2);\ncoreEffMin 0.5;\n")
    write_allrun(root2, SCALING, "a")
    rc, out = run(root2, "-y")
    assert rc == 0 and "Core scaling summary" in out, out[-800:]
    assert e.built == 1, "the screening prepared the container exactly once"


@pytest.mark.parametrize("key", ["coreScreening", "continueFromPrevious", "storeAllTime"])
def test_keys_are_known_to_the_checker(tmp_path, key):
    root = make_suite(tmp_path / "s", tags=("a",), extra_main=f"{key} false;")
    assert not [i for i in Study(root).check() if "unknown entry" in i.message and key in i.message]


def test_calibration_leaves_no_trace_in_the_study(run, tmp_path):
    """Regression: calibration jobs must be archived in the scratch folder, never in the tag's results."""
    root = make_suite(tmp_path / "s", tags=("a",), m="1 2", t="1")
    assert run(root, "-y")[0] == 0
    before = sorted(p.name for p in (root / "tags/a/parametricStudy").iterdir())
    table = (root / "tags/a/paramDatabase/paramTable.csv").read_text()
    rc, out = run(root, "-C", "c1", "--repeat", "1")
    assert rc == 0, out
    assert sorted(p.name for p in (root / "tags/a/parametricStudy").iterdir()) == before
    assert (root / "tags/a/paramDatabase/paramTable.csv").read_text() == table
    assert not list((root / "tags/a/parametricStatus").glob("__*"))


# ---------------------------------------------------- calibration without any case
def test_calibrate_default_works_in_a_study_without_cases(run, tmp_path):
    """-C --default loads the nodes with the built-in benchmark: no case of the study has to exist."""
    root = make_suite(tmp_path / "s", tags=("a",), m="1 2", t="1", nodes="local local 0 4 auto\n")
    assert not (root / "tags/a/parametricStudy").exists()
    rc, out = run(root, "-C", "--repeat", "1", "--default", "--bench-seconds", "1")
    assert rc == 0, out
    assert "builtin benchmark" in out and "Node speed" in out
    d = Path(os.environ["PARAMETRIC_MODEL_DIR"])
    assert "local" in (d / "nodeSpeed.csv").read_text()
    assert not (root / "parametricSuite" / "benchStudy").exists(), "the scratch study is removed"
    assert not (root / "parametricSuite" / "calibration").exists()
    assert not list((root / "tags/a").glob("parametricStudy/*")), "no case folder was created in the study"
    assert states(root) == {} or all(v == "PENDING" for v in states(root).values())


def test_calibrate_without_default_and_without_cases_uses_the_builtin_benchmark(run, tmp_path):
    root = make_suite(tmp_path / "s", tags=("a",), m="1", t="1", nodes="local local 0 4 auto\n")
    rc, out = run(root, "-C", "--repeat", "1", "--bench-seconds", "1")
    assert rc == 0 and "builtin benchmark" in out, out


def test_calibrate_default_ignores_the_study_cases_even_when_they_exist(run, tmp_path):
    root = make_suite(tmp_path / "s", tags=("a",), m="1", t="1", nodes="local local 0 4 auto\n")
    assert run(root, "-y")[0] == 0
    rc, out = run(root, "-C", "--repeat", "1", "--default", "--bench-seconds", "1")
    assert rc == 0 and "builtin benchmark" in out, out
    assert states(root) == {"c1": "DONE"}


def test_calibrate_dry_run_names_the_builtin_benchmark_and_leaves_nothing(run, tmp_path):
    root = make_suite(tmp_path / "s", tags=("a",), m="1", t="1", nodes="local local 0 4 auto\n")
    rc, out = run(root, "-C", "--default", "-n")
    assert rc == 0 and "builtin benchmark" in out
    assert not (root / "parametricSuite" / "benchStudy").exists()


def test_calibrate_default_prepares_the_container_first(run, tmp_path, monkeypatch):
    from test_containers import Env

    e = Env(tmp_path, monkeypatch)
    e.cores = 4
    root = e.study(m="1")
    rc, out = run(root, "-C", "--repeat", "1", "--default", "--bench-seconds", "1")
    assert rc == 0, out[-1500:]
    assert e.built == 1, "the container was compiled once for the benchmark"


# ------------------------------------------------ slowdown against busy cores, load log, old option names
def test_slowdown_depends_on_busy_cores_not_on_the_number_of_cases(tmp_path):
    from parametricStudy.model import Model
    from parametricStudy.util import write_csv

    m = Model(tmp_path / "m", tmp_path / "d")
    (tmp_path / "m").mkdir(exist_ok=True)
    write_csv(
        tmp_path / "m" / "contention.csv",
        ["node", "copies", "slowdown", "host"],
        [{"node": "n", "copies": c, "slowdown": s, "host": ""} for c, s in ((1, 1.0), (8, 1.5), (16, 2.0))],
    )
    # an 8-rank case alone: its learned cost already holds its own contention
    assert m.slowdown("n", 1, 0.0, 20, 8) == pytest.approx(1.0)
    # the same case with 8 foreign busy cores (not ours) is slowed down by the table: 2.0 / 1.5
    assert m.slowdown("n", 1, 8.0, 20, 8) == pytest.approx(2.0 / 1.5)
    # two of our 8-rank cases: the same 16 busy cores give the same factor
    assert m.slowdown("n", 2, 0.0, 20, 8) == pytest.approx(2.0 / 1.5)
    # beyond the physical cores the over-subscription adds to it
    assert m.slowdown("n", 1, 16.0, 20, 8) == pytest.approx((2.0 / 1.5) * 24 / 20)
    assert m.slowdown("other", 2, 4.0, 20, 8) == pytest.approx(1.0)


def test_calibration_axis_is_busy_cores(run, tmp_path):
    root = make_suite(tmp_path / "s", tags=("a",), m="1", t="1", nodes="local local 0 4 auto\n")
    rc, out = run(root, "-C", "--repeat", "1", "--default", "--bench-seconds", "1", "--node", "local")
    assert rc == 0 and "Slowdown against busy cores" in out, out
    d = Path(os.environ["PARAMETRIC_MODEL_DIR"])
    xs = [int(r["copies"]) for r in read_csv(d / "contention.csv") if r["node"] == "local"]
    assert xs == sorted(set(xs)) and len(xs) >= 2 and xs[0] >= 1


def test_load_of_every_node_is_logged_during_a_run(run, tmp_path):
    root = make_suite(tmp_path / "s", tags=("a",), m="1 2", t="1")
    assert run(root, "-y")[0] == 0
    rows = (
        read_csv(root / "parametricSuite" / "load.csv")
        if (root / "parametricSuite" / "load.csv").exists()
        else []
    )
    assert rows and {"time", "node", "busy", "ours", "foreign"} <= set(rows[0])


@pytest.mark.parametrize(
    "old,new",
    [("--run-info", "-m"), ("--suite-status", "-l"), ("--rerun-unfinished", "-r")],
)
def test_old_bash_option_names_work_like_the_new_ones(run, tmp_path, old, new):
    root = make_suite(tmp_path / "s", tags=("a",), m="1", t="1")
    assert run(root, "-y")[0] == 0
    a = run(root, old)
    b = run(root, new)
    assert a[0] == b[0] == 0
    assert a[1].replace(old, new) == b[1].replace(old, new)


def test_old_removed_options_explain(run, tmp_path):
    root = make_suite(tmp_path / "s", tags=("a",), m="1", t="1")
    rc, out = run(root, "--renumber")
    assert rc == 2 and "--close-gaps" in out
    rc, out = run(root, "-s", "-n")
    assert rc == 0
    rc, out = run(root, "--reset-sequence")
    assert rc == 0 and "not needed" in out


def test_rank_levels_are_one_the_powers_of_two_and_the_cap():
    from parametricStudy.commands_model import rank_levels

    assert rank_levels(0) == [] and rank_levels(1) == [1] and rank_levels(2) == [1, 2]
    assert rank_levels(3) == [1, 2, 3] and rank_levels(8) == [1, 2, 4, 8]
    assert rank_levels(18) == [1, 2, 4, 8, 16, 18] and rank_levels(20) == [1, 2, 4, 8, 16, 20]


def test_calibration_grid_fills_the_safe_cores_with_powers_of_two():
    from parametricStudy.commands_model import calibration_grid

    g = calibration_grid(18)
    assert g[0] == (1, 1), "the first run is always one rank alone"
    assert all(p * k <= 18 for p, k in g)
    assert {(1, 1), (1, 2), (1, 4), (1, 8), (1, 16), (1, 18), (2, 1), (2, 9), (4, 4), (8, 2), (16, 1)} <= set(
        g
    )
    assert (3, 1) not in g and (1, 3) not in g, "only powers of two (and the cap)"
    assert len(g) == len(set(g)) and len(g) <= 20
    # sorted by the cores they fill, so a stopped calibration has measured the cheap end first
    assert [p * k for p, k in g] == sorted(p * k for p, k in g)
    assert calibration_grid(1) == [(1, 1)] and calibration_grid(0) == []
    # a case with fixed ranks only varies the copies
    assert calibration_grid(18, ranks=4) == [(4, 1), (4, 2), (4, 4)]
    assert calibration_grid(3, ranks=4) == []


def test_builtin_benchmark_is_about_two_minutes_by_default_and_scales(tmp_path):
    from parametricStudy.commands_model import BENCH_SECONDS, make_bench_study

    root = make_suite(tmp_path / "s", tags=("a",), m="1", t="1")
    assert BENCH_SECONDS >= 120
    st = make_bench_study(Study(root))
    assert "WORK 1300;" in (st.root / "calculationScript").read_text()
    st = make_bench_study(Study(root), 60.0)
    assert "WORK 650;" in (st.root / "calculationScript").read_text()


def test_dry_run_tells_how_long_the_calibration_takes(run, tmp_path):
    root = make_suite(tmp_path / "s", tags=("a",), m="1", t="1")
    rc, out = run(root, "-C", "--default", "-n")
    assert rc == 0 and "at least" in out and "min" in out


def test_bench_seconds_needs_calibration(run, tmp_path):
    root = make_suite(tmp_path / "s", tags=("a",), m="1", t="1")
    rc, out = run(root, "--bench-seconds", "5", "-l")
    assert rc == 2 and "--bench-seconds" in out


# ---------------------------------------- chain: what the case script is told, and the container runtime
ENV_SOLVER = (
    CHAIN_SOLVER
    + 'echo "chain=${PS_CHAIN:-0} from=${PS_CHAIN_FROM:-none}" >> chain.env\n'
    + "if [ -d .chain ]; then echo chain-folder-left >> chain.env; fi\n"
)


def test_the_case_script_is_told_that_it_continues_and_from_which_case(run, tmp_path):
    root = make_plain(tmp_path, [1, 2, 3])
    write_allrun(root, ENV_SOLVER)
    rc, out = run(root, "-y")
    assert rc == 0, out
    got = [(root / f"parametricStudy/c{i}/chain.env").read_text().strip() for i in (1, 2, 3)]
    assert got == ["chain=0 from=none", "chain=1 from=c1", "chain=1 from=c2"], got


def test_the_chain_works_in_the_container_runtime(run, tmp_path, monkeypatch):
    from test_containers import Env

    e = Env(tmp_path, monkeypatch)
    extra = (
        f"continueFromPrevious true;\nworkerRuntime container;\ncontainerImage x:1;\ncontainerSource {e.src};\n"
        f"containerMount {e.src};\ncontainerAllmake never;\n"
    )
    root = make_plain(tmp_path, [1, 2, 3], extra_main=extra)
    pd = root / "system" / "paramDict"
    pd.write_text(pd.read_text().replace("distributed false;", "distributed true;"))
    (root / "system" / "nodes.conf").write_text(f"n1 local 1 4 {e.src}/.wchain\n")
    write_allrun(root, ENV_SOLVER)
    rc, out = run(root, "-y")
    assert rc == 0, out
    assert states(root) == {"c1": "DONE", "c2": "DONE", "c3": "DONE"}
    got = [(root / f"parametricStudy/c{i}/chain.env").read_text().strip() for i in (1, 2, 3)]
    assert got == ["chain=0 from=none", "chain=1 from=c1", "chain=1 from=c2"], got
    assert [(root / f"parametricStudy/c{i}/10/count").read_text().strip() for i in (1, 2, 3)] == [
        "1",
        "2",
        "3",
    ]


@pytest.mark.parametrize("mode", ["true", "first"])
def test_a_chain_script_that_ignores_ps_chain_is_an_error_and_nothing_starts(run, tmp_path, mode):
    root = make_plain(tmp_path, [1, 2], extra_main=f"continueFromPrevious {mode};")
    (root / "AllrunSimple").write_text("#!/bin/bash\nblockMesh\nsetExprFields\nrenumberMesh -overwrite\n")
    (root / "Allrun").write_text('#!/bin/bash\ncd "$(dirname "$0")"; exec ./AllrunSimple\n')
    rc, out = run(root, "-k")
    assert rc == 1 and "never looks at PS_CHAIN" in out, out
    assert f"continueFromPrevious {mode}" in out and "blockMesh" in out and "setExprFields" in out, out
    assert "testCase/container/tags/lidFan/AllrunSimple" in out, "the user is pointed to the example"
    rc, out = run(root, "-y")
    assert rc != 0 and "never looks at PS_CHAIN" in out, out
    assert not (root / "parametricStudy").exists() or not any((root / "parametricStudy").iterdir()), (
        "no case was started"
    )
    # a mention in a comment is not a guard
    (root / "AllrunSimple").write_text("#!/bin/bash\n# PS_CHAIN is explained elsewhere\nblockMesh\n")
    assert "never looks at PS_CHAIN" in run(root, "-k")[1]
    # the guard of the example is accepted
    guard = 'if [ -n "${PS_CHAIN:-}" ]; then\n    echo continuation of "$PS_CHAIN_FROM"\nelse\n    blockMesh\nfi\n'
    (root / "AllrunSimple").write_text("#!/bin/bash\n" + guard)
    assert "never looks at PS_CHAIN" not in run(root, "-k")[1]


def test_the_delivered_lidfan_script_passes_the_check():
    from pathlib import Path

    text = (
        Path(__file__).resolve().parent.parent / "testCase/container/tags/lidFan/AllrunSimple"
    ).read_text()
    assert 'if [ -n "${PS_CHAIN:-}" ]; then' in text


def test_rerunning_a_case_in_the_middle_of_a_chain_says_what_is_stale(run, tmp_path):
    root = make_plain(tmp_path, [1, 2, 3, 4])
    assert run(root, "-y")[0] == 0
    rc, out = run(root, "-R", "c2", "-y")
    assert rc == 0 and "started from the old result of c2" in out and "c3, c4" in out, out


def tag_chain_study(tmp_path, m="1 2 3"):
    """Tag a is a chain (its own paramDict says so), tag b is not; the fake solver of a fails for M = 99."""
    root = make_suite(tmp_path / "tc", tags=("a", "b"), m=m, t="1")
    pd = root / "tags" / "a" / "system" / "paramDict"
    pd.write_text(pd.read_text() + "\ncontinueFromPrevious True;\n")
    write_allrun(root, CHAIN_SOLVER, "a")
    return root


def test_a_tag_can_be_a_chain_while_the_others_run_in_parallel(run, tmp_path):
    root = tag_chain_study(tmp_path)
    rc, out = run(root, "-y")
    assert rc == 0, out
    assert states(root) == {f"c{i}": "DONE" for i in range(1, 7)}
    lines = out.splitlines()
    pos = {
        x: next(i for i, ln in enumerate(lines) if ln.strip().startswith(x))
        for x in ("START  a/c1", "DONE   a/c1", "START  a/c2", "DONE   a/c2", "START  a/c3")
    }
    assert (
        pos["START  a/c1"] < pos["DONE   a/c1"] < pos["START  a/c2"] < pos["DONE   a/c2"] < pos["START  a/c3"]
    ), pos
    first_b = min(i for i, ln in enumerate(lines) if ln.strip().startswith("START  b/"))
    assert first_b < pos["DONE   a/c2"], "tag b was not held back by the chain of tag a"
    assert [(root / f"tags/a/parametricStudy/c{i}/10/count").read_text().strip() for i in (1, 2, 3)] == [
        "1",
        "2",
        "3",
    ]
    assert "(tag a; the other tags run as usual)" in out


def test_a_failed_step_skips_only_the_rest_of_its_own_chain(run, tmp_path):
    root = tag_chain_study(tmp_path, m="1 99 3")
    pdb = root / "tags" / "b" / "system" / "paramDict"
    pdb.write_text(pdb.read_text().replace("99", "5"))  # the fake solver fails for M = 99: only tag a gets it
    rc, out = run(root, "-y")
    st = states(root)
    assert st["c1"] == "DONE" and st["c2"] == "FAILED" and st["c3"] == "SKIPPED", st
    assert {st["c4"], st["c5"], st["c6"]} == {"DONE"}, "tag b is not a chain and ran on"
    assert "the chain of a stops here" in out


# ------------------------------------------------ continueFromPrevious first: one parent, the others in parallel
FAN = "continueFromPrevious first;"
FAN_SOLVER = (
    CHAIN_SOLVER
    + (
        'echo "from=${PS_CHAIN_FROM:-none}" > 10/from\nif [ -n "${PS_CHAIN:-}" ]; then sleep 2; fi\n'  # children overlap in time
    )
)


def line_no(out: str, start: str) -> int:
    return next(i for i, ln in enumerate(out.splitlines()) if ln.strip().startswith(start))


def test_fan_out_every_case_starts_from_the_first_and_they_run_in_parallel(run, tmp_path):
    root = make_plain(tmp_path, [1, 2, 3, 4], extra_main=FAN)
    write_allrun(root, FAN_SOLVER)
    rc, out = run(root, "-y")
    assert rc == 0, out
    assert states(root) == {f"c{i}": "DONE" for i in range(1, 5)}
    arch = root / "parametricStudy"
    assert [(arch / f"c{i}/10/from").read_text().strip() for i in (1, 2, 3, 4)] == ["from=none"] + [
        "from=c1"
    ] * 3
    # a chain would give 1, 2, 3, 4: here every child continues the parent (count 1), so 2
    assert [(arch / f"c{i}/10/count").read_text().strip() for i in (1, 2, 3, 4)] == ["1", "2", "2", "2"]
    assert line_no(out, "DONE   main/c1") < min(line_no(out, f"START  main/c{i}") for i in (2, 3, 4)), (
        "the parent goes first"
    )
    assert max(line_no(out, f"START  main/c{i}") for i in (2, 3, 4)) < min(
        line_no(out, f"DONE   main/c{i}") for i in (2, 3, 4)
    ), "the children run at the same time"
    assert "continueFromPrevious first" in out
    for i in (2, 3, 4):
        assert (arch / f"c{i}/mesh.log").read_text().strip() == "mesh-kept", "the mesh of the parent is used"


def test_fan_out_a_failed_parent_skips_all_the_children(run, tmp_path):
    root = make_plain(tmp_path, [99, 2, 3], extra_main=FAN)
    write_allrun(root, FAN_SOLVER)
    rc, out = run(root, "-y")
    assert states(root) == {"c1": "FAILED", "c2": "SKIPPED", "c3": "SKIPPED"}, out
    assert "fan-out" in out and "the parent c1 is FAILED" in out


def test_fan_out_a_failed_child_does_not_stop_the_others(run, tmp_path):
    root = make_plain(tmp_path, [1, 99, 3], extra_main=FAN)
    write_allrun(root, FAN_SOLVER)
    run(root, "-y")
    assert states(root) == {"c1": "DONE", "c2": "FAILED", "c3": "DONE"}


def test_fan_out_rerun_of_a_child_follows_the_parent_and_rerun_of_the_parent_warns(run, tmp_path):
    root = make_plain(tmp_path, [1, 2, 3], extra_main=FAN)
    write_allrun(root, FAN_SOLVER)
    assert run(root, "-y")[0] == 0
    rc, out = run(root, "-R", "c2", "-y")
    assert rc == 0 and "started from the old result" not in out, out
    assert (root / "parametricStudy/c2/10/from").read_text().strip() == "from=c1"
    rc, out = run(root, "-R", "c1", "-y")
    assert "c2, c3 started from the old result of c1" in out, out


def test_continue_from_previous_rejects_an_unknown_word(run, tmp_path):
    root = make_plain(tmp_path, [1, 2], extra_main="continueFromPrevious sideways;")
    rc, out = run(root, "-k")
    assert rc == 1 and "unknown value" in out, out


# ------------------------------------------------ -m: the cases grouped by the run that ran them, and -m -e (markdown)
def two_runs(run, tmp_path):
    root = make_plain(tmp_path, [1, 2], extra_main="")
    assert run(root, "-y")[0] == 0
    pd = root / "system" / "paramDict"
    pd.write_text(pd.read_text().replace("(2 1)", "(2 1)\n(3 1)\n(4 1)\n(5 1)"))
    rc, out = run(root, "-a", "-y")
    assert rc == 0, out
    return root


def test_metadata_separates_the_runs_and_numbers_them(run, tmp_path):
    root = two_runs(run, tmp_path)
    rc, out = run(root, "-m")
    assert rc == 0, out
    rows = [ln for ln in out.split("All cases")[1].splitlines() if ln.startswith("│") and "main" in ln]
    runs = [ln.split("│")[1].strip() for ln in rows]
    assert runs == ["1", "1", "2", "2", "2"], runs
    assert "├" in out.split("All cases")[1], "a separator line between the runs"


def test_metadata_e_writes_a_markdown_file_with_one_table_per_run(run, tmp_path):
    root = two_runs(run, tmp_path)
    rc, out = run(root, "-m", "-e")
    assert rc == 0 and "parametricMetadata.md" in out, out
    md = (root / "parametricMetadata.md").read_text()
    assert "### Run 1, started" in md and "(2 case(s): 2 DONE)" in md, md
    assert "### Run 2, started" in md and "(3 case(s): 3 DONE)" in md, md
    assert md.count("| case | tag | state | parameters | listed |") == 2
    assert md.index("### Run 1") < md.index("c1 |") < md.index("### Run 2") < md.index("c5 |")
    assert not any(ln.startswith("export PATH") for ln in out.splitlines()), "-m -e is not the PATH setup"
    rc, out = run(root, "-m", "--export-file", "notes/overview.md")
    assert rc == 0 and (root / "notes" / "overview.md").is_file(), out
    assert "Run 2" in (root / "notes" / "overview.md").read_text()


def test_metadata_puts_cases_not_run_yet_last(run, tmp_path):
    root = make_plain(tmp_path, [1, 2], extra_main="")
    assert run(root, "-y")[0] == 0
    pd = root / "system" / "paramDict"
    pd.write_text(pd.read_text().replace("(2 1)", "(2 1)\n(3 1)"))
    rc, out = run(root, "-m", "-e")
    md = (root / "parametricMetadata.md").read_text()
    assert md.index("### Run 1") < md.index("### Not run yet") and "planned" in md, md
