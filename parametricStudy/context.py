"""@file context.py
@brief The object handed to every command: study, console, model, options."""

from __future__ import annotations

import argparse
import itertools
import shlex
import sys
import time
from collections.abc import Iterator
from contextlib import contextmanager
from dataclasses import dataclass, field
from pathlib import Path

from . import history
from .config import Study
from .model import Model
from .ui import UI
from .util import file_lock, fmt_duration


class UserError(Exception):
    """@brief A mistake of the user: printed as ``[FAIL] message`` plus a hint, exit code 2."""

    def __init__(self, message: str, hint: str = ""):
        """@param message What is wrong. @param hint What to do about it."""
        super().__init__(message)
        self.hint = hint


_RUN_IDS = itertools.count(1)


@dataclass
class Ctx:
    """@brief Everything a command needs."""

    root: Path
    ui: UI
    args: argparse.Namespace
    argv: list[str] | None = None
    _study: Study | None = None
    _model: Model | None = None
    run_id: int = field(default_factory=lambda: next(_RUN_IDS))  # one block of the history per command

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
        """@brief The options as typed, without the study folder (``run`` when there are none)."""
        argv = self.argv if self.argv is not None else sys.argv[1:]
        keep = []
        for a in argv:
            try:
                same = not a.startswith("-") and Path(a).expanduser().resolve() == self.root.resolve()
            except OSError:
                same = False
            if not same:
                keep.append(a)
        return " ".join(shlex.quote(a) for a in keep) or "run"

    def log_history(self, lines: list[str] | None = None) -> None:
        """@brief Add this command to the history (not for dry runs)."""
        if not self.dry:
            history.add(self.root, self.study.settings.tz, self.command_line(), lines, self.run_id)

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
                self.root,
                self.study.settings.tz,
                "(automatic recovery)",
                ["interrupted renumbering rolled back"],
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
                self.root,
                self.study.settings.tz,
                "(automatic recovery)",
                [f"interrupted import rolled back: {d.name}"],
            )

    @contextmanager
    def exclusive(self) -> Iterator[None]:
        """@brief Hold the study lock: only one command that changes the study at a time.

        With ``--wait [SEC]`` (or ``lockWait`` in paramDict) a busy study is not an error: the command tries again
        every SEC seconds and starts when the other run or edit is over (like a package manager waiting for the
        dpkg lock).  Ctrl-C stops the waiting.

        @throws UserError when a run (or another editing command) holds it and no waiting was asked for.
        """
        arg = getattr(self.args, "wait", None)
        every = float(arg) if arg is not None else self.study.settings.lock_wait
        began = time.time()
        tries = 0
        while True:
            with file_lock(self.root / "parametricSuite" / "study.lock", blocking=False) as got:
                if got:
                    if tries:
                        self.ui.ok(f"the study is free after {fmt_duration(time.time() - began)}: starting")
                    self.recover_interrupted()
                    yield
                    return
            if every <= 0:
                raise UserError(
                    "another run or edit is using this study (parametricSuite/study.lock)",
                    "wait for it, or stop it, before starting a second one; or let this command wait: --wait [SEC]",
                )
            if tries == 0:
                self.ui.info(
                    f"another run or edit is using this study (parametricSuite/study.lock): trying again every "
                    f"{every:g} s until it is over (Ctrl-C to give up)"
                )
            elif tries % max(1, round(300 / every)) == 0:
                self.ui.info(f"still waiting for the study ({fmt_duration(time.time() - began)})")
            tries += 1
            time.sleep(every)
