"""@file renumber.py
@brief Power-cut safe renumbering of cases (write-ahead journal, rollback on the next start).

Renaming cases is two phases (every case first moves to a temporary name, then to its final name),
so swaps such as ``c1<->c2`` cannot collide.  A power cut between the phases would leave ``.__renum__N``
leftovers that nothing knows about, therefore:

1. Before the first rename the whole plan is written to ``parametricSuite/renumber.journal`` (durably:
   ``fsync`` of the file and of the folder), together with copies of the tables that are rewritten
   afterwards (``caseMatrix.csv``, ``paramTable.csv`` of the tags and the timing history).
2. The renames are done, then the tables are rewritten.
3. The journal and the copies are deleted.

If the master dies anywhere in between, the next command that changes the study (it holds the study
lock) finds the journal, moves every path back in reverse order and restores the copies.  Every undo
step looks at what exists first, so the rollback can itself be cut and repeated.

The test hook ``PARAMETRIC_TEST_CRASH_AFTER=N`` kills the process (``SIGKILL``, no cleanup) after the
N-th step, to prove all of this.
"""

from __future__ import annotations

import json
import os
import shutil
import signal
from collections.abc import Callable
from pathlib import Path

from .config import Study
from .context import UserError
from .store import Store
from .util import natural_key, sha256_file

JOURNAL_NAME = "renumber.journal"
BACKUP_NAME = "renumber.backup"
TMP_PREFIX = ".__renum__"


def _suite(root: Path) -> Path:
    """@brief The ``parametricSuite`` folder of a study."""
    return root / "parametricSuite"


def journal_path(root: Path) -> Path:
    """@brief Path of the renumbering journal of a study."""
    return _suite(root) / JOURNAL_NAME


class Crasher:
    """@brief Test hook: ``SIGKILL`` after ``PARAMETRIC_TEST_CRASH_AFTER`` steps (no effect when unset)."""

    def __init__(self) -> None:
        """@brief Read the limit from the environment."""
        raw = os.environ.get("PARAMETRIC_TEST_CRASH_AFTER", "")
        self.limit = int(raw) if raw.isdigit() else None
        self.count = 0

    def tick(self) -> None:
        """@brief Count one step; die like a power cut when the limit is passed."""
        if self.limit is not None and self.count >= self.limit:
            os.kill(os.getpid(), signal.SIGKILL)
        self.count += 1


def rel(root: Path, p: Path) -> str:
    """@brief Path relative to the study when it lies inside (so a moved study can still be recovered)."""
    try:
        return str(Path(p).relative_to(root))
    except ValueError:
        return str(p)


def durable_write(path: Path, text: str) -> None:
    """@brief Write a file so that it exists completely or not at all, also after a power cut.

    @param path Destination.
    @param text Content.
    """
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + ".tmp")
    with open(tmp, "w") as fh:
        fh.write(text)
        fh.flush()
        os.fsync(fh.fileno())
    os.replace(tmp, path)
    fd = os.open(path.parent, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def case_files(tag_dirs: tuple[Path, Path, Path], name: str) -> list[Path]:
    """@brief Paths that belong to one case: result folder, status file, log file."""
    study_dir, status_dir, log_dir = tag_dirs
    return [study_dir / name, status_dir / f"{name}.status", log_dir / f"{name}.log"]


def build_steps(study: Study, plan: dict[str, dict[str, str]]) -> list[tuple[Path, Path]]:
    """@brief The ordered renames of a plan: all to temporary names, then all to the final names.

    @param study The study.
    @param plan Per tag: old case name to new case name.
    @return ``(from, to)`` path pairs in the order they are done.
    @throws UserError when a final name is already used on disk by something that is not renamed.
    """
    first: list[tuple[Path, Path]] = []
    second: list[tuple[Path, Path]] = []
    moving: set[Path] = set()
    i = 0
    for tn in sorted(plan):
        tag = study.tag(tn)
        dirs = (tag.study_dir, tag.status_dir, tag.log_dir)
        for old in sorted(plan[tn], key=natural_key):
            new = plan[tn][old]
            for src, dst in zip(case_files(dirs, old), case_files(dirs, new), strict=True):
                if not src.exists() and not src.is_symlink():
                    continue
                tmp = src.with_name(f"{TMP_PREFIX}{i}{src.name[len(old) :]}")
                first.append((src, tmp))
                second.append((tmp, dst))
                moving.add(src)
            i += 1
    for _, dst in second:
        if (dst.exists() or dst.is_symlink()) and dst not in moving:
            raise UserError(
                f"cannot rename: {dst} exists and is not part of the renumbering",
                "remove or rename the stray file or folder first; nothing was changed",
            )
    return first + second


def _backup_targets(study: Study, plan: dict[str, dict[str, str]], extra: list[Path]) -> list[Path]:
    """@brief Files that are rewritten after the renames and must be restorable."""
    out: list[Path] = []
    for tn in sorted(plan):
        st = Store(study, study.tag(tn))
        out += [st.matrix_file, st.table_file]
    out += extra
    return [p for p in out if p.is_file()]


def apply(
    study: Study,
    plan: dict[str, dict[str, str]],
    after: Callable[[Crasher], None] | None = None,
    extra_backup: list[Path] | None = None,
) -> None:
    """@brief Rename cases of several tags with a journal; nothing is half done after a crash.

    @param study The study.
    @param plan Per tag: old case name to new case name.
    @param after Called after the renames to rewrite matrices and history (given the crash hook).
    @param extra_backup More files that ``after`` rewrites (for example the timing history).
    """
    plan = {t: {a: b for a, b in m.items() if a != b} for t, m in plan.items()}
    plan = {t: m for t, m in plan.items() if m}
    if not plan:
        return
    root = study.root
    steps = build_steps(study, plan)
    crash = Crasher()
    backups = _backup_targets(study, plan, list(extra_backup or []))
    bdir = _suite(root) / BACKUP_NAME
    shutil.rmtree(bdir, ignore_errors=True)
    bdir.mkdir(parents=True, exist_ok=True)
    saved = []
    for n, f in enumerate(backups):
        shutil.copy2(f, bdir / str(n))
        os.sync()
        saved.append([rel(root, f), str(n), sha256_file(bdir / str(n))])
    durable_write(
        journal_path(root),
        json.dumps({"steps": [[rel(root, a), rel(root, b)] for a, b in steps], "backups": saved}, indent=1)
        + "\n",
    )
    crash.tick()  # a cut right after the journal exists: nothing moved yet
    try:
        for a, b in steps:
            os.rename(a, b)
            crash.tick()
        if after is not None:
            after(crash)
    except BaseException:
        undo(root)
        raise
    crash.tick()
    journal_path(root).unlink(missing_ok=True)
    shutil.rmtree(bdir, ignore_errors=True)


def pending(root: Path) -> bool:
    """@brief ``True`` when an unfinished renumbering (journal or leftover temporary names) exists."""
    return journal_path(root).is_file()


def undo(root: Path) -> list[str]:
    """@brief Roll an unfinished renumbering back: move every path home, restore the tables.

    Safe to repeat and safe to be cut itself: each step looks at what exists.

    @param root Study folder.
    @return Messages about what could not be undone (empty when everything is back).
    """
    jp = journal_path(root)
    if not jp.is_file():
        return []
    problems: list[str] = []
    try:
        data = json.loads(jp.read_text())
    except (OSError, ValueError):
        return [f"{jp} is unreadable; check the .__renum__* leftovers by hand"]
    for a, b in reversed(data.get("steps", [])):
        src, dst = root / a, root / b
        if dst.exists() or dst.is_symlink():
            if src.exists() or src.is_symlink():
                problems.append(f"{src.name} and {dst.name} both exist; left as they are")
                continue
            try:
                os.rename(dst, src)
            except OSError as exc:
                problems.append(f"could not move {dst} back: {exc}")
    bdir = _suite(root) / BACKUP_NAME
    for entry in data.get("backups", []):
        target, name = entry[0], entry[1]
        want = entry[2] if len(entry) > 2 else ""
        saved = bdir / name
        if saved.is_file() and want and sha256_file(saved) != want:
            problems.append(
                f"the saved copy of {target} is damaged (truncated or changed): not restored; "
                f"look at {saved} and the file itself by hand"
            )
            continue
        if saved.is_file():
            try:
                t = root / target
                shutil.copy2(saved, t.with_name(t.name + ".restore"))
                os.replace(t.with_name(t.name + ".restore"), t)
            except OSError as exc:
                problems.append(f"could not restore {target}: {exc}")
    if not problems:
        jp.unlink(missing_ok=True)
        shutil.rmtree(bdir, ignore_errors=True)
    return problems


def leftovers(study: Study) -> list[Path]:
    """@brief ``.__renum__N`` files that no journal explains (a very old crash)."""
    out: list[Path] = []
    for t in study.tags:
        for d in (t.study_dir, t.status_dir, t.log_dir):
            if d.is_dir():
                out += [p for p in d.iterdir() if p.name.startswith(TMP_PREFIX)]
    return out
