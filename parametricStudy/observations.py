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


def from_editor(initial: str = "") -> str:
    """@brief Let the user type the text: ``$VISUAL``/``$EDITOR`` on a terminal, else read standard input.

    @param initial Text placed in the editor after the help comment.
    @return The text without the help comment.
    """
    editor = os.environ.get("VISUAL") or os.environ.get("EDITOR")
    if sys.stdin.isatty() and sys.stdout.isatty():
        if editor:
            with tempfile.NamedTemporaryFile("w+", suffix=".md", delete=False) as tf:
                tf.write(HELP_TEXT + initial)
                name = tf.name
            try:
                subprocess.run([*editor.split(), name], check=False)
                return clean_text(Path(name).read_text())
            finally:
                Path(name).unlink(missing_ok=True)
        print("Type the observation in markdown; finish with Ctrl-D on an empty line:", file=sys.stderr)
    return clean_text(sys.stdin.read())


def matches(e: Entry, about: list[str]) -> bool:
    """@brief Does the observation concern one of the named cases or tags (whole words of its scope)?"""
    if not about:
        return True
    words = set(re.split(r"[\s,]+", e.scope))
    return any(a in words or a.split("/")[-1] in words or a.split("/")[0] in words for a in about)


# ------------------------------------------------------------------------------------------------ PDF
DEFAULT_TEMPLATE: dict[str, object] = {
    "title": "Parametric study: observations",
    "subtitle": "",
    "header": "{study}",
    "footer": "{program} {version} · {date} · page {page} of {pages}",
    "logo": "",
    "page": "A4",
    "orientation": "portrait",
    "font": "Helvetica",
    "fontSize": 10,
    "accent": "#1f4e79",
    "margin_mm": 18,
    "sections": ["identification", "cases", "observations"],
    "author": "",
}


def load_template(root: Path, path: str | None) -> tuple[dict[str, object], str]:
    """@brief The PDF template: ``--pdf-template FILE``, else ``system/observationTemplate.json``, else the built-in one.

    @param root Study folder.
    @param path User-given template file or ``None``.
    @return ``(template, where it came from)``.
    @throws ValueError when the file is not a JSON object.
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
    path.write_text(json.dumps(DEFAULT_TEMPLATE, indent=2) + "\n")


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


def build_pdf(study, entries: list[Entry], out: Path, tpl: dict[str, object], tpl_src: str) -> dict[str, str]:
    """@brief Write the observation PDF with the identification metadata inside the document and its properties.

    @param study The loaded study (:class:`~parametricStudy.config.Study`).
    @param entries Observations to print.
    @param out Destination file.
    @param tpl Template settings (:data:`DEFAULT_TEMPLATE` keys).
    @param tpl_src Where the template came from (printed in the identification block).
    @return The identification fields (also stored as PDF title/subject/keywords).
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

    sizes = {"A4": A4, "A3": A3, "LETTER": LETTER}
    page = sizes.get(str(tpl["page"]).upper(), A4)
    if str(tpl["orientation"]).lower() == "landscape":
        page = landscape(page)
    base = float(tpl["fontSize"])  # type: ignore[arg-type]
    font = str(tpl["font"])
    accent = colors.HexColor(str(tpl["accent"]))
    margin = float(tpl["margin_mm"]) * mm  # type: ignore[arg-type]
    styles = {
        "body": ParagraphStyle(
            "body", fontName=font, fontSize=base, leading=base * 1.35, spaceAfter=base * 0.5
        ),
        "cell": ParagraphStyle("cell", fontName=font, fontSize=base * 0.85, leading=base * 1.1),
        "quote": ParagraphStyle(
            "quote",
            fontName=f"{font}-Oblique" if font == "Helvetica" else font,
            fontSize=base,
            leading=base * 1.35,
            leftIndent=base * 1.2,
            textColor=colors.HexColor("#444444"),
        ),
        "code": ParagraphStyle(
            "code",
            fontName="Courier",
            fontSize=base * 0.85,
            leading=base * 1.1,
            backColor=colors.HexColor("#f3f3f3"),
            leftIndent=4,
        ),
    }
    for lvl, mult in ((1, 1.7), (2, 1.4), (3, 1.2), (4, 1.05)):
        styles[f"h{lvl}"] = ParagraphStyle(
            f"h{lvl}",
            fontName=f"{font}-Bold" if font == "Helvetica" else font,
            fontSize=base * mult,
            leading=base * mult * 1.2,
            textColor=accent,
            spaceBefore=base * 0.8,
            spaceAfter=base * 0.4,
        )
    tz = study.settings.tz
    stamp = fmt_time(now_epoch(), tz)
    try:
        user = f"{getpass.getuser()}@{socket.gethostname()}"
    except KeyError:
        user = f"unknown@{socket.gethostname()}"
    raw = file_of(study.root).read_bytes() if file_of(study.root).is_file() else b""
    digest = hashlib.sha256(raw).hexdigest()[:12]
    states: dict[str, int] = {}
    ncases = 0
    for t in study.tags:
        for v in Store(study, t).states().values():
            states[v] = states.get(v, 0) + 1
            ncases += 1
    author = str(tpl["author"]) or user
    ident = {
        "Document": str(tpl["title"]),
        "Study folder": str(study.root),
        "Case prefix": study.prefix,
        "Tags": ", ".join(t.name for t in study.tags),
        "Cases": f"{ncases} ({', '.join(f'{k} {v}' for k, v in sorted(states.items())) or 'none yet'})",
        "Observations": f"{len(entries)} of {len(read(study.root))}"
        + (f" ({entries[0].when} to {entries[-1].when})" if entries else ""),
        "Source": f"{FILE} (sha256 {digest}…)",
        "Generated": f"{stamp} ({tz}) by {user}",
        "Program": f"allParametric {__version__}",
        "Template": tpl_src,
    }
    subs = {
        "study": study.root.name,
        "program": "allParametric",
        "version": __version__,
        "date": stamp,
        "user": user,
    }

    def fmt(s: object, pageno: int = 0, pages: int = 0) -> str:
        return str(s).format(**subs, page=pageno, pages=pages)

    class Numbered(rl_canvas.Canvas):
        """@brief Canvas that knows the page count for 'page n of N'."""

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
            self.setFont(font, base * 0.8)
            self.setFillColor(colors.grey)
            self.drawString(margin, h - margin * 0.6, fmt(tpl["header"]))
            self.setStrokeColor(accent)
            self.line(margin, h - margin * 0.7, w - margin, h - margin * 0.7)
            self.drawString(margin, margin * 0.5, fmt(tpl["footer"], self._pageNumber, total))

    out.parent.mkdir(parents=True, exist_ok=True)
    tmp = out.with_suffix(out.suffix + ".part")
    doc = BaseDocTemplate(
        str(tmp),
        pagesize=page,
        leftMargin=margin,
        rightMargin=margin,
        topMargin=margin,
        bottomMargin=margin,
        title=str(tpl["title"]),
        author=author,
        subject=f"allParametric observations of {study.root}",
        keywords=", ".join(
            [
                "allParametric",
                f"prefix:{study.prefix}",
                *[f"tag:{t.name}" for t in study.tags],
                f"sha256:{digest}",
            ]
        ),
        creator=f"allParametric {__version__}",
        producer="allParametric with reportlab",
    )
    frame = Frame(margin, margin, page[0] - 2 * margin, page[1] - 2 * margin, id="main")
    doc.addPageTemplates([PageTemplate(id="p", frames=[frame])])
    width = page[0] - 2 * margin
    story: list = []
    logo = str(tpl["logo"])
    if logo and Path(logo).expanduser().is_file():
        story.append(Image(str(Path(logo).expanduser()), width=40 * mm, height=20 * mm, kind="proportional"))
    story.append(Paragraph(escape(str(tpl["title"])), styles["h1"]))
    if tpl["subtitle"]:
        story.append(Paragraph(escape(fmt(tpl["subtitle"])), styles["body"]))
    secs = [str(s) for s in tpl["sections"]]  # type: ignore[union-attr]
    if "identification" in secs:
        rows = [
            [Paragraph(f"<b>{escape(k)}</b>", styles["cell"]), Paragraph(escape(v), styles["cell"])]
            for k, v in ident.items()
        ]
        tb = Table(rows, colWidths=[width * 0.22, width * 0.78], hAlign="LEFT")
        tb.setStyle(
            TableStyle(
                [("GRID", (0, 0), (-1, -1), 0.3, colors.lightgrey), ("VALIGN", (0, 0), (-1, -1), "TOP")]
            )
        )
        story += [tb, Spacer(1, base)]
    if "cases" in secs:
        story.append(Paragraph("Cases", styles["h2"]))
        rows = [[Paragraph(f"<b>{h}</b>", styles["cell"]) for h in ("case", "tag", "state", "parameters")]]
        for t in study.tags:
            st = Store(study, t)
            sts = st.states()
            for c, vals in st.matrix():
                par = " ".join(f"{k}={v}" for k, v in zip(t.param_names, vals))
                rows.append([Paragraph(escape(x), styles["cell"]) for x in (c, t.name, sts.get(c, "?"), par)])
        if len(rows) == 1:
            story.append(
                Paragraph(
                    "No case exists yet (allParametric -P lists what a run would create).", styles["body"]
                )
            )
        tb = Table(
            rows,
            colWidths=[width * 0.14, width * 0.14, width * 0.16, width * 0.56],
            hAlign="LEFT",
            repeatRows=1,
        )
        tb.setStyle(
            TableStyle(
                [
                    ("GRID", (0, 0), (-1, -1), 0.3, colors.lightgrey),
                    ("BACKGROUND", (0, 0), (-1, 0), colors.HexColor("#e8eef5")),
                ]
            )
        )
        story += [tb, Spacer(1, base)]
    if "observations" in secs:
        if "identification" in secs or "cases" in secs:
            story.append(PageBreak())
        story.append(Paragraph("Observations", styles["h2"]))
        if not entries:
            story.append(Paragraph("No observation was written yet.", styles["body"]))
        for e in entries:
            story.append(
                Paragraph(escape(f"#{e.number}  {e.when}  ·  {e.who}  ·  {e.scope}"), styles["h3"]),
            )
            story += markdown_flowables(e.body, styles, base, width)
            story.append(Spacer(1, base * 0.5))
    doc.build(story, canvasmaker=Numbered)
    os.replace(tmp, out)
    return ident
