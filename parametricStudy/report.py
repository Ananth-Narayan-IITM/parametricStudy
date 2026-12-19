"""@file report.py
@brief Run summaries on the console and the Excel workbook."""

from __future__ import annotations

from pathlib import Path

from openpyxl import Workbook
from openpyxl.formatting.rule import CellIsRule
from openpyxl.styles import Alignment, Border, Font, PatternFill, Side
from openpyxl.utils import get_column_letter

from .config import Study
from .context import Ctx
from .engine import Summary
from .model import Model
from .store import Store, all_cases, find_gaps, format_gaps, next_number
from .util import fmt_duration, natural_key, read_csv

HEAD_FILL = PatternFill("solid", fgColor="1F4E78")
HEAD_FONT = Font(bold=True, color="FFFFFF")
TITLE_FONT = Font(bold=True, size=14, color="1F4E78")
THIN = Side(style="thin", color="BFBFBF")
BORDER = Border(left=THIN, right=THIN, top=THIN, bottom=THIN)
STATUS_FILLS = {
    "DONE": "C6EFCE",
    "FAILED": "FFC7CE",
    "RUNNING": "BDD7EE",
    "PENDING": "FFEB9C",
    "TERMINATED": "E4DFEC",
    "SKIPPED": "D9D9D9",
}


def print_run_summary(ctx: Ctx, s: Summary, wall: float) -> None:
    """@brief Closing table of a run: counts, lead time, prediction quality.

    @param ctx Command context.
    @param s The engine summary.
    @param wall Wall-clock seconds of the run.
    """
    ui = ctx.ui
    ui.title("Run finished")
    rows = [
        ("scheduler", s.policy or "-"),
        ("done", s.done),
        ("failed", s.failed),
        ("terminated", s.terminated),
        ("not started", s.skipped),
        ("lead time", fmt_duration(wall)),
    ]
    if s.predicted:
        err = (s.predicted - wall) / wall * 100 if wall else 0
        rows.append(("predicted lead time", f"{fmt_duration(s.predicted)} ({err:+.0f} % against the actual)"))
    if s.errors_pct:
        mae = sum(abs(e) for e in s.errors_pct) / len(s.errors_pct)
        rows.append(("estimate error per case", f"mean {mae:.0f} % over {len(s.errors_pct)} case(s)"))
    ui.kv(rows)
    for w in s.warnings:
        ui.warn(w)
    (ui.ok if s.ok else ui.warn)(
        "all cases finished"
        if s.ok
        else "some cases did not finish; parametricStudy -l shows which, -r repeats them"
    )


def _style_header(ws, row: int, ncols: int) -> None:
    """@brief Style a header row."""
    for c in range(1, ncols + 1):
        cell = ws.cell(row=row, column=c)
        cell.fill, cell.font, cell.border = HEAD_FILL, HEAD_FONT, BORDER
        cell.alignment = Alignment(horizontal="center", vertical="center", wrap_text=True)


def _autowidth(ws, minimum: int = 8, maximum: int = 48) -> None:
    """@brief Fit column widths to the content."""
    for col in ws.columns:
        width = max((len(str(c.value)) for c in col if c.value is not None), default=0) + 2
        ws.column_dimensions[get_column_letter(col[0].column)].width = max(minimum, min(maximum, width))


def _table_sheet(ws, header: list[str], rows: list[list[object]], status_col: str | None = None) -> None:
    """@brief Fill a sheet with a styled table, frozen header and filter."""
    ws.append(header)
    _style_header(ws, 1, len(header))
    for r in rows:
        ws.append(r)
    for row in ws.iter_rows(min_row=2, max_row=ws.max_row, max_col=len(header)):
        for c in row:
            c.border = BORDER
    ws.freeze_panes = "A2"
    if rows:
        ws.auto_filter.ref = f"A1:{get_column_letter(len(header))}{ws.max_row}"
    if status_col and status_col in header and rows:
        col = get_column_letter(header.index(status_col) + 1)
        rng = f"{col}2:{col}{ws.max_row}"
        for state, color in STATUS_FILLS.items():
            ws.conditional_formatting.add(
                rng,
                CellIsRule(
                    operator="equal",
                    formula=[f'"{state}"'],
                    fill=PatternFill("solid", bgColor=color, fgColor=color),
                ),
            )
    _autowidth(ws)


def export_excel(study: Study, model: Model, path: Path) -> Path:
    """@brief Write the workbook: Summary, Cases, one sheet per tag, Timings, Nodes.

    The file is written to a temporary name and renamed, so a workbook that is
    open in a viewer is never left half-written.

    @param study The study.
    @param model Its timing model.
    @param path Destination ``.xlsx``.
    @return The path written.
    @throws OSError when the destination cannot be written.
    """
    wb = Workbook()
    ws = wb.active
    ws.title = "Summary"
    ws["A1"] = f"Parametric study: {study.root.name}"
    ws["A1"].font = TITLE_FONT
    counts: dict[str, int] = {}
    for t in study.tags:
        for s in Store(study, t).states().values():
            counts[s] = counts.get(s, 0) + 1
    info = [
        ("Folder", str(study.root)),
        ("Case prefix", study.prefix),
        ("Cases", sum(counts.values())),
        ("Next free case number", next_number(study)),
        ("Number gaps", format_gaps(find_gaps(study)) or "none"),
        ("Scheduler", study.settings.scheduling),
        ("Nodes", ", ".join(n.name for n in study.nodes)),
    ]
    r = 3
    for k, v in info:
        ws.cell(row=r, column=1, value=k).font = Font(bold=True)
        ws.cell(row=r, column=2, value=v)
        r += 1
    r += 1
    ws.cell(row=r, column=1, value="Status")
    ws.cell(row=r, column=2, value="Cases")
    _style_header(ws, r, 2)
    for state in ("DONE", "RUNNING", "PENDING", "FAILED", "TERMINATED", "SKIPPED"):
        r += 1
        a = ws.cell(row=r, column=1, value=state)
        a.fill = PatternFill("solid", fgColor=STATUS_FILLS[state])
        ws.cell(row=r, column=2, value=counts.get(state, 0))
    _autowidth(ws)

    all_rows: list[list[object]] = []
    header: list[str] = []
    for t in study.tags:
        rows = read_csv(Store(study, t).table_file)
        if not rows:
            continue
        cols = list(rows[0].keys())
        sheet = wb.create_sheet(t.name[:31])
        data = [
            [_cell(c, r.get(c, "")) for c in cols]
            for r in sorted(rows, key=lambda x: natural_key(x["caseName"]))
        ]
        _table_sheet(sheet, cols, data, "status")
        header = header or ["caseName", "tag", "status", "node", "elapsedTime (s)"]
        for r in rows:
            all_rows.append([_cell(c, r.get(c, "")) for c in header])
    cs = wb.create_sheet("Cases", 1)
    _table_sheet(cs, header or ["caseName"], sorted(all_rows, key=lambda x: natural_key(str(x[0]))), "status")

    ob = wb.create_sheet("Timings")
    obs = read_csv(model.obs_file)
    cols = ["epoch", "tag", "case", "node", "ranks", "cells", "wall", "est", "status", "params"]
    _table_sheet(ob, cols, [[_cell(c, o.get(c, "")) for c in cols] for o in obs], "status")

    nd = wb.create_sheet("Nodes")
    rows = []
    for n in study.nodes:
        err, cnt = model.mape(n.name)
        rows.append(
            [
                n.name,
                n.transport,
                round(model.speed(n.name), 3),
                model.speed_source(n.name),
                cnt,
                round(err * 100, 1),
            ]
        )
    _table_sheet(nd, ["node", "transport", "speed", "speed from", "predictions", "mean error %"], rows)

    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.tmp")
    wb.save(tmp)
    tmp.replace(path)
    return path


def _cell(col: str, value: str) -> object:
    """@brief Convert CSV text to a number where it is one."""
    if col in ("caseName", "tag", "status", "node", "case", "params", "runTag", "runComment", "authorNote"):
        return value
    try:
        f = float(value)
        return int(f) if f.is_integer() and "." not in value and "e" not in value.lower() else f
    except ValueError:
        return value


_ = all_cases
