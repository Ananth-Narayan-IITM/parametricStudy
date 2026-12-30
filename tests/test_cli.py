"""@file test_cli.py
@brief Tests of the command line: help, option rules, themes, completion."""

import json
from pathlib import Path

import pytest
from conftest import make_suite
from helpers import cli, matrix_names, states

from parametricStudy import __version__
from parametricStudy.cli import build_parser, completion_script
from parametricStudy.ui import DEFAULT_THEME, ROLES, UI, ThemeError, load_theme, validate_theme


def test_help_lists_every_group_and_the_old_options(run):
    rc, out = run("-h")
    assert rc == 0
    for word in (
        "Most used",
        "Run modes",
        "Tags and numbering",
        "Scheduling and the timing model",
        "Safety",
        "--close-gaps",
        "--append-from",
        "--stop-node",
        "--calibrate",
        "--show-timings",
        "--forget-timings",
        "--plan",
        "--theme",
        "Examples",
    ):
        assert word in out
    for short in (
        "-m,",
        "-r,",
        "-t T",
        "-l,",
        "-x,",
        "-b,",
        "-d,",
        "-a,",
        "-T T",
        "-R C",
        "-D C",
        "-X",
        "-P,",
        "-C",
        "-k,",
        "-e,",
        "-H",
        "-V,",
        "-n,",
        "-y,",
    ):
        assert short in out, short


def test_version_and_completion(run):
    rc, out = run("-V")
    assert rc == 0 and out.strip() == f"allParametric {__version__}"
    rc, out = run("--completion")
    assert "complete -o default -F _allParametric_complete allParametric" in out and "--close-gaps" in out
    assert completion_script().count("--") > 20


@pytest.mark.parametrize(
    "args,msg",
    [
        (["-x", "-m"], "two commands together"),
        (["-d", "-a"], "-d with -a"),
        (["-a", "-x"], "run mode"),
        (["-S", "3", "-x"], "-S is used only"),
        (["--unlist"], "only with -t"),
        (["--model"], "only with -x"),
        (["--repeat", "2"], "only with -C"),
        (["--default", "-m"], "--default is used with"),
        (["--node", "a", "-m"], "--node is used with"),
        (["--on-duplicate", "skip", "-m"], "--on-duplicate is used only"),
        (["--kill-running"], "only with --stop-node"),
        (["--schedule", "zigzag", "-m"], "unknown scheduler"),
        (["-X"], "-X needs case names"),
    ],
)
def test_senseless_combinations_are_rejected_with_a_reason(run, suite, args, msg):
    rc, out = run(suite, *args)
    assert rc == 2 and msg in out, out


def test_unknown_option_gives_usage_error(run, suite):
    rc, out = run(suite, "--nonsense")
    assert rc == 2


def test_scheduler_aliases(run, suite):
    run(suite, "-y")
    rc, out = run(suite, "-P", "-d", "--schedule", "longest")
    assert rc == 0 and "Plan (longestFirst)" in out
    for name in ("fifo", "shortestFirst", "area", "bestFit", "lpt"):
        assert run(suite, "-P", "-d", "--schedule", name)[0] == 0


def test_old_names_still_work_as_aliases(run, suite):
    run(suite, "-y")
    assert run(suite, "--model-show")[0] == 0
    assert run(suite, "--scheduler", "fifo", "-P", "-d")[0] == 0
    assert run(suite, "--terminate-cases", "c1")[0] == 2  # not running: clear error, not a crash


def test_study_folder_as_first_argument_or_dir(run, suite, monkeypatch, tmp_path):
    assert run(suite, "-l")[0] == 0
    assert run("--dir", suite, "-l")[0] == 0
    monkeypatch.chdir(suite)
    assert run("-l")[0] == 0
    monkeypatch.chdir(tmp_path)
    rc, out = run("-l")
    assert rc == 2 and "not found" in out


def test_theme_files_are_validated(tmp_path):
    assert validate_theme({"ok": "bold green"})["ok"] == "bold green"
    assert validate_theme({"_comment": "x"})["error"] == DEFAULT_THEME["error"]
    with pytest.raises(ThemeError, match="unknown role"):
        validate_theme({"okay": "green"})
    with pytest.raises(ThemeError, match="invalid style"):
        validate_theme({"ok": "not-a-colour-at-all"})
    with pytest.raises(ThemeError, match="JSON object"):
        validate_theme(["ok"])
    f = tmp_path / "t.json"
    f.write_text("{broken")
    with pytest.raises(ThemeError, match="not valid JSON"):
        load_theme(str(f))
    with pytest.raises(ThemeError, match="not found"):
        load_theme("nonexistent")


def test_shipped_themes_are_complete_and_valid():
    for name in ("default", "light", "colorblind", "mono"):
        t = load_theme(name)
        assert set(ROLES) <= set(t)


def test_user_theme_via_option_env_and_home(run, suite, tmp_path, monkeypatch):
    f = tmp_path / "my.json"
    f.write_text(json.dumps({"ok": "bold magenta"}))
    assert run(suite, "-l", "--theme", str(f))[0] == 0
    monkeypatch.setenv("PARAMETRICSTUDY_THEME", str(f))
    assert run(suite, "-l")[0] == 0
    monkeypatch.setenv("PARAMETRICSTUDY_THEME", "")
    home = tmp_path / "home" / ".config" / "parametricStudy"
    home.mkdir(parents=True)
    (home / "theme.json").write_text(json.dumps({"warn": "blue"}))
    assert load_theme(None)["warn"] == "blue"
    rc, out = run(suite, "-l", "--theme", "nope")
    assert rc == 2 and "theme" in out


def test_colour_is_used_when_asked_and_off_otherwise(capsys):
    ui = UI(load_theme("default"), color=True, width=80)
    ui.warn("careful")
    ui.ok("fine")
    err = capsys.readouterr()
    assert "\x1b[" in err.err and "\x1b[" in err.out
    ui2 = UI(color=False)
    ui2.warn("plain")
    assert "\x1b[" not in capsys.readouterr().err


def test_no_color_environment_variable(monkeypatch, capsys):
    monkeypatch.setenv("NO_COLOR", "1")
    ui = UI()
    ui.table("T", ["a", "status"], [["x", "DONE"]], status_col="status")
    assert "\x1b[" not in capsys.readouterr().out


def test_confirm_behaviour_without_terminal(capsys):
    ui = UI(color=False)
    assert ui.confirm("go?", assume_yes=True) is True
    assert ui.confirm("go?", assume_yes=False) is False
    assert "no terminal" in capsys.readouterr().err


def test_parser_has_no_duplicate_options():
    seen = []
    for a in build_parser()._actions:
        seen += a.option_strings
    assert len(seen) == len(set(seen))


def test_append_from_another_study(run, tmp_path):
    a = make_suite(tmp_path / "a", tags=("alpha",), m="1 2", t="1")
    b = make_suite(tmp_path / "b", tags=("alpha",), m="1 2", t="1 2")
    run(a, "-y")
    run(b, "-y")
    rc, out = run(a, "--append-from", b, "--on-duplicate", "skip", "-y")
    assert rc == 0, out
    assert matrix_names(a, "alpha") == ["c1", "c2", "c3", "c4"]  # b's c1,c3 repeat a's c1,c2: skipped
    assert states(a) == dict.fromkeys(("c1", "c2", "c3", "c4"), "DONE")
    assert (a / "tags" / "alpha" / "parametricStudy" / "c3" / "1" / "result").is_file()
    assert "observation(s) added" in out
    rc, out = run(a, "--append-from", b, "--on-duplicate", "keep", "-y")
    assert matrix_names(a, "alpha")[-4:] == ["c5", "c6", "c7", "c8"]


def test_append_from_unknown_tag_needs_target_tag_and_parameters_are_united(run, tmp_path):
    a = make_suite(tmp_path / "a", tags=("alpha",))
    b = make_suite(tmp_path / "b", tags=("zeta",))
    run(b, "-y")
    rc, out = run(a, "--append-from", b, "-y")
    assert rc == 2 and "no tag 'zeta'" in out and "--tag" in out
    rc, out = run(a, "--append-from", b, "--tag", "alpha", "-y")  # target tag: every case goes to alpha
    assert rc == 0, out
    assert matrix_names(a, "alpha") == ["c1", "c2", "c3", "c4"]
    c = make_suite(tmp_path / "c", tags=("alpha",))
    p = c / "tags" / "alpha" / "system" / "paramDict"
    p.write_text(p.read_text().replace("parameters (M T);", "parameters (T M);"))
    run(c, "-y")
    rc, out = run(
        a, "--append-from", c, "-y", "--on-duplicate", "keep"
    )  # same names, other order: no refusal
    assert rc == 0, out
    rc, out = run(a, "--append-from", tmp_path / "nothing", "-y")
    assert rc == 2
    rc, out = run(a, "--append-from", a, "-y")
    assert rc == 2 and "this study itself" in out


def test_merge_tags_copies_into_main_tree(run, suite):
    run(suite, "-y")
    rc, out = run(suite, "-M")
    assert rc == 0 and (suite / "parametricStudy" / "c1" / "1" / "result").is_file()
    assert (suite / "paramDatabase" / "paramTable.csv").read_text().count("\n") == 9


def test_export_setup_is_idempotent(run, tmp_path):
    rc, out = run(tmp_path, "-e", "-y")
    assert rc == 0
    rc, out = run(tmp_path, "-e", "-y")
    assert "already set up" in out
    assert "# allParametric" in (tmp_path / "home" / ".bashrc").read_text()


def test_a_study_folder_without_write_permission_is_explained_not_a_traceback(tmp_path):
    import os
    import stat

    from conftest import make_suite

    root = make_suite(tmp_path / "s", tags=("a",), m="1", t="1")
    root.chmod(root.stat().st_mode & ~(stat.S_IWUSR | stat.S_IWGRP | stat.S_IWOTH))
    try:
        if os.access(root, os.W_OK):
            return  # running as root: permissions do not apply
        r = cli(root, "-y")
        assert r.returncode == 2 and "no write permission" in r.stdout + r.stderr, r.stdout + r.stderr
        assert "Traceback" not in r.stdout + r.stderr
        assert cli(root, "-m").returncode == 0, "read-only commands still work"
    finally:
        root.chmod(0o755)


def test_export_writes_a_cached_completion_and_replaces_the_old_line(run, tmp_path):
    bashrc = tmp_path / "home" / ".bashrc"
    bashrc.parent.mkdir(parents=True, exist_ok=True)
    bashrc.write_text(
        'alias x=y\nexport PATH="/old/bin:$PATH"  # allParametric\nsource <(allParametric --completion)  # allParametric completion\n'
    )
    rc, out = run(tmp_path, "-e", "-y")
    text = bashrc.read_text()
    assert rc == 0 and "alias x=y" in text and "source <(" not in text and "/old/bin" not in text, text
    assert ".cache/allParametric.completion" in text and text.count("# allParametric") == 2
    assert run(tmp_path, "-e", "-y")[1].count("already set up") == 1


def test_the_bashrc_lines_build_the_cache_once_and_source_it(tmp_path):
    import subprocess

    from parametricStudy.cli import completion_lines

    home = tmp_path / "h"
    home.mkdir()
    repo = Path(__file__).resolve().parent.parent
    script = f"export HOME={home}\n{completion_lines(repo)}\ncomplete -p allParametric"
    for _ in range(2):
        r = subprocess.run(["bash", "-c", script], capture_output=True, text=True)
        assert r.returncode == 0 and "_allParametric_complete" in r.stdout, r.stdout + r.stderr
    cache = home / ".cache" / "allParametric.completion"
    first = cache.stat().st_mtime_ns
    subprocess.run(["bash", "-c", script], capture_output=True, text=True)
    assert cache.stat().st_mtime_ns == first, "the second shell only sources the cache"


def test_a_default_model_folder_that_cannot_be_written_is_explained(tmp_path, monkeypatch):
    import os
    import stat

    from conftest import make_suite
    from helpers import cli

    ro = tmp_path / "ro"
    ro.mkdir()
    ro.chmod(stat.S_IRUSR | stat.S_IXUSR)
    try:
        if os.access(ro, os.W_OK):
            return
        root = make_suite(
            tmp_path / "s", tags=("a",), m="1 2 3", t="1", extra_main="updateDefaultModel true;\n"
        )
        r = cli(root, "-y", env={"PARAMETRIC_MODEL_DIR": str(ro / "default")})
        out = r.stdout + r.stderr
        assert r.returncode == 0 and "default model not updated" in out and "kept in the study" in out, out
    finally:
        ro.chmod(0o755)


def test_the_default_model_is_not_updated_unless_asked(tmp_path):
    from conftest import make_suite
    from helpers import cli

    md = tmp_path / "md"
    root = make_suite(tmp_path / "s", tags=("a",), m="1 2 3", t="1")
    assert cli(root, "-y", env={"PARAMETRIC_MODEL_DIR": str(md)}).returncode == 0
    assert not (md / "nodeSpeed.csv").exists(), "a normal run leaves the shared model alone"
    assert list((root / "paramTimings").glob("*")), "the study keeps its own timings"
    root2 = make_suite(
        tmp_path / "s2", tags=("a",), m="1 2 3", t="1", extra_main="updateDefaultModel true;\n"
    )
    assert cli(root2, "-y", env={"PARAMETRIC_MODEL_DIR": str(md)}).returncode == 0


def test_required_parameters_stop_a_study_that_forgot_one(tmp_path):
    from conftest import make_suite
    from helpers import cli

    root = make_suite(
        tmp_path / "s", tags=("a",), m="1 2", t="1", extra_main="requiredParameters (M T ghost);\n"
    )
    r = cli(root, "-k")
    assert r.returncode != 0 and "requiredParameters ghost" in r.stdout + r.stderr, r.stdout + r.stderr
    r = cli(root, "-y")
    assert r.returncode != 0 and "ghost" in r.stdout + r.stderr
    ok = make_suite(tmp_path / "s2", tags=("a",), m="1 2", t="1", extra_main="requiredParameters (M T);\n")
    assert cli(ok, "-y").returncode == 0
    none = make_suite(tmp_path / "s3", tags=("a",), m="1 2", t="1")
    assert cli(none, "-y").returncode == 0, "without the entry nothing is monitored"


def test_a_required_constant_is_added_to_every_case_and_every_sets_row(tmp_path):
    from conftest import make_suite

    from parametricStudy.config import Study

    extra = "requiredParameters (M T Pr K);\nPr 1e4;\nK (7);\nparameters (M T);\nsets ((1 2) (3 4));\n"
    root = make_suite(tmp_path / "s", tags=("a",), m="1 2", t="1", tag_extra=extra)
    t = Study(root).tag("a")
    assert t.param_names == ["M", "T", "Pr", "K"], t.param_names
    assert t.combos == [["1", "2", "1e4", "7"], ["3", "4", "1e4", "7"]], t.combos
    assert cli(root, "-k").returncode in (0, 1) and "requiredParameters" not in cli(root, "-k").stdout
    bad = make_suite(
        tmp_path / "s2",
        tags=("a",),
        m="1 2",
        t="1",
        tag_extra="requiredParameters (M T Pr);\nPr (1 2);\nparameters (M T);\nsets ((1 2));\n",
    )
    out = cli(bad, "-k")
    assert out.returncode != 0 and "requiredParameters Pr" in out.stdout + out.stderr


def test_check_refuses_an_allrun_written_for_the_old_bash_engine(tmp_path):
    from conftest import make_suite
    from helpers import cli

    root = make_suite(tmp_path / "s", tags=("a",), m="1", t="1")
    (root / "tags" / "a" / "Allrun").write_text(
        '#!/bin/bash\nsource "$SCRIPT_DIR/../core/runDetails.sh"\nrun_detailed_case\n'
    )
    r = cli(root, "-k")
    assert r.returncode != 0 and "old bash engine" in r.stdout + r.stderr, r.stdout + r.stderr
