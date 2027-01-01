"""@file ui.py
@brief Colour themes and console output.

Colours come from a *theme*: a JSON file mapping roles (``ok``, ``warn``,
``error`` ...) to ``rich`` style strings.  Three themes ship in ``themes/``;
users may write their own file and pass ``--theme FILE`` or set
``PARAMETRICSTUDY_THEME``.  ``NO_COLOR`` and non-terminal output switch colour off.
"""

from __future__ import annotations

import json
import os
import secrets
import sys
from collections.abc import Iterable, Sequence
from pathlib import Path

from rich.console import Console
from rich.style import Style
from rich.table import Table
from rich.text import Text

#: Roles every theme must provide (missing ones fall back to the default theme).
ROLES = (
    "ok",
    "info",
    "warn",
    "error",
    "title",
    "header",
    "key",
    "value",
    "dim",
    "pending",
    "running",
    "done",
    "failed",
    "terminated",
    "node",
    "tag",
    "border",
    "captcha",
)

DEFAULT_THEME: dict[str, str] = {
    "ok": "bold #50fa7b",
    "info": "#8be9fd",
    "warn": "bold #ffcb6b",
    "error": "bold #ff5555",
    "title": "bold #ff79c6",
    "header": "bold #0d1b14 on #5fd38d",
    "key": "bold #8be9fd",
    "value": "#f8f8f2",
    "dim": "#8b93ad",
    "pending": "#ffcb6b",
    "running": "bold #8be9fd",
    "done": "#50fa7b",
    "failed": "bold #ff5555",
    "terminated": "#bd93f9",
    "node": "bold #82aaff",
    "tag": "bold #ff79c6",
    "captcha": "bold #ffffff on #c2185b",
    "border": "#4aa37a",
}

#: Folder of the shipped themes.
THEME_DIR = Path(__file__).resolve().parent.parent / "themes"


class ThemeError(ValueError):
    """@brief Raised when a theme file is unusable."""


def validate_theme(data: object) -> dict[str, str]:
    """@brief Check a theme mapping and merge it over the default theme.

    @param data Parsed JSON.
    @return Complete role-to-style mapping.
    @throws ThemeError when ``data`` is not a mapping or a style is invalid.
    """
    if not isinstance(data, dict):
        raise ThemeError("a theme must be a JSON object of role: style")
    merged = dict(DEFAULT_THEME)
    for role, style in data.items():
        if role.startswith("_"):
            continue
        if role not in ROLES:
            raise ThemeError(f"unknown role '{role}' (valid: {', '.join(ROLES)})")
        try:
            Style.parse(str(style))
        except Exception as exc:  # rich raises StyleSyntaxError
            raise ThemeError(f"role '{role}': invalid style '{style}': {exc}") from exc
        merged[role] = str(style)
    return merged


def find_theme_file(spec: str | None) -> Path | None:
    """@brief Resolve a theme name or path.

    Order: explicit ``spec`` (path or shipped name), ``PARAMETRICSTUDY_THEME``, the
    user file ``~/.config/parametricStudy/theme.json``, then ``themes/default.json``.

    @param spec Value of ``--theme`` or ``None``.
    @return Path to an existing file, or ``None`` for the default theme.
    @throws ThemeError when an explicitly requested theme does not exist.
    """
    explicit = spec or os.environ.get("PARAMETRICSTUDY_THEME")
    if explicit:
        for cand in (Path(explicit).expanduser(), THEME_DIR / f"{explicit}.json"):
            if cand.is_file():
                return cand
        raise ThemeError(f"theme '{explicit}' not found (looked for a file and in {THEME_DIR})")
    user = Path("~/.config/parametricStudy/theme.json").expanduser()
    if user.is_file():
        return user
    shipped = (
        THEME_DIR / "default.json"
    )  # the file you can edit; the dict in this module is only the fallback
    return shipped if shipped.is_file() else None


def load_theme(spec: str | None = None) -> dict[str, str]:
    """@brief Load the theme to use.

    @param spec Value of ``--theme`` or ``None``.
    @return Complete role-to-style mapping.
    @throws ThemeError for a missing or invalid explicit theme.
    """
    path = find_theme_file(spec)
    if path is None:
        return dict(DEFAULT_THEME)
    try:
        return validate_theme(json.loads(path.read_text()))
    except json.JSONDecodeError as exc:
        raise ThemeError(f"{path}: not valid JSON: {exc}") from exc


CAPTCHA_ALPHABET = (
    "ABCDEFGHJKMNPQRSTUVWXYZabcdefghjkmnpqrstuvwxyz23456789"  # mixed case; no i I l L o O 0 1 (look alike)
)


class UI:
    """@brief Console writer with themed messages and tables."""

    def __init__(
        self, theme: dict[str, str] | None = None, color: bool | None = None, width: int | None = None
    ):
        """@brief Create the writer.

        @param theme Role-to-style mapping (default theme when ``None``).
        @param color Force colour on or off; ``None`` decides from the terminal and ``NO_COLOR``.
        @param width Fixed line width (``UI_WIDTH`` is used when unset).
        """
        self.theme = theme or dict(DEFAULT_THEME)
        if color is None:
            if os.environ.get("NO_COLOR"):
                color = False
            elif os.environ.get("FORCE_COLOR"):
                color = True
            else:
                color = sys.stdout.isatty()
        env_width = os.environ.get("UI_WIDTH")
        if width is None and env_width and env_width.isdigit():
            width = int(env_width)
        if width is None and not sys.stdout.isatty():
            width = 120  # logs and pipes: wide enough that tables do not fold
        self.color = color
        self.console = Console(
            no_color=not color,
            color_system="auto" if color else None,
            force_terminal=color or None,
            width=width,
            highlight=False,
            soft_wrap=True,
        )
        self.err = Console(
            stderr=True,
            no_color=not color,
            color_system="auto" if color else None,
            force_terminal=color or None,
            width=width,
            highlight=False,
            soft_wrap=True,
        )
        self.quiet = False

    def style(self, role: str) -> str:
        """@brief Style string of a role."""
        return self.theme.get(role, "")

    def text(self, message: str, role: str) -> Text:
        """@brief Build styled text for ``role``."""
        return Text(message, style=self.style(role))

    def _line(self, tag: str, role: str, message: str, err: bool = False) -> None:
        """@brief Print ``[TAG] message`` with the tag coloured."""
        t = Text()
        t.append(f"[{tag}]", style=self.style(role))
        t.append(f" {message}")
        (self.err if err else self.console).print(t)

    def info(self, message: str) -> None:
        """@brief Informational line."""
        if not self.quiet:
            self._line("INFO", "info", message)

    def ok(self, message: str) -> None:
        """@brief Success line."""
        self._line(" OK ", "ok", message)

    def warn(self, message: str) -> None:
        """@brief Warning line (stderr)."""
        self._line("WARN", "warn", message, err=True)

    def error(self, message: str, hint: str | None = None) -> None:
        """@brief Error line (stderr) with an optional ``what to do`` hint."""
        self._line("FAIL", "error", message, err=True)
        if hint:
            self.err.print(Text(f"       -> {hint}", style=self.style("dim")))

    def title(self, message: str) -> None:
        """@brief Section heading with a rule."""
        self.console.print()
        self.console.print(Text(message, style=self.style("title")))
        self.console.print(Text("-" * min(len(message) + 4, 72), style=self.style("border")))

    def kv(self, rows: Iterable[tuple[str, object]], key_width: int = 18) -> None:
        """@brief Print aligned ``key  value`` pairs (the key column grows to the longest key)."""
        rows = list(rows)
        key_width = max([key_width, *(len(str(k)) + 2 for k, _ in rows)])
        for key, value in rows:
            t = Text()
            t.append(f"  {key:<{key_width}}", style=self.style("key"))
            t.append(str(value), style=self.style("value"))
            self.console.print(t)

    def line(self, message: str = "", role: str = "value") -> None:
        """@brief Plain themed line."""
        self.console.print(Text(message, style=self.style(role)))

    def status_text(self, status: str) -> Text:
        """@brief Status word coloured by its role."""
        role = {
            "DONE": "done",
            "FAILED": "failed",
            "RUNNING": "running",
            "PENDING": "pending",
            "TERMINATED": "terminated",
            "SKIPPED": "pending",
            "AVAILABLE": "done",
            "FULL": "running",
            "BUSY": "failed",
            "STALE": "failed",
            "OFFLINE": "failed",
            "UNUSABLE": "failed",
            "BLOCKED": "failed",
            "UNKNOWN": "pending",
            "PREPARING": "pending",
            "STOPPED": "terminated",
        }.get(status.upper(), "value")
        return Text(status, style=self.style(role))

    def table(
        self,
        title: str,
        columns: Sequence[str],
        rows: Sequence[Sequence[object]],
        status_col: str | None = None,
        right: Sequence[str] = (),
        sections: Sequence[object] | None = None,
    ) -> None:
        """@brief Print a table.

        @param title Heading shown above the table.
        @param columns Column names.
        @param rows Cell values.
        @param status_col Column whose values are coloured as case states.
        @param right Columns to right-align (numbers).
        @param sections One key per row: a separator line is drawn wherever the key changes.
        """
        tbl = Table(
            title=title or None,
            title_style=self.style("title"),
            header_style=self.style("header"),
            border_style=self.style("border"),
            title_justify="left",
            expand=False,
        )
        for c in columns:
            tbl.add_column(c, justify="right" if c in right else "left", overflow="fold")
        for i, r in enumerate(rows):
            if sections is not None and i > 0 and sections[i] != sections[i - 1]:
                tbl.add_section()
            cells: list[object] = []
            for c, v in zip(columns, r):
                if c == status_col:
                    cells.append(self.status_text(str(v)))
                else:
                    cells.append(Text(str(v)))
            tbl.add_row(*cells)  # type: ignore[arg-type]
        self.console.print(tbl)

    def confirm(self, question: str, assume_yes: bool, default: bool = False) -> bool:
        """@brief Ask a yes/no question.

        Without a terminal and without ``--yes`` the answer is ``False``, so a
        script can never confirm a destructive step by accident.

        @param question Text of the question.
        @param assume_yes ``True`` for ``--yes``.
        @param default Answer for an empty reply.
        @return The decision.
        """
        if assume_yes:
            return True
        if not sys.stdin.isatty():
            self.warn(f"{question} -- no terminal and no --yes: answering no")
            return False
        suffix = "[Y/n]" if default else "[y/N]"
        try:
            reply = input(f"{question} {suffix} ").strip().lower()
        except EOFError:
            return False
        return default if not reply else reply in ("y", "yes")

    def choose(self, question: str, letters: str, keep_case: bool = False) -> str | None:
        """@brief Ask for one letter (``k``/``s`` ...); Enter or end of input cancels.

        Without a terminal there is nobody to ask: the answer is ``None`` and the caller must say what to do
        (an option such as ``--on-duplicate``).

        @param question Text of the question, with the letters shown.
        @param letters Allowed answers (lower case, unless ``keep_case``).
        @param keep_case ``True``: ``R`` and ``r`` are different answers (letters are compared as typed).
        @return The chosen letter, or ``None`` when cancelled or when there is no terminal.
        """
        if not sys.stdin.isatty():
            return None
        while True:
            try:
                reply = input(f"{question} ").strip()
                reply = reply if keep_case else reply.lower()
            except EOFError:
                return None
            if not reply:
                self.info("cancelled; nothing was changed")
                return None
            if reply[0] in letters:
                return reply[0]
            self.warn(f"please answer with one of: {', '.join(letters)} (Enter alone cancels)")

    def confirm_destructive(self, question: str, assume_yes: bool) -> bool:
        """@brief Confirm a deletion that cannot be undone by typing a random code.

        With ``--yes`` the deletion is confirmed without asking (the person chose to skip questions).  Otherwise, on a
        terminal, a random code is shown bold, in its own colour, with ``|`` and spaces between the characters: it
        cannot be copied and pasted, it has to be read and typed.  Without a terminal there is nobody to ask and the
        answer is no.

        @param question What will be deleted.
        @param assume_yes ``True`` for ``--yes``.
        @return ``True`` when the deletion is confirmed.
        """
        if assume_yes:
            return True
        if not sys.stdin.isatty():
            self.warn(f"{question} -- no terminal and no --yes: answering no")
            return False
        code = "".join(secrets.choice(CAPTCHA_ALPHABET) for _ in range(5))
        while not (any(c.isupper() for c in code) and any(c.islower() for c in code)):  # always mixed case
            code = "".join(secrets.choice(CAPTCHA_ALPHABET) for _ in range(5))
        self.warn(f"{question}  This cannot be undone.")
        shown = Text(" | ".join(code), style=self.style("captcha") or "bold reverse")
        self.console.print(
            Text("Type the characters without spaces or bars:  ") + Text(" ") + shown + Text(" ")
        )
        try:
            reply = input("code (anything else cancels): ").strip()
        except EOFError:
            return False
        if reply != code:
            self.info("the code did not match: nothing was deleted")
            return False
        return True
