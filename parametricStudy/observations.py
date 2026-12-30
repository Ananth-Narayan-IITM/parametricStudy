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
from dataclasses import dataclass, replace
from pathlib import Path
from xml.sax.saxutils import escape

from . import __version__, latex, noterefs
from .util import atomic_write, fmt_time, now_epoch

FILE = "parametricObservations.md"
_HEAD = re.compile(r"^## Observation (\d+) · (.+?) · (.+?) · (.*)$")
HELP_TEXT = (
    "<!-- Markdown and LaTeX ($x^2$, $$...$$, align, tabular) are allowed.\n"
    "     Cite tags and cases with @tag1, @tag1/c3, @tag1/c1..c10: they follow a renumbering.\n"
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


def parse(text: str) -> list[Entry]:
    """@brief The observations of a markdown text, oldest first."""
    out: list[Entry] = []
    cur: Entry | None = None
    for ln in text.splitlines():
        m = _HEAD.match(ln)
        if m:
            cur = Entry(int(m.group(1)), m.group(2), m.group(3), m.group(4), "")
            out.append(cur)
        elif cur is not None:
            cur.body += ln + "\n"
    for e in out:
        e.body = e.body.strip("\n")
    return out


def read(root: Path) -> list[Entry]:
    """@brief All observations of a study, oldest first (empty when the file does not exist)."""
    f = file_of(root)
    return parse(f.read_text(errors="replace")) if f.is_file() else []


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
                f"# Observations: {root}\n\nWritten with  allParametric -o  (vim: earlier notes can be corrected; the version before is kept as .bak).\n"
            )
        block = compose(root, tz, text, scope)
        fh.write("\n" + block)
        fh.flush()
        os.fsync(fh.fileno())
    return read(root)[-1]


VIM = "vim"  # the editor of the observations is always vim (tests replace it by a script)
MARKER = "<!-- allParametric: new observation below this line: markdown and LaTeX ($x^2$, $$...$$, align, tabular); cite tags and cases as @tag1, @tag1/c3, @tag1/c1..c10 (they follow a renumbering); earlier notes can be edited too. -->"


def interactive() -> bool:
    """@brief Is there a terminal for the editor?"""
    return sys.stdin.isatty() and sys.stdout.isatty()


def install_command() -> list[str] | None:
    """@brief The command that installs vim with the package manager of this PC (``None`` when none is known)."""
    sudo = [] if os.geteuid() == 0 else ["sudo"]
    for mgr, args in (
        ("apt-get", ["apt-get", "install", "-y", "vim"]),
        ("dnf", ["dnf", "install", "-y", "vim-enhanced"]),
        ("yum", ["yum", "install", "-y", "vim-enhanced"]),
        ("pacman", ["pacman", "-S", "--noconfirm", "vim"]),
        ("zypper", ["zypper", "--non-interactive", "install", "vim"]),
        ("apk", ["apk", "add", "vim"]),
    ):
        if shutil.which(mgr):
            return [*sudo, *args]
    if shutil.which("brew"):
        return ["brew", "install", "vim"]
    return None


def ensure_vim(say=print) -> str:
    """@brief Make sure vim exists: install it with the package manager when it is missing.

    @param say Function that prints a message.
    @return The path of vim.
    @throws RuntimeError when vim is missing and cannot be installed.
    """
    path = shutil.which(VIM)
    if path:
        return path
    cmd = install_command()
    if cmd is None:
        raise RuntimeError("vim is not installed and no package manager was found: install vim by hand")
    say(f"vim is not installed; installing it:  {' '.join(cmd)}")
    if subprocess.run(cmd, check=False).returncode != 0 or not shutil.which(VIM):
        raise RuntimeError(f"vim could not be installed; run by hand:  {' '.join(cmd)}")
    return shutil.which(VIM) or VIM


def renumber_text(text: str) -> str:
    """@brief Number the observation headings 1, 2, 3 ... in file order (after a hand edit)."""
    n = 0

    def one(m: re.Match) -> str:
        nonlocal n
        n += 1
        return f"## Observation {n} · {m.group(2)}"

    return re.sub(r"^## Observation (\d+) · (.*)$", one, text, flags=re.M)


def edit_in_vim(root: Path, tz: str, scope: str, say=print) -> tuple[int, int, str]:
    """@brief Open vim on all observations with an empty new one at the end; save what the user typed.

    The earlier notes are in the buffer so the user sees what was written and may correct it.  The version before the
    edit is kept as ``parametricObservations.md.bak``.  When somebody else added a note meanwhile, only the lines the
    user added at the end are appended to the file on disk (nothing is lost); an edit of the old part then goes to a
    ``.conflict`` file.

    @param root Study folder.
    @param tz Time zone name.
    @param scope Scope for the new observation (``--about``).
    @param say Function that prints a message.
    @return ``(observations added, observations changed or removed, status text)``.
    @throws RuntimeError when vim is missing and cannot be installed.
    """
    vim = ensure_vim(say)
    f = file_of(root)
    original = f.read_text() if f.is_file() else ""
    old_entries = read(root)
    head = compose(root, tz, "", scope).rstrip("\n")
    base = original if original else f"# Observations: {root}\n"
    work = base.rstrip("\n") + "\n\n" + head + "\n\n" + MARKER + "\n\n"
    with tempfile.NamedTemporaryFile("w+", suffix=".md", prefix="observations-", delete=False) as tf:
        tf.write(work)
        name = tf.name
    try:
        subprocess.run(
            [vim, "-c", "set filetype=markdown wrap linebreak", "-c", "startinsert", "+", name], check=False
        )
        edited = Path(name).read_text()
    finally:
        Path(name).unlink(missing_ok=True)
    edited = edited.replace(MARKER, "")
    edited = re.sub(r"\n+\Z", "\n", edited)
    # an empty new observation (nothing typed under its heading) is dropped
    edited = re.sub(r"\n*^## Observation \d+ · [^\n]*\n\s*\Z", "\n", edited, flags=re.M)
    edited = renumber_text(edited.rstrip("\n") + "\n")
    if edited.strip() == original.strip() or (not original and not read_text(edited)):
        return 0, 0, "nothing was typed: nothing changed"
    new_entries = parse(edited)
    added = max(0, len(new_entries) - len(old_entries))
    changed = sum(1 for a, b in zip(old_entries, new_entries) if (a.body, a.scope) != (b.body, b.scope))
    changed += max(0, len(old_entries) - len(new_entries))
    f.parent.mkdir(parents=True, exist_ok=True)
    with open(f, "a+") as fh:
        fcntl.flock(fh, fcntl.LOCK_EX)
        fh.seek(0)
        now = fh.read()
        if now != original:  # somebody wrote while vim was open
            if edited.startswith(original.rstrip("\n")):
                extra = edited[len(original.rstrip("\n")) :]
                atomic_write(f, renumber_text(now.rstrip("\n") + "\n" + extra))
                return added, 0, "somebody wrote meanwhile: your new text was appended after theirs"
            alt = f.with_suffix(".md.conflict")
            atomic_write(alt, edited)
            return (
                0,
                0,
                f"the file changed while you edited and so did the old part: your version is in {alt.name}",
            )
        if original:
            atomic_write(f.with_suffix(".md.bak"), original)
        atomic_write(f, edited)
    return added, changed, "saved" + (f" (the version before is {f.name[:-3]}.md.bak)" if original else "")


def read_text(text: str) -> list[Entry]:
    """@brief The observations of a markdown text."""
    return parse(text)


def open_viewer(path: Path) -> bool:
    """@brief Open a file in the default viewer of the desktop (only with a terminal and a display).

    @param path File to open.
    @return ``True`` when a viewer was started.
    """
    if not (sys.stdout.isatty() and (os.environ.get("DISPLAY") or os.environ.get("WAYLAND_DISPLAY"))):
        return False
    for opener in ("xdg-open", "gio", "open"):
        exe = shutil.which(opener)
        if exe:
            cmd = [exe, "open", str(path)] if opener == "gio" else [exe, str(path)]
            subprocess.Popen(
                cmd,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                start_new_session=True,
            )
            return True
    return False


def matches(e: Entry, about: list[str]) -> bool:
    """@brief Does the observation concern one of the named cases or tags (whole words of its scope)?"""
    if not about:
        return True
    words = set(re.split(r"[\s,]+", e.scope))
    words |= {w.rstrip(".,;:") for w in re.findall(r"@([\w.\-]+)", e.body)}  # tags cited with @tag...
    words |= {m.group(1) for m in re.finditer(r"@@ (\S+)", e.body)}  # pinned case names
    return any(a in words or a.split("/")[-1] in words or a.split("/")[0] in words for a in about)


def _text(content: str, tex, base: float) -> str:
    """@brief Plain text with the LaTeX placeholders replaced by the formula images (or the source in red on an error)."""
    if tex is None:
        return escape(content)
    out, pos = [], 0
    for m in latex.PLACEHOLDER.finditer(content):
        out.append(escape(content[pos : m.start()]))
        it = tex.items.get(m.group(2))
        pos = m.end()
        if it is None or it.png is None:
            err = (
                f' <font size="7" color="#c0392b">[{escape(it.error.splitlines()[0])}]</font>'
                if it and it.error
                else ""
            )
            out.append(
                f'<font face="Courier" color="#c0392b">{escape(it.source if it else m.group(0))}</font>{err}'
            )
            continue
        k = base / 10.0
        valign = -it.depth * k if m.group(1) == "I" else 0
        out.append(
            f'<img src="{it.png}" width="{it.width * k:.2f}" height="{it.height * k:.2f}" valign="{valign:.2f}"/>'
        )
    out.append(escape(content[pos:]))
    return "".join(out)


def _inline(tokens, tex=None, base: float = 10.0) -> str:
    """@brief markdown-it inline tokens to the small XML of reportlab paragraphs."""
    out: list[str] = []
    for t in tokens or []:
        k = t.type
        if k == "text":
            out.append(_text(t.content, tex, base))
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


def markdown_flowables(text: str, styles: dict, base: float, width: float, tex=None) -> list:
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
        Image,
        ListFlowable,
        ListItem,
        Paragraph,
        Preformatted,
        Spacer,
        Table,
        TableStyle,
    )

    if tex is not None:
        text = tex.prepare(text)
    md = MarkdownIt("commonmark").enable("table").enable("strikethrough")
    toks = md.parse(text)

    def block(i: int, end: int) -> tuple[list, int]:
        out: list = []
        while i < end:
            t = toks[i]
            k = t.type
            if k == "heading_open":
                level = min(int(t.tag[1]), 4)
                out.append(Paragraph(_inline(toks[i + 1].children, tex, base), styles[f"h{level}"]))
                i += 3
            elif k == "paragraph_open":
                kids = toks[i + 1].children or []
                only = kids[0].content.strip() if len(kids) == 1 and kids[0].type == "text" else ""
                m = latex.PLACEHOLDER.fullmatch(only) if tex is not None and only else None
                item = tex.items.get(m.group(2)) if m else None
                if m and m.group(1) == "D" and item is not None and item.png is not None:
                    k = base / 10.0
                    w, h = item.width * k, item.height * k
                    if w > width:
                        w, h = width, h * width / w
                    out.append(Image(str(item.png), width=w, height=h, hAlign="CENTER"))
                else:
                    out.append(Paragraph(_inline(kids, tex, base), styles["body"]))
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
                        row.append(Paragraph(_inline(toks[j + 1].children, tex, base), styles["cell"]))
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
    "latexPreamble": "",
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

    return re.sub(
        r"(?<![A-Za-z\]}])\{([A-Za-z0-9_.]+)\}", one, text
    )  # \mathrm{m} is LaTeX, not a placeholder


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
        HRFlowable,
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
    # LaTeX: every formula of every text is compiled in one pdflatex run before the flowables are made
    tex = latex.Cache(str(tpl.get("latexPreamble", "")))
    entries = [
        replace(e, body=noterefs.render(e.body, study)) for e in entries
    ]  # @tag/c1..c10 as the cases are named now
    texts = [e.body for e in entries]
    texts += [f(tpl["intro"])] if tpl["intro"] else []
    texts += [f(tpl["tagBlock"], n).strip() for n in infos] if tpl["tagBlock"] else []
    for t_ in texts:
        tex.prepare(t_)
    tex.compile()
    if tex.items:
        ident["LaTeX"] = tex.note

    def p(text: str, st: str = "cell") -> Paragraph:
        return Paragraph(escape(text), styles[st])

    cycle = [pal[k] for k in ("tag", "node", "ok", "warn", "running", "terminated", "accent")]
    tag_color = {n: cycle[k % len(cycle)] for k, n in enumerate(infos)}

    def tint(c: str, a: float = 0.14):
        h = hx(c)
        return colors.Color(h.red, h.green, h.blue, alpha=a)

    def heading(text: str) -> Table:
        """@brief Section heading: a coloured square, the text and a rule."""
        t = Table(
            [[Paragraph("", styles["body"]), Paragraph(escape(text), styles["h2"])]],
            colWidths=[5 * mm, width - 5 * mm],
        )
        t.setStyle(
            TableStyle(
                [
                    ("BACKGROUND", (0, 0), (0, 0), tagc),
                    ("LINEBELOW", (0, 0), (-1, 0), 1.2, accent),
                    ("LEFTPADDING", (1, 0), (1, 0), 8),
                    ("BOTTOMPADDING", (0, 0), (-1, -1), 2),
                    ("TOPPADDING", (0, 0), (-1, -1), 0),
                ]
            )
        )
        return Table([[t]], colWidths=[width], style=[("TOPPADDING", (0, 0), (-1, -1), base)])

    # banner: title on a band in the colour of the theme's table header, a stripe of tag colours below
    band = [
        [
            Paragraph(
                f'<font color="#ffffff">{escape(title)}</font>',
                style("b1", fontName=bold, fontSize=base * 2.1),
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
                ("LEFTPADDING", (0, 0), (-1, -1), 14),
                ("TOPPADDING", (0, 0), (-1, 0), 14),
                ("BOTTOMPADDING", (0, -1), (-1, -1), 12),
            ]
        )
    )
    story.append(bt)
    if infos:  # a stripe with one segment per tag
        seg = width / len(infos)
        stripe = Table([[""] * len(infos)], colWidths=[seg] * len(infos), rowHeights=[4])
        stripe.setStyle(
            TableStyle([("BACKGROUND", (k, 0), (k, 0), hx(c)) for k, c in enumerate(tag_color.values())])
        )
        story.append(stripe)
    story.append(Spacer(1, base))
    # statistics tiles
    tiles = [("cases", str(ncases), pal["accent"]), ("tags", str(len(infos)), pal["tag"])]
    for stname in ("DONE", "RUNNING", "FAILED", "TERMINATED"):
        if states.get(stname):
            tiles.append((stname.lower(), str(states[stname]), pal.get(stname.lower(), pal["accent"])))
    tiles.append(("notes", str(len(entries)), pal["node"]))
    cells = [
        [
            Paragraph(
                f'<font color="{c}" size="{base * 2}"><b>{v}</b></font><br/><font color="#666666" size="{base * 0.8}">{escape(k)}</font>',
                style("tile", alignment=1, leading=base * 2.2),
            )
            for k, v, c in tiles
        ]
    ]
    tt = Table(cells, colWidths=[width / len(tiles)] * len(tiles))
    tt.setStyle(
        TableStyle(
            [
                ("BOX", (0, 0), (-1, -1), 0.5, colors.lightgrey),
                ("INNERGRID", (0, 0), (-1, -1), 0.5, colors.lightgrey),
            ]
            + [("BACKGROUND", (k, 0), (k, 0), tint(c, 0.08)) for k, (_, _, c) in enumerate(tiles)]
            + [("TOPPADDING", (0, 0), (-1, -1), 6), ("BOTTOMPADDING", (0, 0), (-1, -1), 6)]
        )
    )
    story += [tt, Spacer(1, base * 0.5)]
    if tpl["intro"]:
        story += markdown_flowables(f(tpl["intro"]), styles, base, width, tex)

    secs = [str(x) for x in tpl["sections"]]  # type: ignore[union-attr]
    grid = [("GRID", (0, 0), (-1, -1), 0.3, colors.lightgrey), ("VALIGN", (0, 0), (-1, -1), "TOP")]
    zebra = ("ROWBACKGROUNDS", (0, 1), (-1, -1), [colors.white, hx("#f6f8fa")])
    head_bg = ("BACKGROUND", (0, 0), (-1, 0), tint(pal["accent"], 0.18))
    if "identification" in secs:
        story.append(heading("Identification"))
        rows = [[Paragraph(f"<b>{escape(k)}</b>", styles["cell"]), p(v)] for k, v in ident.items()]
        tb = Table(rows, colWidths=[width * 0.2, width * 0.8], hAlign="LEFT")
        tb.setStyle(TableStyle([*grid, ("BACKGROUND", (0, 0), (0, -1), tint(pal["accent"], 0.12))]))
        story += [Spacer(1, 4), tb]
    if "tags" in secs and infos:
        story.append(heading("Tags"))
        story.append(Spacer(1, 4))
        for n, i in infos.items():
            c = tag_color[n]
            body = (
                markdown_flowables(f(tpl["tagBlock"], n).strip(), styles, base, width - 30, tex)
                if tpl["tagBlock"]
                else []
            )
            facts = (
                f'<font color="{c}" size="{base * 1.25}"><b>{escape(n)}</b></font>  '
                f'<font color="#666666">{escape(i["type"])} · {escape(i["ranks"])} ranks · {escape(i["cases"])} cases · '
                f"done {escape(i['done'])}" + (f" · {escape(i['runTag'])}" if i["runTag"] else "") + "</font>"
                f'<br/><font color="#666666" size="{base * 0.85}">parameters: {escape(i["parameters"])}</font>'
            )
            card = Table([[Paragraph(facts, styles["body"])], [body or ""]], colWidths=[width - 8])
            card.setStyle(
                TableStyle(
                    [
                        ("BACKGROUND", (0, 0), (-1, -1), tint(c, 0.07)),
                        ("LEFTPADDING", (0, 0), (-1, -1), 8),
                        ("TOPPADDING", (0, 0), (-1, -1), 3),
                        ("BOTTOMPADDING", (0, 0), (-1, -1), 3),
                    ]
                )
            )
            outer = Table([["", card]], colWidths=[8, width - 8])
            outer.setStyle(
                TableStyle(
                    [
                        ("BACKGROUND", (0, 0), (0, 0), hx(c)),
                        ("LEFTPADDING", (0, 0), (-1, -1), 0),
                        ("RIGHTPADDING", (0, 0), (-1, -1), 0),
                        ("TOPPADDING", (0, 0), (-1, -1), 0),
                        ("BOTTOMPADDING", (0, 0), (-1, -1), 0),
                    ]
                )
            )
            story += [outer, Spacer(1, base * 0.6)]
    if "cases" in secs:
        story.append(heading("Cases"))
        story.append(Spacer(1, 4))
        rows = [[Paragraph(f"<b>{h}</b>", styles["cell"]) for h in ("case", "tag", "state", "parameters")]]
        extra: list = []
        for t in study.tags:
            st = Store(study, t)
            sts = st.states()
            for c, vals in st.matrix():
                state = sts.get(c, "?")
                colr = pal.get(state.lower(), pal["accent"])
                extra.append(("BACKGROUND", (2, len(rows)), (2, len(rows)), tint(colr, 0.18)))
                par = " ".join(f"{k}={v}" for k, v in zip(t.param_names, vals))
                rows.append(
                    [
                        p(c),
                        Paragraph(
                            f'<font color="{tag_color[t.name]}"><b>{escape(t.name)}</b></font>',
                            styles["cell"],
                        ),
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
            tb.setStyle(TableStyle([*grid, head_bg, zebra, *extra]))
            story += [tb, Spacer(1, base)]
    if "observations" in secs:
        if len(secs) > 1:
            story.append(PageBreak())
        story.append(heading("Observations"))
        if not entries:
            story.append(Paragraph("No observation was written yet.", styles["body"]))
        for e in entries:
            names = [w for w in re.split(r"[\s,]+", e.scope) if w]
            chips = " ".join(
                f'<font color="{tag_color.get(w.split("/")[0], pal["tag"])}"><b>{escape(w)}</b></font>'
                for w in names
            )
            first = next((w.split("/")[0] for w in names if w.split("/")[0] in tag_color), "")
            bar = tag_color.get(first, pal["accent"])
            story.append(Spacer(1, base * 0.6))
            story.append(HRFlowable(width="100%", thickness=2.5, color=hx(bar), spaceAfter=0))
            story.append(
                Paragraph(
                    f'<font color="{pal["accent"]}" size="{base * 1.2}"><b>#{e.number}</b></font>  '
                    f"{escape(e.when)}  ·  {escape(e.who)}  ·  {chips}",
                    style(
                        "oh",
                        backColor=tint(bar, 0.1),
                        borderPadding=(4, 6, 4, 6),
                        spaceAfter=base * 0.9,
                        spaceBefore=4,
                    ),
                )
            )
            story += markdown_flowables(e.body, styles, base, width, tex)
    try:
        doc.build(story, canvasmaker=Numbered)
    finally:
        tex.cleanup()
    os.replace(tmp, out)
    return ident
