"""@file context.py
@brief The object handed to every command: study, console, model, options."""

from __future__ import annotations

import argparse
import shlex
import sys
from collections.abc import Iterator
from contextlib import contextmanager
from dataclasses import dataclass
from pathlib import Path

from . import history
from .config import Study
from .model import Model
from .ui import UI
from .util import file_lock


class UserError(Exception):
    """@brief A mistake of the user: printed as ``[FAIL] message`` plus a hint, exit code 2."""

    def __init__(self, message: str, hint: str = ""):
        """@param message What is wrong. @param hint What to do about it."""
        super().__init__(message)
        self.hint = hint


@dataclass
class Ctx:
    """@brief Everything a command needs."""

    root: Path
    ui: UI
    args: argparse.Namespace
    argv: list[str] | None = None
    _study: Study | None = None
    _model: Model | None = None

    @property
    def study(self) -> Study:
        """@brief The loaded study (loaded on first use)."""
        if self._study is None:
            self._study = Study(self.root)
        return self._study

    @property
    def model(self) -> Model:
        """@brief The timing model of the study."""
        if self._model is None:
            s = self.study
            self._model = Model(
                s.timings_dir,
                overrides=s.speed_override,
                half_life_days=s.settings.half_life,
                min_samples=s.settings.min_samples,
            )
        return self._model

    @property
    def yes(self) -> bool:
        """@brief ``--yes`` given."""
        return bool(self.args.yes)

    @property
    def dry(self) -> bool:
        """@brief ``--dry-run`` given."""
        return bool(self.args.dry_run)

    def command_line(self) -> str:
        """@brief The command line as typed."""
        argv = self.argv if self.argv is not None else sys.argv[1:]
        return "parametricStudy " + " ".join(shlex.quote(a) for a in argv)

    def log_history(self, lines: list[str] | None = None) -> None:
        """@brief Add this command to the history (not for dry runs)."""
        if not self.dry:
            history.add(self.root, self.study.settings.tz, self.command_line(), lines)

    def reason(self, default: str = "") -> str:
        """@brief The ``--reason`` text, asked for when missing and a terminal exists."""
        if self.args.reason:
            return str(self.args.reason)
        if sys.stdin.isatty() and not self.yes:
            try:
                return input("Reason (written to the history): ").strip()
            except EOFError:
                return default
        return default

    def recover_interrupted(self) -> None:
        """@brief Undo what a power cut or kill left half done (renumbering, appended cases).

        Called with the study lock held, before the command does anything.
        """
        from . import appendfrom, renumber

        if renumber.pending(self.root):
            self.ui.warn("A renumbering was interrupted (power cut or kill): rolling it back")
            problems = renumber.undo(self.root)
            for p in problems:
                self.ui.warn(p)
            if problems:
                raise UserError(
                    "the interrupted renumbering could not be undone completely",
                    "look at the .__renum__* files and parametricSuite/renumber.journal, fix by hand",
                )
            self.ui.ok("interrupted renumbering rolled back; run it again if you still want it")
            history.add(
                self.root, self.study.settings.tz, "recovery", ["Interrupted renumbering rolled back"]
            )
        for d in appendfrom.unfinished(self.root):
            self.ui.warn(
                f"An earlier --append-from did not finish (power cut or kill): rolling it back ({d.name})"
            )
            problems = appendfrom.rollback(self.root, d)
            for p in problems:
                self.ui.warn(p)
            if problems:
                raise UserError(
                    f"the interrupted import {d.name} could not be undone completely",
                    "the damaged saved copy is named above; restore that file by hand, then delete "
                    f"parametricImport/{d.name}/IN_PROGRESS",
                )
            history.add(
                self.root, self.study.settings.tz, "recovery", [f"Interrupted import rolled back: {d.name}"]
            )

    @contextmanager
    def exclusive(self) -> Iterator[None]:
        """@brief Hold the study lock: only one command that changes the study at a time.

        @throws UserError when a run (or another editing command) holds it.
        """
        with file_lock(self.root / "parametricSuite" / "study.lock", blocking=False) as got:
            if not got:
                raise UserError(
                    "another run or edit is using this study (parametricSuite/study.lock)",
                    "wait for it, or stop it, before starting a second one",
                )
            self.recover_interrupted()
            yield
