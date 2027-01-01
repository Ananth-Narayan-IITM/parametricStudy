"""@file commands_admin.py
@brief Commands that check, repair and edit a study (no case is run)."""

from __future__ import annotations

import json
import re
import shutil
import time
from pathlib import Path

from . import history, renumber
from .appendfrom import cmd_append_from  # noqa: F401 - re-exported for the command table
from .commands_run import parse_case_ref, selected_tags, show_cases, warn_gaps
from .config import ConfigError, Study
from .context import Ctx, UserError
from .engine import Engine
from .store import Store, all_cases, find_gaps, foreign_numbers, plan_by_tag, plan_close_gaps
from .util import atomic_write, natural_key, read_csv, write_csv


# ----------------------------------------------------------------------
# check
# ----------------------------------------------------------------------
def cmd_check(ctx: Ctx) -> int:
    """@brief ``-k``: check configuration, parameters, nodes, disk, numbering; change nothing.

    @param ctx Command context.
    @return 0 when there is no error, 1 otherwise.
    """
    study, ui = ctx.study, ctx.ui
    ui.title("Configuration")
    issues = study.check()
    errors = 0
    for i in issues:
        if i.level == "error":
            errors += 1
            ui.error(i.message, i.hint)
        else:
            ui.warn(i.message + (f"  ({i.hint})" if i.hint else ""))
    if renumber.pending(study.root):
        errors += 1
        ui.error(
            "a renumbering was interrupted (parametricSuite/renumber.journal)",
            "the next command that changes the study rolls it back; or run  allParametric --close-gaps -n",
        )
    for p in renumber.leftovers(study):
        ui.warn(f"leftover of an interrupted renumbering: {p}")
    from .appendfrom import unfinished

    for d in unfinished(study.root):
        errors += 1
        ui.error(
            f"an import did not finish ({d.name})", "the next command that changes the study rolls it back"
        )
    if not issues:
        ui.ok("paramDict, tags, parameters and scripts are consistent")
    cases = sum(len(t.combos) for t in study.tags)
    ui.info(f"{len(study.tags)} tag(s), {cases} case(s) defined; scheduler '{study.settings.scheduling}'")
    ui.title("Case numbering")
    gaps = warn_gaps(ctx)
    if not gaps:
        ui.ok("case numbers are continuous (no gap)")
    ui.title("Nodes")
    eng = Engine(study, ui, ctx.model)
    eng.connect()
    for n in eng.rt.values():
        eng.assess(n, eng.clock())
    rows = []
    problem_lines: list[tuple[str, str, bool]] = []
    need = max((t.processors for t in study.tags), default=1)
    for n in eng.rt.values():
        problems: list[tuple[str, bool]] = []  # (text, is an error)
        if not n.online:
            problems.append((n.error or "no answer", False))
        else:
            if n.safe_ranks < need:
                problems.append(
                    (
                        f"safe ranks {n.safe_ranks} < processors {need}: cases of that size will not run here",
                        False,
                    )
                )
            if n.diskfree_kb and n.diskfree_kb < 5 * 1024 * 1024:
                problems.append((f"only {n.diskfree_kb / 1048576:.1f} GB free", n.diskfree_kb < 1024 * 1024))
            if n.state in ("BUSY", "STALE", "UNKNOWN"):
                problems.append((f"{n.state}: {n.state_reason}; cases will wait", False))
            solver = next((t.solver for t in study.tags if t.solver), "")
            if eng.containers is not None:
                # the solver lives in the container image / source tree, not on the host
                bad = eng.containers.mode_problem() or eng.containers.validate(n)
                if bad:
                    problems.append((bad, True))
                else:
                    st = eng.containers.build_state(n)
                    ui.info(
                        f"{n.name}: solver build is current (no compile at the first case)"
                        if st == "current"
                        else (
                            f"{n.name}: a container is made at the first case, nothing is compiled (containerAllmake never)"
                            if eng.containers.allmake == "never"
                            else f"{n.name}: the solver will be compiled at the first case ({st or 'state unknown'})"
                        )
                    )
            elif solver and n.spec.env_script != "none":
                r = n.tp.run(f". '{n.spec.env_script}' >/dev/null 2>&1; command -v {solver} >/dev/null 2>&1")
                if not r.ok:
                    problems.append((f"solver '{solver}' not found after sourcing {n.spec.env_script}", True))
        for text, is_error in problems:
            problem_lines.append((n.name, text, is_error))
        errors += sum(1 for _, e in problems if e)
        rows.append(
            [
                n.name,
                n.spec.transport,
                n.state,
                n.phys or "-",
                n.safe_ranks or "-",
                f"{n.busy:.1f}" if n.online else "-",
                f"{n.foreign():.1f}" if n.online else "-",
                n.free_now if n.online else "-",
                f"{n.diskfree_kb / 1048576:.0f} GB" if n.diskfree_kb else "-",
                "ok" if not problems else "see below",
            ]
        )
    ui.table(
        "",
        ["node", "transport", "state", "cores", "safe ranks", "busy", "others", "free", "disk free", "check"],
        rows,
        status_col="state",
        right=["cores", "safe ranks", "busy", "others", "free"],
    )
    for name, text, is_error in problem_lines:
        (ui.error if is_error else ui.warn)(f"{name}: {text}")
    usable = [n for n in eng.rt.values() if n.online]
    if usable and all(n.safe_ranks < need for n in usable):
        errors += 1
        ui.error(
            f"no node can take a case of {need} ranks", "raise the cores in nodes.conf or reduce processors"
        )
    if not any(n.online for n in eng.rt.values()):
        errors += 1
        ui.error("no node is usable", "check nodes.conf, the ssh connection and the temp folders")
    ui.title("Timing model")
    cnt = ctx.model.counts()
    ui.info(f"{sum(cnt.values())} finished case(s) in the model; default model: {ctx.model.default_dir}")
    if ctx.model.is_drifting():
        ui.warn(
            "the latest predictions were far off; the scheduler trusts the model less until it has re-learned"
        )
    ui.line()
    (ui.error if errors else ui.ok)(f"{errors} error(s)" if errors else "check passed")
    return 1 if errors else 0


# ----------------------------------------------------------------------
# tagCases editing
# ----------------------------------------------------------------------
def _edit_tag_cases(study: Study, remove: set[str]) -> None:
    """@brief Remove tags from ``tagCases`` and from the positional ``tagNodes.conf``."""
    pd = study.root / "system" / "paramDict"
    text = pd.read_text()
    m = re.search(r"(tagCases\s*\()([^)]*)(\)\s*;)", text)
    if m:
        names = m.group(2).split()
        keep = [n for n in names if n not in remove]
        atomic_write(pd, text[: m.start()] + m.group(1) + " ".join(keep) + m.group(3) + text[m.end() :])
        tn = study.root / str(study.main.get("tagNodesFile", "system/tagNodes.conf"))
        if tn.is_file():
            lines = tn.read_text().splitlines()
            idx = [i for i, ln in enumerate(lines) if ln.split("#", 1)[0].strip()]
            drop = {idx[k] for k, n in enumerate(names) if n in remove and k < len(idx)}
            atomic_write(tn, "\n".join(ln for i, ln in enumerate(lines) if i not in drop) + "\n")


def cmd_delete_tags(ctx: Ctx) -> int:
    """@brief ``-t T...``: delete the results of tags (``--unlist`` / ``--purge`` remove more)."""
    study, ui = ctx.study, ctx.ui
    tags = []
    for n in ctx.args.delete_tags:
        try:
            tags.append(study.tag(n))
        except ConfigError as exc:
            raise UserError(str(exc)) from exc
    what = "results, tag stays configured"
    if ctx.args.purge:
        what = "results, the tag entry and the tag folder"
    elif ctx.args.unlist:
        what = "results and the tag entry (tagCases, tagNodes.conf)"
    for t in tags:
        n = len(Store(study, t).matrix())
        ui.info(f"tag {t.name}: {n} case(s) -> {what}")
    show_cases(
        ctx, [(t, [c for c, _ in Store(study, t).matrix()]) for t in tags], "To be deleted (no backup)"
    )
    if ctx.dry:
        return 0
    if not ui.confirm_destructive("delete these results? No backup is made.", ctx.yes):
        raise UserError("aborted: nothing was deleted")
    for t in tags:
        Store(study, t).clear_results()
    if ctx.args.unlist or ctx.args.purge:
        _edit_tag_cases(study, {t.name for t in tags})
    if ctx.args.purge:
        for t in tags:
            if t.root != study.root:
                shutil.rmtree(t.root, ignore_errors=True)
    ctx.log_history(
        [f"deleted: {what} of {', '.join(t.name for t in tags)}"]
        + ([f"reason: {ctx.args.reason}"] if ctx.args.reason else [])
    )
    ui.ok("done")
    warn_gaps(Ctx(ctx.root, ui, ctx.args))
    return 0


def cmd_delete_cases(ctx: Ctx) -> int:
    """@brief ``-D C...``: delete cases, their logs and rows."""
    refs = [parse_case_ref(ctx, r) for r in ctx.args.delete_cases]
    by_tag: dict[str, tuple[object, list[str]]] = {}
    for t, c in refs:
        by_tag.setdefault(t.name, (t, []))[1].append(c)
    show_cases(ctx, list(by_tag.values()), "To be deleted")  # type: ignore[arg-type]
    if ctx.dry:
        return 0
    if not ctx.ui.confirm_destructive(f"delete {len(refs)} case(s)?", ctx.yes):
        raise UserError("aborted: nothing was deleted")
    by: dict[str, list[str]] = {}
    for t, c in refs:
        by.setdefault(t.name, []).append(c)
    for tn, cs in by.items():
        Store(ctx.study, ctx.study.tag(tn)).remove_cases(cs)
    ctx.log_history([f"deleted: {' '.join(ctx.args.delete_cases)}"])
    ctx.ui.ok("done")
    warn_gaps(Ctx(ctx.root, ctx.ui, ctx.args))
    return 0


# ----------------------------------------------------------------------
# numbering
# ----------------------------------------------------------------------
def apply_renaming(ctx: Ctx, plan: dict[str, dict[str, str]]) -> None:
    """@brief Rename cases of several tags consistently (results, tables, model history), power-cut safe.

    A journal is written first (:mod:`parametricStudy.renumber`); a cut at any point is rolled back by the
    next command that changes the study.

    @param ctx Command context.
    @param plan Per tag: old name to new name.
    """

    def after(crash) -> None:  # type: ignore[no-untyped-def]
        for tn, mapping in plan.items():
            Store(ctx.study, ctx.study.tag(tn)).rename_in_tables({a: b for a, b in mapping.items() if a != b})
            crash.tick()
        for tn, mapping in plan.items():
            ctx.model.rename_cases(tn, mapping)
        crash.tick()

    renumber.apply(ctx.study, plan, after, [ctx.model.obs_file])


def _show_plan(ctx: Ctx, plan: dict[str, dict[str, str]]) -> int:
    """@brief Print a renumbering plan; return the number of changes."""
    n = 0
    rows = []
    for tn, mp in plan.items():
        for a, b in sorted(mp.items(), key=lambda kv: natural_key(kv[0])):
            rows.append([tn, a, b])
            n += 1
    if rows:
        ctx.ui.table("Renumbering", ["tag", "old", "new"], rows)
    return n


def cmd_close_gaps(ctx: Ctx) -> int:
    """@brief ``--close-gaps``: renumber every case from ``-S`` (default 1) without a gap."""
    study, ui = ctx.study, ctx.ui
    start = ctx.args.start or 1
    by_tag = bool(ctx.args.by_tag)
    plan = plan_by_tag(study, start) if by_tag else plan_close_gaps(study, start)
    n = _show_plan(ctx, plan)
    if not n:
        ui.ok("case numbers are already continuous: nothing to do")
        return 0
    if ctx.dry:
        ui.info(f"{n} case(s) would be renamed")
        return 0
    if not ui.confirm(f"rename {n} case(s)?", ctx.yes):
        raise UserError("aborted")
    apply_renaming(ctx, plan)
    ctx.log_history([f"{n} case(s) renumbered from {start}{' (one block per tag)' if by_tag else ''}"])
    ui.ok(f"{n} case(s) renumbered; numbers are now {start}..{start + len(all_cases(study)) - 1}")
    return 0


def cmd_renumber(ctx: Ctx) -> int:
    """@brief ``--renumber-tags T... [-S N]``: renumber the cases of tags in order."""
    study, ui = ctx.study, ctx.ui
    tags = []
    for n in ctx.args.renumber_tags:
        try:
            tags.append(study.tag(n))
        except ConfigError as exc:
            raise UserError(str(exc)) from exc
    start = ctx.args.start or 1
    chosen = {t.name for t in tags}
    others = {c.number for c in all_cases(study) if c.tag not in chosen} | foreign_numbers(study)
    plan: dict[str, dict[str, str]] = {}
    n = start
    for t in tags:
        for c in sorted((c for c, _ in Store(study, t).matrix()), key=natural_key):
            while n in others:
                n += 1
            new = f"{study.prefix}{n}"
            if new != c:
                plan.setdefault(t.name, {})[c] = new
            n += 1
    count = _show_plan(ctx, plan)
    if not count:
        ui.ok("nothing to renumber")
        return 0
    if ctx.dry:
        return 0
    if not ui.confirm(f"rename {count} case(s)?", ctx.yes):
        raise UserError("aborted")
    apply_renaming(ctx, plan)
    ctx.log_history([f"renumbered: {' '.join(chosen)} from {start}"])
    ui.ok("renumbered")
    warn_gaps(Ctx(ctx.root, ui, ctx.args))
    return 0


# ----------------------------------------------------------------------
# clean, merge
# ----------------------------------------------------------------------
def _registered_jobs(study: Study) -> int:
    """@brief Number of jobs ``parametricSuite/jobs.json`` still names (running, or results not fetched yet)."""
    try:
        data = json.loads((study.root / "parametricSuite" / "jobs.json").read_text())
    except (OSError, ValueError):
        return 0
    return len(data) if isinstance(data, dict) else 0


def cmd_clean(ctx: Ctx) -> int:
    """@brief ``-x``: remove what a study generates.

    Always: results, tables, logs, status, ``[backup..]`` folders, the Excel file and ``parametricSuite`` (the run
    state: job list, journals, locks, staging).  On request: ``--model`` the timing model (``paramTimings``),
    ``--clear-history`` the history, ``--all`` all three.  Refused while ``parametricSuite/jobs.json`` still names
    jobs: they run, or hold results nobody has fetched yet (``-r`` fetches, ``--clean-nodes`` cleans the nodes).
    """
    study, ui = ctx.study, ctx.ui
    all_ = bool(ctx.args.all)
    model = bool(ctx.args.model or all_)
    hist = bool(ctx.args.clear_history or all_)
    open_jobs = _registered_jobs(study)
    if open_jobs:
        raise UserError(
            f"{open_jobs} job(s) are still registered in parametricSuite/jobs.json (running, or their results are not fetched)",
            "parametricStudy -r fetches or finishes them; if the nodes are gone for good, delete jobs.json by hand",
        )
    removes = ["results, tables, logs, status, [backup..] folders, Excel file", "parametricSuite (run state)"]
    keeps = []
    if model:
        removes.append("timing model (paramTimings)")
    else:
        keeps.append("the timing model (--model)")
    if hist:
        removes.append(f"history ({len(history.blocks(ctx.root))} entries)")
    else:
        keeps.append("the history (--clear-history)")
    ui.info("removes: " + "; ".join(removes))
    if keeps:
        ui.info("keeps:   " + ", ".join(keeps) + "; --all removes them too")
    show_cases(ctx, [(t, [c for c, _ in Store(study, t).matrix()]) for t in study.tags], "To be deleted")
    if ctx.dry:
        return 0
    if not ui.confirm_destructive("clean everything generated (results, tables, logs, backups)?", ctx.yes):
        raise UserError("aborted")
    for t in study.tags:
        Store(study, t).clear_results()
        for p in t.root.glob("[[]backup*"):
            shutil.rmtree(p, ignore_errors=True)
    shutil.rmtree(study.root / "parametricSuite", ignore_errors=True)
    (study.root / "parametricStudy.xlsx").unlink(missing_ok=True)
    if model:
        m = ctx.model
        shutil.rmtree(m.dir, ignore_errors=True)
        if ctx.args.default:
            m.forget_calibration(True)
            ui.info("default model of this PC cleared")
    if hist:
        history.clear(ctx.root)  # the entry below starts the new history
    ctx.log_history(
        [
            "removed: results, tables, logs, parametricSuite"
            + (", timing model" if model else "")
            + (", the earlier history" if hist else "")
        ]
    )
    ui.ok("clean")
    return 0


def cmd_clear_history(ctx: Ctx) -> int:
    """@brief ``--clear-history``: delete ``parametricHistory.txt`` (nothing else is touched)."""
    ui = ctx.ui
    n = len(history.blocks(ctx.root))
    if not n:
        ui.info("no history to delete")
        return 0
    ui.info(f"the history has {n} entries; it is not used by anything else")
    if ctx.dry:
        return 0
    if not ui.confirm_destructive(f"delete the history ({n} entries)?", ctx.yes):
        raise UserError("aborted: the history was kept")
    history.clear(ctx.root)
    ctx.log_history(["the earlier history was deleted"])
    ui.ok("history deleted; a new one starts with this entry")
    return 0


def cmd_merge_tags(ctx: Ctx) -> int:
    """@brief ``-M``: copy the results of the tags into the main result tree."""
    study, ui = ctx.study, ctx.ui
    dest = study.root / "parametricStudy"
    dbd = study.root / "paramDatabase"
    rows: list[dict[str, str]] = []
    header: list[str] = []
    for t in selected_tags(ctx):
        if t.study_dir.is_dir():
            for c in sorted(t.study_dir.iterdir()):
                if not ctx.dry:
                    shutil.copytree(c, dest / c.name, dirs_exist_ok=True)
        tbl = read_csv(Store(study, t).table_file)
        if tbl:
            header = header or list(tbl[0].keys())
            rows += tbl
    if ctx.dry:
        ui.info(f"would merge {len(rows)} row(s) into {dbd}")
        return 0
    if rows:
        cols = list(dict.fromkeys(h for r in rows for h in r))
        write_csv(dbd / "paramTable.csv", cols, rows)
    ctx.log_history([f"merged: {len(rows)} case(s) into parametricStudy/"])
    ui.ok(f"merged {len(rows)} case(s) into parametricStudy/ and paramDatabase/")
    return 0


# ----------------------------------------------------------------------
# running cases: terminate, stop node
# ----------------------------------------------------------------------
def cmd_terminate_cases(ctx: Ctx, refs: list[str]) -> int:
    """@brief ``-X C...``: stop running cases on purpose (creates ``ABORT`` in their folder)."""
    study, ui = ctx.study, ctx.ui
    eng = Engine(study, ui, ctx.model)
    reg = eng._read_registry()
    reason = ctx.reason("terminated on purpose")
    targets = []
    for r in refs:
        t, c = parse_case_ref(ctx, r)
        entry = reg.get(f"{t.name}/{c}")
        if not entry:
            raise UserError(f"{t.name}/{c} is not running", "parametricStudy -l shows the states")
        targets.append((t, c, entry))
    if ctx.dry:
        for t, c, _ in targets:
            ui.info(f"would stop {t.name}/{c}")
        return 0
    rdir = study.root / "parametricSuite" / "reasons"
    for t, c, entry in targets:
        node = eng.rt.get(str(entry["node"]))
        if node is None:
            raise UserError(f"node {entry['node']} is not in nodes.conf any more")
        atomic_write(rdir / f"{c}.txt", reason)
        res = node.tp.abort_file(str(entry["job_dir"]))
        if not res.ok:
            raise UserError(f"cannot reach {node.name}: {res.err.strip()[:100]}")
        ui.info(f"ABORT written for {t.name}/{c} on {node.name}; waiting for the solver to write and stop")
    deadline = time.time() + study.settings.terminate_wait
    pending = {(t.name, c) for t, c, _ in targets}
    where = {(t.name, c): (eng.rt[str(e["node"])], str(e["job_dir"])) for t, c, e in targets}
    last_touch = time.time()
    while pending and time.time() < deadline:
        for tn, c in list(pending):
            if Store(study, study.tag(tn)).status(c)["state"] != "RUNNING":
                pending.discard((tn, c))
                ui.ok(f"{tn}/{c} stopped")
        if pending and time.time() - last_touch >= 3.0:
            # OpenFOAM's abort function object deletes an ABORT file that is older than itself: one written while the
            # solver was still starting is lost.  Writing it again every few seconds makes the request reach it.
            last_touch = time.time()
            for key in pending:
                node, job_dir = where[key]
                node.tp.abort_file(job_dir)
        time.sleep(1.0)
    for tn, c in pending:
        ui.warn(
            f"{tn}/{c} is still running after {study.settings.terminate_wait} s: the controlDict must stop on the file ABORT"
        )
    ctx.log_history([f"stopped: {' '.join(refs)}", f"reason: {reason}"])
    return 1 if pending else 0


def cmd_stop_node(ctx: Ctx) -> int:
    """@brief ``--stop-node N...``: no new case goes there (``--terminate`` also stops running ones)."""
    study, ui = ctx.study, ctx.ui
    names = ctx.args.stop_node
    known = {n.name for n in study.nodes}
    bad = [n for n in names if n not in known]
    if bad:
        raise UserError(f"unknown node(s): {', '.join(bad)}", f"nodes: {', '.join(sorted(known))}")
    reason = ctx.reason("needed by the owner")
    if ctx.dry:
        ui.info(f"would stop {' '.join(names)}")
        return 0
    f = study.root / "parametricSuite" / "stopped.nodes"
    cur = set(f.read_text().split()) if f.is_file() else set()
    atomic_write(f, "\n".join(sorted(cur | set(names))) + "\n")
    if ctx.args.terminate == [] or ctx.args.kill_running:
        atomic_write(study.root / "parametricSuite" / "terminate.nodes", "\n".join(names) + "\n")
        ui.warn("running cases on these nodes will be stopped (they become TERMINATED)")
    ctx.log_history([f"no new cases on: {' '.join(names)}", f"reason: {reason}"])
    ui.ok(f"{', '.join(names)}: no new case; the running suite re-plans without them")
    return 0


def cmd_start_node(ctx: Ctx) -> int:
    """@brief ``--start-node N...``: give nodes back to the scheduler."""
    f = ctx.study.root / "parametricSuite" / "stopped.nodes"
    cur = set(f.read_text().split()) if f.is_file() else set()
    if not ctx.dry:
        atomic_write(f, "\n".join(sorted(cur - set(ctx.args.start_node))) + "\n")
        ctx.log_history([f"given back: {' '.join(ctx.args.start_node)}"])
    ctx.ui.ok(f"{', '.join(ctx.args.start_node)} given back")
    return 0


def cmd_clean_nodes(ctx: Ctx) -> int:
    """@brief ``--clean-nodes``: delete this study's leftovers from every node.

    Removed: job folders of this study whose worker is not running and whose results are not waiting in
    ``jobs.json`` (those are fetched by ``-r``), and the kept containers.  Never touched: running jobs, jobs of
    other studies or users, folders without an owner (only listed).  ``-n`` lists and removes nothing.
    """
    study, ui = ctx.study, ctx.ui
    eng = Engine(study, ui, ctx.model)
    eng.connect()
    owner = str(study.root)
    registered = {str(d.get("job_dir")) for d in eng._read_registry().values()}
    plan: list[tuple[object, list[str], int, list[str]]] = []
    total_kb = 0
    for n in eng.rt.values():
        if not n.online:
            ui.warn(f"{n.name}: not reachable, nothing removed there")
            continue
        mine, kb, other = [], 0, []
        busy = False
        for d, o, alive, size in n.tp.job_overview(n.spec.temp_root):
            if alive and o == owner:
                busy = True
                ui.info(f"{n.name}: {d} is running: kept")
            elif d in registered:
                ui.info(f"{n.name}: {d} holds results not fetched yet (allParametric -r): kept")
            elif o == owner or (ctx.args.include_others and not alive):
                mine.append(d)
                kb += size
            else:
                other.append(d)
        for d in other:
            ui.info(f"{n.name}: {d} belongs to another study or has no owner: left alone (--include-others)")
        plan.append(
            (n, mine, kb, ["containers"] if not busy and study.settings.runtime == "container" else [])
        )
        total_kb += kb
    for n, mine, kb, cont in plan:
        ui.info(
            f"{n.name}: {len(mine)} job folder(s) in {n.spec.temp_root}/jobs, {kb / 1024:.1f} MB"
            + (", containers" if cont else "")
        )
    if ctx.dry:
        ui.info("dry run: nothing removed")
        return 0
    if not any(m or c for _, m, _, c in plan):
        ui.ok("nothing to remove")
        return 0
    if not ui.confirm_destructive(
        f"delete these leftovers ({total_kb / 1024:.1f} MB) from the nodes?", ctx.yes
    ):
        ui.warn("nothing removed")
        return 1
    removed = containers = 0
    for n, mine, _kb, cont in plan:
        for d in mine:
            n.tp.remove_job(d)
            removed += 1
        if cont and eng.containers is not None:
            containers += eng.containers.remove_all(n)
    ctx.log_history([f"removed from the nodes: {removed} job folder(s), {containers} container(s)"])
    ui.ok(f"removed {removed} job folder(s) and {containers} container(s) from the nodes")
    return 0


def cmd_clean_containers(ctx: Ctx) -> int:
    """@brief ``--clean-containers``: remove the kept per-node containers (``-n`` only lists the nodes)."""
    study, ui = ctx.study, ctx.ui
    if study.settings.runtime != "container":
        ui.info("workerRuntime is not 'container': there is nothing to remove")
        return 0
    eng = Engine(study, ui, ctx.model)
    eng.connect()
    if ctx.dry:
        ui.info(
            "would remove the parametricStudy containers on: "
            + ", ".join(n.name for n in eng.rt.values() if n.online)
        )
        return 0
    if eng.containers is None:
        return 0
    total = 0
    for n in eng.rt.values():
        if not n.online:
            ui.warn(f"{n.name}: not reachable, containers left")
            continue
        k = eng.containers.remove_all(n)
        total += k
        ui.info(f"{n.name}: {k} container(s) removed")
    ctx.log_history([f"removed: {total} container(s)"])
    ui.ok("done; the next study compiles the solver again on every node")
    return 0


# ----------------------------------------------------------------------
# toggle
# ----------------------------------------------------------------------
STATE_WORDS = {
    "p": "DONE",
    "pass": "DONE",
    "passed": "DONE",
    "done": "DONE",
    "ok": "DONE",
    "f": "FAILED",
    "fail": "FAILED",
    "failed": "FAILED",
}


def split_toggle(words: list[str]) -> tuple[str | None, list[str]]:
    """@brief Split the values of ``--toggle`` into the wanted state and the case names.

    @param words ``[STATE] [CASE...]`` as typed.
    @return ``(state or None for flip, case references)``.
    """
    if words and words[0].lower() in STATE_WORDS:
        return STATE_WORDS[words[0].lower()], words[1:]
    return None, list(words)


def cmd_toggle(ctx: Ctx) -> int:
    """@brief ``--toggle [P|F] --case C...``: set or flip DONE and FAILED by hand.

    Only the user knows whether a solution is good, so a case that the engine called FAILED (exit code, a
    diverged but usable result) can be passed and a passed one can be failed.  Running and not yet run
    cases are refused.  The status table, the history and the timing model follow.
    """
    study, ui = ctx.study, ctx.ui
    state, refs = split_toggle(ctx.args.toggle_words)
    if not refs:
        raise UserError(
            "no case given",
            "parametricStudy --toggle P --case c3 c4   (P = pass/DONE, F = fail; without it each case flips)",
        )
    plan: list[tuple[object, str, str, str]] = []  # tag, case, old, new
    for r in refs:
        t, c = parse_case_ref(ctx, r)
        cur = Store(study, t).status(c)["state"]
        if cur in ("RUNNING", "PENDING"):
            hint = "stop it first (-X) or wait for it" if cur == "RUNNING" else "it has not been run yet"
            raise UserError(f"{t.name}/{c} is {cur}: only finished cases can be toggled", hint)
        if state is None:
            if cur not in ("DONE", "FAILED"):
                raise UserError(
                    f"{t.name}/{c} is {cur}: say P or F to set it", "parametricStudy --toggle P --case " + c
                )
            new = "FAILED" if cur == "DONE" else "DONE"
        else:
            new = state
        plan.append((t, c, cur, new))
    reason = ctx.reason("set by hand")
    rows = []
    changed = 0
    for t, c, old, new in plan:
        if old == new:
            rows.append([c, t.name, old, new, "unchanged"])
            continue
        changed += 1
        rows.append([c, t.name, old, new, "would change" if ctx.dry else "changed"])
        if ctx.dry:
            continue
        st = Store(study, t)
        st.update(c, state=new, reason=f"set to {new} by hand (was {old}): {reason}", manual=old)
        st.rebuild_table()
        ctx.model.set_status(t.name, c, new)
    ui.table("Toggle", ["case", "tag", "was", "now", ""], rows, status_col="now")
    if changed and not ctx.dry:
        ctx.log_history([f"set by hand: {' '.join(refs)} -> {state or 'flipped'}", f"reason: {reason}"])
        try:
            from .report import export_excel

            export_excel(study, ctx.model, ctx.root / "parametricStudy.xlsx")
        except OSError as exc:
            ui.warn(f"Excel report not updated: {exc}")
        ui.ok(f"{changed} case(s) changed; the timing model follows (a FAILED case no longer teaches it)")
    elif not changed:
        ui.info("nothing to change")
    return 0


# ----------------------------------------------------------------------
# misc
# ----------------------------------------------------------------------
def cmd_excel(ctx: Ctx) -> int:
    """@brief ``--excel [FILE]``: write the Excel report."""
    from .report import export_excel

    out = Path(ctx.args.excel) if isinstance(ctx.args.excel, str) else ctx.root / "parametricStudy.xlsx"
    p = export_excel(ctx.study, ctx.model, out)
    ctx.ui.ok(f"Excel report written: {p}")
    return 0


def _unused() -> None:
    """@brief Keep a reference to helpers used only by other modules."""
    return None


_ = (find_gaps, _unused)
