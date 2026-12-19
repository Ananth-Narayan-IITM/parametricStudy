"""@file commands_model.py
@brief Calibration and inspection of the timing model."""

from __future__ import annotations

import math
import shutil
import time

from .commands_run import parse_case_ref, preflight
from .context import Ctx, UserError
from .engine import ActiveJob, Engine
from .scheduler import Job
from .store import Store
from .util import fmt_duration, natural_key


def _wait(eng: Engine, node_name: str, jobs: list[ActiveJob], limit: float = 24 * 3600) -> bool:
    """@brief Block until the given jobs of one node have been collected.

    @param eng The engine.
    @param node_name Node the jobs run on.
    @param jobs Active jobs.
    @param limit Give up after this many seconds.
    @return ``True`` when all finished.
    """
    node = eng.rt[node_name]
    t0 = time.time()
    while any(j.key in node.active for j in jobs):
        if time.time() - t0 > limit or eng.interrupted:
            return False
        eng._probe_one(node)
        eng._collect(time.time())
        eng.sleep(eng.s.poll_interval)
    return True


def _bench_cases(ctx: Ctx) -> list[tuple[str, str]]:
    """@brief Benchmark cases: those named, else the cheapest finished case of every tag."""
    study = ctx.study
    out: list[tuple[str, str]] = []
    if ctx.args.calibrate:
        for ref in ctx.args.calibrate:
            t, c = parse_case_ref(ctx, ref)
            out.append((t.name, c))
        return out
    for t in study.tags:
        st = Store(study, t)
        done = [
            (float(st.status(c).get("elapsed") or 1e18), c)
            for c, _ in st.matrix()
            if st.status(c)["state"] == "DONE"
        ]
        if done:
            out.append((t.name, min(done)[1]))
        elif st.matrix():
            out.append((t.name, sorted((c for c, _ in st.matrix()), key=natural_key)[0]))
    return out


def cmd_calibrate(ctx: Ctx) -> int:
    """@brief ``-C [C...]``: measure node speed and slowdown under load with benchmark cases.

    The case runs alone on each node (speed) and then as 1, 2, 3 ... copies at
    once up to the node's safe ranks (slowdown under load).  Nothing here is
    stored in the study's tables.

    @param ctx Command context.
    @return Exit code.
    """
    study, ui, a = ctx.study, ctx.ui, ctx.args
    preflight(ctx)
    benches = _bench_cases(ctx)
    if not benches:
        raise UserError("no benchmark case", "run some cases first, or name one:  paramstudy -C c1")
    eng = Engine(study, ui, ctx.model)
    eng.connect()
    wanted = set(a.node or [])
    if wanted - set(eng.rt):
        raise UserError(f"unknown node(s): {', '.join(sorted(wanted - set(eng.rt)))}")
    nodes = [n for n in eng.rt.values() if n.online and (not wanted or n.name in wanted)]
    yard = None
    if wanted:  # a yardstick that is not measured now: the fastest known node
        known = [n for n in eng.rt.values() if n.online and n.name not in wanted]
        if known:
            yard = max(known, key=lambda n: eng.model.speed(n.name))
            nodes.append(yard)
    if not nodes:
        raise UserError("no online node to calibrate")
    reps = max(1, a.repeat or 2)
    if ctx.dry:
        for n in nodes:
            k = max(
                1,
                min(n.safe_ranks, max(0, int(n.phys - n.busy)))
                // max(1, study.tag(benches[0][0]).processors),
            )
            ui.info(f"{n.name}: alone x{reps}, then 1..{k} copies x{reps} (benchmark {benches[0][1]})")
        return 0
    ui.title("Calibration")
    walls: dict[str, dict[str, float]] = {}  # node -> bench -> alone wall
    lad: dict[str, dict[int, list[float]]] = {}
    base = study.root / "parametricSuite" / "calibration"
    shutil.rmtree(base, ignore_errors=True)
    try:
        for tn, cn in benches:
            tag = study.tag(tn)
            params = dict(zip(tag.param_names, dict(Store(study, tag).matrix())[cn]))
            for n in nodes:
                # never more copies than the node's safe ranks, and never more than its FREE cores:
                # a shared machine must not be pushed over by a measurement
                free_cores = max(0, int(n.phys - n.busy))
                kmax = max(1, min(n.safe_ranks, free_cores) // max(1, tag.processors))
                ladder = [1] if (yard is not None and n is yard) else list(range(1, kmax + 1))
                for k in ladder:
                    for rep in range(reps):
                        batch: list[ActiveJob] = []
                        for i in range(k):
                            j = Job(tn, f"__cal_{n.name}_{k}_{rep}_{i}", tag.processors, 0, params)
                            act = eng.launch(j, n, archive_to=base / n.name / j.case)
                            if act:
                                batch.append(act)
                        # wall times come from the observations of the engine through job end/start
                        before = eng.summary.done
                        if not _wait(eng, n.name, batch):
                            raise UserError("calibration interrupted or timed out")
                        if eng.summary.done - before < len(batch) or len(batch) < k:
                            raise UserError(
                                f"calibration run failed on {n.name}",
                                "see parametricSuite/calibration for the logs",
                            )
                        ws = _walls(eng, [b.case for b in batch])
                        if k == 1:
                            walls.setdefault(n.name, {}).setdefault(cn, math.inf)
                            walls[n.name][cn] = min(walls[n.name][cn], ws[0])
                        lad.setdefault(n.name, {}).setdefault(k, []).extend(ws)
    finally:
        shutil.rmtree(base, ignore_errors=True)
    alone = {n: sum(math.log(w) for w in d.values()) / len(d) for n, d in walls.items() if d}
    gm = {n: math.exp(v) for n, v in alone.items()}
    fastest = min(gm.values())
    if yard is not None:  # new nodes are measured against the yardstick node, whose speed is known
        ref = (ctx.model.speed(yard.name)) * gm[yard.name]
        speeds = {n: (ref / w, w) for n, w in gm.items() if n != yard.name}
    else:
        speeds = {n: (fastest / w, w) for n, w in gm.items()}
    cont: dict[str, list[tuple[int, float]]] = {}
    for n, d in lad.items():
        if yard and n == yard.name:
            continue
        w1 = sum(d[1]) / len(d[1])
        cont[n] = [(k, (sum(v) / len(v)) / w1) for k, v in sorted(d.items())]
    target = ctx.model.store_calibration(
        speeds, cont, ",".join(f"{t}/{c}" for t, c in benches), default=bool(a.default)
    )
    rows = [
        [n, f"{s:.3f}", fmt_duration(w)] for n, (s, w) in sorted(speeds.items(), key=lambda kv: -kv[1][0])
    ]
    ui.table("Node speed (1.0 = fastest)", ["node", "speed", "case alone"], rows, right=["speed"])
    crow = [[n, k, f"{s:.2f}"] for n, pts in cont.items() for k, s in pts]
    if crow:
        ui.table(
            "Slowdown with several copies", ["node", "copies", "slowdown"], crow, right=["copies", "slowdown"]
        )
    ui.ok(f"stored in {target}")
    ctx.log_history([f"calibrate {' '.join(f'{t}/{c}' for t, c in benches)} -> {target}"])
    return 0


def _walls(eng: Engine, cases: list[str]) -> list[float]:
    """@brief Wall times (seconds) of finished calibration cases."""
    return [eng.walls.get(c, 0.0) for c in cases]


def cmd_show_timings(ctx: Ctx) -> int:
    """@brief ``--show-timings``: what the scheduler has learned."""
    study, ui, m = ctx.study, ctx.ui, ctx.model
    nodes = {n.name for n in study.nodes} | {o.node for o in m.obs}
    rows = []
    for n in sorted(nodes, key=lambda x: -m.speed(x)):
        err, cnt = m.mape(n)
        cal = m.calibrated_speed(n)
        rows.append(
            [
                n,
                f"{m.speed(n):.3f}",
                m.speed_source(n),
                f"{cal:.3f}" if cal else "-",
                f"{m.mult.get(n, 1.0):.3f}",
                cnt,
                f"{err * 100:.0f} %" if cnt else "-",
            ]
        )
    ui.table(
        "Node ranking",
        ["node", "speed", "from", "calibrated", "learned x", "predictions", "mean error"],
        rows,
        right=["speed", "calibrated", "learned x", "predictions", "mean error"],
    )
    trows = []
    for tag, c in sorted(m.costs.items()):
        trows.append(
            [
                tag,
                c.n,
                fmt_duration(c.median),
                fmt_duration(c.lo),
                fmt_duration(c.hi),
                f"{c.sigma:.2f}",
                "regression on " + ",".join(c.names) if c.beta is not None else "median",
            ]
        )
    ui.table(
        "Case cost per tag (reference node, alone)",
        ["tag", "samples", "median", "min", "max", "spread", "method"],
        trows,
        right=["samples", "spread"],
    )
    if m.is_drifting():
        ui.warn("the last predictions were all off by more than 50 %: the model is re-learning")
    erows = []
    for t in study.tags:
        st = Store(study, t)
        names = t.param_names
        for c, v in sorted(st.matrix(), key=lambda r: natural_key(r[0]))[:15]:
            if st.status(c)["state"] == "DONE":
                continue
            e = m.estimate(t.name, dict(zip(names, v)), None)
            erows.append(
                [c, t.name, fmt_duration(e.seconds) if e.confidence else "?", f"{e.confidence:.2f}", e.source]
            )
    if erows:
        ui.table("Estimates of the waiting cases", ["case", "tag", "estimate", "confidence", "method"], erows)
    ui.kv([("model folder", m.dir), ("default model", m.default_dir), ("observations", len(m.obs))])
    return 0


def cmd_forget_timings(ctx: Ctx) -> int:
    """@brief ``--forget-timings [T...] [--node N...] [--default]``."""
    ui, m, a = ctx.ui, ctx.model, ctx.args
    tags = a.forget_timings or []
    nodes = a.node or []
    scope = "default model of this PC" if a.default else "study model"
    what = f"tags {tags}" if tags else (f"nodes {nodes}" if nodes else "everything")
    ui.info(f"forget {what} of the {scope}")
    if ctx.dry:
        return 0
    if not ui.confirm("forget it?", ctx.yes):
        raise UserError("aborted")
    if a.default:
        m.forget_calibration(True, nodes or None)
    else:
        if tags or nodes:
            n = m.forget(tags or None, nodes or None)
            if nodes:
                m.forget_calibration(False, nodes)
            ui.ok(f"{n} observation(s) forgotten")
        else:
            n = m.forget()
            m.forget_calibration(False)
            ui.ok(f"{n} observation(s) and the calibration forgotten")
    ctx.log_history([f"forget timings: {what} ({scope})"])
    return 0
