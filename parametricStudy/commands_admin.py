"""@file commands_admin.py
@brief Commands that check, repair and edit a study (no case is run)."""

from __future__ import annotations

import re
import shutil
import time
from pathlib import Path

from .commands_run import parse_case_ref, selected_tags, show_cases, warn_gaps
from .config import ConfigError, Study
from .context import Ctx, UserError
from .engine import Engine
from .model import Model, Obs
from .store import Store, all_cases, find_gaps, plan_close_gaps, read_kv, write_kv
from .util import atomic_write, natural_key, read_csv, split_case, write_csv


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
                problems.append((f"safe ranks {n.safe_ranks} < processors {need}", True))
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
                        else f"{n.name}: the solver will be compiled at the first case ({st or 'state unknown'})"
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
        [f"deleted tags {' '.join(t.name for t in tags)} ({what})", f"reason: {ctx.args.reason or '-'}"]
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
    ctx.log_history([f"deleted cases {' '.join(ctx.args.delete_cases)}"])
    ctx.ui.ok("done")
    warn_gaps(Ctx(ctx.root, ctx.ui, ctx.args))
    return 0


# ----------------------------------------------------------------------
# numbering
# ----------------------------------------------------------------------
def apply_renaming(ctx: Ctx, plan: dict[str, dict[str, str]]) -> None:
    """@brief Rename cases of several tags consistently (results, tables, model history).

    @param ctx Command context.
    @param plan Per tag: old name to new name.
    """
    for tn, mapping in plan.items():
        Store(ctx.study, ctx.study.tag(tn)).rename_cases(mapping)
        ctx.model.rename_cases(tn, mapping)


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
    plan = plan_close_gaps(study, start)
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
    ctx.log_history([f"close gaps: {n} case(s) renumbered from {start}"])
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
    others = {c.number for c in all_cases(study) if c.tag not in chosen}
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
    ctx.log_history([f"renumber tags {' '.join(chosen)} from {start}"])
    ui.ok("renumbered")
    warn_gaps(Ctx(ctx.root, ui, ctx.args))
    return 0


# ----------------------------------------------------------------------
# clean, merge
# ----------------------------------------------------------------------
def cmd_clean(ctx: Ctx) -> int:
    """@brief ``-x``: remove generated results (the timing model is kept unless ``--model``)."""
    study, ui = ctx.study, ctx.ui
    ui.info(
        "removes: results, tables, logs, status, [backup..] folders, parametricSuite"
        + ("; and the study's timing model" if ctx.args.model else "")
    )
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
    if ctx.args.model:
        m = ctx.model
        shutil.rmtree(m.dir, ignore_errors=True)
        if ctx.args.default:
            m.forget_calibration(True)
            ui.info("default model of this PC cleared")
    ctx.log_history(["clean" + (" + model" if ctx.args.model else "")])
    ui.ok("clean")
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
    ctx.log_history(["merge tags"])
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
    while pending and time.time() < deadline:
        for tn, c in list(pending):
            if Store(study, study.tag(tn)).status(c)["state"] != "RUNNING":
                pending.discard((tn, c))
                ui.ok(f"{tn}/{c} stopped")
        time.sleep(1.0)
    for tn, c in pending:
        ui.warn(
            f"{tn}/{c} is still running after {study.settings.terminate_wait} s: the controlDict must stop on the file ABORT"
        )
    ctx.log_history([f"terminate {' '.join(refs)}", f"reason: {reason}"])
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
    ctx.log_history([f"stop node {' '.join(names)}", f"reason: {reason}"])
    ui.ok(f"{', '.join(names)}: no new case; the running suite re-plans without them")
    return 0


def cmd_start_node(ctx: Ctx) -> int:
    """@brief ``--start-node N...``: give nodes back to the scheduler."""
    f = ctx.study.root / "parametricSuite" / "stopped.nodes"
    cur = set(f.read_text().split()) if f.is_file() else set()
    if not ctx.dry:
        atomic_write(f, "\n".join(sorted(cur - set(ctx.args.start_node))) + "\n")
        ctx.log_history([f"start node {' '.join(ctx.args.start_node)}"])
    ctx.ui.ok(f"{', '.join(ctx.args.start_node)} given back")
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
    ctx.log_history([f"clean containers ({total})"])
    ui.ok("done; the next study compiles the solver again on every node")
    return 0


# ----------------------------------------------------------------------
# append-from
# ----------------------------------------------------------------------
def cmd_append_from(ctx: Ctx) -> int:
    """@brief ``--append-from DIR``: add the cases of another study to this one.

    Cases get the next free numbers; their results, logs, status and the timing
    history come along (case names renamed consistently).

    @param ctx Command context.
    @return Exit code.
    """
    study, ui, a = ctx.study, ctx.ui, ctx.args
    src_dir = Path(a.append_from).expanduser()
    try:
        other = Study(src_dir)
    except ConfigError as exc:
        raise UserError(f"cannot read {src_dir}: {exc}") from exc
    if other.root == study.root:
        raise UserError("the folder is this study itself")
    warn_gaps(ctx, "before appending")
    wanted = set(a.tag or [])
    number = max([c.number for c in all_cases(study)], default=0) + 1
    mapping: dict[str, dict[str, str]] = {}
    plan = []
    for ot in other.tags:
        if wanted and ot.name not in wanted:
            continue
        try:
            mine = study.tag(ot.name)
        except ConfigError:
            ui.warn(
                f"tag '{ot.name}' of {src_dir} is not in this study: skipped (add it to tagCases to take it)"
            )
            continue
        if mine.param_names != ot.param_names:
            raise UserError(
                f"tag '{ot.name}': parameters differ ({' '.join(ot.param_names)} here {' '.join(mine.param_names)})"
            )
        have = {tuple(v): c for c, v in Store(study, mine).matrix()}
        for c, vals in sorted(Store(other, ot).matrix(), key=lambda r: natural_key(r[0])):
            if split_case(c, other.prefix) is None:
                continue
            if tuple(vals) in have:
                choice = a.on_duplicate
                if choice is None:
                    choice = (
                        "keep"
                        if ui.confirm(
                            f"{ot.name}/{c} repeats {have[tuple(vals)]}; keep it under a new number?", ctx.yes
                        )
                        else "skip"
                    )
                if choice == "skip":
                    continue
            new = f"{study.prefix}{number}"
            number += 1
            mapping.setdefault(ot.name, {})[c] = new
            plan.append((ot.name, c, new, vals))
    if not plan:
        ui.info("nothing to add")
        return 0
    ui.table(
        "Appending", ["tag", "from", "to", "values"], [[t, c, n, " ".join(v)] for t, c, n, v in plan[:100]]
    )
    if ctx.dry:
        ui.info(f"{len(plan)} case(s) would be added")
        return 0
    for tn, c, new, vals in plan:
        mine, ot = study.tag(tn), other.tag(tn)
        so, sm = Store(other, ot), Store(study, mine)
        sm.add_cases([(new, vals)])
        shutil.copytree(ot.study_dir / c, mine.study_dir / new, dirs_exist_ok=True) if (
            ot.study_dir / c
        ).is_dir() else None
        if (ot.log_dir / f"{c}.log").is_file():
            mine.log_dir.mkdir(parents=True, exist_ok=True)
            shutil.copy2(ot.log_dir / f"{c}.log", mine.log_dir / f"{new}.log")
        st = read_kv(so.status_file(c))
        if st:
            write_kv(sm.status_file(new), st)
    for t in study.tags:
        Store(study, t).rebuild_table()
    _merge_models(ctx, other, mapping)
    ctx.log_history([f"append-from {src_dir}: {len(plan)} case(s) {plan[0][2]}..{plan[-1][2]}"])
    ui.ok(f"{len(plan)} case(s) added ({plan[0][2]} .. {plan[-1][2]})")
    return 0


def _merge_models(ctx: Ctx, other: Study, mapping: dict[str, dict[str, str]]) -> None:
    """@brief Bring the observations and node speeds of another study into this one."""
    om = Model(other.timings_dir, overrides=other.speed_override, host=ctx.model.host)
    added = 0
    for o in om.obs:
        if o.tag in mapping and o.case in mapping[o.tag]:
            ctx.model.observe(
                Obs(
                    o.epoch,
                    o.tag,
                    mapping[o.tag][o.case],
                    o.node,
                    o.wall,
                    o.ranks,
                    o.solver,
                    o.cells,
                    o.peak_kb,
                    o.load,
                    o.status,
                    o.est,
                    o.engine,
                    dict(o.params),
                    o.cores,
                )
            )
            added += 1
    mine = {r["node"]: r for r in read_csv(ctx.model.dir / "nodeSpeed.csv")}
    theirs = read_csv(other.timings_dir / "nodeSpeed.csv")
    changed = False
    for r in theirs:
        cur = mine.get(r["node"])
        if cur is None or cur.get("speed") == r.get("speed"):
            mine.setdefault(r["node"], r)
            changed = True
            continue
        pick = ctx.args.prefer_model
        if pick is None:
            pick = (
                "incoming"
                if ctx.ui.confirm(
                    f"node {r['node']}: speed {cur['speed']} here, {r['speed']} there; take the incoming value?",
                    False,
                )
                else "existing"
            )
        if pick == "incoming":
            mine[r["node"]] = r
            changed = True
    if changed:
        from .model import SPEED_HEADER

        write_csv(ctx.model.dir / "nodeSpeed.csv", SPEED_HEADER, list(mine.values()))
    ctx.ui.info(f"timing history: {added} observation(s) added")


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
        ctx.log_history([f"toggle {' '.join(refs)} -> {state or 'flip'}", f"reason: {reason}"])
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
