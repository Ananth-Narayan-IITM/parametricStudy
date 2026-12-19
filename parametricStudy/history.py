"""@file history.py
@brief The human-readable history of commands (``parametricHistory.txt``)."""

from __future__ import annotations

import getpass
import socket
from pathlib import Path

from .util import append_line, fmt_time, now_epoch

RULE = "=" * 70


def add(study_root: Path, tz: str, command: str, lines: list[str] | None = None) -> None:
    """@brief Append an entry.

    @param study_root Study folder.
    @param tz Time zone name for the stamp.
    @param command The command line that was run.
    @param lines Extra detail lines (indented in the file).
    """
    f = study_root / "parametricHistory.txt"
    first = not f.exists()
    if first:
        append_line(f, f"Parametric Study History\nCase directory: {study_root}\n{RULE}")
    try:
        user = f"{getpass.getuser()}@{socket.gethostname()}"
    except KeyError:
        user = f"unknown@{socket.gethostname()}"
    body = [f"\n{fmt_time(now_epoch(), tz)} {tz}", "Command", f"  By: {user}", f"  Command: {command}"]
    body += [f"  {x}" for x in (lines or [])]
    append_line(f, "\n".join(body))


def tail(study_root: Path, n: int = 10) -> list[str]:
    """@brief Last ``n`` entries of the history.

    @param study_root Study folder.
    @param n Number of entries.
    @return Text lines.
    """
    f = study_root / "parametricHistory.txt"
    if not f.is_file():
        return []
    text = f.read_text(errors="replace")
    parts = text.split("\n\n")
    entries = [p for p in parts[1:] if p.strip()]
    return "\n\n".join(entries[-n:]).splitlines()
