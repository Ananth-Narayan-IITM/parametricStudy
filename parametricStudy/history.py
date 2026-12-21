"""@file history.py
@brief The human-readable history of commands (``parametricHistory.txt``).

One block per command, newest at the bottom::

    Parametric study history: /path/to/study
    Times are Asia/Kolkata.  One block per command: when, who, the options; below it what came of it.

    2026-12-21 13:34:03  poisson@poisson  -T tag1 -a -y
        append: 4 case(s) step13 .. step16
        result: 4 done, 0 failed, 0 terminated in 00:00:22

The first line of a block is *what was asked* (the options as typed, without the program name and the study path);
the lines under it are *what happened*, never a repeat of the options.  The start and the end of one run share
one block.
"""

from __future__ import annotations

import getpass
import socket
from pathlib import Path

from .util import append_line, fmt_time, now_epoch

# (study, run id) of the block that the current process may still extend, and the file size just after it
_open: dict[Path, tuple[object, int]] = {}


def file_of(study_root: Path) -> Path:
    """@brief The history file of a study."""
    return study_root / "parametricHistory.txt"


def add(
    study_root: Path,
    tz: str,
    command: str,
    lines: list[str] | None = None,
    run_id: object | None = None,
) -> None:
    """@brief Write a block, or extend the one this run started.

    @param study_root Study folder.
    @param tz Time zone name for the stamp.
    @param command The options as typed (``run`` when there were none).
    @param lines Detail lines (what happened).
    @param run_id Identifies one run: a second call with the same id continues the block when nobody wrote in between.
    """
    f = file_of(study_root)
    if not f.exists():
        _open.pop(study_root, None)
        append_line(
            f,
            f"Parametric study history: {study_root}\n"
            f"Times are {tz}.  One block per command: when, who, the options; below it what came of it.",
        )
    size = f.stat().st_size
    body = [f"    {x}" for x in (lines or [])]
    if run_id is not None and _open.get(study_root) == (run_id, size):
        text = "\n".join(body)
    else:
        try:
            user = f"{getpass.getuser()}@{socket.gethostname()}"
        except KeyError:
            user = f"unknown@{socket.gethostname()}"
        text = "\n".join([f"\n{fmt_time(now_epoch(), tz)}  {user}  {command}", *body])
    if text.strip():
        append_line(f, text)
    _open[study_root] = (run_id, f.stat().st_size)


def blocks(study_root: Path) -> list[str]:
    """@brief Every block of the history as text (a file of an older version gives its entries)."""
    f = file_of(study_root)
    if not f.is_file():
        return []
    parts = f.read_text(errors="replace").split("\n\n")
    return [p.strip("\n") for p in parts[1:] if p.strip()]


def tail(study_root: Path, n: int = 10) -> list[str]:
    """@brief Last ``n`` blocks of the history.

    @param study_root Study folder.
    @param n Number of blocks.
    @return Text lines.
    """
    return "\n\n".join(blocks(study_root)[-n:]).splitlines()


def clear(study_root: Path) -> int:
    """@brief Delete the history file.

    @param study_root Study folder.
    @return Number of blocks that were in it.
    """
    n = len(blocks(study_root))
    file_of(study_root).unlink(missing_ok=True)
    _open.pop(study_root, None)
    return n
