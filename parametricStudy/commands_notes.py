"""@file commands_notes.py
@brief ``-o`` add an observation, ``-O`` read them, ``--pdf`` make a PDF of them, ``--pdf-template-init``."""

from __future__ import annotations

import sys
from pathlib import Path

from rich.markdown import Markdown
from rich.text import Text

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
    else:
        known = [t.name for t in ctx.study.tags]
        hint = f"     Tags: {', '.join(known)}.  Cases: -P lists them; say which with --about.\n"
        try:
            text = obs.from_editor(hint=hint)
        except RuntimeError as exc:
            raise UserError(str(exc)) from exc
    if not text:
        ui.warn("empty observation: nothing was written")
        return 1
    if ctx.dry:
        ui.info(f"would append to {obs.file_of(ctx.root).name}: {text.splitlines()[0][:70]}")
        return 0
    e = obs.append(ctx.root, ctx.study.settings.tz, text, scope)
    ctx.log_history([f"observation {e.number} added ({e.scope})"])
    ui.ok(
        f"observation {e.number} appended to {obs.file_of(ctx.root).name}  (-O shows them, --pdf makes a PDF)"
    )
    return 0


def cmd_observations(ctx: Ctx) -> int:
    """@brief ``-O [N]``: show the observations (newest N, default all), optionally only those ``--about`` cases or tags."""
    a, ui = ctx.args, ctx.ui
    entries = [e for e in obs.read(ctx.root) if obs.matches(e, a.about or [])]
    if not entries:
        ui.info("no observations yet: write one with  allParametric -o 'text'")
        return 0
    n = a.observations if isinstance(a.observations, int) and a.observations > 0 else 0
    if n:
        entries = entries[-n:]
    for e in entries:
        ui.console.print(Text(f"#{e.number}  {e.when}  {e.who}  [{e.scope}]", style=ui.style("title")))
        ui.console.print(Markdown(e.body))
        ui.console.print()
    return 0


def cmd_pdf(ctx: Ctx) -> int:
    """@brief ``--pdf [FILE]``: PDF of the study identification, its cases and the observations."""
    a, ui = ctx.args, ctx.ui
    try:
        tpl, src = obs.load_template(ctx.root, a.pdf_template)
    except ValueError as exc:
        raise UserError(
            str(exc), "allParametric --pdf-template-init writes a template to start from"
        ) from exc
    entries = [e for e in obs.read(ctx.root) if obs.matches(e, a.about or [])]
    out = Path(a.pdf) if isinstance(a.pdf, str) else ctx.root / "parametricObservations.pdf"
    if ctx.dry:
        ui.info(f"would write {out} with {len(entries)} observation(s), template: {src}")
        return 0
    try:
        ident = obs.build_pdf(ctx.study, entries, out, tpl, src, ctx.ui.theme)
    except ValueError as exc:
        raise UserError(f"template: {exc}") from exc
    except ImportError as exc:
        raise UserError(
            f"the PDF needs the python packages reportlab and markdown-it-py ({exc})",
            "pip install reportlab markdown-it-py",
        ) from exc
    ctx.log_history([f"observation PDF written: {out.name} ({len(entries)} observation(s))"])
    ui.ok(f"PDF written: {out}  ({len(entries)} observation(s), template: {src}, source {ident['Source']})")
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
