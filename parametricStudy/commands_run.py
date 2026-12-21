"""@file commands_run.py
@brief Commands that run, plan, resume, rerun and inspect cases."""

from __future__ import annotations

import time
from dataclasses import dataclass
from pathlib import Path

from . import history
from .config import ConfigError, TagSpec
from .context import Ctx, UserError
from .engine import Engine
from .model import params_string
from .scheduler import Plan, pick_policy, simulate
from .store import Store, all_cases, find_gaps, format_gaps, next_number
from .util import fmt_duration, fmt_time, natural_key, now_epoch


@dataclass
class NewCase:
    """@brief A case that a run mode would create."""

    tag: str
    name: str
    values: list[str]


def selected_tags(ctx: Ctx) -> list[TagSpec]:
    """@brief Tags chosen by ``-T`` (all tags when none is given).

    @param ctx Command context.
    @return The tags in study order.
    @throws UserError for an unknown tag (with a suggestion).
    """
    study = ctx.study
    names = ctx.args.tag or []
    try:
        chosen = {study.tag(n).name for n in names}
    except ConfigError as exc:
        raise UserError(str(exc)) from exc
    return [t for t in study.tags if not chosen or t.name in chosen]


def warn_gaps(ctx: Ctx, context: str = "") -> list[tuple[int, int]]:
    """@brief Print the gap warning when case numbers are not continuous.

    @param ctx Command context.
    @param context Short text added to the warning (``before appending`` ...).
    @return The gaps found.
    """
    gaps = find_gaps(ctx.study)
    if gaps:
        ctx.ui.warn(
            f"case numbers have gaps{(' ' + context) if context else ''}: missing {format_gaps(gaps)}. "
            "Close them with:  parametricStudy --close-gaps   (renumbers every case from 1, no gap)"
        )
    return gaps


def free_numbers(ctx: Ctx, count: int, taken: set[int] | None = None) -> list[int]:
    """@brief The lowest unused case numbers (fills gaps first).

    @param ctx Command context.
    @param count How many numbers.
    @param taken Numbers to treat as used as well.
    @return Ascending list.
    """
    used = {c.number for c in all_cases(ctx.study)} | (taken or set())
    out: list[int] = []
    n = 1
    while len(out) < count:
        if n not in used:
            out.append(n)
        n += 1
    return out


def cross_tag_duplicates(ctx: Ctx, new: list[NewCase], existing_tags: set[str]) -> list[tuple[str, str]]:
    """@brief Find cases whose parameter values already exist under another tag.

    @param ctx Command context.
    @param new Cases about to be created.
    @param existing_tags Tags whose current cases are *not* being replaced (they count as existing).
    @return Pairs ``(new case label, existing case label)``.
    """
    study = ctx.study
    seen: dict[tuple[str, ...], str] = {}
    for t in study.tags:
        if t.name in existing_tags:
            for name, vals in Store(study, t).matrix():
                seen.setdefault(tuple(vals), f"{t.name}/{name}")
    out: list[tuple[str, str]] = []
    for c in new:
        key = tuple(c.values)
        label = f"{c.tag}/{c.name}"
        if key in seen and not seen[key].startswith(f"{c.tag}/"):
            out.append((label, seen[key]))
        seen.setdefault(key, label)
    return out


def compute_new_cases(ctx: Ctx, mode: str, tags: list[TagSpec]) -> list[NewCase]:
    """@brief The cases a run mode would create (nothing is written).

    @param ctx Command context.
    @param mode ``fresh`` (backup/delete) or ``append``.
    @param tags Selected tags.
    @return New cases with their names.
    """
    study = ctx.study
    out: list[NewCase] = []
    if mode == "append":
        start = next_number(study)
        n = start
        for t in tags:
            have = {tuple(v) for _, v in Store(study, t).matrix()}
            for combo in t.combos:
                if tuple(combo) in have:
                    continue
                out.append(NewCase(t.name, f"{study.prefix}{n}", combo))
                n += 1
        return out
    # fresh: the selected tags get the lowest free numbers; nothing of theirs counts as taken
    keep = {c.number for c in all_cases(study) if c.tag not in {t.name for t in tags}}
    total = sum(len(t.combos) for t in tags)
    nums: list[int] = []
    k = 1
    while len(nums) < total:
        if k not in keep:
            nums.append(k)
        k += 1
    i = 0
    for t in tags:
        for combo in t.combos:
            out.append(NewCase(t.name, f"{study.prefix}{nums[i]}", combo))
            i += 1
    return out


def pending_selection(ctx: Ctx, tags: list[TagSpec], only_failed: bool = False) -> dict[str, list[str]]:
    """@brief Cases of the matrix that are not DONE.

    @param ctx Command context.
    @param tags Selected tags.
    @param only_failed Only FAILED/TERMINATED cases.
    @return Tag name to case names in natural order.
    """
    out: dict[str, list[str]] = {}
    for t in tags:
        st = Store(ctx.study, t)
        names = []
        for c, _ in st.matrix():
            s = st.status(c)["state"]
            if s != "DONE" and (not only_failed or s in ("FAILED", "TERMINATED")):
                names.append(c)
        if names:
            out[t.name] = sorted(names, key=natural_key)
    return out


def _mode(ctx: Ctx) -> str:
    """@brief Run mode from the flags: ``backup``, ``delete`` or ``append``."""
    a = ctx.args
    if a.append:
        return "append"
    if a.delete:
        return "delete"
    return "backup"


def preflight(ctx: Ctx) -> None:
    """@brief Check the configuration and stop on errors.

    @param ctx Command context.
    @throws UserError when the study cannot run.
    """
    issues = ctx.study.check()
    errors = [i for i in issues if i.level == "error"]
    for i in issues:
        if i.level == "error":
            ctx.ui.error(i.message, i.hint)
        else:
            ctx.ui.warn(i.message + (f"  ({i.hint})" if i.hint else ""))
    if errors:
        raise UserError(
            f"{len(errors)} configuration error(s); nothing was started",
            "run  parametricStudy -k  for the full check",
        )


def show_cases(ctx: Ctx, items: list[tuple[TagSpec, list[str]]], title: str) -> None:
    """@brief List the cases that are about to be deleted, with what ``paramDict`` says about them.

    @param ctx Command context.
    @param items ``(tag, case names)`` pairs.
    @param title Heading of the table.
    """
    rows = []
    total = 0
    for tag, names in items:
        st = Store(ctx.study, tag)
        values = dict(st.matrix())
        note = "; ".join(x for x in (tag.comment, tag.run_tag, tag.note) if x)
        for c in sorted(names, key=natural_key):
            total += 1
            params = " ".join(f"{n}={v}" for n, v in zip(tag.param_names, values.get(c, [])))
            rows.append([tag.name, c, st.status(c)["state"], params, note])
    if rows:
        ctx.ui.table(
            f"{title}: {total} case(s)",
            ["tag", "case", "state", "parameters", "comment (paramDict)"],
            rows,
            "state",
        )


def cmd_run(ctx: Ctx) -> int:
    """@brief Start a run (default command): backup / delete / append modes.

    @param ctx Command context.
    @return Exit code.
    """
    study, ui = ctx.study, ctx.ui
    if (
        study.settings.core_screening
    ):  # a screening replaces the normal run (and exits before any case is made)
        from .commands_model import cmd_core_screening

        return cmd_core_screening(ctx)
    preflight(ctx)
    mode = _mode(ctx)
    tags = selected_tags(ctx)
    new = compute_new_cases(ctx, "append" if mode == "append" else "fresh", tags)
    if mode == "append":
        gaps = warn_gaps(ctx, "before appending")
        if gaps and study.settings.strict_numbering:
            raise UserError("strictNumbering is on and the numbers have gaps", "parametricStudy --close-gaps")
        if not new:
            ui.info("nothing to append: every parameter combination already has a case")
            return 0
    if not new:
        raise UserError("the selected tags define no cases", "check parameters / sets in the tag paramDict")
    for t in tags:
        if t.duplicates:
            ui.warn(f"tag {t.name}: {len(t.duplicates)} duplicate combination(s) inside the tag were dropped")
    # same values under another tag: ask (no terminal, no --yes: refuse before anything starts)
    others = (
        {t.name for t in study.tags} - {t.name for t in tags}
        if mode != "append"
        else {t.name for t in study.tags}
    )
    dups = cross_tag_duplicates(ctx, new, others)
    if dups:
        ui.warn(f"{len(dups)} case(s) repeat parameter values of another tag:")
        for a, b in dups[:10]:
            ui.line(f"    {a}  =  {b}", "dim")
        if not ctx.yes and not ui.confirm("run these repeated cases anyway?", False):
            raise UserError(
                "aborted: repeated parameter values", "use --yes to run them, or change the parameters"
            )
    if ctx.dry:
        ui.title("Dry run")
        ui.info(f"mode: {mode}; {len(new)} case(s) would be created")
        _print_new(ui, new)
        return 0
    # destructive step: make sure
    if mode in ("backup", "delete"):
        existing = [t for t in tags if Store(study, t).matrix()]
        if existing and mode == "delete":
            show_cases(
                ctx,
                [(t, [c for c, _ in Store(study, t).matrix()]) for t in existing],
                "To be deleted (no backup)",
            )
        if (
            existing
            and mode == "delete"
            and not ui.confirm_destructive(
                f"delete the earlier results of {', '.join(t.name for t in existing)}?", ctx.yes
            )
        ):
            raise UserError("aborted: nothing was deleted")
        for t in existing:
            st = Store(study, t)
            if mode == "delete":
                st.clear_results()
                ui.info(f"deleted earlier results of {t.name}")
            else:
                n = st.backup()
                ui.info(f"earlier results of {t.name} kept as [backup{n}]...")
    by_tag: dict[str, list[NewCase]] = {}
    for c in new:
        by_tag.setdefault(c.tag, []).append(c)
    for t in tags:
        rows = [(c.name, c.values) for c in by_tag.get(t.name, [])]
        Store(study, t).add_cases(rows)
        Store(study, t).rebuild_table()
    ctx.log_history([f"mode: {mode}", f"cases: {len(new)} ({new[0].name} .. {new[-1].name})"])
    selection = {t: [c.name for c in cs] for t, cs in by_tag.items()}
    return execute(ctx, selection)


def _print_new(ui, new: list[NewCase]) -> None:
    """@brief Table of cases a mode would create."""
    ui.table("New cases", ["case", "tag", "values"], [[c.name, c.tag, " ".join(c.values)] for c in new[:200]])
    if len(new) > 200:
        ui.line(f"  ... and {len(new) - 200} more", "dim")


def execute(ctx: Ctx, selection: dict[str, list[str]]) -> int:
    """@brief Run the selected cases with the engine and report.

    @param ctx Command context.
    @param selection Tag to case names.
    @return Exit code (0 all done, 1 some failed, 130 interrupted).
    """
    from .report import export_excel, print_run_summary

    study, ui = ctx.study, ctx.ui
    eng = Engine(study, ui, ctx.model)
    jobs = eng.build_jobs(selection)
    if not jobs:
        ui.info("nothing to run")
        return 0
    sched = ctx.args.schedule or study.settings.scheduling
    ui.title(f"Running {len(jobs)} case(s)")
    t0 = time.time()
    summary = eng.run(jobs, sched)
    for t in study.tags:
        Store(study, t).rebuild_table()
    print_run_summary(ctx, summary, time.time() - t0)
    try:
        path = export_excel(study, ctx.model, ctx.root / "parametricStudy.xlsx")
        ui.info(f"Excel report: {path}")
    except OSError as exc:
        ui.warn(f"Excel report not written: {exc}")
    ctx.log_history(
        [f"result: {summary.done} done, {summary.failed} failed, {summary.terminated} terminated"]
    )
    if summary.interrupted:
        return 130
    if summary.detached and not summary.disk_full:
        return 129
    return 0 if summary.ok else 1


def cmd_resume(ctx: Ctx) -> int:
    """@brief ``-r``: finish every case that is not DONE."""
    preflight(ctx)
    tags = selected_tags(ctx)
    sel = pending_selection(ctx, tags)
    if not sel:
        ctx.ui.ok("every case is DONE: nothing to resume")
        return 0
    n = sum(len(v) for v in sel.values())
    if ctx.dry:
        ctx.ui.title("Dry run: resume")
        for t, cs in sel.items():
            ctx.ui.info(f"{t}: {', '.join(cs)}")
        return 0
    ctx.log_history([f"resume {n} case(s)"])
    return execute(ctx, sel)


def parse_case_ref(ctx: Ctx, ref: str) -> tuple[TagSpec, str]:
    """@brief Resolve ``c12`` or ``tag/c12`` to a tag and case.

    @param ctx Command context.
    @param ref User text.
    @return ``(tag, case name)``.
    @throws UserError when the case is unknown or ambiguous.
    """
    study = ctx.study
    if "/" in ref:
        tn, cn = ref.split("/", 1)
        try:
            t = study.tag(tn)
        except ConfigError as exc:
            raise UserError(str(exc)) from exc
        if cn not in {c for c, _ in Store(study, t).matrix()}:
            raise UserError(f"case '{cn}' not found in tag '{tn}'")
        return t, cn
    hits = [t for t in study.tags if ref in {c for c, _ in Store(study, t).matrix()}]
    if not hits:
        known = [c.name for c in all_cases(study)]
        from .util import suggest

        s = suggest(ref, known)
        raise UserError(
            f"case '{ref}' not found", f"did you mean '{s}'?" if s else "parametricStudy -l lists the cases"
        )
    if len(hits) > 1:
        raise UserError(f"case '{ref}' exists in several tags", "write it as tag/case")
    return hits[0], ref


def cmd_rerun(ctx: Ctx) -> int:
    """@brief ``-R``: run named cases again from the base case."""
    preflight(ctx)
    sel: dict[str, list[str]] = {}
    for ref in ctx.args.rerun:
        t, c = parse_case_ref(ctx, ref)
        sel.setdefault(t.name, []).append(c)
    if ctx.dry:
        ctx.ui.title("Dry run: rerun")
        for t, cs in sel.items():
            ctx.ui.info(f"{t}: {', '.join(cs)}")
        return 0
    import shutil

    for t, cs in sel.items():
        st = Store(ctx.study, ctx.study.tag(t))
        for c in cs:
            shutil.rmtree(st.tag.study_dir / c, ignore_errors=True)
            st.update(c, state="PENDING", node=None, start=None, end=None, elapsed=None, rc=None, reason=None)
        st.rebuild_table()
    ctx.log_history([f"rerun {' '.join(ctx.args.rerun)}"])
    return execute(ctx, sel)


def cmd_plan(ctx: Ctx) -> int:
    """@brief ``-P``: show which case would run where and when; starts nothing."""
    study, ui = ctx.study, ctx.ui
    mode = "append" if ctx.args.append else "fresh"
    tags = selected_tags(ctx)
    pend = pending_selection(ctx, tags)
    has_matrix = any(Store(study, t).matrix() for t in tags)
    jobs_sel: dict[str, list[str]] = {}
    labels: dict[str, str] = {}
    new: list[NewCase] = []
    if ctx.args.append or ctx.args.delete or ctx.args.backup or not has_matrix:
        new = compute_new_cases(ctx, mode, tags)
        for c in new:
            jobs_sel.setdefault(c.tag, []).append(c.name)
            labels[f"{c.tag}/{c.name}"] = " ".join(c.values)
    else:
        jobs_sel = pend
    eng = Engine(study, ui, ctx.model)
    # a plan for cases that are not stored yet needs temporary matrix rows in memory
    if new:
        jobs = []
        from .scheduler import Job

        for order, c in enumerate(new):
            t = study.tag(c.tag)
            params = dict(zip(t.param_names, c.values))
            j = Job(c.tag, c.name, t.processors, order, params)
            e = ctx.model.estimate(c.tag, params, None, ranks=j.ranks)
            j.base, j.known = e.seconds, e.confidence > 0 and e.seconds > 0
            jobs.append(j)
    else:
        jobs = eng.build_jobs(jobs_sel)
    if not jobs:
        ui.info("nothing to plan: every case is DONE")
        return 0
    eng.connect()
    now = time.time()
    views = [eng.node_view(n, now) for n in eng.rt.values() if n.online]
    for v in views:
        v.free_now = None
    if not views:
        raise UserError("no node answers", "parametricStudy -k shows why")
    dur = eng.duration_fn(jobs)
    sched = ctx.args.schedule or study.settings.scheduling
    pol, spans, why = pick_policy(
        sched, jobs, views, dur, eng.confidence(jobs), eng.allowed_nodes(), study.settings.tag_fallback
    )
    plan = simulate(pol, jobs, views, dur, eng.allowed_nodes(), study.settings.tag_fallback)
    print_plan(ctx, plan, why, spans, eng)
    return 0


def print_plan(ctx: Ctx, plan: Plan, why: str, spans: dict[str, float], eng: Engine) -> None:
    """@brief Print a plan as a table with predicted start and end.

    Without any history the durations are unknown: the order and the node are
    shown, the times are not (a guess would only look like knowledge).

    @param ctx Command context.
    @param plan The simulated plan.
    @param why Reason of the scheduler choice.
    @param spans Predicted lead time per policy (empty when not simulated).
    @param eng The engine (for node information).
    """
    ui = ctx.ui
    ui.title(f"Plan ({plan.policy})")
    ui.info(why)
    rows = []
    known = 0
    for i, a in enumerate(sorted(plan.assignments, key=lambda x: (x.start, x.job.order)), 1):
        e = ctx.model.estimate(a.job.tag, a.job.params, None, ranks=a.job.ranks)
        ok = e.confidence > 0
        known += ok
        rows.append(
            [
                i,
                a.job.case,
                a.job.tag,
                a.node,
                fmt_duration(a.start) if ok else "-",
                fmt_duration(a.end) if ok else "-",
                fmt_duration(a.end - a.start) if ok else "?",
                " ".join(f"{k}={v}" for k, v in a.job.params.items()),
            ]
        )
    ui.table(
        "", ["order", "case", "tag", "node", "start", "end", "duration", "parameters"], rows, right=["order"]
    )
    if spans:
        ui.table(
            "Predicted lead time by scheduler",
            ["scheduler", "lead time", ""],
            [
                [k, fmt_duration(v), "<- chosen" if k == plan.policy else ""]
                for k, v in sorted(spans.items(), key=lambda kv: kv[1])
            ],
        )
    if known:
        ui.ok(
            f"predicted lead time {fmt_duration(plan.makespan)}"
            + ("" if known == len(rows) else f" ({len(rows) - known} case(s) without history use the mean)")
        )
    else:
        ui.info(
            "no timing history yet: the lead time cannot be predicted. Run the cases once (or calibrate: parametricStudy -C) and the plan will show times"
        )
    if plan.note:
        ui.warn(plan.note)
    del eng


def cmd_status(ctx: Ctx) -> int:
    """@brief ``-l``: tag status table and the next free case number."""
    study, ui = ctx.study, ctx.ui
    rows = []
    totals: dict[str, int] = {}
    for t in study.tags:
        st = Store(study, t)
        counts: dict[str, int] = {}
        for c, _ in st.matrix():
            s = st.status(c)["state"]
            counts[s] = counts.get(s, 0) + 1
            totals[s] = totals.get(s, 0) + 1
        n = sum(counts.values())
        rows.append(
            [
                t.name,
                n,
                counts.get("DONE", 0),
                counts.get("RUNNING", 0),
                counts.get("FAILED", 0) + counts.get("TERMINATED", 0),
                counts.get("PENDING", 0),
                len(t.combos),
                t.processors,
            ]
        )
    ui.table(
        "Tags",
        ["tag", "cases", "done", "running", "failed", "pending", "defined", "ranks"],
        rows,
        right=["cases", "done", "running", "failed", "pending", "defined", "ranks"],
    )
    cases = all_cases(study)
    ui.kv([("next case number", next_number(study)), ("cases in total", len(cases))])
    warn_gaps(ctx)
    if ctx.args.verbose:
        detail = []
        for t in study.tags:
            st = Store(study, t)
            m = dict(st.matrix())
            for c in sorted(m, key=natural_key):
                s = st.status(c)
                detail.append(
                    [
                        c,
                        t.name,
                        s["state"],
                        s.get("node", ""),
                        fmt_duration(float(s["elapsed"])) if s.get("elapsed") else "-",
                        params_string(t.param_names, m[c]).replace(";", " "),
                        s.get("reason", ""),
                    ]
                )
        ui.table(
            "Cases",
            ["case", "tag", "status", "node", "time", "parameters", "reason"],
            detail,
            status_col="status",
        )
    return 0


def cmd_metadata(ctx: Ctx) -> int:
    """@brief ``-m``: settings, tag comments, case groups and status."""
    study, ui, s = ctx.study, ctx.ui, ctx.study.settings
    ui.title("Study")
    ui.kv(
        [
            ("folder", study.root),
            ("prefix", study.prefix),
            ("tagged", study.tagged),
            ("scheduling", s.scheduling),
            ("distributed", s.distributed),
            ("nodes", ", ".join(f"{n.name}({n.transport})" for n in study.nodes)),
            ("utilizationTarget", s.utilization),
            ("loadGuard", s.load_guard),
            ("time zone", s.tz),
        ]
    )
    rows = []
    for t in study.tags:
        st = Store(study, t)
        states = st.states()
        done = sum(1 for v in states.values() if v == "DONE")
        rows.append(
            [
                t.name,
                t.study_type,
                t.processors,
                " ".join(t.param_names),
                f"{done}/{len(states)}",
                t.run_tag,
                t.comment,
                t.note,
            ]
        )
    ui.table("Tags", ["tag", "type", "ranks", "parameters", "done", "runTag", "comment", "note"], rows)
    cnt = ctx.model.counts()
    ui.kv(
        [
            ("timing observations", sum(cnt.values())),
            ("tags with history", ", ".join(f"{k}:{v}" for k, v in cnt.items()) or "-"),
        ]
    )
    warn_gaps(ctx)
    return 0


def cmd_history(ctx: Ctx) -> int:
    """@brief ``-H [N]``: newest history entries."""
    n = ctx.args.history if isinstance(ctx.args.history, int) else 10
    lines = history.tail(ctx.root, n)
    if not lines:
        ctx.ui.info("no history yet")
    for ln in lines:
        ctx.ui.line(ln)
    return 0


def cmd_case(ctx: Ctx) -> int:
    """@brief ``-c CASE...``: show cases; the log tail also of a running case."""
    for ref in ctx.args.case:
        show_case(ctx, ref)
    return 0


def show_case(ctx: Ctx, ref: str) -> int:
    """@brief Show one case with the tail of its log."""
    t, c = parse_case_ref(ctx, ref)
    st = Store(ctx.study, t)
    s = st.status(c)
    m = dict(st.matrix())
    ctx.ui.title(f"Case {c} ({t.name})")
    rows = [
        ("state", s["state"]),
        ("node", s.get("node", "-")),
        ("started", fmt_time(float(s["start"]), ctx.study.settings.tz) if s.get("start") else "-"),
        ("elapsed", fmt_duration(float(s["elapsed"])) if s.get("elapsed") else "-"),
        ("reason", s.get("reason", "-")),
    ]
    rows += [(n, v) for n, v in zip(t.param_names, m[c])]
    ctx.ui.kv(rows)
    log = t.log_dir / f"{c}.log"
    if s["state"] == "RUNNING":
        reg = Engine(ctx.study, ctx.ui, ctx.model)._read_registry().get(f"{t.name}/{c}")
        if reg:
            nd = next((n for n in ctx.study.nodes if n.name == reg["node"]), None)
            if nd:
                from .transport import make_transport

                txt = make_transport(nd).read_file(f"{reg['job_dir']}/case.log", tail=20)
                ctx.ui.title("last log lines (on the node)")
                ctx.ui.line(txt)
                return 0
    if log.is_file():
        ctx.ui.title("last log lines")
        ctx.ui.line("".join(log.read_text(errors="replace").splitlines(True)[-20:]))
    return 0


def now_text(tz: str) -> str:
    """@brief Current time as text in ``tz``."""
    return fmt_time(now_epoch(), tz)


_ = Path
