"""@file util.py
@brief Small shared helpers: atomic files, locks, time, CSV and names.

Every state file of the study is written with :func:`atomic_write` (temporary
file, then rename) so a crash or power cut can never leave a half-written file.
"""

from __future__ import annotations

import csv
import fcntl
import io
import os
import re
import tempfile
import time
from collections.abc import Iterator, Sequence
from contextlib import contextmanager, suppress
from datetime import datetime
from pathlib import Path
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError


def atomic_write(path: Path | str, text: str) -> None:
    """@brief Write a text file so readers never see a partial file.

    @param path Destination file; parent folders are created.
    @param text Content to write.
    """
    p = Path(path)
    p.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=p.parent, prefix=f".{p.name}.", suffix=".tmp")
    try:
        with os.fdopen(fd, "w") as fh:
            fh.write(text)
            fh.flush()
            os.fsync(fh.fileno())
        # mkstemp makes the file private (0600); keep the mode of the file it replaces, else the
        # normal one (a container user or a colleague on a node must be able to read case files)
        try:
            mode = p.stat().st_mode & 0o7777
        except OSError:
            um = os.umask(0)
            os.umask(um)
            mode = 0o666 & ~um
        os.chmod(tmp, mode)
        os.replace(tmp, p)
        with suppress(OSError):  # the rename itself must survive a power cut as well
            dfd = os.open(p.parent, os.O_RDONLY)
            try:
                os.fsync(dfd)
            finally:
                os.close(dfd)
    except BaseException:
        with suppress(OSError):
            os.unlink(tmp)
        raise


def sha256_file(path: Path | str) -> str:
    """@brief SHA-256 of a file (empty string when it cannot be read)."""
    import hashlib

    try:
        return hashlib.sha256(Path(path).read_bytes()).hexdigest()
    except OSError:
        return ""


def repair_csv_tail(path: Path | str) -> str:
    """@brief Cut a half-written last line off a CSV file (a power cut in the middle of an append).

    A complete line ends with a newline.  The partial text is kept in ``<file>.corrupt`` and removed from the file,
    so the next appended row does not stick to it and a cut number is never read as a value.

    @param path CSV file.
    @return The removed text (empty when the file was fine or missing).
    """
    p = Path(path)
    try:
        data = p.read_bytes()
    except OSError:
        return ""
    if not data or data.endswith(b"\n"):
        return ""
    cut = data.rfind(b"\n") + 1
    bad = data[cut:].decode(errors="replace")
    with open(f"{p}.corrupt", "a") as fh:
        fh.write(bad + "\n")
    with open(p, "r+b") as fh:
        fh.truncate(cut)
        fh.flush()
        os.fsync(fh.fileno())
    return bad


def append_line(path: Path | str, line: str) -> None:
    """@brief Append one line under an exclusive lock.

    @param path File to extend; created when missing.
    @param line Text without trailing newline.
    """
    p = Path(path)
    p.parent.mkdir(parents=True, exist_ok=True)
    with open(p, "a") as fh:
        fcntl.flock(fh, fcntl.LOCK_EX)
        fh.write(line.rstrip("\n") + "\n")
        fh.flush()


@contextmanager
def file_lock(path: Path | str, blocking: bool = True) -> Iterator[bool]:
    """@brief Hold an exclusive advisory lock on ``path`` (created if needed).

    @param path Lock file.
    @param blocking Wait for the lock when ``True``; else yield ``False`` when busy.
    @return Context manager yielding ``True`` when the lock is held.
    """
    p = Path(path)
    p.parent.mkdir(parents=True, exist_ok=True)
    fh = open(p, "a+")  # noqa: SIM115 - closed in the finally block
    got = True
    try:
        try:
            fcntl.flock(fh, fcntl.LOCK_EX | (0 if blocking else fcntl.LOCK_NB))
        except OSError:
            got = False
        yield got
    finally:
        if got:
            fcntl.flock(fh, fcntl.LOCK_UN)
        fh.close()


def read_csv(path: Path | str) -> list[dict[str, str]]:
    """@brief Read a CSV file as dictionaries; a missing or empty file gives ``[]``.

    @param path CSV file with a header line.
    @return One dictionary per data row.
    """
    p = Path(path)
    if not p.is_file():
        return []
    with open(p, newline="") as fh:
        return [dict(r) for r in csv.DictReader(fh)]


def write_csv(path: Path | str, header: Sequence[str], rows: Sequence[dict[str, object]]) -> None:
    """@brief Write a CSV file atomically.

    @param path Destination.
    @param header Column names in order.
    @param rows Dictionaries; missing keys become empty cells.
    """
    buf = io.StringIO()
    w = csv.writer(buf, lineterminator="\n")
    w.writerow(header)
    for r in rows:
        w.writerow(["" if r.get(h) is None else r.get(h) for h in header])
    atomic_write(path, buf.getvalue())


def now_epoch() -> int:
    """@brief Current time in whole seconds since the epoch."""
    return int(time.time())


def resolve_tz(name: str) -> ZoneInfo:
    """@brief Look up a time zone, falling back to UTC for unknown names.

    @param name IANA zone name such as ``Asia/Kolkata``.
    @return The zone (UTC when unknown).
    """
    try:
        return ZoneInfo(name or "UTC")
    except (ZoneInfoNotFoundError, ValueError):
        return ZoneInfo("UTC")


def fmt_time(epoch: float | None, tz: str = "UTC") -> str:
    """@brief Format an epoch as ``YYYY-MM-DD HH:MM:SS`` in zone ``tz``.

    @param epoch Seconds since the epoch, or ``None``.
    @param tz Zone name.
    @return Text, or an empty string for ``None``.
    """
    if epoch is None:
        return ""
    return datetime.fromtimestamp(float(epoch), resolve_tz(tz)).strftime("%Y-%m-%d %H:%M:%S")


def parse_time(text: str, tz: str = "UTC") -> int | None:
    """@brief Parse the output of :func:`fmt_time`.

    @param text Time text; a trailing zone word is ignored.
    @param tz Zone the text is written in.
    @return Epoch seconds or ``None`` when the text is not a time.
    """
    m = re.match(r"\s*(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)", text or "")
    if not m:
        return None
    dt = datetime.strptime(m.group(1), "%Y-%m-%d %H:%M:%S").replace(tzinfo=resolve_tz(tz))
    return int(dt.timestamp())


def fmt_duration(seconds: float | None) -> str:
    """@brief Format seconds as ``HH:MM:SS`` (``-`` for ``None``).

    @param seconds Duration.
    @return Text such as ``01:02:03``.
    """
    if seconds is None:
        return "-"
    s = max(0, round(seconds))
    return f"{s // 3600:02d}:{s % 3600 // 60:02d}:{s % 60:02d}"


def natural_key(text: str) -> list[object]:
    """@brief Sort key that orders ``c2`` before ``c10``.

    @param text String with embedded numbers.
    @return List usable as ``sorted`` key.
    """
    return [int(p) if p.isdigit() else p for p in re.split(r"(\d+)", text)]


def split_case(name: str, prefix: str) -> int | None:
    """@brief Extract the number of a case name.

    @param name Case name such as ``c0R6v12``.
    @param prefix Case-name prefix such as ``c0R6v``.
    @return The number, or ``None`` when the name does not fit the prefix.
    """
    if name.startswith(prefix) and name[len(prefix) :].isdigit():
        return int(name[len(prefix) :])
    return None


def suggest(word: str, choices: Sequence[str]) -> str | None:
    """@brief Return the closest known word for a typo, if any.

    @param word What the user typed.
    @param choices Valid words.
    @return Best match or ``None``.
    """
    import difflib

    hit = difflib.get_close_matches(word, list(choices), n=1, cutoff=0.6)
    return hit[0] if hit else None
