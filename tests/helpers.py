"""@file helpers.py
@brief Small helpers shared by the integration tests."""

from __future__ import annotations

import hashlib
import os
import subprocess
import sys
from pathlib import Path

from parametricStudy.config import Study
from parametricStudy.store import Store, write_kv


def states(root: Path) -> dict[str, str]:
    """@brief Case name to state over all tags."""
    s = Study(root)
    out: dict[str, str] = {}
    for t in s.tags:
        out.update(Store(s, t).states())
    return out


def status(root: Path, tag: str, case: str) -> dict[str, str]:
    """@brief Status fields of one case."""
    s = Study(root)
    return Store(s, s.tag(tag)).status(case)


def matrix_names(root: Path, tag: str) -> list[str]:
    """@brief Case names of a tag in natural order."""
    s = Study(root)
    return Store(s, s.tag(tag)).matrix_names()


REPO = Path(__file__).resolve().parent.parent


def fake_cases(root: Path, tag: str, cases: dict[str, tuple[str, str]], state: str = "DONE") -> None:
    """@brief Put finished-looking cases into a study without running a solver (fast).

    Every case gets a result folder whose ``id`` file holds its parameter values (the property the tests
    check after renumbering: data stays with its parameters), a status file and a log.

    @param root Study folder.
    @param tag Tag name.
    @param cases ``case name -> (M, T)``.
    @param state State written to the status file.
    """
    s = Study(root)
    t = s.tag(tag)
    st = Store(s, t)
    st.save_matrix(
        [*[(c, list(v)) for c, v in st.matrix()], *[(c, list(v)) for c, v in cases.items()]],
    )
    for c, (m, tt) in cases.items():
        d = t.study_dir / c
        (d / "1").mkdir(parents=True, exist_ok=True)
        (d / "1" / "result").write_text(f"M={m}\n")
        (d / "id").write_text(f"{m} {tt}\n")
        write_kv(st.status_file(c), {"state": state, "node": "local", "elapsed": "1.0"})
        t.log_dir.mkdir(parents=True, exist_ok=True)
        (t.log_dir / f"{c}.log").write_text(f"log of {m} {tt}\n")
    st.rebuild_table()


def snapshot(root: Path) -> dict[str, str]:
    """@brief Relative path to content hash for every file of a study (locks, journals and history excluded)."""
    out: dict[str, str] = {}
    for dp, dn, fn in os.walk(root):
        rel = Path(dp).relative_to(root)
        dn[:] = [d for d in dn if (rel / d).parts[:1] not in (("parametricSuite",), ("parametricImport",))]
        if rel.parts[:1] in (("parametricSuite",), ("parametricImport",)):
            continue
        for f in fn:
            if f in ("parametricHistory.txt",) or f.endswith(".lock"):
                continue
            p = Path(dp) / f
            out[str(rel / f)] = hashlib.sha1(p.read_bytes()).hexdigest()
        for d in dn:
            out[str(rel / d) + "/"] = ""
    return out


def check_data_follows_names(root: Path) -> None:
    """@brief Assert that every case's files still belong to its parameters (the renaming never mixes cases)."""
    s = Study(root)
    for t in s.tags:
        st = Store(s, t)
        for c, v in st.matrix():
            ident = t.study_dir / c / "id"
            assert ident.read_text().split() == v, (
                f"{t.name}/{c}: result folder of {ident.read_text()} vs {v}"
            )
            assert (t.log_dir / f"{c}.log").read_text().split()[-2:] == v
            assert st.status(c)["state"] == "DONE"
        names = {p.name for p in t.study_dir.iterdir()} if t.study_dir.is_dir() else set()
        assert names == {c for c, _ in st.matrix()}, f"{t.name}: result folders {sorted(names)}"


def cli(
    root: Path | str,
    *args: str,
    env: dict[str, str] | None = None,
    timeout: float = 120.0,
    input: str | None = None,
):
    """@brief Run the CLI in a fresh process (so it can be killed like a power cut)."""
    e = {**os.environ, **(env or {})}
    return subprocess.run(
        [
            sys.executable,
            "-I",
            "-c",
            f"import sys; sys.path.insert(0, {str(REPO)!r}); from parametricStudy.cli import main; "
            "sys.exit(main(sys.argv[1:]))",
            str(root),
            *args,
        ],
        env=e,
        capture_output=True,
        text=True,
        stdin=subprocess.DEVNULL if input is None else None,
        input=input,
        timeout=timeout,
    )
