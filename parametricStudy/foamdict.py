"""@file foamdict.py
@brief Minimal reader and writer for OpenFOAM style dictionaries.

The master PC must not need OpenFOAM to read ``paramDict`` or
``calculationScript``, so this module parses the small subset of the dictionary
syntax that the study files use: ``key value;`` entries, ``( ... )`` lists
(also nested), ``{ ... }`` blocks, quoted strings and both comment styles.
"""

from __future__ import annotations

import re
from collections.abc import Iterator
from pathlib import Path
from typing import Any

from .util import atomic_write


class FoamParseError(ValueError):
    """@brief Raised when a dictionary file cannot be parsed."""


_TOKEN_RE = re.compile(
    r"""
    (?P<string>"(?:\\.|[^"\\])*")
  | (?P<punct>[(){};])
  | (?P<word>[^\s(){};"]+)
    """,
    re.VERBOSE,
)


def strip_comments(text: str) -> str:
    """@brief Remove ``//`` and ``/* */`` comments, leaving strings intact.

    @param text Raw file content.
    @return Content without comments (line structure is kept).
    """
    out: list[str] = []
    i, n = 0, len(text)
    while i < n:
        ch = text[i]
        if ch == '"':
            j = i + 1
            while j < n and text[j] != '"':
                j += 2 if text[j] == "\\" else 1
            out.append(text[i : j + 1])
            i = j + 1
        elif text.startswith("//", i):
            j = text.find("\n", i)
            i = n if j < 0 else j
        elif text.startswith("/*", i):
            j = text.find("*/", i + 2)
            if j < 0:
                raise FoamParseError("unterminated /* comment")
            out.append("\n" * text.count("\n", i, j))
            i = j + 2
        else:
            out.append(ch)
            i += 1
    return "".join(out)


def tokenize(text: str) -> list[str]:
    """@brief Split comment-free text into tokens.

    @param text Content without comments.
    @return List of tokens; quoted strings keep their quotes.
    """
    return [m.group(0) for m in _TOKEN_RE.finditer(text)]


def _unquote(tok: str) -> str:
    """@brief Remove the quotes of a string token."""
    if len(tok) >= 2 and tok[0] == '"' and tok[-1] == '"':
        return tok[1:-1]
    return tok


def _parse_list(tokens: list[str], pos: int) -> tuple[list[Any], int]:
    """@brief Parse a ``( ... )`` list; ``pos`` points just after ``(``."""
    items: list[Any] = []
    while pos < len(tokens):
        tok = tokens[pos]
        if tok == ")":
            return items, pos + 1
        if tok == "(":
            sub, pos = _parse_list(tokens, pos + 1)
            items.append(sub)
        else:
            items.append(_unquote(tok))
            pos += 1
    raise FoamParseError("unbalanced parentheses")


def _parse_entries(tokens: list[str], pos: int, nested: bool) -> tuple[dict[str, Any], int]:
    """@brief Parse entries until the end of input or a closing brace."""
    result: dict[str, Any] = {}
    while pos < len(tokens):
        tok = tokens[pos]
        if tok == "}":
            if not nested:
                raise FoamParseError("unexpected }")
            return result, pos + 1
        if tok in (";", ")"):
            pos += 1
            continue
        key = _unquote(tok)
        pos += 1
        if pos >= len(tokens):
            break
        if tokens[pos] == "{":
            value, pos = _parse_entries(tokens, pos + 1, True)
            result[key] = value
            continue
        parts: list[Any] = []
        while pos < len(tokens) and tokens[pos] not in (";", "}"):
            if tokens[pos] == "(":
                sub, pos = _parse_list(tokens, pos + 1)
                parts.append(sub)
            else:
                parts.append(_unquote(tokens[pos]))
                pos += 1
        if pos < len(tokens) and tokens[pos] == ";":
            pos += 1
        if len(parts) == 1:
            result[key] = parts[0]
        elif not parts:
            result[key] = ""
        elif all(isinstance(p, str) for p in parts):
            result[key] = " ".join(parts)
        else:
            result[key] = parts
    if nested:
        raise FoamParseError("missing closing brace")
    return result, pos


def parse(text: str) -> dict[str, Any]:
    """@brief Parse dictionary text.

    @param text Dictionary content.
    @return Mapping of keys to ``str``, ``list`` or nested ``dict`` values.
    @throws FoamParseError on unbalanced brackets.
    """
    entries, _ = _parse_entries(tokenize(strip_comments(text)), 0, False)
    entries.pop("FoamFile", None)
    return entries


def load(path: Path | str) -> dict[str, Any]:
    """@brief Read and parse a dictionary file.

    @param path File to read.
    @return Parsed dictionary.
    @throws FileNotFoundError when the file does not exist.
    @throws FoamParseError with the file name added when it is malformed.
    """
    p = Path(path)
    try:
        return parse(p.read_text(errors="replace"))
    except FoamParseError as exc:
        raise FoamParseError(f"{p}: {exc}") from exc


def as_list(value: Any) -> list[str]:
    """@brief Turn a scalar or flat list into a list of strings.

    @param value Parsed value or ``None``.
    @return Strings; an empty list for ``None``.
    """
    if value is None or value == "":
        return []
    if isinstance(value, list):
        return [str(v) for v in value]
    return str(value).split()


def as_bool(value: Any, default: bool = False) -> bool:
    """@brief Interpret OpenFOAM switch words.

    @param value Parsed value.
    @param default Result for ``None`` or unknown words.
    @return ``True`` for true/yes/on/1, ``False`` for false/no/off/0.
    """
    if value is None:
        return default
    word = str(value).strip().lower()
    if word in ("true", "yes", "on", "1", "y"):
        return True
    if word in ("false", "no", "off", "0", "n", "none"):
        return False
    return default


def iter_entries(path: Path | str) -> Iterator[tuple[str, str]]:
    """@brief Yield simple ``key value;`` lines of a file in order.

    Used for ``calculationScript`` where the file order matters for tables.

    @param path File to read.
    @return Iterator of ``(key, raw value)`` pairs.
    """
    text = strip_comments(Path(path).read_text(errors="replace"))
    text = re.sub(
        r"\bFoamFile\s*\{[^}]*\}", "", text
    )  # the file header (version, format, class, object) is no value
    for m in re.finditer(r"^[ \t]*([A-Za-z_][\w.]*)[ \t]+([^;\n]*);", text, re.MULTILINE):
        yield m.group(1), m.group(2).strip()


def set_entry(path: Path | str, key: str, value: str) -> bool:
    """@brief Replace the value of ``key`` in a dictionary file in place.

    The indentation and any trailing comment of the line are kept.

    @param path File to edit.
    @param key Entry name.
    @param value New value text.
    @return ``True`` when the entry was found and changed, else ``False``.
    """
    p = Path(path)
    text = p.read_text()
    pat = re.compile(rf"^([ \t]*{re.escape(key)}[ \t]+)[^;\n]*;", re.MULTILINE)
    new, count = pat.subn(lambda m: f"{m.group(1)}{value};", text, count=1)
    if count:
        atomic_write(p, new)
    return bool(count)


def set_geo_variable(path: Path | str, name: str, value: str) -> bool:
    """@brief Set ``name = value;`` in a gmsh ``.geo`` file.

    @param path The geo file.
    @param name Variable name.
    @param value New value.
    @return ``True`` when the variable line exists and was changed.
    """
    p = Path(path)
    text = p.read_text()
    pat = re.compile(rf"^([ \t]*{re.escape(name)}[ \t]*=[ \t]*)[^;\n]*;", re.MULTILINE)
    new, count = pat.subn(lambda m: f"{m.group(1)}{value};", text, count=1)
    if count:
        atomic_write(p, new)
    return bool(count)


def has_geo_variable(path: Path | str, name: str) -> bool:
    """@brief Tell whether a geo file defines ``name = ...;``.

    @param path The geo file.
    @param name Variable name.
    @return ``True`` when found.
    """
    p = Path(path)
    if not p.is_file():
        return False
    return bool(re.search(rf"^[ \t]*{re.escape(name)}[ \t]*=", p.read_text(), re.MULTILINE))
