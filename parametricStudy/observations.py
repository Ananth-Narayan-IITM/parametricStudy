"""@file observations.py
@brief The observation log: markdown notes of the user, append-only, and a PDF made from them.

Running many tags and looking back later is confusing without the notes of what was seen and done.  The notes live in
one markdown file of the study, ``parametricObservations.md``.  They are only ever *appended* (``-o``), at any time,
also while a run is going, and as often as wanted; nothing rewrites or deletes them (not even ``-x --all``).

File format (plain markdown, readable and editable with any editor)::

    # Observations: /path/to/study

    ## Observation 1 · 2026-12-22 08:10:00 · poisson@poisson · tag1/step3 step4
    Text in **markdown** ...

    ## Observation 2 · ...
"""

from __future__ import annotations

import fcntl
import getpass
import hashlib
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile
from dataclasses import dataclass
from pathlib import Path
from xml.sax.saxutils import escape

from . import __version__
from .util import fmt_time, now_epoch

FILE = "parametricObservations.md"
_HEAD = re.compile(r"^## Observation (\d+) · (.+?) · (.+?) · (.*)$")
HELP_TEXT = (
    "<!-- Write your observation in markdown below this line (lists, **bold**, `code`, tables, headings ...).\n"
    "     Lines inside this comment are dropped.  An empty text is not saved. -->\n"
)


@dataclass
class Entry:
    """@brief One observation."""

    number: int
    when: str
    who: str
    scope: str
    body: str


def file_of(root: Path) -> Path:
    """@brief The observation file of a study."""
    return root / FILE


def read(root: Path) -> list[Entry]:
    """@brief All observations, oldest first.

    @param root Study folder.
    @return Entries (empty when the file does not exist).
    """
    f = file_of(root)
    if not f.is_file():
        return []
    out: list[Entry] = []
    cur: Entry | None = None
    for ln in f.read_text(errors="replace").splitlines():
        m = _HEAD.match(ln)
        if m:
            cur = Entry(int(m.group(1)), m.group(2), m.group(3), m.group(4), "")
            out.append(cur)
        elif cur is not None:
            cur.body += ln + "\n"
    for e in out:
        e.body = e.body.strip("\n")
    return out


def clean_text(text: str) -> str:
    """@brief Remove the help comment of the editor template and surrounding blank lines."""
    return re.sub(r"<!--.*?-->", "", text, flags=re.S).strip()


def compose(root: Path, tz: str, text: str, scope: str) -> str:
    """@brief The markdown block of a new observation (numbered by the entries already there)."""
    n = (max((e.number for e in read(root)), default=0)) + 1
    try:
        who = f"{getpass.getuser()}@{socket.gethostname()}"
    except KeyError:
        who = f"unknown@{socket.gethostname()}"
    body = text.rstrip()
    return f"## Observation {n} · {fmt_time(now_epoch(), tz)} · {who} · {scope or 'study'}\n\n{body}\n"


def append(root: Path, tz: str, text: str, scope: str) -> Entry:
    """@brief Append an observation under an exclusive lock (safe when several people write at once).

    @param root Study folder.
    @param tz Time zone name.
    @param text Markdown text (not empty).
    @param scope Cases or tags the note is about; ``study`` when empty.
    @return The new entry.
    """
    f = file_of(root)
    f.parent.mkdir(parents=True, exist_ok=True)
    with open(f, "a+") as fh:
        fcntl.flock(fh, fcntl.LOCK_EX)
        if fh.tell() == 0:
            fh.write(
                f"# Observations: {root}\n\nAppend with  allParametric -o  (never rewritten by the tool).\n"
            )
        block = compose(root, tz, text, scope)
        fh.write("\n" + block)
        fh.flush()
        os.fsync(fh.fileno())
    return read(root)[-1]


def editor_command() -> list[str]:
    """@brief The editor to open: ``$VISUAL``, ``$EDITOR``, else the first one found on this PC.

    @return Command words, or an empty list when no editor exists.
    """
    for var in ("VISUAL", "EDITOR"):
        if os.environ.get(var, "").strip():
            return os.environ[var].split()
    for name in ("sensible-editor", "editor", "nano", "pico", "vim", "vi", "emacs"):
        if shutil.which(name):
            return [name]
    return []


def from_editor(initial: str = "", hint: str = "") -> str:
    """@brief Let the user write the text in an editor (so mistakes can be corrected); standard input without a terminal.

    @param initial Text placed in the editor after the help comment.
    @param hint Extra lines for the help comment (known tags and cases).
    @return The text without the help comment.
    @throws RuntimeError when a terminal exists but no editor can be found.
    """
    if sys.stdin.isatty() and sys.stdout.isatty():
        ed = editor_command()
        if not ed:
            raise RuntimeError("no text editor found: set EDITOR (for example  export EDITOR=nano)")
        help_text = HELP_TEXT.replace("-->\n", (hint + "-->\n") if hint else "-->\n")
        with tempfile.NamedTemporaryFile("w+", suffix=".md", delete=False) as tf:
            tf.write(help_text + initial)
            name = tf.name
        try:
            subprocess.run([*ed, name], check=False)
            return clean_text(Path(name).read_text())
        finally:
            Path(name).unlink(missing_ok=True)
    return clean_text(sys.stdin.read())


def matches(e: Entry, about: list[str]) -> bool:
    """@brief Does the observation concern one of the named cases or tags (whole words of its scope)?"""
    if not about:
        return True
    words = set(re.split(r"[\s,]+", e.scope))
    return any(a in words or a.split("/")[-1] in words or a.split("/")[0] in words for a in about)


def _inline(tokens) -> str:
    """@brief markdown-it inline tokens to the small XML of reportlab paragraphs."""
    out: list[str] = []
    for t in tokens or []:
        k = t.type
        if k == "text":
            out.append(escape(t.content))
        elif k in ("softbreak", "hardbreak"):
            out.append("<br/>")
        elif k == "code_inline":
            out.append(f'<font face="Courier">{escape(t.content)}</font>')
        elif k == "strong_open":
            out.append("<b>")
        elif k == "strong_close":
            out.append("</b>")
        elif k == "em_open":
            out.append("<i>")
        elif k == "em_close":
            out.append("</i>")
        elif k == "s_open":
            out.append("<strike>")
        elif k == "s_close":
            out.append("</strike>")
        elif k == "link_open":
            out.append(f'<link href="{escape(t.attrGet("href") or "", {chr(34): "&quot;"})}" color="blue">')
        elif k == "link_close":
            out.append("</link>")
        elif k == "html_inline":
            out.append(escape(t.content))
        elif k == "image":
            out.append(escape(t.content or "[image]"))
    return "".join(out)


def markdown_flowables(text: str, styles: dict, base: float, width: float) -> list:
    """@brief Convert markdown into reportlab flowables (headings, paragraphs, lists, code, quotes, tables, rules).

    @param text Markdown source.
    @param styles Paragraph styles by name (``body``, ``h1``..``h4``, ``code``, ``quote``).
    @param base Base font size.
    @param width Usable width in points (tables).
    @return Flowables.
    """
    from markdown_it import MarkdownIt
    from reportlab.lib import colors
    from reportlab.platypus import (
        HRFlowable,
        ListFlowable,
        ListItem,
        Paragraph,
        Preformatted,
        Spacer,
        Table,
        TableStyle,
    )

    md = MarkdownIt("commonmark").enable("table").enable("strikethrough")
    toks = md.parse(text)

    def block(i: int, end: int) -> tuple[list, int]:
        out: list = []
        while i < end:
            t = toks[i]
            k = t.type
            if k == "heading_open":
                level = min(int(t.tag[1]), 4)
                out.append(Paragraph(_inline(toks[i + 1].children), styles[f"h{level}"]))
                i += 3
            elif k == "paragraph_open":
                out.append(Paragraph(_inline(toks[i + 1].children), styles["body"]))
                i += 3
            elif k in ("fence", "code_block"):
                out.append(Preformatted(t.content.rstrip("\n"), styles["code"]))
                i += 1
            elif k == "hr":
                out.append(HRFlowable(width="100%", color=colors.lightgrey))
                i += 1
            elif k in ("bullet_list_open", "ordered_list_open"):
                close = k.replace("_open", "_close")
                j, depth = i + 1, 1
                while depth:
                    if toks[j].type == k:
                        depth += 1
                    elif toks[j].type == close:
                        depth -= 1
                    j += 1
                items = []
                m = i + 1
                while m < j - 1:
                    if toks[m].type == "list_item_open":
                        d, n = 1, m + 1
                        while d:
                            d += (toks[n].type == "list_item_open") - (toks[n].type == "list_item_close")
                            n += 1
                        inner, _ = block(m + 1, n - 1)
                        items.append(ListItem(inner or [Spacer(1, 1)]))
                        m = n
                    else:
                        m += 1
                kind = "bullet" if k == "bullet_list_open" else "1"
                out.append(ListFlowable(items, bulletType=kind, leftIndent=base * 1.6, bulletFontSize=base))
                i = j
            elif k == "blockquote_open":
                j, depth = i + 1, 1
                while depth:
                    depth += (toks[j].type == "blockquote_open") - (toks[j].type == "blockquote_close")
                    j += 1
                inner, _ = block(i + 1, j - 1)
                for f in inner:
                    if isinstance(f, Paragraph):
                        f.style = styles["quote"]
                out.extend(inner)
                i = j
            elif k == "table_open":
                j = i + 1
                rows: list[list] = []
                while toks[j].type != "table_close":
                    if toks[j].type == "tr_open":
                        row = []
                    elif toks[j].type in ("th_open", "td_open"):
                        row.append(Paragraph(_inline(toks[j + 1].children), styles["cell"]))
                    elif toks[j].type == "tr_close":
                        rows.append(row)
                    j += 1
                if rows:
                    tb = Table(rows, hAlign="LEFT", repeatRows=1)
                    tb.setStyle(
                        TableStyle(
                            [
                                ("GRID", (0, 0), (-1, -1), 0.4, colors.grey),
                                ("BACKGROUND", (0, 0), (-1, 0), colors.HexColor("#e8eef5")),
                                ("VALIGN", (0, 0), (-1, -1), "TOP"),
                            ]
                        )
                    )
                    out.append(tb)
                    out.append(Spacer(1, base * 0.6))
                i = j + 1
            else:
                i += 1
        return out, i

    flow, _ = block(0, len(toks))
    _ = width
    return flow


# ------------------------------------------------------------------------------------------------ PDF template
DEFAULT_TEMPLATE: dict[str, object] = {
    "title": "Parametric study: observations",
    "subtitle": "{study}: {ncases} cases in {ntags} tags ({done} done), {nobs} observations",
    "header": "{study}",
    "footer": "{program} {version} · {date} · page {page} of {pages}",
    "logo": "",
    "page": "A4",
    "orientation": "portrait",
    "font": "Helvetica",
    "fontSize": 10,
    "margin_mm": 16,
    "author": "",
    "colors": {},
    "sections": ["identification", "tags", "cases", "observations"],
    "intro": "",
    "tagBlock": "{tag.comment}\n\n*{tag.note}*",
    "placeholders": (
        "{study} {prefix} {tags} {ntags} {ncases} {done} {nobs} {user} {date} {program} {version} {page} {pages}; "
        "per tag: {TAGNAME.comment} {TAGNAME.note} {TAGNAME.runTag} {TAGNAME.type} {TAGNAME.ranks} "
        "{TAGNAME.parameters} {TAGNAME.cases} {TAGNAME.done}; inside tagBlock the current tag is {tag.NAME}"
    ),
}
TAG_FIELDS = ("name", "comment", "note", "runTag", "type", "ranks", "parameters", "cases", "done")


def load_template(root: Path, path: str | None) -> tuple[dict[str, object], str]:
    """@brief The PDF template: ``--pdf-template FILE``, else ``system/observationTemplate.json``, else the built-in one.

    @param root Study folder.
    @param path User-given template file or ``None``.
    @return ``(template, where it came from)``.
    @throws ValueError when the file is not a JSON object, has unknown keys or does not exist.
    """
    tpl = dict(DEFAULT_TEMPLATE)
    src = "built-in"
    f = Path(path).expanduser() if path else root / "system" / "observationTemplate.json"
    if f.is_file():
        try:
            data = json.loads(f.read_text())
        except json.JSONDecodeError as exc:
            raise ValueError(f"template {f}: not valid JSON ({exc})") from exc
        if not isinstance(data, dict):
            raise ValueError(f"template {f}: a JSON object is expected")
        unknown = sorted(set(data) - set(DEFAULT_TEMPLATE))
        if unknown:
            raise ValueError(
                f"template {f}: unknown key(s) {', '.join(unknown)}; known: {', '.join(DEFAULT_TEMPLATE)}"
            )
        tpl.update(data)
        src = str(f)
    elif path:
        raise ValueError(f"template {f} does not exist")
    return tpl, src


def write_template(path: Path) -> None:
    """@brief Write the built-in template as a starting point."""
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(DEFAULT_TEMPLATE, indent=2, ensure_ascii=False) + "\n")


def palette(theme: dict[str, str], override: dict[str, str] | None = None) -> dict[str, str]:
    """@brief The PDF colours (``#rrggbb``) taken from the allParametric theme, so the PDF looks like the terminal.

    @param theme Role-to-style mapping of the theme in use.
    @param override Colours of the template (``colors``) that replace single roles.
    @return Roles ``accent title headerBg headerFg tag node ok warn error done failed running pending terminated``.
    """
    from rich.style import Style

    def col(role: str, bg: bool = False, default: str = "#1f4e79") -> str:
        try:
            st = Style.parse(theme.get(role, ""))
            c = st.bgcolor if bg else st.color
            return c.get_truecolor().hex if c is not None else default
        except Exception:  # an unusual style: use the default colour
            return default

    out = {
        "accent": col("border"),
        "title": col("title", default="#8a2be2"),
        "headerBg": col("header", bg=True),
        "headerFg": "#ffffff",
        "tag": col("tag", default="#8a2be2"),
        "node": col("node"),
        "ok": col("ok", default="#2e8b57"),
        "warn": col("warn", default="#d4a017"),
        "error": col("error", default="#c0392b"),
        "done": col("done", default="#2e8b57"),
        "failed": col("failed", default="#c0392b"),
        "running": col("running", default="#1f78b4"),
        "pending": col("pending", default="#d4a017"),
        "terminated": col("terminated", default="#8a2be2"),
    }
    for k, v in (override or {}).items():
        if k in out:
            out[k] = str(v)
    return out


def tag_info(study, t) -> dict[str, str]:
    """@brief The placeholders of one tag (``{TAG.comment}`` ...)."""
    from .store import Store

    states = Store(study, t).states()
    done = sum(1 for v in states.values() if v == "DONE")
    return {
        "name": t.name,
        "comment": t.comment,
        "note": t.note,
        "runTag": t.run_tag,
        "type": t.study_type,
        "ranks": str(t.processors),
        "parameters": " ".join(t.param_names),
        "cases": str(len(states)),
        "done": f"{done}/{len(states)}",
    }


def fill(
    text: str, values: dict[str, str], tags: dict[str, dict[str, str]], current: str | None = None
) -> str:
    """@brief Replace ``{key}`` and ``{TAG.field}`` in ``text``.

    @param text Template text.
    @param values Global placeholders.
    @param tags Placeholders of every tag by tag name.
    @param current Tag name for ``{tag.field}`` (inside ``tagBlock``).
    @return The text with everything replaced.
    @throws ValueError for an unknown placeholder (the message lists the known ones).
    """

    def one(m: re.Match) -> str:
        key = m.group(1)
        if "." in key:
            name, field = key.split(".", 1)
            if name == "tag" and current:
                name = current
            if name not in tags:
                raise ValueError(f"placeholder {{{key}}}: no tag '{name}' (tags: {', '.join(tags)})")
            if field not in TAG_FIELDS:
                raise ValueError(
                    f"placeholder {{{key}}}: unknown field '{field}' (fields: {', '.join(TAG_FIELDS)})"
                )
            return tags[name][field]
        if key not in values:
            raise ValueError(f"placeholder {{{key}}} is unknown (known: {', '.join(sorted(values))})")
        return values[key]

    return re.sub(r"\{([A-Za-z0-9_.]+)\}", one, text)


def build_pdf(
    study,
    entries: list[Entry],
    out: Path,
    tpl: dict[str, object],
    tpl_src: str,
    theme: dict[str, str] | None = None,
) -> dict[str, str]:
    """@brief Write the observation PDF: colours of the allParametric theme, identification inside and in the properties.

    @param study The loaded study (:class:`~parametricStudy.config.Study`).
    @param entries Observations to print.
    @param out Destination file.
    @param tpl Template settings (:data:`DEFAULT_TEMPLATE` keys).
    @param tpl_src Where the template came from (printed in the identification block).
    @param theme The allParametric theme (``--theme``); the default one when ``None``.
    @return The identification fields (also stored as PDF title/subject/keywords).
    @throws ValueError for an unknown placeholder in the template.
    """
    from reportlab.lib import colors
    from reportlab.lib.pagesizes import A3, A4, LETTER, landscape
    from reportlab.lib.styles import ParagraphStyle
    from reportlab.lib.units import mm
    from reportlab.pdfgen import canvas as rl_canvas
    from reportlab.platypus import (
        BaseDocTemplate,
        Frame,
        Image,
        PageBreak,
        PageTemplate,
        Paragraph,
        Spacer,
        Table,
        TableStyle,
    )

    from .store import Store
    from .ui import DEFAULT_THEME

    pal = palette(theme or DEFAULT_THEME, tpl.get("colors") or {})  # type: ignore[arg-type]
    hx = colors.HexColor
    accent, tagc = hx(pal["accent"]), hx(pal["tag"])
    light = colors.Color(accent.red, accent.green, accent.blue, alpha=0.12)
    page = {"A4": A4, "A3": A3, "LETTER": LETTER}.get(str(tpl["page"]).upper(), A4)
    if str(tpl["orientation"]).lower() == "landscape":
        page = landscape(page)
    base = float(tpl["fontSize"])  # type: ignore[arg-type]
    font = str(tpl["font"])
    bold = f"{font}-Bold" if font in ("Helvetica", "Courier", "Times-Roman") else font
    margin = float(tpl["margin_mm"]) * mm  # type: ignore[arg-type]
    width = page[0] - 2 * margin

    def style(name: str, **kw) -> ParagraphStyle:
        kw.setdefault("fontName", font)
        kw.setdefault("fontSize", base)
        kw.setdefault("leading", kw["fontSize"] * 1.35)
        return ParagraphStyle(name, **kw)

    styles = {
        "body": style("body", spaceAfter=base * 0.5),
        "cell": style("cell", fontSize=base * 0.85, leading=base * 1.1),
        "quote": style("quote", leftIndent=base * 1.2, textColor=colors.HexColor("#555555")),
        "code": style(
            "code", fontName="Courier", fontSize=base * 0.85, backColor=hx("#f3f3f3"), leftIndent=4
        ),
    }
    for lvl, mult in ((1, 1.7), (2, 1.4), (3, 1.2), (4, 1.05)):
        styles[f"h{lvl}"] = style(
            f"h{lvl}",
            fontName=bold,
            fontSize=base * mult,
            textColor=accent if lvl > 1 else hx(pal["title"]),
            spaceBefore=base * 0.8,
            spaceAfter=base * 0.4,
        )
    tz = study.settings.tz
    stamp = fmt_time(now_epoch(), tz)
    try:
        user = f"{getpass.getuser()}@{socket.gethostname()}"
    except KeyError:
        user = f"unknown@{socket.gethostname()}"
    rawfile = file_of(study.root)
    digest = hashlib.sha256(rawfile.read_bytes() if rawfile.is_file() else b"").hexdigest()[:12]
    infos = {t.name: tag_info(study, t) for t in study.tags}
    states: dict[str, int] = {}
    for t in study.tags:
        for v in Store(study, t).states().values():
            states[v] = states.get(v, 0) + 1
    ncases = sum(states.values())
    values = {
        "study": study.root.name,
        "prefix": study.prefix,
        "tags": ", ".join(infos),
        "ntags": str(len(infos)),
        "ncases": str(ncases),
        "done": str(states.get("DONE", 0)),
        "nobs": str(len(entries)),
        "user": user,
        "date": stamp,
        "program": "allParametric",
        "version": __version__,
        "page": "{page}",
        "pages": "{pages}",
    }

    def f(text: object, current: str | None = None) -> str:
        return fill(str(text), values, infos, current)

    title = f(tpl["title"])
    author = str(tpl["author"]) or user
    ident = {
        "Document": title,
        "Study folder": str(study.root),
        "Case prefix": study.prefix,
        "Tags": ", ".join(infos) or "-",
        "Cases": f"{ncases} ({', '.join(f'{k} {v}' for k, v in sorted(states.items())) or 'none yet'})",
        "Observations": f"{len(entries)} of {len(read(study.root))}"
        + (f" ({entries[0].when} to {entries[-1].when})" if entries else ""),
        "Source": f"{FILE} (sha256 {digest}…)",
        "Generated": f"{stamp} ({tz}) by {user}",
        "Program": f"allParametric {__version__}",
        "Template": tpl_src,
    }
    header, footer = f(tpl["header"]), f(tpl["footer"])

    class Numbered(rl_canvas.Canvas):
        """@brief Canvas that knows the page count for 'page n of N' and draws the coloured header and footer."""

        def __init__(self, *a, **kw):
            super().__init__(*a, **kw)
            self._saved: list[dict] = []

        def showPage(self):
            self._saved.append(dict(self.__dict__))
            self._startPage()

        def save(self):
            total = len(self._saved)
            for st in self._saved:
                self.__dict__.update(st)
                self._decorate(total)
                super().showPage()
            super().save()

        def _decorate(self, total: int):
            w, h = page
            self.setFillColor(accent)
            self.rect(0, h - margin * 0.55, w, margin * 0.55, stroke=0, fill=1)
            self.setFillColor(colors.white)
            self.setFont(bold, base * 0.85)
            self.drawString(margin, h - margin * 0.38, header)
            self.setFillColor(colors.grey)
            self.setFont(font, base * 0.75)
            txt = footer.replace("{page}", str(self._pageNumber)).replace("{pages}", str(total))
            self.drawString(margin, margin * 0.45, txt)
            self.setStrokeColor(accent)
            self.setLineWidth(0.6)
            self.line(margin, margin * 0.7, w - margin, margin * 0.7)

    out.parent.mkdir(parents=True, exist_ok=True)
    tmp = out.with_suffix(out.suffix + ".part")
    doc = BaseDocTemplate(
        str(tmp),
        pagesize=page,
        leftMargin=margin,
        rightMargin=margin,
        topMargin=margin * 1.1,
        bottomMargin=margin,
        title=title,
        author=author,
        subject=f"allParametric observations of {study.root}",
        keywords=", ".join(
            ["allParametric", f"prefix:{study.prefix}", *[f"tag:{n}" for n in infos], f"sha256:{digest}"]
        ),
        creator=f"allParametric {__version__}",
        producer="allParametric with reportlab",
    )
    doc.addPageTemplates(
        [PageTemplate(id="p", frames=[Frame(margin, margin, width, page[1] - margin * 2.1, id="main")])]
    )
    story: list = []

    def p(text: str, st: str = "cell") -> Paragraph:
        return Paragraph(escape(text), styles[st])

    # banner: title on a band in the colour of the theme's table header
    band = [
        [
            Paragraph(
                f'<font color="#ffffff">{escape(title)}</font>',
                style("b1", fontName=bold, fontSize=base * 1.9),
            )
        ]
    ]
    sub = f(tpl["subtitle"]) if tpl["subtitle"] else ""
    if sub:
        band.append(
            [Paragraph(f'<font color="#ffffff">{escape(sub)}</font>', style("b2", fontSize=base * 1.05))]
        )
    logo = Path(str(tpl["logo"])).expanduser() if tpl["logo"] else None
    if logo and logo.is_file():
        story.append(Image(str(logo), width=40 * mm, height=18 * mm, kind="proportional", hAlign="LEFT"))
    bt = Table(band, colWidths=[width])
    bt.setStyle(
        TableStyle(
            [
                ("BACKGROUND", (0, 0), (-1, -1), hx(pal["headerBg"])),
                ("LEFTPADDING", (0, 0), (-1, -1), 12),
                ("TOPPADDING", (0, 0), (-1, -1), 8),
                ("BOTTOMPADDING", (0, 0), (-1, -1), 8),
                ("LINEBELOW", (0, -1), (-1, -1), 3, tagc),
            ]
        )
    )
    story += [bt, Spacer(1, base)]
    if tpl["intro"]:
        story += markdown_flowables(f(tpl["intro"]), styles, base, width)

    secs = [str(s) for s in tpl["sections"]]  # type: ignore[union-attr]
    grid = [("GRID", (0, 0), (-1, -1), 0.3, colors.lightgrey), ("VALIGN", (0, 0), (-1, -1), "TOP")]
    if "identification" in secs:
        story.append(Paragraph("Identification", styles["h2"]))
        rows = [[Paragraph(f"<b>{escape(k)}</b>", styles["cell"]), p(v)] for k, v in ident.items()]
        tb = Table(rows, colWidths=[width * 0.2, width * 0.8], hAlign="LEFT")
        tb.setStyle(TableStyle([*grid, ("BACKGROUND", (0, 0), (0, -1), light)]))
        story += [tb, Spacer(1, base)]
    if "tags" in secs and infos:
        story.append(Paragraph("Tags", styles["h2"]))
        rows = [
            [
                Paragraph(f"<b>{h}</b>", styles["cell"])
                for h in ("tag", "type", "ranks", "parameters", "done", "runTag")
            ]
        ]
        for n, i in infos.items():
            rows.append(
                [
                    Paragraph(f'<font color="{pal["tag"]}"><b>{escape(n)}</b></font>', styles["cell"]),
                    p(i["type"]),
                    p(i["ranks"]),
                    p(i["parameters"]),
                    p(i["done"]),
                    p(i["runTag"]),
                ]
            )
        tb = Table(
            rows,
            colWidths=[width * x for x in (0.14, 0.2, 0.08, 0.34, 0.1, 0.14)],
            hAlign="LEFT",
            repeatRows=1,
        )
        tb.setStyle(
            TableStyle(
                [
                    *grid,
                    ("BACKGROUND", (0, 0), (-1, 0), light),
                    ("ROWBACKGROUNDS", (0, 1), (-1, -1), [colors.white, hx("#f7f7f7")]),
                ]
            )
        )
        story += [tb, Spacer(1, base * 0.6)]
        for n in infos:  # the comment and note of every tag, from the tagBlock of the template
            body = f(tpl["tagBlock"], n).strip()
            if body:
                story.append(Paragraph(f'<font color="{pal["tag"]}">{escape(n)}</font>', styles["h3"]))
                story += markdown_flowables(body, styles, base, width)
    if "cases" in secs:
        story.append(Paragraph("Cases", styles["h2"]))
        rows = [[Paragraph(f"<b>{h}</b>", styles["cell"]) for h in ("case", "tag", "state", "parameters")]]
        for t in study.tags:
            st = Store(study, t)
            sts = st.states()
            for c, vals in st.matrix():
                state = sts.get(c, "?")
                colr = pal.get(state.lower(), pal["accent"])
                par = " ".join(f"{k}={v}" for k, v in zip(t.param_names, vals))
                rows.append(
                    [
                        p(c),
                        Paragraph(f'<font color="{pal["tag"]}">{escape(t.name)}</font>', styles["cell"]),
                        Paragraph(f'<font color="{colr}"><b>{escape(state)}</b></font>', styles["cell"]),
                        p(par),
                    ]
                )
        if len(rows) == 1:
            story.append(
                Paragraph(
                    "No case exists yet (allParametric -P lists what a run would create).", styles["body"]
                )
            )
        else:
            tb = Table(
                rows, colWidths=[width * x for x in (0.14, 0.14, 0.16, 0.56)], hAlign="LEFT", repeatRows=1
            )
            tb.setStyle(
                TableStyle(
                    [
                        *grid,
                        ("BACKGROUND", (0, 0), (-1, 0), light),
                        ("ROWBACKGROUNDS", (0, 1), (-1, -1), [colors.white, hx("#f7f7f7")]),
                    ]
                )
            )
            story += [tb, Spacer(1, base)]
    if "observations" in secs:
        if len(secs) > 1:
            story.append(PageBreak())
        story.append(Paragraph("Observations", styles["h2"]))
        if not entries:
            story.append(Paragraph("No observation was written yet.", styles["body"]))
        for e in entries:
            head = (
                f'<font color="{pal["accent"]}"><b>#{e.number}</b></font>  {escape(e.when)}  ·  {escape(e.who)}  ·  '
                f'<font color="{pal["tag"]}"><b>{escape(e.scope)}</b></font>'
            )
            story.append(
                Paragraph(
                    head,
                    style(
                        "oh",
                        fontName=font,
                        backColor=light,
                        borderPadding=(3, 4, 3, 4),
                        spaceBefore=base,
                        spaceAfter=base * 0.7,
                    ),
                )
            )
            story += markdown_flowables(e.body, styles, base, width)
    doc.build(story, canvasmaker=Numbered)
    os.replace(tmp, out)
    return ident
