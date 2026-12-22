"""@file commands_notes.py
@brief ``-o`` add an observation, ``-O`` read them, ``--pdf`` make a PDF of them, ``--pdf-template-init``."""

from __future__ import annotations

import os
import shutil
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
    elif obs.interactive():
        if ctx.dry:
            ui.info("would open vim on the observations")
            return 0
        try:
            added, changed, status = obs.edit_in_vim(ctx.root, ctx.study.settings.tz, scope, ui.info)
        except RuntimeError as exc:
            raise UserError(str(exc)) from exc
        if added or changed:
            ctx.log_history([f"observations: {added} added, {changed} changed ({scope or 'study'})"])
            ui.ok(f"{status}; {added} added, {changed} changed  (-O shows them, --pdf makes a PDF)")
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
    ctx.log_history([f"observation {e.number} added ({e.scope})"])
    ui.ok(
        f"observation {e.number} appended to {obs.file_of(ctx.root).name}  (-O shows them, --pdf makes a PDF)"
    )
    return 0


def _build(ctx: Ctx, out: Path, only_notes: bool) -> tuple[dict[str, str], str, int]:
    """@brief Make the PDF (template, theme, ``--about`` filter); returns ``(identification, template source, notes)``."""
    a = ctx.args
    try:
        tpl, src = obs.load_template(ctx.root, a.pdf_template)
        if only_notes:
            tpl["sections"] = ["observations"]
            tpl["intro"] = ""
        entries = [e for e in obs.read(ctx.root) if obs.matches(e, a.about or [])]
        if only_notes and isinstance(a.observations, int) and a.observations > 0:
            entries = entries[-a.observations :]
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


def cmd_observations(ctx: Ctx) -> int:
    """@brief ``-O [N]``: the observations rendered (markdown) as a preview in the PDF viewer; in the terminal without one."""
    a, ui = ctx.args, ctx.ui
    entries = [e for e in obs.read(ctx.root) if obs.matches(e, a.about or [])]
    if not entries:
        ui.info("no observations yet: write one with  allParametric -o")
        return 0
    n = a.observations if isinstance(a.observations, int) and a.observations > 0 else 0
    if n:
        entries = entries[-n:]
    if not a.text and not a.no_open and _viewer_possible():
        import tempfile

        fd, name = tempfile.mkstemp(prefix="allParametric-observations-", suffix=".pdf")
        os.close(fd)
        _build(ctx, Path(name), True)
        if obs.open_viewer(Path(name)):
            ui.ok(f"preview opened in the PDF viewer ({len(entries)} observation(s)): {name}")
            return 0
    for e in entries:
        ui.console.print(Text(f"#{e.number}  {e.when}  {e.who}  [{e.scope}]", style=ui.style("title")))
        ui.console.print(Markdown(e.body))
        ui.console.print()
    return 0


def _viewer_possible() -> bool:
    """@brief Is there a terminal, a display and an opener?"""
    return bool(
        sys.stdout.isatty()
        and (os.environ.get("DISPLAY") or os.environ.get("WAYLAND_DISPLAY"))
        and any(shutil.which(x) for x in ("xdg-open", "gio", "open"))
    )


def cmd_pdf(ctx: Ctx) -> int:
    """@brief ``--pdf [FILE]``: PDF of the study identification, its tags and cases and the observations; opened afterwards."""
    a, ui = ctx.args, ctx.ui
    out = Path(a.pdf) if isinstance(a.pdf, str) else ctx.root / "parametricObservations.pdf"
    if ctx.dry:
        ui.info(f"would write {out}")
        return 0
    ident, src, n = _build(ctx, out, False)
    ctx.log_history([f"observation PDF written: {out.name} ({n} observation(s))"])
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
