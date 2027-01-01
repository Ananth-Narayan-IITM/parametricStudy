"""@file appendfrom.py
@brief ``--append-from``: add the cases of another study folder to this one, safely.

The rules (ported from the bash engine and kept the same):

* **Target tag.**  ``--tag T`` names the tag of *this* study that receives every case of the folder.  Without it a
  case goes to the tag of the same name; a folder without tags (or with a tag this study lacks) needs ``--tag``.
* **Numbers.**  The cases get the next free numbers of this study, in the order of their old numbers.
* **Columns are united.**  The tables are merged by column name: a parameter only one side has stays empty on the
  other side's rows.  No "parameters differ" refusal.
* **Duplicates** are checked per target tag (same parameter values in the same tag): kept under a new number or
  skipped (``--on-duplicate`` or asked).
* **The learned model is merged** (``model.csv``, ``nodeSpeed.csv``, ``contention.csv``, ``speedup.csv``,
  ``scaling.csv``, ``observations.csv``); where both have an entry with different values the person chooses
  (``--prefer-model``).
* **The plan is shown before any question** and ``-n`` shows it and stops.
* **Names are validated** (tags and cases): a name with a path separator or odd characters is ignored, so a
  broken or hostile folder cannot write outside the study.
* **Crash safe.**  Every import has a journal ``parametricImport/<time>/`` (what was created, copies of the files
  that were replaced).  Any failure or Ctrl-C rolls back; a power cut is rolled back by the next command that
  changes the study.  The replaced tables stay in ``parametricImport/<time>/backup/``.

The folder that is read is never changed, and it must not be in use by a running study.
"""

from __future__ import annotations

import csv
import os
import re
import shutil
import signal
import sys
import time
from dataclasses import dataclass, field
from pathlib import Path

from .commands_run import warn_gaps
from .config import ConfigError, Study
from .context import Ctx, UserError
from .store import Store, all_cases, foreign_numbers, read_kv, write_kv
from .util import file_lock, natural_key, sha256_file, split_case, write_csv

IMPORT_DIR = "parametricImport"
NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*$")
MODEL_FILES = ("model.csv", "nodeSpeed.csv", "contention.csv", "speedup.csv", "scaling.csv")
SAME_TOLERANCE = 0.005  # two learned numbers within 0.5 % are the same


def valid_name(name: str) -> bool:
    """@brief ``True`` for a tag or case name that is safe to use as a file name."""
    return bool(NAME_RE.match(name or "")) and ".." not in name


# ----------------------------------------------------------------------
# journal
# ----------------------------------------------------------------------
class Journal:
    """@brief Record of one import: what it created, copies of what it replaced, a marker while unfinished."""

    def __init__(self, root: Path, source: Path, allow: list[Path]):
        """@brief Open a new journal and mark it unfinished.

        @param root Study folder.
        @param source Folder that is imported.
        @param allow Extra folders (outside the study) that the rollback may touch, e.g. the timing model.
        """
        self.root = root
        stamp = time.strftime("%Y%m%d-%H%M%S") + f"-{os.getpid()}-{time.time_ns() % 1_000_000:06d}"
        self.dir = root / IMPORT_DIR / stamp
        (self.dir / "backup").mkdir(parents=True)
        for n in ("created.list", "backup.list"):
            (self.dir / n).touch()
        (self.dir / "source").write_text(f"{source}\n")
        (self.dir / "allow.list").write_text("".join(f"{p}\n" for p in allow))
        (self.dir / "IN_PROGRESS").write_text(f"{os.getpid()}\n")
        self._sync()
        raw = os.environ.get("PARAMETRIC_TEST_APPEND_CRASH", "")
        self.limit = int(raw) if raw.isdigit() else None
        self.step = 0

    def rel(self, p: Path) -> str:
        """@brief Path relative to the study when inside (a moved study can still be recovered)."""
        try:
            return str(Path(p).relative_to(self.root))
        except ValueError:
            return str(p)

    def _sync(self) -> None:
        """@brief Make the journal folder durable."""
        fd = os.open(self.dir, os.O_RDONLY)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)

    def tick(self) -> None:
        """@brief Test hook: ``SIGKILL`` once more than ``PARAMETRIC_TEST_APPEND_CRASH`` steps were done."""
        self.step += 1
        if self.limit is not None and self.step > self.limit:
            os.kill(os.getpid(), signal.SIGKILL)

    def created(self, path: Path) -> None:
        """@brief Record that ``path`` is about to be created (written before the file exists)."""
        with open(self.dir / "created.list", "a") as fh:
            fh.write(f"{self.rel(path)}\n")
            fh.flush()
            os.fsync(fh.fileno())

    def backup(self, target: Path) -> None:
        """@brief Keep a copy of a file that is about to be replaced (or note that it does not exist yet)."""
        rel = str(target).strip("/").replace("/", "_")
        line = f"{self.rel(target)}\tnone\n"
        if target.is_file():
            shutil.copy2(target, self.dir / "backup" / rel)
            os.sync()
            line = f"{self.rel(target)}\t{rel}\t{sha256_file(self.dir / 'backup' / rel)}\n"
        with open(self.dir / "backup.list", "a") as fh:
            fh.write(line)
            fh.flush()
            os.fsync(fh.fileno())

    def commit(self, mapping: list[tuple[str, str, str, str]]) -> None:
        """@brief Mark the import done and keep the old-to-new map.

        @param mapping ``(old case, old tag, new case, new tag)`` rows.
        """
        text = "old\ttag\tnew\tnewTag\n" + "".join("\t".join(r) + "\n" for r in mapping)
        (self.dir / "map.tsv").write_text(text)
        (self.dir / "IN_PROGRESS").unlink(missing_ok=True)
        (self.dir / "result").write_text("done\n")
        self._sync()


def _allowed(path: Path, root: Path, allow: list[Path]) -> bool:
    """@brief ``True`` when a rollback may touch ``path`` (inside the study or an allowed folder)."""
    p = Path(os.path.abspath(path))
    return any(p == b or b in p.parents for b in [Path(os.path.abspath(root)), *map(Path, allow)])


def unfinished(root: Path) -> list[Path]:
    """@brief Import journals that were never finished (power cut or kill)."""
    base = root / IMPORT_DIR
    if not base.is_dir():
        return []
    return sorted(d for d in base.iterdir() if (d / "IN_PROGRESS").is_file())


def complete_lines(path: Path) -> list[str]:
    """@brief The finished lines of a journal list (a last line without its newline was torn by a power cut: ignored).

    A torn line may be the beginning of a longer path; acting on it could remove or overwrite the wrong file.
    """
    if not path.is_file():
        return []
    text = path.read_text(errors="replace")
    if text and not text.endswith("\n"):
        text = text[: text.rfind("\n") + 1]
    return [x for x in text.split("\n") if x]


def rollback(root: Path, d: Path) -> list[str]:
    """@brief Undo an unfinished import: remove what it created, put back what it replaced.

    Safe to repeat.  Only paths inside the study (or the timing model folder) are touched, only complete journal
    lines are used, and a saved copy whose checksum does not match is never restored.

    @param root Study folder.
    @param d Journal folder.
    @return Problems (damaged copies); the journal stays marked unfinished then.
    """
    problems: list[str] = []
    allow = [Path(x) for x in complete_lines(d / "allow.list")]
    for line in reversed(complete_lines(d / "created.list")):
        p = root / line
        if not _allowed(p, root, allow):
            continue
        if p.is_dir() and not p.is_symlink():
            shutil.rmtree(p, ignore_errors=True)
        else:
            p.unlink(missing_ok=True)
    for line in reversed(complete_lines(d / "backup.list")):
        target, _, rest = line.partition("\t")
        rel, _, want = rest.partition("\t")
        t = root / target
        if not _allowed(t, root, allow):
            continue
        if rel == "none":
            t.unlink(missing_ok=True)
            continue
        saved = d / "backup" / rel
        if not saved.is_file() or (want and sha256_file(saved) != want):
            problems.append(
                f"the saved copy of {target} is missing or damaged: not restored (look at {saved})"
            )
            continue
        tmp = t.with_name(t.name + ".restore")
        shutil.copy2(saved, tmp)
        os.replace(tmp, t)
    if problems:
        return problems
    (d / "IN_PROGRESS").unlink(missing_ok=True)
    (d / "result").write_text("rolled back\n")
    return []


# ----------------------------------------------------------------------
# reading the folder
# ----------------------------------------------------------------------
@dataclass
class Row:
    """@brief One case of the folder that may be appended."""

    src_tag: str
    dest: str
    old: str
    number: int
    cols: dict[str, str]  # parameters (and other columns) of the case, without caseName/tag
    state: str = ""
    new: str = ""
    dup_of: str = ""
    action: str = "copy"

    @property
    def canon(self) -> str:
        """@brief Parameter values as one comparable string (empty values do not count)."""
        return canon(self.cols)


def canon(cols: dict[str, str]) -> str:
    """@brief ``name=value`` pairs sorted by name; empty values are left out (a missing column is empty)."""
    return ";".join(f"{k}={v}" for k, v in sorted(cols.items()) if v not in ("", None))


def read_matrix(path: Path) -> tuple[list[str], list[dict[str, str]]]:
    """@brief Header and rows of a ``caseMatrix.csv`` (without the ``tag`` column some versions had)."""
    if not path.is_file():
        return [], []
    with open(path, newline="") as fh:
        rd = csv.DictReader(fh)
        head = [h.strip() for h in (rd.fieldnames or [])]
        rows = [{k.strip(): (v or "").strip() for k, v in r.items() if k} for r in rd]
    return head, rows


@dataclass
class Scan:
    """@brief What was found in the folder."""

    rows: list[Row] = field(default_factory=list)
    bad_names: int = 0
    other_prefix: int = 0


def scan_source(other: Study, dest_for) -> Scan:  # type: ignore[no-untyped-def]
    """@brief Collect the cases of the folder with their target tag.

    @param other The folder as a study.
    @param dest_for Function ``source tag name -> target tag name`` (raises :class:`UserError`).
    @return The cases, and how many names were ignored.
    """
    out = Scan()
    seen: set[tuple[str, str]] = set()
    for ot in other.tags:
        if not valid_name(ot.name):
            out.bad_names += 1
            continue
        _, rows = read_matrix(Store(other, ot).matrix_file)
        for r in rows:
            case = r.get("caseName", "")
            if not valid_name(case):
                out.bad_names += 1
                continue
            n = split_case(case, other.prefix)
            if n is None:
                out.other_prefix += 1
                continue
            if (ot.name, case) in seen:
                continue
            seen.add((ot.name, case))
            cols = {k: v for k, v in r.items() if k not in ("caseName", "tag")}
            st = read_kv(Store(other, ot).status_file(case)).get("state", "PENDING")
            out.rows.append(Row(ot.name, dest_for(ot.name), case, n, cols, st))
    return out


# ----------------------------------------------------------------------
# merging tables
# ----------------------------------------------------------------------
def read_table(path: Path) -> tuple[list[str], list[dict[str, str]]]:
    """@brief Header and rows of any CSV file (``([], [])`` when missing)."""
    if not path.is_file():
        return [], []
    with open(path, newline="") as fh:
        rd = csv.DictReader(fh)
        return list(rd.fieldnames or []), [{k: (v or "") for k, v in r.items() if k} for r in rd]


def _same_number(a: str, b: str) -> bool:
    """@brief Equal text, or numbers that differ by less than 0.5 %."""
    if a == b:
        return True
    try:
        x, y = float(a), float(b)
    except ValueError:
        return False
    m = max(abs(x), abs(y))
    return m == 0 or abs(x - y) / m < SAME_TOLERANCE


@dataclass
class Merged:
    """@brief Result of merging one table."""

    header: list[str]
    rows: list[dict[str, str]]
    conflicts: list[tuple[str, str, str]]  # (entry, here, incoming)
    added: int = 0
    replaced: int = 0

    @property
    def changed(self) -> bool:
        """@brief ``True`` when the merged table differs from the study's table."""
        return bool(self.added or self.replaced)


def merge_table(
    dst: tuple[list[str], list[dict[str, str]]],
    src: tuple[list[str], list[dict[str, str]]],
    key,  # type: ignore[no-untyped-def]
    value: str,
    prefer: str,
) -> Merged:
    """@brief Merge the rows of an incoming model table into the study's table.

    The study's rows stay; an incoming row is added when the study has no row with its key; when both have the
    key and the values differ it is a conflict, resolved by ``prefer``.

    @param dst Header and rows of the study's file.
    @param src Header and rows of the incoming file (already mapped to this study's tag names).
    @param key Function row -> key (``None`` = row is not imported).
    @param value Name of the column that is compared.
    @param prefer ``existing`` or ``incoming``.
    @return The merged table and the conflicts found.
    """
    header = list(dst[0]) or list(src[0])
    for h in src[0]:
        if h not in header:
            header.append(h)
    rows = [dict(r) for r in dst[1]]
    index = {}
    for i, r in enumerate(rows):
        k = key(r)
        if k is not None:
            index.setdefault(k, i)
    m = Merged(header, rows, [])
    for r in src[1]:
        k = key(r)
        if k is None:
            continue
        if k not in index:
            rows.append(dict(r))
            index[k] = len(rows) - 1
            m.added += 1
        elif not _same_number(rows[index[k]].get(value, ""), r.get(value, "")):
            m.conflicts.append((" ".join(str(x) for x in k), rows[index[k]].get(value, ""), r.get(value, "")))
            if prefer == "incoming":
                rows[index[k]] = dict(r)
                m.replaced += 1
    return m


def model_merge(ctx: Ctx, other: Study, tagmap: dict[str, str], prefer: str) -> dict[Path, Merged]:
    """@brief Merge every model file of the folder into this study's model files.

    @param ctx Command context.
    @param other The folder.
    @param tagmap Source tag name to target tag name for the tags that are imported.
    @param prefer ``existing`` or ``incoming`` for conflicts.
    @return Target file to merge result (only files whose content changes, and conflict reports for all).
    """
    mine, theirs = ctx.model.dir, other.timings_dir
    out: dict[Path, Merged] = {}

    def mapped(rows, col):  # type: ignore[no-untyped-def]
        keep = []
        for r in rows:
            if col and r.get(col) in tagmap:
                r = {**r, col: tagmap[r[col]]}
            elif col and r.get(col):
                continue
            keep.append(r)
        return keep

    spec = {
        "model.csv": (lambda r: (r.get("kind", ""), r.get("key", "")), "value"),
        "nodeSpeed.csv": (lambda r: (r.get("node", ""),), "speed"),
        "contention.csv": (lambda r: (r.get("node", ""), r.get("copies", "")), "slowdown"),
        "speedup.csv": (lambda r: (r.get("node", ""), r.get("ranks", "")), "speedup"),
        "scaling.csv": (lambda r: (r.get("tag", ""), r.get("ranks", "")), "speedup"),
    }
    for name in MODEL_FILES:
        src_head, src_rows = read_table(theirs / name)
        if not src_rows:
            continue
        key, value = spec[name]
        if name == "model.csv":  # learned costs belong to a tag: rename the key of kind=tag rows
            fixed = []
            for r in src_rows:
                if r.get("kind") == "tag":
                    if r.get("key") not in tagmap:
                        continue
                    r = {**r, "key": tagmap[r["key"]]}
                fixed.append(r)
            src_rows = fixed
        elif name == "scaling.csv":
            src_rows = mapped(src_rows, "tag")
        m = merge_table(read_table(mine / name), (src_head, src_rows), key, value, prefer)
        out[mine / name] = m
    return out


# ----------------------------------------------------------------------
# the command
# ----------------------------------------------------------------------
def _target_tag(ctx: Ctx) -> str:
    """@brief The ``--tag`` value (one tag of this study that receives all cases), or ``""``."""
    wanted = ctx.args.tag or []
    if len(wanted) > 1:
        raise UserError(
            f"--tag takes one tag here: the tag of this study that receives the cases (got: {' '.join(wanted)})"
        )
    if not wanted:
        return ""
    t = wanted[0]
    if not valid_name(t):
        raise UserError(f"invalid tag name: '{t}'")
    if not ctx.study.tagged:
        raise UserError(
            "--tag does not apply: this study has no tags (tag false): the cases go to the main folder"
        )
    try:
        ctx.study.tag(t)
    except ConfigError as exc:
        raise UserError(
            str(exc), f"tags here: {' '.join(ctx.study.tag_names)}; create the tag first"
        ) from exc
    return t


def _dest_resolver(ctx: Ctx, other: Study, target: str):  # type: ignore[no-untyped-def]
    """@brief Function that gives the receiving tag for a tag of the folder (the target-tag semantics)."""
    study = ctx.study
    here = ", ".join(study.tag_names)

    def dest_for(src_tag: str) -> str:
        if not study.tagged:
            if other.tagged:
                raise UserError(
                    f"the folder is a tagged study (tag {src_tag}) and this study has no tags: not supported",
                    "make this study tagged first, or append the cases of one tag by hand",
                )
            return "main"
        if target:
            return target
        if not other.tagged:
            raise UserError(
                "the folder has no tags, and this study has tags: say which tag receives the cases",
                f"example:  allParametric --append-from <folder> --tag <tag>   (tags here: {here})",
            )
        if src_tag not in study.tag_names:
            raise UserError(
                f"this study has no tag '{src_tag}' (the folder has it)",
                f"tags here: {here}; create it, or put all cases in one tag of this study:  --tag <tag>",
            )
        return src_tag

    return dest_for


def _assign(rows: list[Row], study: Study, action: str) -> list[Row]:
    """@brief Give the new numbers (duplicates are skipped or kept as ``action`` says); return the order used."""
    order = sorted(rows, key=lambda r: (r.number, r.src_tag, natural_key(r.old)))
    nxt = max([c.number for c in all_cases(study)] + sorted(foreign_numbers(study)), default=0) + 1
    for r in order:
        r.new, r.action = "", "copy"
        if r.dup_of and action == "skip":
            r.action = "skip"
            continue
        r.new = f"{study.prefix}{nxt}"
        nxt += 1
    return order


def _find_duplicates(rows: list[Row], study: Study) -> None:
    """@brief Mark cases whose tag and parameter values exist already in the receiving tag."""
    have: dict[str, dict[str, str]] = {}
    for dest in {r.dest for r in rows}:
        _, mrows = read_matrix(Store(study, study.tag(dest)).matrix_file)
        have[dest] = {
            canon({k: v for k, v in m.items() if k != "caseName"}): m.get("caseName", "") for m in mrows
        }
    for r in rows:
        r.dup_of = have[r.dest].get(r.canon, "") if r.cols else ""


def _show_plan(ctx: Ctx, order: list[Row], title: str = "Append plan") -> None:
    """@brief Print the plan: where every case goes, its new name, duplicates."""
    ui = ctx.ui
    ui.title(title)
    rows = []
    for r in order:
        if r.action == "skip":
            note = f"duplicate of {r.dup_of}: skipped"
        else:
            note = " ".join(f"{k}={v}" for k, v in sorted(r.cols.items()) if v)[:60]
            if r.dup_of:
                note += f"  (same as {r.dup_of}, kept)"
        rows.append([r.old, r.src_tag, r.new or "-", r.dest, r.state, note])
    ui.table("Cases", ["old", "old tag", "new", "new tag", "state", "parameters / note"], rows[:200])
    if len(rows) > 200:
        ui.info(f"... and {len(rows) - 200} more")


def cmd_append_from(ctx: Ctx) -> int:
    """@brief ``--append-from DIR``: add the cases of another study to this one (see the module text).

    @param ctx Command context.
    @return Exit code.
    """
    study, ui, a = ctx.study, ctx.ui, ctx.args
    src_dir = Path(a.append_from).expanduser()
    if not src_dir.is_dir():
        raise UserError(f"not a folder: {src_dir}")
    try:
        other = Study(src_dir)
    except ConfigError as exc:
        raise UserError(f"cannot read {src_dir}: {exc}") from exc
    if other.root == study.root:
        raise UserError("the folder to append is this study itself")
    lock = other.root / "parametricSuite" / "study.lock"
    if lock.is_file():
        with file_lock(lock, blocking=False) as got:
            if not got:
                raise UserError(
                    "the folder is in use by a running study (its study lock is held)",
                    "wait until it has finished",
                )
    target = _target_tag(ctx)
    warn_gaps(ctx, "before appending")

    scan = scan_source(other, _dest_resolver(ctx, other, target))
    if scan.bad_names:
        ui.warn(f"{scan.bad_names} case/tag name(s) with unusual characters were ignored")
    if scan.other_prefix:
        ui.warn(f"{scan.other_prefix} case(s) ignored: their name is not {other.prefix}<number>")
    rows = scan.rows
    if not rows:
        raise UserError(
            f"nothing to append: no cases found in {src_dir}", "expected paramDatabase/caseMatrix.csv"
        )
    _find_duplicates(rows, study)
    for r in rows:
        if r.dup_of is None:
            r.dup_of = ""

    # ---- numbers (as if duplicates are kept), so the plan can be shown before any question ----
    dup_action = a.on_duplicate or ""
    order = _assign(rows, study, dup_action or "keep")
    tagmap = {r.src_tag: r.dest for r in rows}
    prefer = a.prefer_model or ""
    merges = model_merge(ctx, other, tagmap, "existing")
    conflicts = [(f.name, *c) for f, m in merges.items() for c in m.conflicts]

    _show_plan(ctx, order)
    ndup = sum(1 for r in rows if r.dup_of)
    ui.kv(
        [
            ("From", src_dir),
            ("Into", study.root),
            ("Cases", f"{len(rows)} found, {ndup} already exist in the receiving tag"),
            (
                "Model",
                f"{sum(1 for m in merges.values() if m.added or m.conflicts)} file(s) to merge, "
                f"{len(conflicts)} conflicting entr{'y' if len(conflicts) == 1 else 'ies'}",
            ),
        ]
    )
    if conflicts:
        ui.table(
            "The two models disagree",
            ["file", "entry", "this study", "the folder"],
            [list(c) for c in conflicts],
        )

    # ---- the questions (after the plan) ----
    if ndup and not dup_action:
        if ctx.dry:
            dup_action = "keep"
            ui.info(
                "dry run: shown as if the duplicates are kept (a real run asks, or use --on-duplicate keep|skip)"
            )
        elif ctx.yes:
            dup_action = "keep"
            ui.info("-y given: the duplicates are kept as new cases (--on-duplicate skip leaves them out)")
        else:
            ans = ui.choose(
                "[k] keep them as new cases   [s] skip them   (Enter cancels)  Your choice [k/s]:", "ks"
            )
            if ans is None:
                if not sys.stdin.isatty():
                    raise UserError(
                        f"{ndup} case(s) exist already and there is no terminal to ask",
                        "say what to do:  --on-duplicate keep   or   --on-duplicate skip",
                    )
                raise UserError("cancelled; nothing was changed")
            dup_action = "keep" if ans == "k" else "skip"
    dup_action = dup_action or "keep"
    if conflicts and not prefer:
        if ctx.dry:
            prefer = "existing"
            ui.info("dry run: shown as if this study's values are kept")
        elif ctx.yes:
            prefer = "existing"
            ui.info(
                "-y given: this study's values are kept (--prefer-model incoming takes those of the folder)"
            )
        else:
            ans = ui.choose(
                "[e] keep the values of this study   [i] take the values of the folder  [e/i]:", "ei"
            )
            if ans is None:
                if not sys.stdin.isatty():
                    raise UserError(
                        f"{len(conflicts)} model entr(y/ies) differ and there is no terminal to ask",
                        "say which to keep:  --prefer-model existing   or   --prefer-model incoming",
                    )
                raise UserError("cancelled; nothing was changed")
            prefer = "existing" if ans == "e" else "incoming"
    prefer = prefer or "existing"
    merges = model_merge(ctx, other, tagmap, prefer)
    order = _assign(rows, study, dup_action)
    copy = [r for r in order if r.action == "copy"]
    if not copy:
        ui.ok("nothing to append: every case of the folder exists already")
        return 0
    if ndup:
        _show_plan(ctx, order, "Final plan")
    ui.info(
        f"{len(copy)} case(s) to append: {copy[0].new} .. {copy[-1].new}"
        + (f"; {len(order) - len(copy)} duplicate(s) skipped" if len(copy) < len(order) else "")
    )
    for r in copy:
        d = study.tag(r.dest).study_dir / r.new
        if d.exists():
            raise UserError(
                f"case name {r.new} is already taken on disk: {d}", "remove the stray folder first"
            )
    if ctx.dry:
        ui.info("dry run; nothing was changed")
        return 0
    if not ui.confirm(f"append these {len(copy)} case(s) now?", ctx.yes):
        raise UserError("aborted; nothing was changed")

    apply_import(ctx, other, src_dir, copy, merges, dup_action, prefer, len(order) - len(copy))
    return 0


def apply_import(
    ctx: Ctx,
    other: Study,
    src_dir: Path,
    copy: list[Row],
    merges: dict[Path, Merged],
    dup_action: str,
    prefer: str,
    skipped: int,
) -> None:
    """@brief Do the import under a journal; any failure or interrupt rolls everything back.

    @param ctx Command context.
    @param other The folder.
    @param src_dir The folder path.
    @param copy Cases to copy, with their new names.
    @param merges Model files to write.
    @param dup_action ``keep`` or ``skip`` (for the history).
    @param prefer ``existing`` or ``incoming`` (for the history).
    @param skipped Number of skipped duplicates.
    """
    study, ui = ctx.study, ctx.ui
    j = Journal(study.root, src_dir, [ctx.model.dir])
    pid = os.getpid()
    try:
        # ---- the files of the cases ----
        for r in copy:
            tag, ot = study.tag(r.dest), other.tag(r.src_tag)
            so, sm = Store(other, ot), Store(study, tag)
            if (ot.study_dir / r.old).is_dir():
                dst = tag.study_dir / r.new
                j.created(dst)
                tag.study_dir.mkdir(parents=True, exist_ok=True)
                shutil.copytree(ot.study_dir / r.old, dst, symlinks=True)
            j.tick()
            if (ot.log_dir / f"{r.old}.log").is_file():
                dst = tag.log_dir / f"{r.new}.log"
                j.created(dst)
                tag.log_dir.mkdir(parents=True, exist_ok=True)
                shutil.copy2(ot.log_dir / f"{r.old}.log", dst)
            st = read_kv(so.status_file(r.old))
            if st:
                j.created(sm.status_file(r.new))
                write_kv(sm.status_file(r.new), st)
            j.tick()

        # ---- the tables, staged next to their targets ----
        staged: list[tuple[Path, Path]] = []

        def stage(target: Path, header: list[str], rows: list[dict[str, str]]) -> None:
            tmp = target.with_name(f"{target.name}.append.{pid}")
            j.created(tmp)
            target.parent.mkdir(parents=True, exist_ok=True)
            write_csv(tmp, header, rows)
            staged.append((tmp, target))

        for dest in sorted({r.dest for r in copy}):
            tag = study.tag(dest)
            head, mrows = read_matrix(Store(study, tag).matrix_file)
            head = head or ["caseName", *tag.param_names]
            for r in copy:
                if r.dest != dest:
                    continue
                for k in r.cols:
                    if k not in head:
                        head.append(k)
                mrows.append({"caseName": r.new, **r.cols})
            stage(Store(study, tag).matrix_file, head, mrows)
        for target, m in merges.items():
            if m.changed:
                stage(target, m.header, m.rows)
        # the timing history: the observations of the appended cases under their new names
        omap = {(r.src_tag, r.old): r for r in copy}
        ohead, orows = read_table(ctx.model.obs_file)
        shead, srows = read_table(other.timings_dir / "observations.csv")
        add = []
        for o in srows:
            r = omap.get((o.get("tag", ""), o.get("case", "")))
            if r:
                add.append({**o, "tag": r.dest, "case": r.new})
        if add:
            head = ohead or shead
            stage(ctx.model.obs_file, head, orows + add)

        # ---- replace (the old files are kept in backup/) ----
        targets = [t for _, t in staged]
        for t in targets:
            j.backup(t)
        for r_dest in sorted({r.dest for r in copy}):
            j.backup(Store(study, study.tag(r_dest)).table_file)
        j.tick()
        for tmp, target in staged:
            j.tick()
            os.replace(tmp, target)
        for r_dest in sorted({r.dest for r in copy}):
            Store(study, study.tag(r_dest)).rebuild_table()
        j.tick()
        j.commit([(r.old, r.src_tag, r.new, r.dest) for r in copy])
    except BaseException:
        ui.error("the append did not finish; undoing it")
        for p in rollback(study.root, j.dir):
            ui.error(p)
        ctx.log_history([f"failed and rolled back: nothing was added (from {src_dir})"])
        raise
    ctx.model.load()
    ctx.log_history(
        [
            f"from {src_dir}: {len(copy)} case(s) {copy[0].new} .. {copy[-1].new}; "
            f"duplicates {dup_action}, {skipped} skipped; model conflicts: {prefer}",
            f"undo information: {j.dir.relative_to(study.root)}",
            *[f"  {r.dest}: {r.old} -> {r.new}" for r in copy[:10]],
            *(
                [f"  ... and {len(copy) - 10} more (parametricImport has the full list)"]
                if len(copy) > 10
                else []
            ),
        ]
    )
    ui.ok(f"{len(copy)} case(s) added ({copy[0].new} .. {copy[-1].new}); {len(add)} observation(s) added")
