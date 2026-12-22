"""@file latex.py
@brief LaTeX inside the markdown notes: equations, tables and other environments become images in the PDF.

The text of a note is scanned for LaTeX (outside code):

* inline math ``$x^2$`` and ``\\(x^2\\)``;
* display math ``$$ ... $$``, ``\\[ ... \\]`` and the environments ``equation``, ``align``, ``gather``, ``multline`` ...;
* any other ``\\begin{env} ... \\end{env}`` (``tabular``, ``array``, ``matrix`` ...), compiled as it is (a ``table`` float
  loses its float wrapper; ``\\caption`` becomes bold text);
* ``itemize``/``enumerate`` become markdown lists; ``\\textbf \\emph \\textit \\texttt`` and ``\\section`` are converted.

Every formula is compiled by the real ``pdflatex`` (all packages of the installation work: amsmath, booktabs, ...) in ONE
run, cropped with the ``preview`` package and turned into transparent PNG files by ``pdftocairo``.  The depth of
inline formulas is measured so they sit on the baseline of the text.  A formula that does not compile is printed as
source in red with the first LaTeX error; the others are not affected.
"""

from __future__ import annotations

import hashlib
import os
import re
import shutil
import subprocess
import tempfile
from dataclasses import dataclass, field
from pathlib import Path

PLACEHOLDER = re.compile(r"ZZMATH([ID])([0-9a-f]{12})ZZ")
DPI = 300
PACKAGES = (
    "amsmath",
    "amssymb",
    "amsfonts",
    "mathtools",
    "bm",
    "array",
    "booktabs",
    "multirow",
    "makecell",
    "siunitx",
    "physics",
    "xcolor",
    "graphicx",
    "cancel",
    "mhchem",
)
_FLOAT = re.compile(r"\\(?:begin|end)\{table\*?\}(?:\[[^\]]*\])?|\\centering|\\label\{[^}]*\}")
_ENV = re.compile(r"\\begin\{([A-Za-z]+\*?)\}(.*?)\\end\{\1\}", re.S)
_DISPLAY_DOLLAR = re.compile(r"\$\$(.+?)\$\$", re.S)
_DISPLAY_BRACKET = re.compile(r"\\\[(.+?)\\\]", re.S)
_INLINE_PAREN = re.compile(r"\\\((.+?)\\\)", re.S)
_INLINE_DOLLAR = re.compile(r"(?<![\\$])\$(?![\s$])((?:[^$\\\n]|\\.)+?)(?<![\s\\])\$(?![\d$])")
_CODE = re.compile(r"(```.*?```|~~~.*?~~~|`[^`\n]+`)", re.S)


@dataclass
class Item:
    """@brief One compiled formula."""

    kind: str
    source: str
    png: Path | None = None
    width: float = 0.0
    height: float = 0.0
    depth: float = 0.0
    error: str = ""


@dataclass
class Cache:
    """@brief All formulas of one document; ``prepare`` collects them, ``compile`` renders them in one run."""

    preamble: str = ""
    items: dict[str, Item] = field(default_factory=dict)
    prepared: dict[str, str] = field(default_factory=dict)
    note: str = ""
    workdir: Path | None = None

    def _add(self, kind: str, source: str) -> str:
        h = hashlib.sha1(f"{kind}\n{source}".encode()).hexdigest()[:12]
        self.items.setdefault(h, Item(kind, source))
        return f"ZZMATH{kind}{h}ZZ"

    def _display(self, m: re.Match) -> str:
        """@brief ``$$x$$`` or ``\\[x\\]`` to a display placeholder in its own paragraph."""
        return "\n\n" + self._add("D", "\\[" + m.group(1) + "\\]") + "\n\n"

    def prepare(self, text: str) -> str:
        """@brief The markdown of ``text`` with every LaTeX part replaced by a placeholder (memoised).

        @param text Markdown with LaTeX.
        @return Markdown for the markdown parser; code stays untouched.
        """
        if text in self.prepared:
            return self.prepared[text]
        codes: list[str] = []

        def keep(m: re.Match) -> str:
            codes.append(m.group(0))
            return f"ZZCODE{len(codes) - 1}ZZ"

        t = _CODE.sub(keep, text)
        t = _lists(t)

        def env(m: re.Match) -> str:
            name = m.group(1)
            if name in ("document", "itemize", "enumerate"):
                return m.group(0)
            src = m.group(0)
            if name.startswith("table"):
                src = _table_without_float(src)
            kind = "D"
            return f"\n\n{self._add(kind, src)}\n\n"

        t = _ENV.sub(env, t)
        t = _DISPLAY_DOLLAR.sub(self._display, t)
        t = _DISPLAY_BRACKET.sub(self._display, t)
        t = _INLINE_PAREN.sub(lambda m: self._add("I", "$" + m.group(1).strip() + "$"), t)
        t = _INLINE_DOLLAR.sub(lambda m: self._add("I", "$" + m.group(1).strip() + "$"), t)
        t = _commands(t)
        t = re.sub(r"ZZCODE(\d+)ZZ", lambda m: codes[int(m.group(1))], t)
        self.prepared[text] = t
        return t

    def compile(self) -> None:
        """@brief Compile every formula with pdflatex and turn the pages into PNG files (errors are kept per formula)."""
        if not self.items:
            return
        tex, cairo = shutil.which("pdflatex"), shutil.which("pdftocairo")
        if not tex or not cairo:
            miss = "pdflatex (texlive)" if not tex else "pdftocairo (poppler-utils)"
            self.note = f"LaTeX not rendered: {miss} not found"
            for it in self.items.values():
                it.error = self.note
            return
        self.workdir = Path(tempfile.mkdtemp(prefix="allParametric-tex-"))
        order = list(self.items)
        if not self._run(order, "all"):
            for h in order:  # find the formula(s) that do not compile
                if not self._run([h], h):
                    pass
        bad = [it for it in self.items.values() if it.error]
        self.note = f"{len(self.items) - len(bad)} formula(s) rendered by pdflatex" + (
            f", {len(bad)} with LaTeX errors (shown as source)" if bad else ""
        )

    def _doc(self, hashes: list[str]) -> str:
        pk = "\n".join(f"\\IfFileExists{{{p}.sty}}{{\\usepackage{{{p}}}}}{{}}" for p in PACKAGES)
        body = []
        for h in hashes:
            it = self.items[h]
            if it.kind == "I":
                body.append(f"\\setbox0\\hbox{{{it.source}}}\\immediate\\write\\dfile{{\\the\\dp0}}")
            else:
                body.append("\\immediate\\write\\dfile{0pt}")
            body.append(f"\\begin{{preview}}\n{it.source}\n\\end{{preview}}")
        return (
            "\\documentclass[10pt]{article}\n"
            f"{pk}\n\\usepackage[active,tightpage]{{preview}}\n\\setlength\\PreviewBorder{{1pt}}\n"
            f"{self.preamble}\n\\newwrite\\dfile\\immediate\\openout\\dfile=depths.txt\n"
            "\\pagestyle{empty}\\begin{document}\n" + "\n".join(body) + "\n\\end{document}\n"
        )

    def _run(self, hashes: list[str], name: str) -> bool:
        """@brief Compile ``hashes`` into one PDF; fill the items.  Returns ``False`` when pdflatex failed."""
        assert self.workdir is not None
        d = self.workdir / f"run_{name}"
        d.mkdir(exist_ok=True)
        (d / "f.tex").write_text(self._doc(hashes))
        env = {**os.environ, "openin_any": "p", "openout_any": "p"}
        try:
            r = subprocess.run(
                ["pdflatex", "-interaction=nonstopmode", "-halt-on-error", "-no-shell-escape", "f.tex"],
                cwd=d,
                env=env,
                capture_output=True,
                text=True,
                timeout=180,
                stdin=subprocess.DEVNULL,
            )
            ok = r.returncode == 0 and (d / "f.pdf").is_file()
            log = r.stdout
        except (subprocess.TimeoutExpired, OSError) as exc:
            ok, log = False, f"! {exc}"
        if not ok:
            if len(hashes) == 1:
                m = re.search(r"^! .*(?:\n.*){0,2}", log, re.M)
                self.items[hashes[0]].error = (m.group(0).strip() if m else "pdflatex failed")[:300]
            return False
        subprocess.run(
            ["pdftocairo", "-png", "-transp", "-r", str(DPI), "f.pdf", "p"],
            cwd=d,
            check=False,
            capture_output=True,
            stdin=subprocess.DEVNULL,
        )
        depths = [
            float(x[:-2]) * 72.0 / 72.27 if x.endswith("pt") else 0.0
            for x in (d / "depths.txt").read_text().split()
            if x
        ]
        pngs = sorted(d.glob("p-*.png"), key=lambda p: int(p.stem.split("-")[1]))
        if len(pngs) != len(hashes):
            for h in hashes:
                self.items[h].error = "the formula produced no page"
            return False
        from PIL import Image as PILImage

        for h, png, dp in zip(hashes, pngs, depths + [0.0] * len(hashes)):
            with PILImage.open(png) as im:
                w, hh = im.size
            it = self.items[h]
            it.png, it.width, it.height = png, w * 72.0 / DPI, hh * 72.0 / DPI
            it.depth = dp + 1.0  # the border of the preview
            it.error = ""
        return True

    def cleanup(self) -> None:
        """@brief Remove the work folder (after the PDF is written)."""
        if self.workdir:
            shutil.rmtree(self.workdir, ignore_errors=True)


def _table_without_float(src: str) -> str:
    """@brief A ``table`` float cannot be compiled alone: drop the wrapper, keep the caption as bold text."""
    src = re.sub(r"\\caption\{([^}]*)\}", r"\\par\\textbf{\1}\\par", src)
    return _FLOAT.sub("", src)


def _lists(text: str) -> str:
    """@brief ``itemize``/``enumerate`` environments to markdown lists."""

    def one(m: re.Match) -> str:
        bullet = m.group(1) == "itemize"
        items = [x.strip() for x in re.split(r"\\item\b", m.group(2))[1:]]
        lines = [f"{'-' if bullet else f'{n}.'} {' '.join(x.split())}" for n, x in enumerate(items, 1)]
        return "\n\n" + "\n".join(lines) + "\n\n"

    return re.sub(r"\\begin\{(itemize|enumerate)\}(.*?)\\end\{\1\}", one, text, flags=re.S)


def _commands(text: str) -> str:
    """@brief Plain text commands of LaTeX to markdown (outside math)."""
    for cmd, mark in (("textbf", "**"), ("textit", "*"), ("emph", "*"), ("texttt", "`")):
        text = re.sub(rf"\\{cmd}\{{([^{{}}]*)\}}", rf"{mark}\1{mark}", text)
    for lvl, cmd in enumerate(("section", "subsection", "subsubsection"), 1):
        text = re.sub(
            rf"\\{cmd}\*?\{{([^{{}}]*)\}}", lambda m, n=lvl: f"\n\n{'#' * (n + 1)} {m.group(1)}\n\n", text
        )
    text = re.sub(r"\\par\b", "\n\n", text)
    return re.sub(r"\\\\(?:\[[^\]]*\])?[ \t]*$", "  ", text, flags=re.M)


def available() -> bool:
    """@brief Can formulas be rendered on this PC?"""
    return bool(shutil.which("pdflatex") and shutil.which("pdftocairo"))
