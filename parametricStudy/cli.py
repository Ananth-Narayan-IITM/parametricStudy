"""@file cli.py
@brief Command line: option definitions, validation and dispatch.

Option names follow the old bash engine (``-m -r -t -l -x -P -C ...``).  Where a
better name exists it is added and the old one is kept as an alias, so no
script breaks.  ``allParametric --help`` lists everything; ``--help-topics`` lists
the longer explanations.
"""

from __future__ import annotations

import argparse
import os
import sys
from pathlib import Path

from . import __version__
from .config import ConfigError
from .context import Ctx, UserError
from .ui import UI, ThemeError, load_theme

PROG = "allParametric"

EPILOG = """\
Combinations that make sense
  -r -T T... -n            preview a resume for some tags
  -d -T T...               rerun only some tags from scratch
  -t T... then --renumber-tags U... -S 1     drop old results, close the gaps
  --close-gaps [--by-tag]  renumber all cases from 1 without a gap (--by-tag: one block per tag)
  Not allowed: two commands together (-x -m), run modes with commands (-a -x),
  -d with -a, or a modifier that the command does not use (-S -x).

Number gaps
  -a (append) and -k warn when case numbers have gaps (e.g. after -t or -D).
  Fix with  --close-gaps  (preview with -n).  strictNumbering true in paramDict
  makes -a stop instead of warn.

Colours
  --theme NAME|FILE   themes/default|light|colorblind|mono, or your own JSON file
  PARAMETRICSTUDY_THEME / ~/.config/parametricStudy/theme.json are used when --theme is absent.
  NO_COLOR=1 or --no-color switches colour off.

Examples
  allParametric -k                              check everything before a long run
  allParametric /path/study -d                  fresh run, delete old results
  allParametric -a                              add a new batch of cases
  allParametric -P                              plan: which case where, predicted lead time
  allParametric -r -n                           what would a resume do?
  allParametric -R c12 c15                      rerun two cases
  allParametric -X c12 -W "not converging"      stop a running case, keep its files
  allParametric -t coarse -n                    preview a tag deletion
  allParametric --close-gaps -y                 renumber from 1, no gap
  allParametric -C --default                    measure the nodes, keep it in models/default
  allParametric --stop-node n3 -W "needed"      nobody new on n3 for the running suite
  allParametric --toggle P --case c3 c4         mark cases as passed (F = failed; no P/F flips them)
  allParametric --excel                         write the Excel report
"""

COMMAND_DESTS = [
    "observe",
    "pdf",
    "pdf_template_init",
    "metadata",
    "resume",
    "delete_tags",
    "status",
    "clean",
    "case",
    "toggle",
    "rerun",
    "delete_cases",
    "terminate_cases",
    "renumber_tags",
    "close_gaps",
    "merge_tags",
    "append_from",
    "stop_node",
    "start_node",
    "clean_containers",
    "clean_nodes",
    "core_screening",
    "plan",
    "calibrate",
    "show_timings",
    "forget_timings",
    "check",
    "export",
    "history",
    "completion",
    "excel",
    "version",
]


def build_parser() -> argparse.ArgumentParser:
    """@brief Build the argument parser.

    @return The parser (also used to generate the shell completion).
    """
    p = argparse.ArgumentParser(
        prog=PROG,
        usage=f"{PROG} [caseDir] [run mode]  |  {PROG} [caseDir] <command> [options]",
        description="allParametric - parametric study engine for OpenFOAM / DAFoam (Python master, thin bash workers).\n"
        "caseDir is optional; the current directory is used when it is left out.",
        epilog=EPILOG,
        formatter_class=argparse.RawDescriptionHelpFormatter,
        add_help=False,
        allow_abbrev=False,
    )
    g = p.add_argument_group("Most used")
    g.add_argument(
        "-m",
        "--metadata",
        "--run-info",
        action="store_true",
        help="overview: settings, tag comments, case groups, status",
    )
    g.add_argument(
        "-r",
        "--resume",
        "--rerun-unfinished",
        action="store_true",
        help="finish every case that is not DONE (after a stop or crash)",
    )
    g.add_argument(
        "-l",
        "--status",
        "--suite-status",
        action="store_true",
        help="tag status table and the next free case number (-v: every case)",
    )
    g.add_argument(
        "-t",
        "--delete-tags",
        nargs="+",
        metavar="T",
        help="delete the RESULTS of tags (the tags stay configured)",
    )
    g.add_argument(
        "-x", "--clean", action="store_true", help="remove generated results (the timing model is kept)"
    )
    g.add_argument(
        "--model",
        action="store_true",
        help="with -x: also remove the study's timing model (paramTimings); with --default as well the default model",
    )
    g.add_argument(
        "--clear-history",
        action="store_true",
        help="delete parametricHistory.txt (alone, or together with -x)",
    )
    g.add_argument(
        "--all",
        action="store_true",
        help="with -x: remove everything generated: results, parametricSuite, timing model and history",
    )

    g = p.add_argument_group("Run modes (what happens to earlier results; default is --backup)")
    g.add_argument("-b", "--backup", action="store_true", help="keep earlier results as [backupN]... folders")
    g.add_argument("-d", "--delete", action="store_true", help="delete earlier results first")
    g.add_argument(
        "-a", "--append", action="store_true", help="keep earlier results and add new case numbers"
    )
    g.add_argument(
        "-T", "--tag", "--tags", nargs="+", metavar="T", help="run, clean, resume or plan only these tags"
    )

    g = p.add_argument_group("Cases")
    g.add_argument(
        "-c",
        "--case",
        nargs="+",
        metavar="NAME",
        help="show a case; a RUNNING case is followed live (its log, like tail -f, until it ends or Ctrl-C; "
        "--no-follow shows only the last lines); with --toggle: the cases to change",
    )
    g.add_argument(
        "--wait",
        nargs="?",
        const=60.0,
        type=float,
        metavar="SEC",
        help="when another run or edit holds the study, try again every SEC seconds (60 without a value) instead of "
        "stopping, and go on when it is over (0: stop; paramDict lockWait sets the default)",
    )
    g.add_argument(
        "--no-follow", action="store_true", help="with -c: print the last log lines, do not follow"
    )
    g.add_argument(
        "--toggle",
        nargs="*",
        metavar="[P|F] [C]",
        help="set finished cases to P (pass = DONE) or F (FAILED) by hand, or flip them when P/F is left out: "
        "--toggle P --case c3 c4  (the solution is for you to judge); status table, history and model follow",
    )
    g.add_argument(
        "-R", "--rerun", nargs="+", metavar="C", help="rerun named cases from the base case (C or tag/C)"
    )
    g.add_argument("-D", "--delete-cases", nargs="+", metavar="C", help="delete cases, their logs and rows")
    g.add_argument(
        "-X",
        "--terminate",
        "--terminate-cases",
        nargs="*",
        metavar="C",
        help="stop running cases on purpose (creates ABORT in their folder; the controlDict must stop on it). With --stop-node and no names: stop the cases there",
    )
    g.add_argument(
        "-W", "--reason", metavar="TEXT", help="why (asked for when left out); stored in the history"
    )

    g = p.add_argument_group("Tags and numbering")
    g.add_argument(
        "--unlist", action="store_true", help="with -t: also remove the tags from tagCases and tagNodes.conf"
    )
    g.add_argument(
        "--purge",
        "--remove-tag-dirs",
        action="store_true",
        help="with -t: --unlist and delete the tag folder too",
    )
    g.add_argument(
        "--renumber-tags", nargs="+", metavar="T", help="renumber the cases of the given tags in order"
    )
    g.add_argument(
        "-S",
        "--start",
        type=int,
        metavar="N",
        help="first number for --renumber-tags / --close-gaps (default 1)",
    )
    g.add_argument(
        "--close-gaps",
        action="store_true",
        help="renumber ALL cases from 1 without a gap (results, tables, history follow)",
    )
    g.add_argument(
        "--by-tag",
        action="store_true",
        help="with --close-gaps: one block of numbers per tag (tags in study order) instead of the compact layout",
    )
    g.add_argument(
        "-M", "--merge-tags", action="store_true", help="copy tag results into the main result tree"
    )
    g.add_argument(
        "--append-from",
        metavar="DIR",
        help="add the cases of another study folder: next numbers, tables, logs, timing model; --tag T = the tag that receives them",
    )
    g.add_argument(
        "--on-duplicate",
        choices=["keep", "skip"],
        help="a case with the same parameter values already exists (with --append-from: same tag and values; "
        "in a run: any tag): keep = run it again under a new number, skip = leave it out; "
        "without it you are asked per case, and -y skips repeats of the same tag and keeps those of other tags",
    )
    g.add_argument(
        "--prefer-model",
        choices=["existing", "incoming"],
        help="with --append-from: both models have a node, with different values",
    )

    g = p.add_argument_group("Taking a node away from a RUNNING suite")
    g.add_argument(
        "--stop-node",
        nargs="+",
        metavar="N",
        help="no new case goes to these nodes; running cases finish; the scheduler plans without them",
    )
    g.add_argument(
        "--kill-running",
        action="store_true",
        help="with --stop-node: stop the cases running there at once (they become TERMINATED)",
    )
    g.add_argument("--start-node", nargs="+", metavar="N", help="give the nodes back")
    g.add_argument(
        "--core-screening",
        action="store_true",
        help="time the base case with 1, 2, 4 ... ranks (coreList) on one node (--node N) and recommend a rank "
        "count (same as coreScreening true in paramDict)",
    )
    g.add_argument("-s", "--save-on-failure", action="store_true", help=argparse.SUPPRESS)  # old, ignored
    g.add_argument("--reset-sequence", action="store_true", help=argparse.SUPPRESS)  # old, only a notice
    g.add_argument(
        "-f", "--force", "-N", "--renumber", "--renumber-cases", action="store_true", help=argparse.SUPPRESS
    )
    g.add_argument(
        "--clean-nodes",
        action="store_true",
        help="remove what this study left on EVERY node: finished or orphaned job folders and (container runtime) "
        "the kept containers; running jobs and results not yet fetched are never touched (-n only lists)",
    )
    g.add_argument(
        "--include-others",
        action="store_true",
        help="with --clean-nodes: also remove the NOT RUNNING job folders of other studies or without an owner in the "
        "tempRoot of the nodes (your own leftovers of earlier studies); the list is shown first, running ones stay",
    )
    g.add_argument(
        "--clean-containers",
        action="store_true",
        help="container runtime: remove the kept per-node containers (the next study compiles again)",
    )

    g = p.add_argument_group("Scheduling and the timing model")
    g.add_argument(
        "-P",
        "--plan",
        action="store_true",
        help="show which case would run where and when; starts nothing (add -a/-b/-d for that mode's numbers)",
    )
    g.add_argument(
        "-C",
        "--calibrate",
        nargs="*",
        metavar="C",
        help="measure the nodes: alone = speed, 1..k copies = slowdown against busy cores; without a case name (and \nalways with --default) the built-in benchmark is used, no study case is needed",
    )
    g.add_argument(
        "--node", "--nodes", nargs="+", metavar="N", help="with -C or --forget-timings: only these nodes"
    )
    g.add_argument(
        "--repeat",
        "--repeats",
        type=int,
        metavar="N",
        help="with -C: runs per level (default 2; 1 for the built-in one)",
    )
    g.add_argument(
        "--bench-seconds",
        type=float,
        metavar="S",
        help="with -C and the built-in benchmark: time of one copy alone (default 120 s; shorter is less exact)",
    )
    g.add_argument(
        "--default",
        action="store_true",
        help="with -C / --forget-timings / -x --model: use the default model of this PC (models/default)",
    )
    g.add_argument(
        "--schedule",
        "--scheduler",
        metavar="MODE",
        help="auto (default), fifo, longestFirst, shortestFirst, area, bestFit",
    )
    g.add_argument(
        "--show-timings",
        "--model-show",
        action="store_true",
        help="what the scheduler has learned: node ranking, case costs, estimates",
    )
    g.add_argument(
        "--forget-timings",
        "--model-forget",
        nargs="*",
        metavar="T",
        help="clear the study's timing model (all, some tags, or with --node some nodes)",
    )

    g = p.add_argument_group("Reports")
    g.add_argument(
        "--excel",
        nargs="?",
        const=True,
        metavar="FILE",
        help="write the Excel report (default parametricStudy.xlsx)",
    )
    g.add_argument(
        "-H",
        "--history",
        nargs="?",
        const=10,
        type=int,
        metavar="N",
        help="show the newest N history entries (default 10)",
    )
    g.add_argument("-v", "--verbose", action="store_true", help="more detail (-l: every case)")

    g = p.add_argument_group("Observations (your notes, markdown, appended any time)")
    g.add_argument(
        "-o",
        "--observe",
        nargs="?",
        const="",
        metavar="TEXT",
        help="write an observation: without TEXT vim opens with the earlier notes (correct them, add yours at the end); with TEXT it is appended. \\n in TEXT is a new line",
    )
    g.add_argument(
        "--from-file", metavar="FILE", help="with -o: take the markdown from FILE (- = standard input)"
    )
    g.add_argument(
        "--about",
        nargs="+",
        metavar="X",
        help="with -o: the tags/cases the note is about; with --pdf: only the notes about them",
    )
    g.add_argument(
        "--pdf",
        nargs="?",
        const=True,
        metavar="FILE",
        help="PDF of the study identification, the cases and the observations (default parametricObservations.pdf)",
    )
    g.add_argument("--no-open", action="store_true", help="with --pdf: do not open the PDF viewer")
    g.add_argument(
        "--pdf-template", metavar="FILE", help="PDF template (default system/observationTemplate.json)"
    )
    g.add_argument(
        "--pdf-template-init",
        action="store_true",
        help="write system/observationTemplate.json (title, header/footer, logo, page, font, colour, sections) to edit",
    )

    g = p.add_argument_group("Safety")
    g.add_argument("-n", "--dry-run", action="store_true", help="show what would happen; change nothing")
    g.add_argument(
        "-y",
        "--yes",
        action="store_true",
        help="answer yes to every question, including the typed code of big deletions (-d, -x, -t, -D); required "
        "without a terminal",
    )

    g = p.add_argument_group("Setup and help")
    g.add_argument(
        "-k",
        "--check",
        action="store_true",
        help="check configuration, parameters, nodes, disk, numbering; change nothing",
    )
    g.add_argument(
        "-e",
        "--export",
        action="store_true",
        help="add the command to PATH (~/.bashrc) and enable tab completion;  with -m: write the overview as "
        "markdown (parametricMetadata.md in the study folder)",
    )
    g.add_argument(
        "--export-file",
        metavar="FILE",
        help="with -m: the markdown file to write (relative paths are in the study folder); implies -e",
    )
    g.add_argument("--completion", action="store_true", help="print the bash completion script")
    g.add_argument(
        "--theme", metavar="NAME|FILE", help="colour theme: default, light, colorblind, mono, or a JSON file"
    )
    g.add_argument("--no-color", action="store_true", help="no colours")
    g.add_argument("--dir", metavar="DIR", help="study folder (same as the first argument)")
    g.add_argument("-V", "--version", action="store_true", help="show the version")
    g.add_argument("-h", "--help", action="store_true", help="this text")
    return p


def _active_commands(a: argparse.Namespace) -> list[str]:
    """@brief Names of the commands that were given."""
    out = []
    for d in COMMAND_DESTS:
        v = getattr(a, d, None)
        if d == "terminate_cases":
            continue
        if v not in (None, False):
            out.append(d)
    return out


def validate(a: argparse.Namespace) -> None:
    """@brief Reject combinations that make no sense.

    @param a Parsed arguments.
    @throws UserError with an explanation.
    """
    if a.force:
        raise UserError(
            "-f/--force, -N/--renumber and --renumber-cases were removed in the bash engine too",
            "delete old results with  -t <tags>  and close the gaps with  --close-gaps",
        )
    cmds = _active_commands(a)
    if a.metadata and "export" in cmds:  # -m -e: the overview as markdown, not the PATH setup
        cmds.remove("export")
    if a.export_file and not a.metadata:
        raise UserError("--export-file belongs to -m", "allParametric -m --export-file overview.md")
    # --stop-node with -X and no names is a modifier, not a second command
    if a.stop_node and a.terminate is not None and not a.terminate:
        a.kill_running = True
        a.terminate = None
        cmds = _active_commands(a)
    if a.toggle is not None:  # --case names are the cases to toggle, not a second command
        a.toggle_words = [*a.toggle, *(a.case or [])]
        a.case = None
        cmds = _active_commands(a)
    if a.terminate:
        a.terminate_cases = a.terminate
        cmds.append("terminate_cases")
    if a.terminate is not None and not a.terminate and not a.stop_node:
        raise UserError("-X needs case names", "allParametric -X c12 -W 'why'")
    # -t is also read as --tag by mistake? keep both distinct
    if len(cmds) > 1:
        raise UserError(
            f"two commands together: {', '.join('--' + c.replace('_', '-') for c in cmds)}",
            "run them one after the other",
        )
    modes = [m for m in ("backup", "delete", "append") if getattr(a, m)]
    if a.delete and a.append:
        raise UserError("-d with -a", "-d deletes the earlier results, -a keeps them: choose one")
    if len(modes) > 1 and False:
        pass
    if cmds and modes and not (cmds == ["plan"] or False):
        raise UserError(
            f"run mode (-{modes[0][0]}) with command --{cmds[0].replace('_', '-')}",
            "run modes start a run; commands only inspect or edit",
        )
    if a.start is not None and not (a.renumber_tags or a.close_gaps):
        raise UserError("-S is used only with --renumber-tags or --close-gaps")
    if a.by_tag and not a.close_gaps:
        raise UserError("--by-tag is used only with --close-gaps")
    if (a.unlist or a.purge) and not a.delete_tags:
        raise UserError("--unlist/--purge are used only with -t")
    if a.kill_running and not a.stop_node:
        raise UserError("--kill-running is used only with --stop-node")
    if a.model and not a.clean:
        raise UserError("--model is used only with -x")
    if a.all and not a.clean:
        raise UserError("--all is used only with -x")
    if a.clear_history and not a.clean and (cmds or modes):
        raise UserError("--clear-history is used alone or with -x")
    if a.prefer_model and not a.append_from:
        raise UserError("--prefer-model is used only with --append-from")
    if a.on_duplicate and cmds and not a.append_from:
        raise UserError("--on-duplicate is used only with --append-from or a run (-a, -b, -d)")
    if a.bench_seconds is not None and (a.calibrate is None or a.bench_seconds <= 0):
        raise UserError("--bench-seconds is used with -C and must be positive")
    if a.repeat is not None and a.calibrate is None:
        raise UserError("--repeat is used only with -C")
    if a.default and not (a.calibrate is not None or a.forget_timings is not None or a.clean):
        raise UserError("--default is used with -C, --forget-timings or -x --model")
    if a.node and not (a.calibrate is not None or a.forget_timings is not None):
        raise UserError("--node is used with -C or --forget-timings")
    if a.schedule:
        from .scheduler import canonical

        try:
            a.schedule = canonical(a.schedule)
        except ValueError as exc:
            raise UserError(str(exc)) from exc


def completion_script() -> str:
    """@brief Bash completion for the options."""
    opts = sorted({s for act in build_parser()._actions for s in act.option_strings if s.startswith("--")})
    return (
        f'_{PROG}_complete() {{\n  local cur="${{COMP_WORDS[COMP_CWORD]}}"\n'
        f'  COMPREPLY=( $(compgen -W "{" ".join(opts)}" -- "$cur") )\n}}\n'
        f"complete -o default -F _{PROG}_complete {PROG}\n"
    )


def _resolve_root(argv: list[str], a: argparse.Namespace) -> tuple[Path, list[str]]:
    """@brief Split the optional leading study folder from the arguments."""
    if a.dir:
        return Path(a.dir), argv
    if argv and not argv[0].startswith("-") and Path(argv[0]).is_dir():
        return Path(argv[0]), argv[1:]
    return Path.cwd(), argv


def main(argv: list[str] | None = None) -> int:
    """@brief Entry point.

    @param argv Arguments (default ``sys.argv[1:]``).
    @return Exit code: 0 ok, 1 cases failed or check failed, 2 usage error, 130 interrupted.
    """
    argv = list(sys.argv[1:] if argv is None else argv)
    parser = build_parser()
    pre_root: Path | None = None
    if argv and not argv[0].startswith("-") and Path(argv[0]).is_dir():
        pre_root, argv = Path(argv[0]), argv[1:]
    try:
        a = parser.parse_args(argv)
    except SystemExit as exc:
        return int(exc.code or 0) if exc.code != 2 else 2
    if a.version:
        print(f"{PROG} {__version__}")
        return 0
    if a.help:
        parser.print_help()
        return 0
    if a.completion:
        print(completion_script(), end="")
        return 0
    if a.reset_sequence:
        print(
            "--reset-sequence is not needed: the next case number is recomputed from disk on every command (-l shows it)"
        )
        return 0
    color = False if a.no_color else None
    try:
        theme = load_theme(a.theme)
    except ThemeError as exc:
        print(f"[FAIL] theme: {exc}", file=sys.stderr)
        return 2
    ui = UI(theme, color=color)
    root = pre_root or (Path(a.dir) if a.dir else Path.cwd())
    ctx = Ctx(root, ui, a, argv=[*([str(pre_root)] if pre_root else []), *argv])
    try:
        validate(a)
        return dispatch(ctx)
    except UserError as exc:
        ui.error(str(exc), exc.hint)
        return 2
    except ConfigError as exc:
        ui.error(str(exc), "allParametric -k checks the whole configuration")
        return 2
    except KeyboardInterrupt:
        ui.warn("interrupted")
        return 130
    except PermissionError as exc:
        ui.error(
            f"permission denied: {exc.filename or exc}",
            _permission_hint(exc.filename),
        )
        return 2
    except BrokenPipeError:
        return 0


def check_writable(root: Path) -> None:
    """@brief Stop with an explanation when this user cannot write in the study folder (typical in a container mount).

    @param root Study folder.
    @throws UserError naming the owner, the mode and what to do.
    """
    suite = root / "parametricSuite"
    for d in (root, suite) if suite.exists() else (root,):
        if os.access(d, os.W_OK | os.X_OK):
            continue
        try:
            st = d.stat()
            who = f"owner uid {st.st_uid}, group gid {st.st_gid}, mode {st.st_mode & 0o7777:o}"
        except OSError:
            who = "unknown owner"
        raise UserError(
            f"no write permission in {d} ({who}); this user is uid {os.getuid()}, groups {sorted(os.getgroups())}",
            "give this user (or a group it belongs to) write access, e.g. on the host:  chgrp -R <group> <study> && "
            "chmod -R g+rwX <study> && chmod g+s <study>;  or work in a copy of the study that this user owns",
        )


def _permission_hint(filename: object) -> str:
    """@brief Owner, mode and the user's ids of the folder that refused the write, and what to do."""
    d = Path(str(filename)).parent if filename else None
    while d is not None and not d.exists() and d != d.parent:
        d = d.parent
    try:
        st = d.stat() if d else None
    except OSError:
        st = None
    who = (
        f"{d}: owner uid {st.st_uid}, group gid {st.st_gid}, mode {st.st_mode & 0o7777:o}; "
        if st and d
        else ""
    )
    return (
        f"{who}this user is uid {os.getuid()}, groups {sorted(os.getgroups())}.  Give the group write access "
        "(the files of the host user are 'other' for a container user); with the DAFoam helper: "
        "sudo bash fixPermissions/fix_dafoam_permissions.sh (it also covers the mounted study folder)"
    )


def dispatch(ctx: Ctx) -> int:
    """@brief Run the chosen command (commands that change the study hold the study lock).

    @param ctx Command context.
    @return Exit code.
    """
    fn, mutating = select_command(ctx)
    if not mutating or ctx.dry:
        return fn(ctx)
    check_writable(ctx.root)
    with ctx.exclusive():
        return fn(ctx)


def select_command(ctx: Ctx):
    """@brief Pick the function for the given options.

    @param ctx Command context.
    @return ``(function, changes_the_study)``.
    """
    from . import commands_admin as adm
    from . import commands_model as mod
    from . import commands_notes as notes
    from . import commands_run as run

    a = ctx.args
    table = [
        (a.export and not a.metadata, cmd_export, False),
        (a.observe is not None, notes.cmd_observe, False),
        (bool(a.pdf), notes.cmd_pdf, False),
        (a.pdf_template_init, notes.cmd_pdf_template_init, False),
        (a.check, adm.cmd_check, False),
        (a.history is not None, run.cmd_history, False),
        (a.status, run.cmd_status, False),
        (a.metadata, run.cmd_metadata, False),
        (a.show_timings, mod.cmd_show_timings, False),
        (a.forget_timings is not None, mod.cmd_forget_timings, True),
        (a.calibrate is not None, mod.cmd_calibrate, True),
        (a.plan, run.cmd_plan, False),
        (a.close_gaps, adm.cmd_close_gaps, True),
        (bool(a.renumber_tags), adm.cmd_renumber, True),
        (bool(a.delete_tags), adm.cmd_delete_tags, True),
        (bool(a.delete_cases), adm.cmd_delete_cases, True),
        (a.merge_tags, adm.cmd_merge_tags, True),
        (bool(a.append_from), adm.cmd_append_from, True),
        (bool(a.stop_node), adm.cmd_stop_node, False),
        (bool(a.start_node), adm.cmd_start_node, False),
        (a.clean_containers, adm.cmd_clean_containers, False),
        (a.clean_nodes, adm.cmd_clean_nodes, False),
        (a.core_screening, mod.cmd_core_screening, True),
        (
            bool(getattr(a, "terminate_cases", None)),
            lambda c: adm.cmd_terminate_cases(c, a.terminate_cases),
            False,
        ),
        (a.clean, adm.cmd_clean, True),
        (a.clear_history, adm.cmd_clear_history, True),
        (a.toggle is not None, adm.cmd_toggle, True),
        (bool(a.case), run.cmd_case, False),
        (bool(a.rerun), run.cmd_rerun, True),
        (a.resume, run.cmd_resume, True),
        (bool(a.excel), adm.cmd_excel, False),
    ]
    for cond, fn, mut in table:
        if cond:
            return fn, mut
    return run.cmd_run, True


COMPLETION_CACHE = "~/.cache/allParametric.completion"


def completion_lines(root: Path) -> str:
    """@brief The ``~/.bashrc`` lines: PATH and a completion script that is generated once and then only sourced.

    Starting Python for ``--completion`` costs about 0.3 s in every new shell; the cache file is rebuilt only when the
    program is newer than it (after an update).
    """
    cache = COMPLETION_CACHE
    return (
        f'export PATH="{root}/bin:$PATH"  # allParametric\n'
        f'[ {cache} -nt "{root}/parametricStudy/cli.py" ] || {{ mkdir -p ~/.cache; '
        f"{PROG} --completion > {cache} 2>/dev/null; }}; "
        f"source {cache}  # allParametric completion\n"
    )


def cmd_export(ctx: Ctx) -> int:
    """@brief ``-e``: add the command and a cached tab completion to ``~/.bashrc`` (an older line is replaced)."""
    root = Path(__file__).resolve().parent.parent
    line = completion_lines(root)
    rc = Path("~/.bashrc").expanduser()
    text = rc.read_text() if rc.is_file() else ""
    if line in text:
        ctx.ui.ok("already set up in ~/.bashrc")
        return 0
    old = [ln for ln in text.splitlines() if "# allParametric" in ln]
    ctx.ui.line(line)
    if old:
        ctx.ui.info(
            f"an earlier setup ({len(old)} line(s) marked '# allParametric') is replaced by these lines"
        )
    if ctx.dry or not ctx.ui.confirm(
        "replace them in ~/.bashrc?" if old else "append these lines to ~/.bashrc?", ctx.yes
    ):
        return 0
    kept = "\n".join(ln for ln in text.splitlines() if "# allParametric" not in ln).rstrip("\n")
    rc.write_text((kept + "\n\n" if kept else "") + line)
    ctx.ui.ok("added; open a new shell (the completion is cached in " + COMPLETION_CACHE + ")")
    return 0


if __name__ == "__main__":
    sys.exit(main())

_ = os
