"""@file commands_notes.py
@brief ``-o`` add an observation (vim), ``--pdf`` make a PDF of them, ``--pdf-template-init``."""

from __future__ import annotations

import sys
from pathlib import Path

from . import noterefs
from . import observations as obs
from .commands_run import case_names_planned
from .context import Ctx, UserError
from .store import Store


def _scope(ctx: Ctx) -> str:
    """@brief The ``--about`` words (cases and tags); unknown ones only warn: a note must never be lost over a typo."""
    words = list(ctx.args.about or [])
    if not words:
        return ""
    known = {t.name for t in ctx.study.tags}
    for t in ctx.study.tags:
        known |= {c for c, _ in Store(ctx.study, t).matrix()}
    known |= case_names_planned(ctx)
    for w in words:
        if w not in known and w.split("/")[-1] not in known:
            ctx.ui.warn(f"'{w}' is neither a tag nor a case (now or planned); written as typed")
    return " ".join(words)


def _pin(ctx: Ctx) -> None:
    """@brief Pin the tag and case references of the notes (see :mod:`noterefs`); say what could not be pinned."""
    n, problems = noterefs.pin_file(ctx.root, ctx.study)
    for p in problems:
        ctx.ui.warn(p)
    if n:
        ctx.ui.info(
            f"{n} note(s): references to cases pinned to their parameter values (they follow a renumbering)"
        )


def cmd_observe(ctx: Ctx) -> int:
    """@brief ``-o [TEXT]``: append an observation (markdown); typed in the editor or on standard input when TEXT is left out."""
    a, ui = ctx.args, ctx.ui
    scope = _scope(ctx)
    if a.from_file:
        src = sys.stdin if a.from_file == "-" else None
        try:
            text = obs.clean_text(src.read() if src else Path(a.from_file).expanduser().read_text())
        except OSError as exc:
            raise UserError(f"cannot read {a.from_file}: {exc.strerror}") from exc
    elif a.observe:
        text = a.observe.replace("\\n", "\n")
    elif obs.interactive():
        if ctx.dry:
            ui.info("would open vim on the observations")
            return 0
        try:
            added, changed, status = obs.edit_in_vim(ctx.root, ctx.study.settings.tz, scope, ui.info)
        except RuntimeError as exc:
            raise UserError(str(exc)) from exc
        if added or changed:
            _pin(ctx)
            ctx.log_history([f"observations: {added} added, {changed} changed ({scope or 'study'})"])
            ui.ok(f"{status}; {added} added, {changed} changed  (--pdf renders them as a PDF)")
        else:
            ui.info(status)
        return 0
    else:
        text = obs.clean_text(sys.stdin.read())
    if not text:
        ui.warn("empty observation: nothing was written")
        return 1
    if ctx.dry:
        ui.info(f"would append to {obs.file_of(ctx.root).name}: {text.splitlines()[0][:70]}")
        return 0
    e = obs.append(ctx.root, ctx.study.settings.tz, text, scope)
    _pin(ctx)
    ctx.log_history([f"observation {e.number} added ({e.scope})"])
    ui.ok(f"observation {e.number} appended to {obs.file_of(ctx.root).name}  (--pdf renders them as a PDF)")
    return 0


def _build(ctx: Ctx, out: Path) -> tuple[dict[str, str], str, int]:
    """@brief Make the PDF (template, theme, ``--about`` filter); returns ``(identification, template source, notes)``."""
    a = ctx.args
    try:
        tpl, src = obs.load_template(ctx.root, a.pdf_template)
        entries = [e for e in obs.read(ctx.root) if obs.matches(e, a.about or [])]
        ident = obs.build_pdf(ctx.study, entries, out, tpl, src, ctx.ui.theme)
    except ValueError as exc:
        raise UserError(
            f"template: {exc}", "allParametric --pdf-template-init writes a template to start from"
        ) from exc
    except ImportError as exc:
        raise UserError(
            f"the PDF needs the python packages reportlab and markdown-it-py ({exc})",
            "pip install reportlab markdown-it-py",
        ) from exc
    return ident, src, len(entries)


def cmd_pdf(ctx: Ctx) -> int:
    """@brief ``--pdf [FILE]``: PDF of the study identification, its tags and cases and the observations; opened afterwards."""
    a, ui = ctx.args, ctx.ui
    out = Path(a.pdf) if isinstance(a.pdf, str) else ctx.root / "parametricObservations.pdf"
    if ctx.dry:
        ui.info(f"would write {out}")
        return 0
    ident, src, n = _build(ctx, out)
    ctx.log_history([f"observation PDF written: {out.name} ({n} observation(s))"])
    if "LaTeX" in ident:
        (ui.warn if "error" in ident["LaTeX"] or "not" in ident["LaTeX"] else ui.info)(ident["LaTeX"])
    ui.ok(f"PDF written: {out}  ({n} observation(s), template: {src}, source {ident['Source']})")
    if not a.no_open and obs.open_viewer(out):
        ui.info("opened in the PDF viewer")
    return 0


def cmd_pdf_template_init(ctx: Ctx) -> int:
    """@brief ``--pdf-template-init``: write ``system/observationTemplate.json`` (never over an existing one)."""
    f = ctx.root / "system" / "observationTemplate.json"
    if f.exists():
        raise UserError(f"{f} exists already", "edit it, or delete it to get the built-in template back")
    if ctx.dry:
        ctx.ui.info(f"would write {f}")
        return 0
    obs.write_template(f)
    ctx.ui.ok(f"template written: {f}  (title, header/footer text, logo, page, font, colour, sections)")
    return 0
