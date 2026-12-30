"""@file noterefs.py
@brief References to tags and cases inside notes that survive renumbering.

Case names change (``--close-gaps``, ``--renumber-tags``, appended or removed cases), so "cases c1 to c10 have the
parameters X" written in a note stops being true.  A note therefore *cites* tags and cases::

    @tag1                 the tag
    @tag1/c3              one case of it
    @tag1/c1..c10         the cases from c1 to c10 in the order of the tag (a range)

When the note is saved every case reference is **pinned**: the parameter values of the cases are written into an
invisible comment at the end of that note (``<!-- pin ... -->``).  When the notes are shown (``--pdf``) each reference
is looked up again *by those values* in the tag, and printed with the names the cases have today; when the names
changed it says so (``was c1..c10``), and when the cases are gone it says that too.  Only names of tags that exist in
the study are references, so an ``@`` in an e-mail address or a formula is left alone.
"""

from __future__ import annotations

import fcntl
import re
from dataclasses import dataclass
from pathlib import Path

from .store import Store
from .util import atomic_write

PIN = re.compile(r"<!-- pin (?P<ref>\S+) @@ (?P<body>.*?) -->\n?")


@dataclass
class Ref:
    """@brief One reference found in a text."""

    raw: str
    tag: str
    first: str
    last: str
    start: int
    end: int


def _pattern(study) -> re.Pattern | None:
    """@brief The regular expression of references to the tags of the study (longest tag name first)."""
    names = sorted((t.name for t in study.tags), key=len, reverse=True)
    if not names:
        return None
    alt = "|".join(re.escape(n) for n in names)
    return re.compile(rf"(?<![\w@])@(?P<tag>{alt})(?:/(?P<a>[A-Za-z0-9_]+)(?:\.\.(?P<b>[A-Za-z0-9_]+))?)?")


def find(text: str, study) -> list[Ref]:
    """@brief The references of a text (outside the pin comments)."""
    pat = _pattern(study)
    if pat is None:
        return []
    clean = PIN.sub(lambda m: " " * len(m.group(0)), text)
    return [
        Ref(
            m.group(0),
            m.group("tag"),
            m.group("a") or "",
            m.group("b") or m.group("a") or "",
            m.start(),
            m.end(),
        )
        for m in pat.finditer(clean)
    ]


def _cases(study, tag: str) -> list[tuple[str, dict[str, str]]]:
    """@brief The cases of a tag, in order, with their parameter values by name."""
    t = study.tag(tag)
    return [(c, dict(zip(t.param_names, vals))) for c, vals in Store(study, t).matrix()]


def _select(cases: list[tuple[str, dict[str, str]]], ref: Ref) -> list[tuple[str, dict[str, str]]] | None:
    """@brief The cases a reference names now (``None`` when a name is not there)."""
    names = [c for c, _ in cases]
    if ref.first not in names or ref.last not in names:
        return None
    i, j = names.index(ref.first), names.index(ref.last)
    return cases[min(i, j) : max(i, j) + 1]


def _pins(text: str) -> dict[str, list[tuple[str, dict[str, str]]]]:
    """@brief The pinned cases of a note by reference: ``[(name then, {parameter: value})]``."""
    out: dict[str, list[tuple[str, dict[str, str]]]] = {}
    for m in PIN.finditer(text):
        rows = []
        for part in m.group("body").split(" @@ "):
            name, *kv = part.split()
            rows.append((name, dict(x.split("=", 1) for x in kv if "=" in x)))
        out[m.group("ref")] = rows
    return out


def pin_entry(body: str, study) -> tuple[str, list[str]]:
    """@brief Pin the case references of one note that are not pinned yet.

    @param body Text of the note.
    @param study The study.
    @return ``(new text, problems)``; a reference that names no case now is left unpinned and reported.
    """
    have = _pins(body)
    add: list[str] = []
    problems: list[str] = []
    for ref in find(body, study):
        if not ref.first or ref.raw in have or any(ref.raw in a for a in add):
            continue
        sel = _select(_cases(study, ref.tag), ref)
        if sel is None:
            problems.append(f"{ref.raw}: no such case in {ref.tag} now; kept as typed (not pinned)")
            continue
        rows = " @@ ".join(f"{c} " + " ".join(f"{k}={v}" for k, v in kv.items()) for c, kv in sel)
        add.append(f"<!-- pin {ref.raw} @@ {rows} -->")
    if not add:
        return body, problems
    return body.rstrip("\n") + "\n\n" + "\n".join(add), problems


def pin_file(root: Path, study) -> tuple[int, list[str]]:
    """@brief Pin the references of every note of the notes file (under the file lock).

    @return ``(number of notes changed, problems)``.
    """
    from . import observations as obs

    f = obs.file_of(root)
    if not f.is_file():
        return 0, []
    with open(f, "a+") as fh:
        fcntl.flock(fh, fcntl.LOCK_EX)
        fh.seek(0)
        text = fh.read()
        problems: list[str] = []
        changed = 0
        parts = re.split(r"(?m)^(?=## Observation \d+ · )", text)
        for i, part in enumerate(parts):
            if not part.startswith("## Observation"):
                continue
            head, _, body = part.partition("\n")
            new, pr = pin_entry(body, study)
            problems += [f"{head.split(' · ')[0][3:]}: {p}" for p in pr]
            if new != body:
                parts[i] = head + "\n" + new.rstrip("\n") + "\n\n"
                changed += 1
        if changed:
            atomic_write(f, "".join(parts).rstrip("\n") + "\n")
    return changed, problems


def _runs(names: list[str], order: list[str]) -> str:
    """@brief Case names as ``c1..c10`` when they are neighbours in the tag, else comma separated."""
    idx = sorted(order.index(n) for n in names)
    if len(idx) > 2 and idx == list(range(idx[0], idx[0] + len(idx))):
        return f"{order[idx[0]]}..{order[idx[-1]]}"
    return ",".join(order[i] for i in idx)


def render(body: str, study) -> str:
    """@brief The text of a note with every reference as it reads today (pin comments removed).

    @param body Text of the note.
    @param study The study.
    @return Markdown text.
    """
    pins = _pins(body)
    refs = find(body, study)
    out = body
    # references are replaced from the end so the offsets stay valid; positions refer to the original body
    for ref in reversed(refs):
        out = out[: ref.start] + _one(ref, pins.get(ref.raw), study) + out[ref.end :]
    return PIN.sub("", out)


def _one(ref: Ref, pinned, study) -> str:
    """@brief One reference as text."""
    if not ref.first:
        return f"**{ref.tag}**"
    cases = _cases(study, ref.tag)
    order = [c for c, _ in cases]
    typed = f"{ref.first}..{ref.last}" if ref.last != ref.first else ref.first
    if not pinned:  # never pinned (a case that did not exist when the note was written): names as typed
        return f"**{ref.tag}/{typed}**"
    found: list[str] = []
    for _, kv in pinned:
        hit = next((c for c, vals in cases if kv and all(vals.get(k) == v for k, v in kv.items())), None)
        if hit and hit not in found:
            found.append(hit)
    if not found:
        return f"**{ref.tag}/{typed}** (these cases are no longer in the study)"
    now = _runs(found, order)
    gone = len(pinned) - len(found)
    note = f" (was {typed})" if now != typed else ""
    if gone:
        note += f" ({gone} of the {len(pinned)} cases no longer in the study)"
    return f"**{ref.tag}/{now}**{note}"
