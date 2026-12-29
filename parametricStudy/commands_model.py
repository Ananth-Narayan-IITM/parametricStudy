"""@file commands_model.py
@brief Calibration and inspection of the timing model."""

from __future__ import annotations

import math
import shutil
import threading
import time
from pathlib import Path

from .commands_run import compute_new_cases, preflight
from .config import ConfigError, Study
from .context import Ctx, UserError
from .engine import ActiveJob, Engine, NodeRT
from .scheduler import Job
from .store import Store
from .util import fmt_duration, natural_key


def foreign_busy(n: NodeRT) -> float:
    """@brief Cores in use by somebody else on the node (ours are subtracted)."""
    return max(0.0, n.busy - n.our_ranks())


def calibration_free(n: NodeRT) -> int:
    """@brief Cores a calibration may fill: all cores of the node minus the busy ones (utilisation factor 1.0)."""
    return max(0, int(n.cores or n.phys) - round(n.busy))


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


def case_universe(ctx: Ctx) -> dict[tuple[str, str], list[str]]:
    """@brief Every case a calibration may use: those of the study and those a run would create from the paramDict.

    A calibration must not need an earlier run: before the first run there is no case list yet, so the cases the
    paramDict defines are numbered as the first run would number them (``-a`` rules: after the existing ones).

    @param ctx Command context.
    @return ``(tag, case)`` to parameter values.
    """
    study = ctx.study
    out: dict[tuple[str, str], list[str]] = {}
    for t in study.tags:
        for c, v in Store(study, t).matrix():
            out[(t.name, c)] = v
    for n in compute_new_cases(ctx, "append", list(study.tags)):
        out.setdefault((n.tag, n.name), n.values)
    return out


def _resolve_bench(ctx: Ctx, universe: dict[tuple[str, str], list[str]], ref: str) -> tuple[str, str]:
    """@brief ``c12`` or ``tag/c12`` to ``(tag, case)`` among the cases of :func:`case_universe`."""
    if "/" in ref:
        tn, cn = ref.split("/", 1)
        try:
            tn = ctx.study.tag(tn).name
        except ConfigError as exc:
            raise UserError(str(exc)) from exc
        if (tn, cn) in universe:
            return tn, cn
        hits: list[tuple[str, str]] = []
    else:
        hits = [k for k in universe if k[1] == ref]
    if len(hits) == 1:
        return hits[0]
    if hits:
        raise UserError(f"case '{ref}' exists in several tags", "write it as tag/case")
    from .util import suggest

    s = suggest(ref.split("/")[-1], [c for _, c in universe])
    raise UserError(
        f"case '{ref}' is neither in the study nor defined by the paramDict",
        f"did you mean '{s}'?" if s else "parametricStudy -P lists the cases a run would create",
    )


def _bench_cases(ctx: Ctx) -> list[tuple[str, str]]:
    """@brief Benchmark cases: those named (finished or not, even before the first run), else the cheapest finished one per tag."""
    study = ctx.study
    out: list[tuple[str, str]] = []
    if ctx.args.calibrate:
        universe = case_universe(ctx)
        for ref in ctx.args.calibrate:
            out.append(_resolve_bench(ctx, universe, ref))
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


BENCH_CASE = Path(__file__).resolve().parent.parent / "benchmark" / "bench"
BENCH_NAME = "builtin benchmark"
BENCH_SECONDS = 120.0  # one copy alone takes about this long on a 3 GHz core (WORK 1300 in the case)
BENCH_WORK = 1300  # millions of loop iterations that take BENCH_SECONDS


def rank_levels(cap: int) -> list[int]:
    """@brief 1, the powers of two up to ``cap``, and ``cap`` itself (so the safe cores are filled).

    @param cap Largest number wanted.
    @return Increasing list, empty for ``cap < 1``.
    """
    if cap < 1:
        return []
    out = {1, cap}
    k = 2
    while k <= cap:
        out.add(k)
        k *= 2
    return sorted(out)


def calibration_grid(cap: int, ranks: int | None = None) -> list[tuple[int, int]]:
    """@brief ``(ranks per run, simultaneous runs)`` combinations that fit in ``cap`` cores.

    For the built-in benchmark every power of two of ranks is combined with every power of two of copies (and the
    count that fills ``cap``), as long as ``ranks * copies <= cap``: 1x1, 1x2, 1x4 ... 2x1, 2x2 ... 8x2 ...  For a
    case with fixed ranks only the copies vary.  The first entry is always the run alone.

    @param cap Cores that may be filled (the safe cores minus other people's load).
    @param ranks Fixed ranks of the benchmark case (``None`` = the built-in benchmark, any ranks).
    @return The combinations, in the order they are measured (few cores first).
    """
    if cap < 1:
        return []
    rs = [ranks] if ranks else rank_levels(cap)
    combos = [(r, k) for r in rs if r <= cap for k in rank_levels(cap // r)]
    return sorted(set(combos), key=lambda c: (c[0] * c[1], c[0]))


def make_bench_study(study: Study, seconds: float = BENCH_SECONDS) -> Study:
    """@brief A throw-away study that runs the built-in solver-free benchmark on the nodes of ``study``.

    It reuses the settings of the real study (nodes, ssh, runtime, container, load guard ...) but has its own case: a
    fixed amount of CPU work.  The folder is ``parametricSuite/benchStudy`` and is removed after the calibration.

    @param study The real study.
    @param seconds Wanted run time of one copy alone (the work is scaled from ``BENCH_SECONDS``).
    @return The benchmark study.
    """
    root = study.root / "parametricSuite" / "benchStudy"
    shutil.rmtree(root, ignore_errors=True)
    shutil.copytree(BENCH_CASE, root, symlinks=True)
    real = study.root / "system" / "paramDict"
    nodes = study.root / str(study.main.get("nodesFile", "system/nodes.conf"))
    if nodes.is_file():  # a study that runs on this PC only may have no node list
        shutil.copy2(nodes, root / "system" / "nodes.conf")
    work = max(1, round(BENCH_WORK * seconds / BENCH_SECONDS))
    calc = root / "calculationScript"
    calc.write_text(
        "".join(
            f"WORK {work};\n" if ln.split()[:1] == ["WORK"] else ln + "\n"
            for ln in calc.read_text().splitlines()
        )
    )
    own = (root / "system" / "paramDict").read_text()
    overrides = """
// -- the benchmark itself (later entries win over the settings copied from the real study) --
tag false; tagCases (); tagMerge false;
nodesFile system/nodes.conf;
sets ((1 1));
geoParameters ();
smokeCases 0;
coreScreening false;
continueFromPrevious false;
storeAllTime no;
"""
    text = (real.read_text() if real.is_file() else "") + "\n" + own + overrides
    (root / "system" / "paramDict").write_text(text)
    return Study(root)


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
    named = bool(a.calibrate)
    benches = _bench_cases(ctx) if (named or not a.default) else []
    # no case named, and either the default model (a PC-wide measurement) or no case finished yet:
    # load the nodes with the built-in solver-free benchmark, no case of the study is needed
    builtin = not named and (bool(a.default) or not benches)
    cstudy = study
    if builtin:
        cstudy = make_bench_study(study, float(a.bench_seconds or BENCH_SECONDS))
        benches = [(cstudy.tags[0].name, f"{cstudy.tags[0].prefix}1")]
        ui.info(f"{BENCH_NAME}: a fixed amount of CPU work, the study's own cases are not used")
    idle_max = study.settings.calibration_idle_max
    universe = case_universe(ctx) if not builtin else {}
    eng = Engine(cstudy, ui, ctx.model)
    eng.connect()
    wanted = set(a.node or [])
    if wanted - set(eng.rt):
        bad = sorted(wanted - set(eng.rt))
        conf = study.root / "system" / "nodes.conf"
        listed = (
            {
                ln.split()[0]
                for ln in conf.read_text().splitlines()
                if ln.strip() and not ln.lstrip().startswith("#")
            }
            if conf.is_file()
            else set()
        )
        inconf = [b for b in bad if b in listed]
        raise UserError(
            f"unknown node(s): {', '.join(bad)}",
            "they are in nodes.conf but not used: set  distributed true;  in system/paramDict"
            if inconf
            else f"nodes in use: {', '.join(sorted(eng.rt))}",
        )
    nodes = [n for n in eng.rt.values() if n.online and (not wanted or n.name in wanted)]
    yard = None
    if wanted:  # a yardstick that is not measured now: the fastest known node
        known = [n for n in eng.rt.values() if n.online and n.name not in wanted]
        if known:
            yard = max(known, key=lambda n: eng.model.speed(n.name))
            nodes.append(yard)
    if not nodes:
        raise UserError("no online node to calibrate")
    reps = max(1, a.repeat or (1 if builtin else 2))  # the built-in runs are long: one run per level
    if ctx.dry:
        secs = float(a.bench_seconds or BENCH_SECONDS) if builtin else 0.0
        for n in nodes:
            fixed = None if builtin else max(1, cstudy.tag(benches[0][0]).processors)
            free = calibration_free(n)
            gr = calibration_grid(free, fixed)
            txt = " ".join(f"{p}x{k}" for p, k in gr) or "nothing (no free core)"
            idle = foreign_busy(n) <= study.settings.calibration_idle_max
            msg = (
                f"{n.name}: {'idle' if idle else f'BUSY ({foreign_busy(n):.1f} cores of others): ignored'}, "
                f"{free} free core(s) (utilisation 1.0); runs (ranks x copies): {txt} (x{reps})"
            )
            if builtin:
                msg += f"; at least {len(gr) * reps * secs / 60:.0f} min"
            ui.info(msg)
        if builtin:
            shutil.rmtree(cstudy.root, ignore_errors=True)
        return 0
    ui.title("Calibration")
    if eng.containers is not None:  # the benchmark runs in the node's container: make it ready first
        for n in nodes:
            err = eng.prepare_node_now(n)
            if err:
                raise UserError(f"node {n.name} cannot run the benchmark: {err}")
    walls: dict[str, dict[str, float]] = {}  # node -> bench -> alone wall
    rat: dict[str, dict[tuple[int, int], list[float]]] = {}  # node -> (ranks, copies) -> wall / alone wall
    others: dict[str, list[float]] = {}  # node -> busy cores of other people seen before each run
    skipped: list[str] = []
    bad_nodes: list[str] = []  # nodes on which a calibration case failed: left out, the others go on
    base = study.root / "parametricSuite" / "calibration"
    shutil.rmtree(base, ignore_errors=True)
    errors: list[BaseException] = []
    lock = threading.Lock()

    def capacity(n: NodeRT) -> int:
        """@brief Cores the measurement may fill: all cores (utilisation factor 1.0) minus everything busy now."""
        eng._probe_one(n)
        if not n.online or n.stopped:
            return 0
        return calibration_free(n) if study.settings.load_guard else int(n.cores or n.phys)

    def measure(n: NodeRT) -> None:
        """@brief The whole grid of one node (nodes are measured at the same time: they do not disturb each other)."""
        eng._probe_one(n)
        if (
            study.settings.load_guard and n.online and foreign_busy(n) > idle_max
        ):  # the node must be free before anything is measured on it
            ui.warn(
                f"{n.name} is busy with other people's work ({foreign_busy(n):.1f} cores in use, more than "
                f"{idle_max:g}): ignored, calibrate it when it is idle"
            )
            return
        for tn, cn in benches:
            tag = cstudy.tag(tn)
            if builtin:
                params = dict.fromkeys(tag.param_names, "1")
            else:
                params = dict(zip(tag.param_names, universe[(tn, cn)]))
            cap = capacity(n)  # a shared machine must not be pushed over by a measurement
            if cap < max(1, 1 if builtin else tag.processors):
                with lock:
                    skipped.append(
                        f"{n.name}: only {max(cap, 0)} free core(s), the case needs {tag.processors}"
                    )
                return
            fixed = None if builtin else max(1, tag.processors)
            grid = [(fixed or 1, 1)] if (yard is not None and n is yard) else calibration_grid(cap, fixed)
            got: dict[tuple[int, int], float] = {}
            for p, k in grid:
                for rep in range(reps):
                    eng._probe_one(n)  # nothing of ours runs now: everything busy is somebody else's
                    with lock:
                        others.setdefault(n.name, []).append(n.busy)
                    batch: list[ActiveJob] = []
                    for i in range(k):
                        j = Job(tn, f"__cal_{n.name}_{p}x{k}_{rep}_{i}", p, 0, params)
                        act = eng.launch(j, n, archive_to=base / n.name / j.case)
                        if act:
                            batch.append(act)
                    if not _wait(eng, n.name, batch):
                        raise UserError("calibration interrupted or timed out")
                    why = [f"{b.case}: {eng.fail_info[b.case]}" for b in batch if b.case in eng.fail_info]
                    if why:
                        with lock:
                            bad_nodes.append(
                                f"{n.name}: calibration case {tn}/{cn} failed ({p} ranks x {k} copies): {why[0][:300]}"
                            )
                        return
                    ws = _walls(eng, [b.case for b in batch])
                    if len(batch) < k or not all(w > 0 for w in ws):
                        raise UserError(
                            f"calibration run failed on {n.name} ({p} ranks x {k} copies)",
                            "see parametricSuite/calibration for the logs",
                        )
                    got.setdefault((p, k), []).extend(ws)  # type: ignore[arg-type]
            mean = {c: sum(v) / len(v) for c, v in got.items()}  # type: ignore[attr-defined]
            alone = mean[(fixed or 1, 1)]
            with lock:
                walls.setdefault(n.name, {})[cn] = alone
                for c, w in mean.items():
                    rat.setdefault(n.name, {}).setdefault(c, []).append(w / alone)

    def guarded(n: NodeRT) -> None:
        try:
            measure(n)
        except BaseException as exc:  # reported by the main thread
            errors.append(exc)

    try:
        if len(nodes) > 1:
            ui.info(f"measuring {len(nodes)} nodes at the same time")
        threads = [threading.Thread(target=guarded, args=(n,), name=f"cal-{n.name}") for n in nodes]
        for th in threads:
            th.start()
        for th in threads:
            th.join()
        if errors:
            raise errors[0]
    finally:
        shutil.rmtree(base, ignore_errors=True)
        if builtin:
            shutil.rmtree(cstudy.root, ignore_errors=True)
        if eng.containers is not None:
            eng.containers.teardown()
    if not walls:
        for msg in [*bad_nodes, *skipped]:
            ui.warn(f"not measured - {msg}")
        raise UserError(
            "no node could be measured",
            "see the warnings above: a node that failed the case (missing tool, wrong envScript) or is busy "
            "(calibrationIdleMax in paramDict raises the limit)",
        )
    alone = {n: sum(math.log(w) for w in d.values()) / len(d) for n, d in walls.items() if d}
    gm = {n: math.exp(v) for n, v in alone.items()}
    fastest = min(gm.values())
    if yard is not None:  # new nodes are measured against the yardstick node, whose speed is known
        ref = (ctx.model.speed(yard.name)) * gm[yard.name]
        speeds = {n: (ref / w, w) for n, w in gm.items() if n != yard.name}
    else:
        speeds = {n: (fastest / w, w) for n, w in gm.items()}
    for msg in bad_nodes:
        ui.warn(f"not measured - {msg}")
    for msg in skipped:
        ui.warn(f"not measured - {msg}")
    if not walls:
        raise UserError(
            "no node could be measured",
            "every node is busy with other people's work (or has too few free cores); try again when they are idle",
        )
    cont: dict[str, list[tuple[int, float]]] = {}
    spd: dict[str, list[tuple[int, float]]] = {}
    for n, d in rat.items():
        if yard and n == yard.name:
            continue
        # x axis: busy cores in total = other people's (seen before the first run) + ranks x copies
        off = round(min(others.get(n, [0.0])))
        by_x: dict[int, list[float]] = {}
        for (p, k), vals in d.items():
            by_x.setdefault(p * k + off, []).append(math.exp(sum(math.log(v) for v in vals) / len(vals)))
        cont[n] = sorted(
            (x, max(1.0, math.exp(sum(math.log(v) for v in vs) / len(vs)))) for x, vs in by_x.items()
        )  # noise can make a loaded run look faster: the scheduler never believes in a speed-up from load
        if builtin:  # one run of p ranks against one rank: the speedup the scheduler may count on
            spd[n] = sorted(
                (p, min(float(p), p / max(1e-9, math.exp(sum(math.log(v) for v in vals) / len(vals)))))
                for (p, k), vals in d.items()
                if k == 1
            )
    for n, seen in others.items():
        if max(seen) >= 0.5:
            ui.warn(
                f"{n}: {min(seen):.1f}-{max(seen):.1f} cores were busy with other people's work while measuring. "
                "The speed includes that load and the slowdown below it is unknown (taken as 1.0): "
                "repeat on an idle node for a clean default model"
            )
    target = ctx.model.store_calibration(
        speeds,
        cont,
        BENCH_NAME if builtin else ",".join(f"{t}/{c}" for t, c in benches),
        default=bool(a.default),
        speedup=spd if builtin else None,
    )
    rows = [
        [n, f"{s:.3f}", fmt_duration(w)] for n, (s, w) in sorted(speeds.items(), key=lambda kv: -kv[1][0])
    ]
    ui.table("Node speed (1.0 = fastest)", ["node", "speed", "case alone"], rows, right=["speed"])
    crow = [[n, k, f"{s:.2f}"] for n, pts in cont.items() for k, s in pts]
    if crow:
        ui.table(
            "Slowdown against busy cores",
            ["node", "busy cores", "slowdown"],
            crow,
            right=["busy cores", "slowdown"],
        )
    srow = [[n, p, f"{v:.2f}", f"{v / p:.0%}"] for n, pts in spd.items() for p, v in pts]
    if srow:
        ui.table(
            "Speedup of one run with several ranks",
            ["node", "ranks", "speedup", "efficiency"],
            srow,
            right=["ranks", "speedup", "efficiency"],
        )
    ui.ok(f"stored in {target}")
    ctx.log_history(
        [
            f"calibrated with {BENCH_NAME if builtin else ' '.join(f'{t}/{c}' for t, c in benches)}; stored in {target}"
        ]
    )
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
                m.tag_ranks.get(tag, "-"),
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
        ["tag", "ranks", "samples", "median", "min", "max", "spread", "method"],
        trows,
        right=["ranks", "samples", "spread"],
    )
    crows, srows = [], []
    for n in sorted(nodes):
        crows += [[n, x, f"{v:.2f}"] for x, v in m._contention_table(n)]
        sp = m._table("speedup.csv", n, "ranks", "speedup")
        srows += [[n, r, f"{v:.2f}", f"{v / r:.0%}"] for r, v in sp]
    if crows:
        ui.table(
            "Slowdown against busy cores (calibration)",
            ["node", "busy cores", "slowdown"],
            crows,
            right=["busy cores", "slowdown"],
        )
    if srows:
        ui.table(
            "Speedup of a run with several ranks (calibration)",
            ["node", "ranks", "speedup", "efficiency"],
            srows,
            right=["ranks", "speedup", "efficiency"],
        )
    trs = [[t, r, f"{v:.2f}", f"{v / r:.0%}"] for t, pts in sorted(m.tag_scaling.items()) for r, v in pts]
    if trs:
        ui.table(
            "Speedup measured for a tag (core screening)",
            ["tag", "ranks", "speedup", "efficiency"],
            trs,
            right=["ranks", "speedup", "efficiency"],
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
            e = m.estimate(t.name, dict(zip(names, v)), None, ranks=t.processors)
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
    if not ui.confirm_destructive("forget the learned timings?", ctx.yes):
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
    ctx.log_history([f"forgot timings: {what} ({scope})"])
    return 0


# ----------------------------------------------------------------------
# core screening
# ----------------------------------------------------------------------
def analyse_screening(
    times: list[tuple[int, float]], eff_min: float, tolerance: float = 1.05
) -> dict[str, object]:
    """@brief Speedup, efficiency and the recommended rank count of a core-scaling study.

    @param times ``(ranks, seconds)`` in coreList order; the first entry is the serial baseline.
    @param eff_min Minimum parallel efficiency counted as good.
    @param tolerance A rank count within this factor of the fastest time counts as just as fast.
    @return rows ``(ranks, seconds, speedup, efficiency, good)``, ``highest_acceptable``, ``fastest``,
            ``recommended`` (the fewest ranks that are within ``tolerance`` of the fastest time).
    """
    t1 = times[0][1]
    rows = []
    acceptable = times[0][0]
    for p, t in times:
        sp = t1 / t if t > 0 else 0.0
        eff = sp / p
        good = eff >= eff_min
        if good:
            acceptable = p
        rows.append((p, t, sp, eff, good))
    fastest_p, fastest_t = min(times, key=lambda x: x[1])
    recommended = next(p for p, t in times if t <= fastest_t * tolerance)
    return {
        "rows": rows,
        "highest_acceptable": acceptable,
        "fastest": fastest_p,
        "recommended": recommended,
    }


def cmd_core_screening(ctx: Ctx) -> int:
    """@brief ``coreScreening true`` / ``--core-screening``: time the case for every rank count of ``coreList``.

    The base case of each selected tag runs alone on one node (``--node N``, default the first node) with 1, 2, 4 ...
    ranks, one after the other; the serial run is the baseline of speedup and efficiency.  The result is printed
    and written to ``coreScalingLogs/``; nothing is stored in the case tables.

    @param ctx Command context.
    @return Exit code.
    """
    study, ui, a = ctx.study, ctx.ui, ctx.args
    preflight(ctx)
    st = study.settings
    cores = st.core_list
    eng = Engine(study, ui, ctx.model)
    eng.connect()
    wanted = list(a.node or [])
    online = [n for n in eng.rt.values() if n.online and not n.stopped]
    node = next((n for n in online if not wanted or n.name == wanted[0]), None)
    if node is None:
        raise UserError(
            "no online node for the core screening", "parametricStudy -k shows why; --node N picks one"
        )
    too_big = [c for c in cores if c > node.safe_ranks]
    if too_big:
        raise UserError(
            f"coreList has {too_big} but node {node.name} allows {node.safe_ranks} ranks",
            "shorten coreList or choose a bigger node with --node",
        )
    tags = list(study.tags)
    if ctx.dry:
        for t in tags:
            ui.info(
                f"{t.name}: base case on {node.name} with {' '.join(map(str, cores))} rank(s), one after the other"
            )
        return 0
    if node.busy > 0.3 * node.phys:
        ui.warn(
            f"{node.name} is busy ({node.busy:.1f} of {node.phys} cores): somebody else's load disturbs the timing"
        )
    err = eng.prepare_node_now(node)
    if err:
        raise UserError(f"node {node.name} cannot run cases: {err}")
    out_dir = study.root / "coreScalingLogs"
    out_dir.mkdir(exist_ok=True)
    base = study.root / "parametricSuite" / "screening"
    shutil.rmtree(base, ignore_errors=True)
    rc = 0
    try:
        for t in tags:
            ui.title(f"Core scaling: {t.name} on {node.name}")
            times: list[tuple[int, float]] = []
            for c in cores:
                ui.info(f"[TEST] {c} core(s)")
                j = Job(t.name, f"__cs_{t.name}_{c}", c, 0, {})
                done_before = eng.summary.done
                act = eng.launch(j, node, archive_to=base / f"{t.name}_{c}")
                if act is None or not _wait(eng, node.name, [act]):
                    raise UserError(f"the run with {c} core(s) could not be started or was interrupted")
                w = eng.walls.get(j.case, 0.0)
                if w <= 0 or eng.summary.done == done_before:
                    raise UserError(
                        f"the run with {c} core(s) failed",
                        f"see {base}/{t.name}_{c}/log.Allrun.full; fix the case first",
                    )
                times.append((c, w))
                shutil.rmtree(base / f"{t.name}_{c}", ignore_errors=True)
            res = analyse_screening(times, st.core_eff_min)
            rows = [
                [p, f"{s:.0f}", f"{sp:.2f}", f"{ef:.2f}", "yes" if g else "no"]
                for p, s, sp, ef, g in res["rows"]  # type: ignore[attr-defined]
            ]
            ui.table(
                "Core scaling summary",
                ["cores", "time (s)", "speedup", "efficiency", "good"],
                rows,
                right=["cores", "time (s)", "speedup", "efficiency"],
            )
            ui.kv(
                [
                    ("efficiency threshold", f"{st.core_eff_min:g}"),
                    ("highest acceptable core", res["highest_acceptable"]),
                    ("fastest runtime core", res["fastest"]),
                    ("recommended production core", res["recommended"]),
                ]
            )
            ui.ok(f"{t.name}: recommended production core: {res['recommended']}")
            suffix = f"_{t.name}" if study.tagged else ""
            (out_dir / f"coreScaling{suffix}.dat").write_text("".join(f"{p} {s:.0f}\n" for p, s in times))
            (out_dir / f"coreScaling{suffix}.csv").write_text(
                "cores,seconds,speedup,efficiency\n"
                + "".join(f"{p},{s:.1f},{sp:.3f},{ef:.3f}\n" for p, s, sp, ef, _ in res["rows"])  # type: ignore[attr-defined]
            )
    finally:
        shutil.rmtree(base, ignore_errors=True)
        if eng.containers is not None:
            eng.containers.teardown()
    ctx.log_history(["core screening with " + " ".join(map(str, cores)) + " rank(s)"])
    return rc
