"""@file store.py
@brief Persistent state of the cases of one tag, and global case numbering.

Per tag the state lives in plain files so it can be read with any tool and
survives crashes (all writes are atomic):

* ``paramDatabase/caseMatrix.csv``  - the cases that were submitted (name + parameter values)
* ``parametricStatus/<case>.status`` - ``key=value`` lines, the state of one case
* ``paramDatabase/paramTable.csv``  - the result table, rebuilt from the two above

Case numbers are global over all tags: ``c1 c2 c3 ...`` with no repeats.
"""

from __future__ import annotations

import shutil
from collections.abc import Iterable
from dataclasses import dataclass
from pathlib import Path

from . import foamdict
from .config import Study, TagSpec
from .util import atomic_write, file_lock, fmt_time, natural_key, read_csv, split_case, write_csv

STATES = ("PENDING", "RUNNING", "DONE", "FAILED", "TERMINATED", "SKIPPED")

TABLE_FIXED = [
    "caseName",
    "tag",
    "studyType",
    "runTag",
    "runComment",
    "authorNote",
    "node",
    "suiteId",
    "jobId",
    "startTime",
    "endTime",
    "elapsedTime (s)",
    "status",
    "reason",
    "exitCode",
    "ranks",
    "peakMemKB",
]


@dataclass
class CaseRef:
    """@brief A case with its tag and number."""

    tag: str
    name: str
    number: int


def read_kv(path: Path) -> dict[str, str]:
    """@brief Read a ``key=value`` file; a missing file gives ``{}``.

    @param path File to read.
    @return Mapping of keys to text.
    """
    out: dict[str, str] = {}
    if not path.is_file():
        return out
    for line in path.read_text(errors="replace").splitlines():
        if "=" in line and not line.startswith("#"):
            k, v = line.split("=", 1)
            out[k.strip()] = v.strip()
    return out


def write_kv(path: Path, data: dict[str, object]) -> None:
    """@brief Write a ``key=value`` file atomically.

    @param path Destination.
    @param data Values; newlines inside values are replaced by spaces.
    """
    atomic_write(path, "".join(f"{k}={str(v).replace(chr(10), ' ')}\n" for k, v in data.items()))


class Store:
    """@brief State files of one tag."""

    def __init__(self, study: Study, tag: TagSpec):
        """@param study The loaded study. @param tag The tag to manage."""
        self.study = study
        self.tag = tag

    # ---- matrix ------------------------------------------------------
    @property
    def matrix_file(self) -> Path:
        """@brief ``caseMatrix.csv`` of the tag."""
        return self.tag.db_dir / "caseMatrix.csv"

    @property
    def table_file(self) -> Path:
        """@brief ``paramTable.csv`` of the tag."""
        return self.tag.db_dir / "paramTable.csv"

    def matrix(self) -> list[tuple[str, list[str]]]:
        """@brief Submitted cases in file order.

        @return ``(case name, parameter values)`` pairs.
        """
        rows = read_csv(self.matrix_file)
        names = self.tag.param_names
        return [(r["caseName"], [r.get(n, "") for n in names]) for r in rows if r.get("caseName")]

    def save_matrix(self, rows: list[tuple[str, list[str]]]) -> None:
        """@brief Replace the matrix.

        @param rows ``(case name, values)`` pairs.
        """
        names = self.tag.param_names
        write_csv(
            self.matrix_file,
            ["caseName", *names],
            [{"caseName": c, **dict(zip(names, v))} for c, v in rows],
        )

    def add_cases(self, rows: list[tuple[str, list[str]]]) -> None:
        """@brief Add cases to the matrix (existing names are kept as they are).

        @param rows New ``(case name, values)`` pairs.
        """
        with file_lock(self.tag.db_dir / ".lock"):
            have = self.matrix()
            known = {c for c, _ in have}
            self.save_matrix(have + [r for r in rows if r[0] not in known])

    def matrix_names(self) -> list[str]:
        """@brief Case names of the matrix, in natural order."""
        return sorted((c for c, _ in self.matrix()), key=natural_key)

    # ---- status ------------------------------------------------------
    def status_file(self, case: str) -> Path:
        """@brief Status file of a case."""
        return self.tag.status_dir / f"{case}.status"

    def status(self, case: str) -> dict[str, str]:
        """@brief Current state fields of a case (``state=PENDING`` when none)."""
        d = read_kv(self.status_file(case))
        d.setdefault("state", "PENDING")
        return d

    def update(self, case: str, **fields: object) -> dict[str, str]:
        """@brief Merge fields into the status file of a case.

        @param case Case name.
        @param fields New values; ``None`` removes a key.
        @return The new status.
        """
        with file_lock(self.tag.status_dir / ".lock"):
            d: dict[str, object] = dict(read_kv(self.status_file(case)))
            for k, v in fields.items():
                if v is None:
                    d.pop(k, None)
                else:
                    d[k] = v
            d.setdefault("state", "PENDING")
            write_kv(self.status_file(case), d)
        return {k: str(v) for k, v in d.items()}

    def states(self) -> dict[str, str]:
        """@brief Map case name to state for every case of the matrix."""
        return {c: self.status(c)["state"] for c, _ in self.matrix()}

    # ---- table -------------------------------------------------------
    def rebuild_table(self) -> None:
        """@brief Regenerate ``paramTable.csv`` from the matrix and status files."""
        names = self.tag.param_names
        calc_keys = self._calc_keys()
        header = [*TABLE_FIXED, *names, *[k for k in calc_keys if k not in names]]
        rows: list[dict[str, object]] = []
        tz = self.study.settings.tz
        for case, values in sorted(self.matrix(), key=lambda r: natural_key(r[0])):
            st = self.status(case)
            row: dict[str, object] = {
                "caseName": case,
                "tag": self.tag.name,
                "studyType": self.tag.study_type,
                "runTag": st.get("runTag", self.tag.run_tag),
                "runComment": st.get("comment", self.tag.comment),
                "authorNote": st.get("note", self.tag.note),
                "node": st.get("node", ""),
                "suiteId": st.get("suite", ""),
                "jobId": st.get("job", ""),
                "startTime": fmt_time(_num(st.get("start")), tz),
                "endTime": fmt_time(_num(st.get("end")), tz),
                "elapsedTime (s)": st.get("elapsed", ""),
                "status": st["state"],
                "reason": st.get("reason", ""),
                "exitCode": st.get("rc", ""),
                "ranks": st.get("ranks", self.tag.processors),
                "peakMemKB": st.get("peakKB", ""),
            }
            row.update(dict(zip(names, values)))
            calc = self.tag.study_dir / case / "calculationScript"
            if calc.is_file():
                row.update({k: v for k, v in foamdict.iter_entries(calc) if k not in names})
            rows.append(row)
        write_csv(self.table_file, header, rows)

    def _calc_keys(self) -> list[str]:
        """@brief Keys of the tag's ``calculationScript`` in file order."""
        calc = self.tag.root / "calculationScript"
        return [k for k, _ in foamdict.iter_entries(calc)] if calc.is_file() else []

    # ---- bulk operations ----------------------------------------------
    def remove_cases(self, cases: Iterable[str]) -> list[str]:
        """@brief Delete cases: results, logs, status files and matrix rows.

        @param cases Case names.
        @return Names that were part of the matrix.
        """
        wanted = set(cases)
        removed: list[str] = []
        with file_lock(self.tag.db_dir / ".lock"):
            keep: list[tuple[str, list[str]]] = []
            for c, v in self.matrix():
                if c in wanted:
                    removed.append(c)
                else:
                    keep.append((c, v))
            self.save_matrix(keep)
        for c in wanted:
            shutil.rmtree(self.tag.study_dir / c, ignore_errors=True)
            for p in (self.status_file(c), self.tag.log_dir / f"{c}.log"):
                p.unlink(missing_ok=True)
        self.rebuild_table()
        return removed

    def rename_cases(self, mapping: dict[str, str]) -> None:
        """@brief Rename cases everywhere (two phases, so swaps cannot collide).

        @param mapping Old name to new name.
        """
        mapping = {a: b for a, b in mapping.items() if a != b}
        if not mapping:
            return
        tmp = {a: f".__renum__{i}" for i, a in enumerate(mapping)}
        for src_of, dst_of in ((lambda a: a, lambda a: tmp[a]), (lambda a: tmp[a], lambda a: mapping[a])):
            for a in mapping:
                s, d = src_of(a), dst_of(a)
                for base, suffix in (
                    (self.tag.study_dir, ""),
                    (self.tag.status_dir, ".status"),
                    (self.tag.log_dir, ".log"),
                ):
                    sp, dp = base / f"{s}{suffix}", base / f"{d}{suffix}"
                    if sp.exists():
                        sp.rename(dp)
        with file_lock(self.tag.db_dir / ".lock"):
            self.save_matrix([(mapping.get(c, c), v) for c, v in self.matrix()])
        self.rebuild_table()

    def clear_results(self) -> None:
        """@brief Remove every generated folder of the tag (matrix, table, results, logs, status)."""
        for d in (self.tag.study_dir, self.tag.db_dir, self.tag.log_dir, self.tag.status_dir):
            shutil.rmtree(d, ignore_errors=True)

    def backup(self) -> int | None:
        """@brief Move the generated folders to ``[backupN]<name>``.

        @return The backup number, or ``None`` when there was nothing to keep.
        """
        dirs = [
            d
            for d in (self.tag.study_dir, self.tag.db_dir, self.tag.log_dir, self.tag.status_dir)
            if d.exists()
        ]
        if not dirs:
            return None
        n = 1
        while any((self.tag.root / f"[backup{n}]{d.name}").exists() for d in dirs):
            n += 1
        for d in dirs:
            d.rename(self.tag.root / f"[backup{n}]{d.name}")
        return n


def _num(text: str | None) -> float | None:
    """@brief ``float(text)`` or ``None``."""
    try:
        return float(text) if text not in (None, "") else None
    except ValueError:
        return None


# ----------------------------------------------------------------------
# global numbering
# ----------------------------------------------------------------------
def all_cases(study: Study) -> list[CaseRef]:
    """@brief Every submitted case of every tag with its number.

    @param study The study.
    @return References sorted by number.
    """
    out: list[CaseRef] = []
    for t in study.tags:
        for name, _ in Store(study, t).matrix():
            n = split_case(name, study.prefix)
            if n is not None:
                out.append(CaseRef(t.name, name, n))
    return sorted(out, key=lambda c: c.number)


def next_number(study: Study) -> int:
    """@brief First free case number (highest used + 1, or 1)."""
    nums = [c.number for c in all_cases(study)]
    return (max(nums) + 1) if nums else 1


def find_gaps(study: Study) -> list[tuple[int, int]]:
    """@brief Ranges of unused numbers below the highest used number.

    @param study The study.
    @return ``(first, last)`` pairs, e.g. ``[(3, 4), (9, 9)]``.
    """
    used = {c.number for c in all_cases(study)}
    if not used:
        return []
    gaps: list[tuple[int, int]] = []
    start: int | None = None
    for n in range(1, max(used) + 1):
        if n not in used:
            start = n if start is None else start
        elif start is not None:
            gaps.append((start, n - 1))
            start = None
    return gaps


def format_gaps(gaps: list[tuple[int, int]]) -> str:
    """@brief Human text for gap ranges, e.g. ``3-4, 9``."""
    return ", ".join(str(a) if a == b else f"{a}-{b}" for a, b in gaps)


def plan_close_gaps(study: Study, start: int = 1) -> dict[str, dict[str, str]]:
    """@brief Renumbering that removes all gaps, keeping the order of the numbers.

    @param study The study.
    @param start First number to hand out.
    @return Per tag: old case name to new case name (changed cases only).
    """
    plan: dict[str, dict[str, str]] = {}
    for i, c in enumerate(all_cases(study), start):
        new = f"{study.prefix}{i}"
        if new != c.name:
            plan.setdefault(c.tag, {})[c.name] = new
    return plan
