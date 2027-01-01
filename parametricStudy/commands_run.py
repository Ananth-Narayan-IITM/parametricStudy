"""@file commands_run.py
@brief Commands that run, plan, resume, rerun and inspect cases."""

from __future__ import annotations

import sys
import time
from dataclasses import dataclass, field
from pathlib import Path

from . import foamdict, history
from .config import ConfigError, TagSpec
from .context import Ctx, UserError
from .engine import Engine
from .model import params_string
from .scheduler import Plan, pick_policy, simulate
from .store import Store, all_cases, find_gaps, foreign_numbers, format_gaps, next_number, split_case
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
            "Close them with:  allParametric --close-gaps   (renumbers every case from 1, no gap)"
        )
    return gaps


def free_numbers(ctx: Ctx, count: int, taken: set[int] | None = None) -> list[int]:
    """@brief The lowest unused case numbers (fills gaps first).

    @param ctx Command context.
    @param count How many numbers.
    @param taken Numbers to treat as used as well.
    @return Ascending list.
    """
    used = {c.number for c in all_cases(ctx.study)} | foreign_numbers(ctx.study) | (taken or set())
    out: list[int] = []
    n = 1
    while len(out) < count:
        if n not in used:
            out.append(n)
        n += 1
    return out


def value_key(names: list[str], values: list[str]) -> tuple[tuple[str, str], ...]:
    """@brief ``name=value`` pairs sorted by name, numbers normalised (``10`` equals ``10.0``)."""

    def norm(v: str) -> str:
        try:
            return repr(float(v))
        except ValueError:
            return v.strip()

    return tuple(sorted((n, norm(v)) for n, v in zip(names, values)))


@dataclass
class Repeat:
    """@brief A case about to be created whose parameter values already exist in other cases."""

    case: NewCase
    tag: TagSpec
    matches: list[tuple[str, str]]  # (tag, case) of the existing cases with the same values
    info: dict[tuple[str, str], tuple[list[str], str]] = field(
        default_factory=dict
    )  # (values, state) of each

    @property
    def same_tag(self) -> bool:
        """@brief ``True`` when one of the existing cases belongs to the same tag."""
        return any(t == self.tag.name for t, _ in self.matches)


def find_repeats(ctx: Ctx, new: list[NewCase], replaced: set[str]) -> list[Repeat]:
    """@brief Find the new cases that repeat the parameter values of an existing case (any tag).

    @param ctx Command context.
    @param new Cases about to be created.
    @param replaced Tags whose current cases are being backed up or deleted (they do not count as existing).
    @return One entry per repeating new case.
    """
    study = ctx.study
    index: dict[tuple[tuple[str, str], ...], list[tuple[str, str]]] = {}
    info: dict[tuple[str, str], tuple[list[str], str]] = {}
    for t in study.tags:
        if t.name in replaced:
            continue
        st = Store(study, t)
        for name, vals in st.matrix():
            index.setdefault(value_key(t.param_names, vals), []).append((t.name, name))
            info[(t.name, name)] = (vals, st.status(name).get("state", "?"))
    out = []
    for c in new:
        t = study.tag(c.tag)
        key = value_key(t.param_names, c.values)
        hit = [m for m in index.get(key, []) if m[0] != c.tag or m not in {(x.tag, x.name) for x in new}]
        if hit:
            out.append(Repeat(c, t, list(hit), {m: info[m] for m in hit if m in info}))
        # a later case of another tag with the same values repeats this one (both are new in this run)
        index.setdefault(key, []).append((c.tag, c.name))
        info[(c.tag, c.name)] = (c.values, "new in this run")
    return out


def _meta(ctx: Ctx, tag: TagSpec, case: str | None) -> list[str]:
    """@brief Run tag, comment and note of an existing case (its own paramDict copy), or of the tag."""
    if case is not None:
        d = tag.study_dir / case / "system" / "paramDict"
        if d.is_file():
            e = foamdict.load(d)
            get = lambda k: str(e.get(k, "")).strip('"')  # noqa: E731
            return [
                f"Run tag: {get('runTag')}",
                f"Comment: {get('runComment')}",
                f"Note:    {get('authorNote')}",
            ]
    return [f"Run tag: {tag.run_tag}", f"Comment: {tag.comment}", f"Note:    {tag.note}"]


def resolve_repeats(ctx: Ctx, repeats: list[Repeat]) -> set[str] | None:
    """@brief Decide, case by case, what happens to the repeated parameter values.

    ``--on-duplicate keep|skip`` decides for all.  With ``--yes`` (and in a dry run) a repeat of the same tag is
    skipped and a repeat of another tag is run.  On a terminal every repeat is shown (the new case against the
    existing ones, with run tag, comment and note) and you choose.  Without a terminal and without one of those
    options nothing starts.

    @param ctx Command context.
    @param repeats Result of :func:`find_repeats`.
    @return The ``tag/case`` labels (new names) to leave out, or ``None`` when the user aborted.
    @throws UserError when a decision is needed and there is no terminal.
    """
    ui, study = ctx.ui, ctx.study
    skip: set[str] = set()
    rule = ctx.args.on_duplicate or ("auto" if (ctx.yes or ctx.dry) else "")

    def label(r: Repeat) -> str:
        return f"{r.case.tag}/{r.case.name}"

    def params(r: Repeat) -> str:
        return " ".join(f"{n}={v}" for n, v in zip(r.tag.param_names, r.case.values))

    def state(r: Repeat, t: str, c: str) -> str:
        return r.info.get((t, c), ([], "?"))[1]

    ui.title("Repeated parameter values")
    ui.info(f"{len(repeats)} new case(s) have exactly the parameter values of an existing case")
    if rule:
        for r in repeats:
            old = ", ".join(f"{t}/{c} ({state(r, t, c)})" for t, c in r.matches[:3])
            more = f" and {len(r.matches) - 3} more" if len(r.matches) > 3 else ""
            ui.line(f"    {r.case.tag}  {params(r)}   =  {old}{more}", "dim")
        for r in repeats:
            if rule == "skip" or (rule == "auto" and r.same_tag):
                skip.add(label(r))
        mode = {"keep": "run again", "skip": "skip", "auto": "same tag: skip, other tag: run again"}[rule]
        ui.info(f"decided by {'--on-duplicate' if ctx.args.on_duplicate else '--yes'}: {mode}")
        return skip
    if not sys.stdin.isatty():
        for r in repeats:
            old = ", ".join(f"{t}/{c} ({state(r, t, c)})" for t, c in r.matches[:3])
            ui.line(f"    {r.case.tag}  {params(r)}   =  {old}", "dim")
        raise UserError(
            "aborted: repeated parameter values need a decision and there is no terminal; nothing was started",
            "add --on-duplicate keep (run again) or --on-duplicate skip, or -y; or change the values / delete the old case (-D)",
        )
    choice = ""
    for i, r in enumerate(repeats, 1):
        if not choice:
            ui.line()
            ui.line(f"  Repeat {i} of {len(repeats)}", "header")
            ui.line(f"    NEW      tag {r.case.tag}   {params(r)}", "key")
            for line in _meta(ctx, r.tag, None):
                ui.line(f"             {line}", "dim")
            for t, c in r.matches[:3]:
                tg = study.tag(t)
                vals, st_text = r.info.get((t, c), ([], "?"))
                took = Store(study, tg).status(c).get("elapsed") if st_text != "new in this run" else ""
                ui.line(
                    f"    BEFORE   {t}/{c}   {' '.join(f'{n}={v}' for n, v in zip(tg.param_names, vals))}   "
                    f"({st_text}" + (f", {took} s" if took else "") + ")",
                    "value",
                )
                for line in _meta(ctx, tg, None if st_text == "new in this run" else c):
                    ui.line(f"             {line}", "dim")
            if len(r.matches) > 3:
                ui.line(f"    ... and {len(r.matches) - 3} more existing case(s) with the same values", "dim")
            ans = ui.choose(
                "  [r] run it again (next free number)   [s] skip it   [a] abort   (R / S = the same for all remaining):",
                "rsaRS",
                keep_case=True,
            )
            if ans in (None, "a"):
                ui.info("aborted; nothing was started")
                return None
            if ans in ("R", "S"):
                choice = ans
            ans = ans.lower() if choice == "" else choice.lower()
        else:
            ans = choice.lower()
        if ans == "s":
            skip.add(label(r))
    return skip


def case_names_planned(ctx: Ctx) -> set[str]:
    """@brief Names of the cases a run would create (empty when the paramDict cannot be planned)."""
    try:
        return {n.name for n in compute_new_cases(ctx, "append", list(ctx.study.tags))}
    except UserError:
        return set()


def compute_new_cases(
    ctx: Ctx, mode: str, tags: list[TagSpec], include_existing: bool = False, skip: set[str] | None = None
) -> list[NewCase]:
    """@brief The cases a run mode would create (nothing is written).

    @param ctx Command context.
    @param mode ``fresh`` (backup/delete) or ``append``.
    @param tags Selected tags.
    @param include_existing Append: also list combinations the tag already has (to find the repeats).
    @param skip ``tag/name`` labels (as numbered with ``include_existing``) that are left out; the rest is renumbered.
    @return New cases with their names.
    """
    study = ctx.study
    skip = skip or set()
    if mode == "append":
        cands = []
        for t in tags:
            have = {tuple(v) for _, v in Store(study, t).matrix()}
            cands.extend((t, c) for c in t.combos if include_existing or tuple(c) not in have)
        start = next_number(study)
        labelled = [(t, c, f"{t.name}/{study.prefix}{start + i}") for i, (t, c) in enumerate(cands)]
        kept = [(t, c) for t, c, lab in labelled if lab not in skip]
        return [NewCase(t.name, f"{study.prefix}{start + i}", c) for i, (t, c) in enumerate(kept)]
    # fresh: the selected tags get the lowest free numbers; nothing of theirs counts as taken
    keep = {c.number for c in all_cases(study) if c.tag not in {t.name for t in tags}} | foreign_numbers(
        study
    )
    cands = [(t, c) for t in tags for c in t.combos]
    nums = []
    k = 1
    while len(nums) < len(cands):
        if k not in keep:
            nums.append(k)
        k += 1
    labelled = [(t, c, f"{t.name}/{study.prefix}{nums[i]}") for i, (t, c) in enumerate(cands)]
    kept = [(t, c) for t, c, lab in labelled if lab not in skip]
    nums2 = []
    k = 1
    while len(nums2) < len(kept):
        if k not in keep:
            nums2.append(k)
        k += 1
    return [NewCase(t.name, f"{study.prefix}{nums2[i]}", c) for i, (t, c) in enumerate(kept)]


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
            "run  allParametric -k  for the full check",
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
    for t in tags:
        if t.duplicates:
            ui.warn(f"tag {t.name}: {len(t.duplicates)} duplicate combination(s) inside the tag were dropped")
    # parameter values that already have a case (any tag): show both, decide per case (legacy behaviour)
    kind = "append" if mode == "append" else "fresh"
    if mode == "append":
        new = compute_new_cases(ctx, kind, tags, include_existing=True)
    replaced = {t.name for t in tags} if mode != "append" else set()
    repeats = find_repeats(ctx, new, replaced)
    skipped: set[str] = set()
    if repeats:
        decided = resolve_repeats(ctx, repeats)
        if decided is None:
            return 1
        skipped = decided
        new = compute_new_cases(ctx, kind, tags, include_existing=True, skip=skipped)
        ran = [f"{r.case.tag}/{r.case.name}" for r in repeats if f"{r.case.tag}/{r.case.name}" not in skipped]
        ctx.log_history(
            [
                f"repeated parameter values: {len(ran)} run again, {len(skipped)} skipped",
            ]
        )
    if not new:
        if mode == "append":
            ui.info(
                "nothing to append: every parameter combination already has a case"
                + (" (the repeats were skipped)" if repeats else "")
            )
            return 0
        if repeats:
            ui.info("every new case repeated existing parameter values and was skipped; nothing to run")
            return 0
        raise UserError("the selected tags define no cases", "check parameters / sets in the tag paramDict")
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
    span = f"{new[0].name} .. {new[-1].name}" if len(new) > 1 else new[0].name
    label = {"append": "append", "delete": "new run, earlier results deleted"}.get(mode, "new run")
    ctx.log_history([f"{label}: {len(new)} case(s) {span}"])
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
    extra = f", {summary.skipped} skipped" if summary.skipped else ""
    note = (
        "; detached, the jobs run on"
        if summary.detached
        else ("; interrupted" if summary.interrupted else "")
    )
    ctx.log_history(
        [
            f"result: {summary.done} done, {summary.failed} failed, {summary.terminated} terminated{extra} "
            f"in {fmt_duration(time.time() - t0)}{note}"
        ]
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
    ctx.log_history([f"resume: {n} case(s) to finish"])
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

    for t, cs in sel.items():  # a chain: what follows was computed from the old result
        if ctx.study.tag(t).chain:
            order = Store(ctx.study, ctx.study.tag(t)).matrix_names()
            if ctx.study.tag(t).fan:  # only the parent has dependants
                later = [c for c in order[1:] if c not in cs] if order and order[0] in cs else []
                first = 0
            else:
                first = min((order.index(c) for c in cs if c in order), default=len(order))
                later = [c for c in order[first + 1 :] if c not in cs]
            if later:
                ctx.ui.warn(
                    f"continueFromPrevious: {', '.join(later[:6])}{' ...' if len(later) > 6 else ''} started from the "
                    f"old result of {order[first]}; they are not run again by this command "
                    f"(to follow the new result run them too:  -R {' '.join([*cs, *later[:3]])}"
                    f"{' ...' if len(later) > 3 else ''})"
                )

    for t, cs in sel.items():
        st = Store(ctx.study, ctx.study.tag(t))
        for c in cs:
            shutil.rmtree(st.tag.study_dir / c, ignore_errors=True)
            st.update(c, state="PENDING", node=None, start=None, end=None, elapsed=None, rc=None, reason=None)
        st.rebuild_table()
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
            "no timing history yet: the lead time cannot be predicted. Run the cases once (or calibrate: allParametric -C) and the plan will show times"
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


def _study_kv(ctx: Ctx) -> list[tuple[str, object]]:
    """@brief The settings shown at the top of ``-m``."""
    study, s = ctx.study, ctx.study.settings
    return [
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


TAG_COLUMNS = ["tag", "listed", "type", "ranks", "parameters", "cases", "done", "runTag", "comment", "note"]
TAG_TITLE = "Tags (every folder in tags/; 'listed' = in tagCases, the ones a run uses)"
CASE_COLUMNS = ["run", "started", "case", "tag", "state", "parameters", "listed"]
CASE_TITLE = "All cases of all tags, grouped by the run that ran them (existing, and planned by the paramDict of the listed tags)"


def cmd_metadata(ctx: Ctx) -> int:
    """@brief ``-m``: settings, tag comments, case groups and status (``-e``: also written as markdown)."""
    study, ui = ctx.study, ctx.ui
    ui.title("Study")
    ui.kv(_study_kv(ctx))
    tag_rows = [_tag_row(study, t, True, "") for t in study.tags] + [
        _tag_row(study, sp, False, err, name) for name, sp, err in study.unlisted_tags()
    ]
    ui.table(TAG_TITLE, TAG_COLUMNS, tag_rows)
    cnt = ctx.model.counts()
    extra = [
        ("timing observations", sum(cnt.values())),
        ("tags with history", ", ".join(f"{k}:{v}" for k, v in cnt.items()) or "-"),
    ]
    ui.kv(extra)
    rows = _metadata_cases(ctx)
    if ctx.args.export or getattr(ctx.args, "export_file", None):
        target = Path(getattr(ctx.args, "export_file", None) or "parametricMetadata.md")
        if not target.is_absolute():
            target = ctx.root / target
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(_metadata_markdown(ctx, tag_rows, extra, rows))
        ui.ok(f"metadata written as markdown: {target}")
    return 0


def _metadata_markdown(ctx: Ctx, tag_rows, extra, rows: list[list[object]]) -> str:
    """@brief The ``-m`` overview as a markdown document: one table per run, so it can be edited and analysed."""

    def cell(v: object) -> str:
        return str(v).replace("|", "\\|").replace("\n", " ")

    def table(cols, body) -> list[str]:
        out = ["| " + " | ".join(cols) + " |", "|" + "|".join("---" for _ in cols) + "|"]
        out += ["| " + " | ".join(cell(v) for v in r) + " |" for r in body]
        return [*out, ""]

    study = ctx.study
    md = [
        f"# Parametric study {study.root.name}",
        "",
        f"Written {fmt_time(now_epoch(), study.settings.tz)} by `allParametric -m -e`.",
        "",
    ]
    md += ["## Study", ""] + [f"- **{k}**: {v}" for k, v in _study_kv(ctx) + list(extra)] + [""]
    md += ["## Tags", "", *table(TAG_COLUMNS, tag_rows)]
    md += ["## Cases, by run", ""]
    groups: dict[tuple[str, str], list[list[object]]] = {}
    for r in rows:
        groups.setdefault((str(r[0]), str(r[1])), []).append(r)
    for (run, started), rs in groups.items():
        states: dict[str, int] = {}
        for r in rs:
            states[str(r[4])] = states.get(str(r[4]), 0) + 1
        summary = ", ".join(f"{n} {k}" for k, n in sorted(states.items()))
        head = f"Run {run}, started {started}" if run != "-" else "Not run yet"
        md += [f"### {head} ({len(rs)} case(s): {summary})", ""]
        md += table(CASE_COLUMNS[2:], [r[2:] for r in rs])
    return "\n".join(md)


def _tag_row(study, t, listed: bool, problem: str, name: str = "") -> list[object]:
    """@brief One row of the ``-m`` tag table (``t`` is ``None`` for a tag whose paramDict cannot be read)."""
    if t is None:
        return [name, "no", "?", "?", "?", "?", "?", "", f"cannot be read: {problem}"[:60], ""]
    st = Store(study, t)
    states = st.states()
    done = sum(1 for v in states.values() if v == "DONE")
    return [
        t.name,
        "yes" if listed else "no",
        t.study_type,
        t.processors,
        " ".join(t.param_names),
        len(states) or len(t.combos),
        f"{done}/{len(states)}",
        t.run_tag,
        t.comment,
        t.note,
    ]


def _metadata_cases(ctx: Ctx) -> list[list[object]]:
    """@brief ``-m``: every case of every tag folder (existing, and planned for the listed tags) and the gap options.

    The cases are grouped by the run (suite) that ran them, oldest run first, with a separator line between the
    groups; the cases no run has started come last.

    @return The rows ``[run, started, case, tag, state, parameters, listed]`` in the order shown.
    """
    study, ui = ctx.study, ctx.ui
    unlisted = [(n, sp) for n, sp, _ in study.unlisted_tags() if sp is not None]
    everyone = [(t, True) for t in study.tags] + [(sp, False) for _, sp in unlisted]
    rows = []
    used: set[int] = set()
    for t, listed in everyone:
        st = Store(study, t)
        states = st.states()
        for c, vals in st.matrix():
            n = split_case(c, study.prefix)
            if n is not None:
                used.add(n)
            stat = st.status(c)
            rows.append(
                [
                    c,
                    t.name,
                    states.get(c, "?"),
                    " ".join(f"{k}={v}" for k, v in zip(t.param_names, vals)),
                    "yes" if listed else "no",
                    stat.get("suite", ""),
                    stat.get("start", ""),
                ]
            )
    existing = {(r[1], r[0]) for r in rows}
    try:
        planned = compute_new_cases(ctx, "append", list(study.tags))
    except UserError:
        planned = []
    for n in planned:
        if (n.tag, n.name) not in existing:
            t = study.tag(n.tag)
            rows.append(
                [
                    n.name,
                    n.tag,
                    "planned",
                    " ".join(f"{k}={v}" for k, v in zip(t.param_names, n.values)),
                    "yes",
                    "",
                    "",
                ]
            )
    suites = sorted({str(r[5]) for r in rows if r[5]})
    number = {sid: i for i, sid in enumerate(suites, 1)}
    first: dict[str, float] = {}
    for r in rows:
        if r[5] and str(r[6]).isdigit():
            first[str(r[5])] = min(first.get(str(r[5]), float(r[6])), float(r[6]))
    tz = study.settings.tz
    rows.sort(
        key=lambda r: (number.get(str(r[5]), len(suites) + 1), split_case(r[0], study.prefix) or 0, r[1])
    )
    shown = [
        [
            number.get(str(r[5]), "-"),
            fmt_time(first[str(r[5])], tz)[:16] if str(r[5]) in first else "",
            r[0],
            r[1],
            r[2],
            r[3],
            r[4],
        ]
        for r in rows
    ]
    ui.table(
        CASE_TITLE,
        CASE_COLUMNS,
        shown,
        status_col="state",
        sections=[r[0] for r in shown],
    )
    others = [n for n, _ in unlisted] + [n for n, sp, _ in study.unlisted_tags() if sp is None]
    if others:
        ui.info(
            f"tags not in tagCases: {', '.join(others)}.  A run, -l, --close-gaps and --renumber-tags only see the listed "
            "tags; add the others to tagCases to work with them"
        )
    real = _gaps_of(used)
    mine = find_gaps(study)
    if real:
        ui.warn(f"case numbers have gaps (all tags counted): missing {format_gaps(real)}")
        ui.line("  Renumbering options (preview any of them with -n):")
        ui.line("    allParametric --close-gaps             renumber every case from 1, no gap")
        ui.line("    allParametric --close-gaps --by-tag    one continuous block per tag")
        ui.line("    allParametric --renumber-tags T... -S N   renumber the cases of the given tags from N")
        ui.line(
            "    allParametric -a                       or keep the gaps: new cases fill the lowest free numbers"
        )
    else:
        ui.ok("case numbers are continuous (no gap) when all tags are counted")
    if mine and not real:
        ui.info(
            f"the listed tags alone have gaps ({format_gaps(mine)}): the numbers belong to the tags that are not in "
            "tagCases, so they are not free; do not --close-gaps before those tags are listed or moved away"
        )

    return shown


def _gaps_of(used: set[int]) -> list[tuple[int, int]]:
    """@brief Ranges of unused numbers below the highest used number."""
    out: list[tuple[int, int]] = []
    start: int | None = None
    for n in range(1, (max(used) if used else 0) + 1):
        if n not in used:
            start = n if start is None else start
        elif start is not None:
            out.append((start, n - 1))
            start = None
    return out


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
    refs = ctx.args.case
    # a running case is followed live when exactly one case is asked for and a person is watching
    follow = len(refs) == 1 and not ctx.args.no_follow and sys.stdout.isatty()
    for ref in refs:
        show_case(ctx, ref, follow)
    return 0


def show_case(ctx: Ctx, ref: str, follow: bool = False) -> int:
    """@brief Show one case with its log: the tail, or (a running case, ``follow``) the log live until it ends or Ctrl-C."""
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

                tp = make_transport(nd)
                tp.resolve()
                if follow:
                    ctx.ui.title(f"live log on {nd.name} (Ctrl-C stops watching; the case goes on)")
                    sys.stdout.flush()
                    rc = tp.follow_file(f"{reg['job_dir']}/case.log", f"{reg['job_dir']}/job.pid")
                    ctx.ui.info(
                        "watching stopped" if rc == 130 else "the case has ended: -c shows its final state"
                    )
                    return 0
                txt = tp.read_file(f"{reg['job_dir']}/case.log", tail=20)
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
