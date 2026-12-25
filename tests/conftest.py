"""@file conftest.py
@brief Shared fixtures: throw-away studies with a fake solver, fake ssh, no OpenFOAM."""

from __future__ import annotations

import textwrap
from pathlib import Path

import pytest

BIN = Path(__file__).resolve().parent / "bin"

ALLRUN = """\
#!/bin/bash
# Fake solver: sleeps FAKE_SLEEP (+ M seconds / 10), fails when M == 99, else writes the final time.
mkdir -p 0.5 processor0/0.5
echo partial > 0.5/partial
echo "solver iteration 1 residual 1e-3"
M=$(grep -E '^M[[:space:]]' calculationScript | awk '{print $2}' | tr -d ';')
[ -n "$FAKE_RUNLOG" ] && echo "M=$M T=$(grep -E '^T[[:space:]]' calculationScript | awk '{print $2}' | tr -d ';')" >> "$FAKE_RUNLOG"
n=$(( ${FAKE_SLEEP:-0} * 5 ))
while [ "$n" -gt 0 ] && [ ! -f ABORT ]; do sleep 0.2; n=$((n - 1)); done
[ -f ABORT ] && { rm -f ABORT; exit 0; }  # like the OpenFOAM abort function object: the file is removed
if [ "$M" = 99 ]; then echo "fake solver failure" >&2; exit 1; fi
mkdir -p 1; echo "M=$M" > 1/result
exit 0
"""


def tag_dict(prefix: str, procs: int, tag: str, m: str, t: str, extra: str = "") -> str:
    """@brief paramDict text of a tag."""
    return textwrap.dedent(f"""\
        FoamFile {{ version 2.0; format ascii; class dictionary; object paramDict; }}
        solver      fakeFoam;
        prefix      {prefix};
        processors  {procs};
        meshFile    "Mesh/x.geo";
        meshOut     "Mesh/x.msh";
        runComment  "comment-{tag}";
        runTag      "runtag-{tag}";
        authorNote  "note-{tag}";
        parameters (M T);
        M ({m});
        T ({t});
        {extra}
        """)


def make_suite(
    root: Path,
    tags: tuple[str, ...] = ("alpha", "beta"),
    m: str = "1 2",
    t: str = "1 2",
    procs: int = 1,
    nodes: str | None = None,
    distributed: bool = False,
    extra_main: str = "",
    tag_extra: str = "",
) -> Path:
    """@brief Build a tagged suite (4 cases per tag by default) with a fake solver."""
    (root / "system").mkdir(parents=True, exist_ok=True)
    (root / "system" / "paramDict").write_text(
        textwrap.dedent(f"""\
        FoamFile {{ version 2.0; format ascii; class dictionary; object paramDict; }}
        solver      fakeFoam;
        prefix      c;
        processors  {procs};
        tag         true;
        tagCases    ({" ".join(tags)});
        distributed {"true" if distributed else "false"};
        utilizationTarget 0.9;
        logTimeZone UTC;
        pollInterval 0.2;
        smokeCases 0;
        nodeLoadGuard false;  // the tests run in parallel and share the CPU: tests of the guard switch it on

        {extra_main}
        """)
    )
    if nodes:
        (root / "system" / "nodes.conf").write_text(nodes)
    for tag in tags:
        d = root / "tags" / tag
        for sub in ("system", "constant", "0", "Mesh"):
            (d / sub).mkdir(parents=True, exist_ok=True)
        (d / "system" / "paramDict").write_text(tag_dict("c", procs, tag, m, t, tag_extra))
        (d / "calculationScript").write_text(
            "FoamFile { version 2.0; object calculationScript; }\nM 1;\nT 1;\n"
        )
        (d / "Allrun").write_text(ALLRUN)
        (d / "Allrun").chmod(0o755)
        (d / "Mesh" / "x.geo").write_text("Nx = 10;\n")
    return root


@pytest.fixture(autouse=True)
def env(tmp_path, monkeypatch):
    """@brief Isolated environment: own default model, fake ssh/rsync, no colour, fast probes."""
    monkeypatch.setenv("NO_COLOR", "1")
    monkeypatch.setenv("UI_WIDTH", "140")
    monkeypatch.setenv("PARAMETRIC_MODEL_DIR", str(tmp_path / "defaultModel"))
    monkeypatch.setenv("PARAMETRICSTUDY_SSH", str(BIN / "ssh"))
    monkeypatch.setenv("PARAMETRICSTUDY_RSYNC", str(BIN / "rsync"))
    monkeypatch.setenv("PS_PROBE_SLEEP", "0.05")
    monkeypatch.setenv("PARAMETRICSTUDY_HOST", "testhost")
    monkeypatch.setenv("PARAMETRICSTUDY_THEME", "")
    monkeypatch.setenv("HOME", str(tmp_path / "home"))
    (tmp_path / "home").mkdir()
    yield


@pytest.fixture
def suite(tmp_path) -> Path:
    """@brief A default two-tag study."""
    return make_suite(tmp_path / "study")


@pytest.fixture
def run(capfd):
    """@brief Run the CLI in-process; returns ``(rc, text)`` of stdout and stderr."""
    from parametricStudy.cli import main

    def _run(*args: str) -> tuple[int, str]:
        capfd.readouterr()
        rc = main([str(a) for a in args])
        out = capfd.readouterr()
        return rc, out.out + out.err

    return _run
