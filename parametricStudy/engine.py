"""@file engine.py
@brief The run engine: connects to the nodes, schedules, launches, watches, collects.

One :class:`Engine` object runs one batch of cases.  All decisions (which case,
which node) come from :mod:`parametricStudy.scheduler`; all node access goes through
:mod:`parametricStudy.transport`; all learning goes into :mod:`parametricStudy.model`.

Foreign load
------------
Every probe of a node reports how many cores are busy.  What is not explained by
our own running ranks is *foreign* load (the owner of the node started something).
When the node is then over its capacity the engine warns once per episode and
**does nothing to the running cases**; the load is simply part of the next
decision (no new case goes there until it has room, and the estimates for it
include the slow-down).
"""

from __future__ import annotations

import fnmatch
import json
import math
import os
import re
import shutil
import signal
import threading
import time
from collections.abc import Callable
from concurrent.futures import ThreadPoolExecutor
from contextlib import suppress
from dataclasses import dataclass, field
from pathlib import Path

from . import foamdict, guard
from .config import NodeSpec, Study, TagSpec, physical_cores_local
from .containers import ContainerManager
from .context import UserError
from .model import Model, Obs, params_string
from .scheduler import Job, NodeView, choose, pick_policy
from .store import Store
from .transport import EXCLUDES, NODE_DIR, Transport, TransportError, make_transport
from .ui import UI
from .util import atomic_write, file_lock, fmt_duration, natural_key

#: Names that never belong into a case workspace.
STUDY_ONLY = {"parametricSuite", "paramTimings", "tags", "parametricHistory.txt", "system/nodes.conf"}
UNREACHABLE_GRACE = float(
    os.environ.get("PARAMETRICSTUDY_UNREACHABLE_GRACE", "600")
)  # seconds a node may stay silent before its jobs are given up
PREP_ETA = 120.0  # a node that prepares its container looks busy for this long (re-evaluated every tick)


class EngineError(UserError):
    """@brief A run cannot continue; the message tells the user what to do."""


@dataclass
class ActiveJob:
    """@brief A case that is running (or being started) on a node."""

    tag: str
    case: str
    node: str
    job_dir: str
    ranks: int
    params: dict[str, str]
    launched: float
    est: float = 0.0
    state: str = "STARTING"
    silent_since: float | None = None
    lost_seen: int = 0
    archive_to: Path | None = None  # calibration runs are archived elsewhere
    est_now: float = (
        0.0  # the estimate after the latest model correction (``est`` stays what was said at launch)
    )
    boot: str = ""  # boot id of the node when the job started: another one means the node rebooted and the job is dead
    adopted: bool = False  # taken over from an earlier run (master power cut): a lost one is queued again
    busy_sum: float = 0.0  # busy cores of the node seen by the probes while this case ran
    busy_n: int = 0

    @property
    def busy_mean(self) -> float:
        """@brief Mean busy cores of the node (ours and other people's) while the case ran."""
        return self.busy_sum / self.busy_n if self.busy_n else 0.0

    @property
    def key(self) -> str:
        """@brief Unique key ``tag/case``."""
        return f"{self.tag}/{self.case}"


class DiskFull(EngineError):
    """@brief The master's disk cannot take the results of a finished job."""


@dataclass
class NodeRT:
    """@brief Run-time state of one node."""

    spec: NodeSpec
    tp: Transport
    online: bool = False
    phys: int = 0
    logical: int = 0
    safe_ranks: int = 0
    busy: float = 0.0
    memfree_kb: int = 0
    diskfree_kb: int = 0
    stopped: bool = False
    active: dict[str, ActiveJob] = field(default_factory=dict)
    fail_since: float | None = None
    last_probe: float = 0.0
    window: guard.LoadWindow = field(default_factory=guard.LoadWindow)
    last_good: float = 0.0  # time of the last valid load reading
    bad_readings: int = 0
    cores: int = 0  # usable physical cores (probe, limited by the nodes list)
    state: str = guard.UNKNOWN
    state_reason: str = ""
    free_now: int = 0
    last_launch: float = 0.0
    over_warned: bool = False
    peak_foreign: float = 0.0
    episodes: int = 0
    error: str = ""
    blocked: str = ""
    unusable: str = ""  # answers, but no disk / folder for a case (state UNUSABLE, not OFFLINE)
    boot_id: str = ""  # boot id the node reported last
    prep: str = ""  # container runtime: "", "building", "ready", "failed"
    prep_since: float = 0.0

    @property
    def name(self) -> str:
        """@brief Node name."""
        return self.spec.name

    def our_ranks(self) -> int:
        """@brief Ranks of the cases we run here."""
        return sum(a.ranks for a in self.active.values())

    def foreign(self) -> float:
        """@brief Other people's busy cores: smoothed over the last readings (the latest one when there are none)."""
        w = getattr(self, "window", None)
        if w is not None and w.n:
            return w.effective()
        return max(0.0, self.busy - self.our_ranks())


@dataclass
class Summary:
    """@brief Result of a run."""

    done: int = 0
    failed: int = 0
    terminated: int = 0
    skipped: int = 0
    seconds: float = 0.0
    predicted: float = 0.0
    policy: str = ""
    interrupted: bool = False
    detached: bool = False  # SIGHUP: the jobs were left running on their nodes
    disk_full: bool = False
    warnings: list[str] = field(default_factory=list)
    errors_pct: list[float] = field(default_factory=list)

    @property
    def ok(self) -> bool:
        """@brief ``True`` when every case finished DONE and no interrupt happened."""
        return not (
            self.failed
            or self.terminated
            or self.skipped
            or self.interrupted
            or self.detached
            or self.disk_full
        )


def cells_of(case_dir: Path) -> str:
    """@brief Number of cells from the header note of ``constant/polyMesh/owner``.

    @param case_dir Case folder.
    @return The number as text, or an empty string.
    """
    for name in ("owner", "owner.gz"):
        f = case_dir / "constant" / "polyMesh" / name
        if not f.is_file():
            continue
        try:
            if name.endswith(".gz"):
                import gzip

                with gzip.open(f, "rt", errors="replace") as gz:
                    head = gz.read(4000)
            else:
                head = f.read_text(errors="replace")[:4000]
        except OSError:
            continue
        m = re.search(r"nCells:\s*(\d+)", head)
        if m:
            return m.group(1)
    return ""


def copy_base(src: Path, dst: Path, is_study_root: bool) -> None:
    """@brief Copy a tag base to a workspace without generated folders.

    @param src Tag folder.
    @param dst New workspace (must not exist).
    @param is_study_root ``True`` for an untagged study (its root also holds study files).
    """
    patterns = [e.rstrip("/") for e in EXCLUDES] + [r"\[backup*"]
    patterns = [p.replace("[[]", "[").replace("[]]", "]") for p in patterns]

    def ignore(folder: str, names: list[str]) -> set[str]:
        skip: set[str] = set()
        for n in names:
            if (
                any(
                    fnmatch.fnmatch(n, p)
                    for p in (
                        "processor*",
                        "dynamicCode",
                        "log.*",
                        "parametric*",
                        "paramDatabase",
                        "coreScalingLogs",
                    )
                )
                or n.startswith("[backup")
                or (is_study_root and Path(folder) == src and n in STUDY_ONLY)
            ):
                skip.add(n)
        return skip

    del patterns
    shutil.copytree(src, dst, ignore=ignore, symlinks=True)


class Engine:
    """@brief Runs a batch of cases on the study's nodes."""

    def __init__(
        self,
        study: Study,
        ui: UI,
        model: Model,
        clock: Callable[[], float] = time.time,
        sleep: Callable[[float], None] = time.sleep,
    ):
        """@brief Create the engine.

        @param study Loaded study.
        @param ui Console.
        @param model Timing model (learns from this run).
        @param clock Time source (tests may replace it).
        @param sleep Sleep function (tests may replace it).
        """
        self.study = study
        self.ui = ui
        self.model = model
        self.clock = clock
        self.sleep = sleep
        self.s = study.settings
        self.suite_id = time.strftime("%Y%m%d-%H%M%S") + f"-{os.getpid()}"
        self.rt: dict[str, NodeRT] = {n.name: NodeRT(n, make_transport(n)) for n in study.nodes}
        self.stores = {t.name: Store(study, t) for t in study.tags}
        self.interrupted = False
        self._detach = (
            False  # SIGHUP (terminal closed): leave the jobs running, exit, let a later run take them over
        )
        self._requeues: dict[str, int] = {}
        self._hard_stop = False
        self.summary = Summary()
        self.walls: dict[str, float] = {}
        self.fail_info: dict[
            str, str
        ] = {}  # case -> why it did not finish (with the end of its log): for calibration
        self._sig_old: dict[int, object] = {}
        self._wait_reported: set[str] = set()
        self._allow_new = True  # may the scheduler pick a node whose container is not prepared yet?
        self._pending_ref: list[Job] = []
        self._load_logged: dict[str, float] = {}
        self._plan_sig: tuple[object, ...] = ()
        self._registry_damaged = False
        self._collect_lock = threading.RLock()  # calibration measures several nodes at once
        self._reserved: dict[str, str] = {}  # case -> node that is preparing its container for it
        self._lock = threading.Lock()
        self.suite_dir = study.root / "parametricSuite"
        self.containers = ContainerManager(self) if self.s.runtime == "container" else None

    # ------------------------------------------------------------------
    # nodes
    # ------------------------------------------------------------------
    def connect(self, names: set[str] | None = None) -> None:
        """@brief Probe the nodes (in parallel) and fix their capacity.

        @param names Only these nodes (default: all).
        """
        targets = [n for n in self.rt.values() if names is None or n.name in names]
        with ThreadPoolExecutor(max_workers=max(1, len(targets))) as ex:
            list(ex.map(self._probe_one, targets))
        for n in targets:
            self._apply_stop_files(n)

    def _probe_one(self, n: NodeRT) -> None:
        """@brief Probe one node and update its state."""
        jobs = [a.job_dir for a in n.active.values()]
        now = self.clock()
        try:
            n.tp.resolve()
            facts, lines = n.tp.probe(jobs)
        except TransportError as exc:
            n.error = str(exc)
            if n.fail_since is None:
                n.fail_since = now
            if n.online:
                self.ui.warn(
                    f"node {n.name}: no answer ({n.error[:120]}); running cases there are kept and checked again"
                )
            n.online = False
            return
        was_off = not n.online and n.last_probe > 0
        n.error = ""
        n.unusable = ""
        n.fail_since = None
        n.online = True
        n.last_probe = now
        n.phys = max(1, int(facts.get("phys", "1") or 1))
        n.logical = int(facts.get("logical", str(n.phys)) or n.phys)
        if was_off:
            n.window.clear()  # the old readings are not true any more
        try:
            reading = float(facts.get("busy", "-1"))
        except ValueError:
            reading = -1.0
        if reading < 0 or reading > 4 * max(
            n.logical, n.phys
        ):  # the probe reports -1 when it could not measure
            n.bad_readings += 1
            if n.bad_readings == 3:
                self.ui.warn(
                    f"node {n.name}: the load readings are invalid ({facts.get('busy', 'none')}); "
                    "no new case goes there until they are valid again"
                )
        else:
            n.bad_readings = 0
            n.busy = reading
            n.last_good = now
            n.window.add(now, reading, n.our_ranks())
            for aj in n.active.values():  # what the case ran next to: the model divides this out again
                aj.busy_sum += reading
                aj.busy_n += 1
        n.boot_id = facts.get("boot", "") or n.boot_id
        n.memfree_kb = int(facts.get("memfreekb", "0") or 0)
        n.diskfree_kb = int(facts.get("diskfreekb", "0") or 0)
        cores = n.phys if n.spec.cores == "auto" else int(n.spec.cores)
        n.cores = min(cores, n.phys) if cores > 0 else n.phys
        n.safe_ranks = max(1, math.floor(cores * self.s.utilization))
        if facts.get("writable") == "0":
            n.online = False  # takes no case (the state shows UNUSABLE, not OFFLINE: the node does answer)
            n.unusable = f"temp folder {n.spec.temp_root} is not writable"
        elif n.diskfree_kb and n.diskfree_kb < self.s.min_free_disk_gb * 1048576:
            n.online = False
            n.unusable = (
                f"only {n.diskfree_kb / 1048576:.1f} GB free in {n.spec.temp_root} "
                f"(minFreeDiskGB {self.s.min_free_disk_gb:g})"
            )
        if n.blocked:
            n.online = False
            n.error = n.blocked
        if was_off and n.online:
            self.ui.info(f"node {n.name}: reachable again")
        n.job_lines = lines  # type: ignore[attr-defined]

    def _apply_stop_files(self, n: NodeRT) -> None:
        """@brief Read ``parametricSuite/stopped.nodes`` (written by ``--stop-node``)."""
        f = self.suite_dir / "stopped.nodes"
        names = set(f.read_text().split()) if f.is_file() else set()
        if n.name in names and not n.stopped:
            self.ui.warn(f"node {n.name} taken away (--stop-node): no new case goes there")
        if n.name not in names and n.stopped:
            self.ui.info(f"node {n.name} given back")
        n.stopped = n.name in names

    def _note_state(self, n: NodeRT, now: float) -> None:
        """@brief Assess a node after a probe and say so when it changes into or out of a state that stops new cases.

        BUSY is announced by :meth:`check_foreign_load` (with who loaded it); here are the data problems: readings that
        became stale or invalid, and the way back.

        @param n Node after a probe.
        @param now Time now.
        """
        before = n.state
        self.assess(n, now)
        if n.state == before:
            return
        if n.state in (guard.STALE, guard.UNKNOWN) and n.online:
            self.ui.warn(
                f"node {n.name}: {n.state_reason}; no new case goes there until the load is known again"
            )
        elif before in (guard.STALE, guard.UNKNOWN) and n.state not in (guard.STALE, guard.UNKNOWN):
            self.ui.info(f"node {n.name}: load readings are valid again ({n.state})")

    def _log_load(self, n: NodeRT, now: float) -> None:
        """@brief Append the load of a node to ``parametricSuite/load.csv`` (at most every 30 s per node).

        The probes run all the time (every ``pollInterval`` while the node has our cases, else every
        ``nodeLoadInterval``); this keeps a record of what they saw: busy cores, ours, and other people's.

        @param n Node state after a probe.
        @param now Clock time.
        """
        if not n.online or now - self._load_logged.get(n.name, -1e9) < 30:
            return
        self._load_logged[n.name] = now
        f = self.suite_dir / "load.csv"
        try:
            self.suite_dir.mkdir(parents=True, exist_ok=True)
            new = not f.is_file()
            with f.open("a", encoding="utf-8") as fh:
                if new:
                    fh.write("time,node,state,busy,ours,foreign,free,running_cases\n")
                fh.write(
                    f"{int(now)},{n.name},{n.state},{n.busy:.2f},{n.our_ranks()},{n.foreign():.2f},"
                    f"{n.free_now},{len(n.active)}\n"
                )
        except OSError:
            pass  # a full disk must not stop a run

    def check_foreign_load(self, n: NodeRT) -> str | None:
        """@brief Warn (once per episode) when somebody else overloads a node where OUR cases are running.

        Nothing is stopped or moved: this only reports.  A node without a running case of ours is not reported (the
        scheduler still keeps new cases away from it, and ``load.csv`` has the readings).  The load must be over the
        limit in the last three readings in a row, so one short burst is not an episode.  The condition re-arms when
        the load falls below 90 % of the limit.

        @param n Node state after a probe.
        @return The warning text when one was printed.
        """
        if not n.online or n.phys <= 0:
            return None
        limit = float(n.safe_ranks)
        if not n.active:  # no case of ours here: nothing to warn about
            n.over_warned = False
            return None
        n.peak_foreign = max(n.peak_foreign, n.foreign())
        steady = (
            n.window.sustained(3) + n.our_ranks()
        )  # the least of the last readings: a burst does not count
        over = steady > limit + 0.5
        total = n.foreign() + n.our_ranks()
        if over and not n.over_warned and n.window.sustained(3) >= 1.0:
            n.over_warned = True
            msg = (
                f"node {n.name} exceeded its capacity: {steady:.1f} cores busy for at least the last 3 readings "
                f"(limit {limit:.0f} of {n.phys}); ours {n.our_ranks()}, others {n.window.sustained(3):.1f} - "
                f"somebody else started work there. Running cases are left alone; no new case goes to {n.name} "
                "until it has room"
            )
            self.ui.warn(msg)
            n.episodes += 1
            return msg
        if n.over_warned and total < 0.9 * limit:
            n.over_warned = False
            self.ui.info(f"node {n.name}: load is back under its limit ({n.busy:.1f} busy)")
        return None

    def stale_after(self) -> float:
        """@brief Age after which a load reading is no longer trusted (a few probe intervals, at least 20 s)."""
        return max(20.0, 4.0 * max(self.s.poll_interval, float(self.s.load_interval)))

    def assess(self, n: NodeRT, now: float) -> guard.Assessment:
        """@brief State of a node for the scheduler (see :mod:`parametricStudy.guard`); remembered for the hysteresis.

        @param n Node.
        @param now Time now.
        @return The assessment.
        """
        a = guard.assess(
            online=n.online,
            blocked=n.blocked,
            stopped=n.stopped,
            preparing=n.prep == "building",
            error=n.error,
            unusable=n.unusable,
            last_good=n.last_good
            or (n.last_probe if n.last_probe and not n.window.n and not n.bad_readings else 0.0),
            now=now,
            stale_after=self.stale_after(),
            cores=n.cores or n.phys,
            safe_ranks=n.safe_ranks,
            ours=n.our_ranks(),
            foreign=n.foreign(),
            margin=self.s.load_margin,
            guard_on=self.s.load_guard,
            previous=n.state,
        )
        n.state, n.state_reason, n.free_now = a.state, a.reason, a.free
        return a

    def node_view(self, n: NodeRT, now: float) -> NodeView:
        """@brief Scheduler view of a node: its state decides whether it takes a case, and how many ranks."""
        running = [(self._pred_end(a, now), a.ranks) for a in n.active.values()]
        a = self.assess(n, now)
        free: int | None = None
        if self.s.load_guard and n.last_probe:
            free = a.free
        if n.prep == "building":
            # being prepared (container start, maybe a compile): looks full until it is ready
            running = [*running, (now + PREP_ETA, n.safe_ranks)]
        online = n.online and a.state not in (guard.STALE, guard.UNKNOWN, guard.BLOCKED)
        if self.containers is not None and n.prep == "" and not self._allow_new:
            online = False  # the prepared nodes can take everything that waits: do not compile another one
        return NodeView(n.name, n.safe_ranks, running, free, online, n.stopped)

    def _pred_end(self, a: ActiveJob, now: float) -> float:
        """@brief Predicted end of a running case (never in the past)."""
        est = a.est_now or a.est or 60.0
        end = a.launched + est
        if end <= now:
            end = now + max(30.0, 0.2 * est)
        return end

    # ------------------------------------------------------------------
    # jobs
    # ------------------------------------------------------------------
    def build_jobs(self, selection: dict[str, list[str]]) -> list[Job]:
        """@brief Make scheduler jobs from case names.

        @param selection Tag name to the case names to run (queue order).
        @return Jobs with estimates filled in.
        """
        jobs: list[Job] = []
        order = 0
        for tag in self.study.tags:
            names = selection.get(tag.name, [])
            if not names:
                continue
            matrix = dict(self.stores[tag.name].matrix())
            for c in names:
                vals = matrix.get(c)
                if vals is None:
                    continue
                params = dict(zip(tag.param_names, vals))
                j = Job(tag.name, c, tag.processors, order, params)
                e = self.model.estimate(tag.name, params, None, ranks=j.ranks)
                j.base, j.known = e.seconds, e.confidence > 0 and e.seconds > 0
                jobs.append(j)
                order += 1
        return jobs

    def duration_fn(self, jobs: list[Job]) -> Callable[[Job, str, int], float]:
        """@brief Build the duration function for the scheduler: the same model the estimates use.

        ``reference time (at the ranks of the case) * node factor (speed and feedback bias) * contention``, where
        the contention follows the busy cores the case would see: other people's (as probed now) and our own ranks
        on the node including this case.

        @param jobs Jobs whose known estimates give the stand-in for the unknown ones.
        @return ``dur(job, node, our_ranks_there_after_start)`` in seconds.
        """
        known = [j.base for j in jobs if j.known]
        fallback = (sum(known) / len(known)) if known else 1.0

        def dur(job: Job, node: str, ours_after: int) -> float:
            n = self.rt.get(node)
            base = job.base if job.known else fallback
            foreign = n.foreign() if n else 0.0
            cores = (n.cores or n.phys) if n else 0
            sl = self.model.contention(node, foreign + max(ours_after, job.ranks), job.ranks, cores)
            return max(1e-6, base * self.model.node_factor(node) * sl)

        return dur

    def allowed_nodes(self) -> Callable[[Job], list[str]]:
        """@brief Tag affinity function."""
        return lambda j: self.study.tag_nodes.get(j.tag, list(self.rt))

    def confidence(self, jobs: list[Job]) -> float:
        """@brief Mean confidence of the estimates of a queue."""
        vals = []
        for j in jobs:
            e = self.model.estimate(j.tag, j.params, None, ranks=j.ranks)
            vals.append(e.confidence)
        return sum(vals) / len(vals) if vals else 0.0

    # ------------------------------------------------------------------
    # workspace and launch
    # ------------------------------------------------------------------
    @staticmethod
    def _seed_from_previous(dest: Path, seed: Path, case: str) -> None:
        """@brief ``continueFromPrevious``: hand the last written time of the previous case to the node.

        The fields are NOT copied into ``0`` here: a written field holds only evaluated numbers, so the boundary
        conditions of the new step (``$enableEHD``, ``#calc``, ``#include "../calculationScript"``) would be lost
        and the case would repeat the step before.  The last time goes to ``.chain/prev`` together with
        ``chainseed.sh``; the worker runs it on the node before the case script.  It builds ``0`` and ``0.orig``
        from the previous internal fields and the expanded boundary conditions of the base case, and removes
        ``.chain``.  ``uniform/`` (the time information) is dropped, and the mesh of the previous case is kept.

        @param dest The new workspace.
        @param seed Archived folder of the previous case.
        @param case Case name (for messages).
        @throws EngineError when the previous case has no written time.
        """
        times = []
        for d in seed.iterdir() if seed.is_dir() else []:
            try:
                if d.is_dir() and float(d.name) > 0:
                    times.append((float(d.name), d))
            except ValueError:
                continue
        if not times:
            raise EngineError(
                f"{case}: the previous result {seed.name} has no written time to continue from "
                "(a decomposed case needs reconstructPar in its script)"
            )
        latest = max(times)[1]
        chain = dest / ".chain"
        shutil.rmtree(chain, ignore_errors=True)
        chain.mkdir(parents=True)
        shutil.copytree(latest, chain / "prev", symlinks=True)
        shutil.rmtree(chain / "prev" / "uniform", ignore_errors=True)
        (chain / "info").write_text(f"{seed.name}, time {latest.name}\n")
        shutil.copy(NODE_DIR / "chainseed.sh", chain / "seed.sh")
        poly = seed / "constant" / "polyMesh"
        if poly.is_dir():
            shutil.rmtree(dest / "constant" / "polyMesh", ignore_errors=True)
            (dest / "constant").mkdir(exist_ok=True)
            shutil.copytree(poly, dest / "constant" / "polyMesh", symlinks=True)

    def chain_seed(self, tag: TagSpec, case: str) -> Path | None:
        """@brief ``continueFromPrevious``: the archived folder of the case before ``case``.

        @param tag The tag.
        @param case The case about to start.
        @return The folder (the previous case; with ``continueFromPrevious first`` always the first case), or ``None``
            for the first case (it starts from the base case).
        @throws EngineError when the previous case is not DONE (the chain cannot go on).
        """
        names = sorted((c for c, _ in self.stores[tag.name].matrix()), key=natural_key)
        i = names.index(case) if case in names else 0
        if i == 0:
            return None
        prev = (
            names[0] if tag.fan else names[i - 1]
        )  # fan-out: every case starts from the parent (the first case)
        state = self.stores[tag.name].status(prev)["state"]
        if state != "DONE":
            raise EngineError(
                f"{case}: the {'parent' if tag.fan else 'previous'} case {prev} is {state}, not DONE: "
                f"{'the cases cannot start' if tag.fan else 'the chain cannot go on'}"
            )
        return tag.study_dir / prev

    def prepare_workspace(
        self,
        tag: TagSpec,
        case: str,
        values: list[str],
        dest: Path,
        ranks: int | None = None,
        seed: Path | None = None,
    ) -> None:
        """@brief Build the case folder to send: base + parameter values.

        @param tag The tag.
        @param case Case name (for messages).
        @param values Parameter values in ``tag.param_names`` order.
        @param dest Folder to create.
        @param ranks Rank count of this case (default: the tag's ``processors``).
        @param seed ``continueFromPrevious``: archived folder of the previous case.
        @throws EngineError when a parameter cannot be applied.
        """
        copy_base(tag.root, dest, tag.root == self.study.root)
        if seed is not None:
            self._seed_from_previous(dest, seed, case)
        calc = dest / "calculationScript"
        for name, value in zip(tag.param_names, values):
            if value == "":  # screening and the like: the base case values stay
                continue
            if name in tag.geo_params:
                geo = dest / tag.mesh_file
                if not foamdict.set_geo_variable(geo, name, value):
                    raise EngineError(f"{case}: no line '{name} = ...;' in {tag.mesh_file}")
            elif not foamdict.set_entry(calc, name, value):
                raise EngineError(f"{case}: no entry '{name}' in calculationScript")
        # the engine's own copy of the tag settings travels with the case (the solver script may read it)
        pd = dest / "system" / "paramDict"
        if pd.is_file():
            foamdict.set_entry(pd, "processors", str(ranks or tag.processors))
        dp = dest / "system" / "decomposeParDict"
        if ranks and dp.is_file():
            foamdict.set_entry(dp, "numberOfSubdomains", str(ranks))

    def job_env(self, tag: TagSpec, case: str, node: NodeRT, ranks: int | None = None) -> dict[str, str]:
        """@brief Content of ``job.env`` for the worker."""
        e: dict[str, str] = {
            "JOB_ID": f"{self.suite_id}-{case}",
            "TAG": tag.name,
            "CASE_NAME": case,
            "PS_OWNER": str(self.study.root),  # lets a later run find this job again without the registry
            "RUNNER": tag.run_script,
            "ENV_SCRIPT": node.spec.env_script,
            "RUNTIME": self.s.runtime,
            "NP": str(ranks or tag.processors),
            "STORE_ALL_TIME": "1" if self.s.store_all_time else "0",
            "OMP_NUM_THREADS": str(self.s._s("ompNumThreads", "1")),
            "MPI_BINDING": str(self.s._s("mpiBinding", "none")),
        }
        if self.containers is not None and node.name in self.containers.info:
            cm = self.containers
            e.update(
                CONTAINER=cm.info[node.name].name,
                CPATH=cm.container_path(node.name, self.job_dir(node, tag.name, case)),
                CENV=cm.env_script,
            )
        return e

    def job_dir(self, node: NodeRT, tag: str, case: str) -> str:
        """@brief Job folder on the node."""
        return f"{node.spec.temp_root}/jobs/{self.suite_id}/{tag}/{case}"

    def launch(self, job: Job, node: NodeRT, archive_to: Path | None = None) -> ActiveJob | None:
        """@brief Prepare, send and start one case.

        On failure the case is marked ``FAILED`` and ``None`` is returned; the
        run goes on with the other cases.

        @param job Scheduler job.
        @param node Target node.
        @param archive_to Archive the result here instead of the tag folder (calibration).
        @return The active job, or ``None``.
        """
        tag = self.study.tag(job.tag)
        store = self.stores[tag.name]
        now = self.clock()
        stage = self.suite_dir / "stage" / self.suite_id / tag.name / job.case
        try:
            shutil.rmtree(stage, ignore_errors=True)
            values = [job.params.get(n, "") for n in tag.param_names]
            seed = self.chain_seed(tag, job.case) if tag.chain and archive_to is None else None
            self.prepare_workspace(tag, job.case, values, stage, ranks=job.ranks, seed=seed)
        except (EngineError, OSError) as exc:
            self._fail_launch(store, job, str(exc), archive_to)
            shutil.rmtree(stage, ignore_errors=True)
            return None
        jd = self.job_dir(node, tag.name, job.case)
        err = ""
        if archive_to is None:
            # write-ahead: the master knows about the job BEFORE anything starts on the node.  A power cut at any
            # later point finds the entry, looks at the node and either takes the job over or queues it again.
            self._register(
                ActiveJob(
                    job.tag,
                    job.case,
                    node.name,
                    jd,
                    job.ranks,
                    dict(job.params),
                    now,
                    0.0,
                    "STARTING",
                    boot=node.boot_id,
                )
            )
            shutil.rmtree(
                self.suite_dir / "pull" / job.tag / job.case, ignore_errors=True
            )  # no stale partial pull
            self._crash_point("registered")
        for attempt in range(1, self.s.launch_retries + 1):
            r = node.tp.prepare_job(stage, jd)
            if r.ok:
                r = node.tp.launch(jd, self.job_env(tag, job.case, node, job.ranks))
            if r.ok:
                err = ""
                break
            err = (
                (r.err or r.out or f"exit {r.rc}").strip().splitlines()[-1][:200]
                if (r.err or r.out)
                else f"exit {r.rc}"
            )
            if attempt < self.s.launch_retries:
                self.ui.warn(
                    f"starting {job.tag}/{job.case} on {node.name} failed (attempt {attempt}): {err}; retrying"
                )
                self.sleep(min(self.s.launch_delay * attempt, 6.0))
        shutil.rmtree(stage, ignore_errors=True)
        if err:
            if archive_to is None:
                self._register(None, remove=f"{job.tag}/{job.case}")
            self._fail_launch(store, job, f"cannot start on {node.name}: {err}", archive_to)
            return None
        self._crash_point("launched")
        ours_after = node.our_ranks() + job.ranks
        est = self.model.estimate(
            job.tag,
            job.params,
            node.name,
            busy=node.foreign(),
            cores=node.cores or node.phys,
            ranks=job.ranks,
            our_ranks=ours_after,
        ).seconds
        a = ActiveJob(
            job.tag,
            job.case,
            node.name,
            jd,
            job.ranks,
            job.params,
            now,
            est,
            "RUNNING",
            archive_to=archive_to,
            est_now=est,
            busy_sum=node.foreign() + ours_after,
            busy_n=1,
            boot=node.boot_id,
        )
        node.active[a.key] = a
        node.last_launch = now
        if archive_to is None:
            self._register(a)  # first: a crash after this line is recovered; the status file follows
            store.update(
                job.case,
                state="RUNNING",
                node=node.name,
                start=int(now),
                suite=self.suite_id,
                job=f"{self.suite_id}-{job.case}",
                ranks=job.ranks,
                comment=tag.comment,
                runTag=tag.run_tag,
                note=tag.note,
                end=None,
                elapsed=None,
                rc=None,
                reason=None,
            )
            store.rebuild_table()
        self.ui.line(
            f"  START  {job.tag}/{job.case} -> {node.name}  ({job.ranks} ranks"
            + (f", estimate {fmt_duration(est)}" if est else "")
            + f")  {self._counts(f'{job.tag}/{job.case}', True)}",
            "running",
        )
        return a

    def _fail_launch(self, store: Store, job: Job, reason: str, archive_to: Path | None) -> None:
        """@brief Record a case that could not be started."""
        self.ui.error(f"{job.tag}/{job.case}: {reason}")
        self.summary.failed += 1
        if archive_to is None:
            store.update(job.case, state="FAILED", reason=reason, end=int(self.clock()))
            store.rebuild_table()

    # ---- registry of active jobs (survives a crash of the master) ---------
    @property
    def registry_file(self) -> Path:
        """@brief ``parametricSuite/jobs.json``."""
        return self.suite_dir / "jobs.json"

    @property
    def registry_backup(self) -> Path:
        """@brief ``parametricSuite/jobs.json.bak``: the registry as it was before the last change."""
        return self.suite_dir / "jobs.json.bak"

    def _read_registry(self) -> dict[str, dict[str, object]]:
        """@brief Read the registry.

        A file that cannot be read (torn by a power cut or damaged) is replaced by the backup copy; what the backup
        lacks is found again by :meth:`_scan_nodes`.
        """
        if not self.registry_file.is_file():
            return {}
        for f in (self.registry_file, self.registry_backup):
            try:
                data = json.loads(f.read_text())
            except (OSError, ValueError):
                continue
            if isinstance(data, dict):
                if f is self.registry_backup:
                    self._registry_damaged = True
                    self.ui.warn(
                        "jobs.json is damaged: using jobs.json.bak, and looking for jobs on the nodes"
                    )
                return data
        self._registry_damaged = True
        self.ui.warn("jobs.json and its backup are damaged: looking for the jobs on the nodes")
        return {}

    def _crash_point(self, name: str) -> None:
        """@brief Test hook: die like a power cut (``SIGKILL``) at the named point when ``PARAMETRIC_TEST_CRASH_POINT`` says so."""
        if os.environ.get("PARAMETRIC_TEST_CRASH_POINT") == name:
            os.kill(os.getpid(), signal.SIGKILL)

    def _register(self, a: ActiveJob | None, remove: str | None = None, lost: str = "") -> None:
        """@brief Add or remove a registry entry.

        @param a Job to record (``None`` when only removing).
        @param remove Key to remove.
        @param lost Reason text when the node was unreachable: the entry stays so that the results can still be
            fetched from the node when it answers again.
        """
        with file_lock(self.suite_dir / ".registry.lock"):
            reg = self._read_registry()
            if self.registry_file.is_file() and not self._registry_damaged:
                with suppress(OSError):  # the last good state, for the day the file is torn
                    atomic_write(self.registry_backup, self.registry_file.read_text())
            self._registry_damaged = False
            if a is not None:
                reg[a.key] = {
                    "tag": a.tag,
                    "case": a.case,
                    "node": a.node,
                    "job_dir": a.job_dir,
                    "ranks": a.ranks,
                    "launched": a.launched,
                    "est": a.est,
                    "boot": a.boot,
                    "suite": self.suite_id,
                    "params": a.params,
                    **({"lost": lost} if lost else {}),
                }
            if remove:
                reg.pop(remove, None)
            atomic_write(self.registry_file, json.dumps(reg, indent=1))

    def recover(self) -> int:
        """@brief Re-adopt jobs left by an earlier run (master crash or double Ctrl-C).

        @return Number of jobs taken over.
        """
        reg = self._read_registry()
        n = 0
        for key, d in reg.items():
            node = self.rt.get(str(d["node"]))
            if node is None or key in node.active:
                continue
            tag_name, _, case = key.partition("/")
            if (
                tag_name in self.stores
                and self.stores[tag_name].status(case).get("state")
                in (
                    "DONE",
                    "FAILED",
                    "TERMINATED",
                )
                and not d.get("lost")
            ):
                # the master finished this case (status written) but died before the node was cleaned up
                self.ui.info(
                    f"{key}: finished before the earlier run died; removing its job folder on {node.name}"
                )
                if node.online:
                    node.tp.remove_job(str(d["job_dir"]))
                    self._register(None, remove=key)
                continue
            if d.get("lost") and not node.online:
                self.ui.warn(
                    f"{key}: its results may still be on {node.name}:{d['job_dir']} (node unreachable); "
                    "the case is run again elsewhere, or fetched when the node answers in a later run"
                )
                continue
            a = ActiveJob(
                str(d["tag"]),
                str(d["case"]),
                node.name,
                str(d["job_dir"]),
                int(d["ranks"]),  # type: ignore[call-overload]
                dict(d.get("params", {})),
                float(d.get("launched", self.clock())),
                float(d.get("est", 0.0)),  # type: ignore[arg-type]
                "RUNNING",
                boot=str(d.get("boot", "")),
            )
            a.adopted = True
            node.active[key] = a
            n += 1
            self.ui.info(f"taking over {key} on {node.name} from an earlier run")
        n += self._scan_nodes(reg)
        return n

    def _scan_nodes(self, reg: dict[str, dict[str, object]]) -> int:
        """@brief Find jobs of this study on the nodes that the registry does not know (lost or torn ``jobs.json``).

        Looked for when a case is still marked RUNNING (or the registry was damaged) but nothing is registered for
        it.  A job folder belongs to this study when its ``job.env`` names the study folder (``PS_OWNER``).

        @param reg The registry as read.
        @return Number of jobs taken over.
        """
        known = {k for nd in self.rt.values() for k in nd.active} | set(reg)
        wanted: set[str] = set()
        for tname, st in self.stores.items():
            for case, _ in st.matrix():
                state = st.status(case).get("state")
                wants = (
                    state == "RUNNING"
                    or self._registry_damaged
                    or "may still be on" in st.status(case).get("reason", "")
                )
                if f"{tname}/{case}" not in known and state in ("RUNNING", "PENDING", "FAILED") and wants:
                    wanted.add(f"{tname}/{case}")
        if not wanted:
            return 0
        found = 0
        for node in self.rt.values():
            if not node.online:
                continue
            best: dict[str, str] = {}
            for d, owner in node.tp.scan_jobs(node.spec.temp_root):
                if owner != str(self.study.root):
                    continue
                parts = d.rstrip("/").split("/")
                key = f"{parts[-2]}/{parts[-1]}"
                if key in wanted and (key not in best or d > best[key]):  # the newest suite wins
                    best[key] = d
            for key, d in best.items():
                tname, _, case = key.partition("/")
                tag = self.study.tag(tname)
                vals = dict(Store(self.study, tag).matrix()).get(case, [])
                a = ActiveJob(
                    tname,
                    case,
                    node.name,
                    d,
                    tag.processors,
                    dict(zip(tag.param_names, vals)),
                    self.clock(),
                    0.0,
                    "RUNNING",
                    boot=node.boot_id,
                )
                a.adopted = True
                node.active[key] = a
                wanted.discard(key)
                self._register(a)
                found += 1
                self.ui.info(f"found {key} on {node.name} ({d}): taking it over (it was not in jobs.json)")
        return found

    # ------------------------------------------------------------------
    # the run loop
    # ------------------------------------------------------------------
    def run(self, jobs: list[Job], policy: str = "auto") -> Summary:
        """@brief Run the jobs to the end.

        @param jobs Cases to run, in queue order.
        @param policy Scheduler name from settings or command line.
        @return The summary.
        """
        t0 = self.clock()
        pending = list(jobs)
        self._install_signals()
        try:
            self.connect()
            self._report_nodes()
            self.recover()
            # a case taken over from an earlier run is already running: it must not be started a second time
            adopted = {k for n in self.rt.values() for k in n.active}
            pending[:] = [j for j in pending if f"{j.tag}/{j.case}" not in adopted]
            self._loop(pending, policy, t0)
        finally:
            self._restore_signals()
            if self.containers is not None and not self.summary.detached:
                self.containers.teardown()
            self._finalize(t0)
        return self.summary

    def _report_nodes(self) -> None:
        """@brief Print the node table (state, load, free ranks) and complain about unusable nodes."""
        now = self.clock()
        rows = []
        for n in self.rt.values():
            self.assess(n, now)
            rows.append(
                [
                    n.name,
                    n.state,
                    n.phys or "-",
                    n.safe_ranks or "-",
                    f"{n.busy:.1f}" if n.online else "-",
                    f"{n.foreign():.1f}" if n.online else "-",
                    n.free_now if n.online else "-",
                    f"{self.model.speed(n.name):.2f}",
                    self.model.speed_source(n.name),
                    (n.error or n.state_reason)[:120] if n.state not in (guard.AVAILABLE, guard.FULL) else "",
                ]
            )
        self.ui.table(
            "Nodes",
            [
                "node",
                "state",
                "cores",
                "safe ranks",
                "busy",
                "others",
                "free",
                "speed",
                "speed from",
                "problem",
            ],
            rows,
            status_col="state",
            right=["cores", "safe ranks", "busy", "others", "free", "speed"],
        )
        if not any(n.online for n in self.rt.values()):
            if any(n.unusable for n in self.rt.values()):
                raise EngineError(
                    "no node can take a case: "
                    + "; ".join(f"{n.name}: {n.unusable}" for n in self.rt.values() if n.unusable)
                    + " (free disk space, or lower minFreeDiskGB)"
                )
            raise EngineError("no node answers; check nodes.conf and the ssh connection (allParametric -k)")

    def _loop(self, pending: list[Job], policy: str, t0: float) -> None:
        """@brief Main loop: poll, collect, launch."""
        chain_tags = {t.name for t in self.study.tags if t.chain and any(j.tag == t.name for j in pending)}
        serial = {t for t in chain_tags if not self.study.tag(t).fan}
        fans = chain_tags - serial
        if serial and serial == {j.tag for j in pending}:
            policy = "fifo"  # only serial chains: each has one order
        if chain_tags:
            where = (
                ""
                if not self.study.tagged
                else f" (tag {', '.join(sorted(chain_tags))}; the other tags run as usual)"
            )
            if fans:
                self.ui.info(
                    "continueFromPrevious first: the first case runs alone, then all others start from its "
                    f"result in parallel{where}"
                )
            if serial:
                self.ui.info(
                    f"continueFromPrevious: one case at a time, each starts from the previous result{where}"
                )
        resolved, spans, why = self._resolve_policy(pending, policy)
        self._plan_sig = self._signature()
        self.summary.policy = resolved
        if spans:
            self.summary.predicted = spans.get(resolved, 0.0)
        self.ui.info(f"scheduler: {resolved} - {why}")
        if spans:
            self.ui.info(
                "predicted lead time: " + ", ".join(f"{k} {fmt_duration(v)}" for k, v in spans.items())
            )
        smoke_done = self.s.smoke_cases <= 0 or len(pending) <= self.s.smoke_cases
        smoke_started = False
        smoke_deadline = 0.0
        smoke_keys: set[str] = set()
        self._pending_ref = pending
        while pending or self._active_total():
            now = self.clock()
            if self._detach:
                self._leave_running()
                break
            if self.interrupted:
                self._stop_everything()
                break
            self._refresh(now)
            self._collect(now)
            if self._detach:
                continue
            for tg in sorted(
                chain_tags
            ):  # a chain whose last case did not finish cannot go on; the other tags do
                mine = [j for j in pending if j.tag == tg]
                broken = self._chain_broken(tg, mine)
                if mine and broken:
                    self._skip(mine, f"chain stopped: {broken}", "SKIPPED")
                    for j in mine:
                        pending.remove(j)
                    self.ui.error(
                        f"the {'fan-out' if self.study.tag(tg).fan else 'chain'}{f' of {tg}' if self.study.tagged else ''} "
                        f"stops here: the rest of its cases are SKIPPED "
                        f"({broken})",
                        "fix the cause, then allParametric -r continues from the first case that is not DONE",
                    )
            self._apply_controls()
            new = self._replan(pending, policy, resolved)
            if new is not None:
                resolved, spans, why = new
                self.summary.policy = resolved
            # smoke test: the cheapest cases first, on different nodes
            if not smoke_done and not smoke_started:
                smoke_started = True
                smoke = sorted(
                    (j for j in pending if self._chain_ready(j, pending)),
                    key=lambda j: (j.base if j.known else 1e18, j.order),
                )[: self.s.smoke_cases]
                used: set[str] = set()
                plan: list[tuple[Job, NodeRT]] = []
                for j in smoke:
                    cands = [n for n in self.rt.values() if self._can_start(n, j, now)]
                    cands.sort(key=lambda n: (n.name in used, -self.model.speed(n.name)))
                    if cands:
                        used.add(cands[0].name)
                        plan.append((j, cands[0]))
                if self.containers is not None:
                    # container runtime: the smoke nodes are prepared (and compiled) first, all at once
                    for _, node in plan:
                        if node.prep == "":
                            self.ui.info(f"node {node.name}: preparing the container for the smoke test")
                            self.containers.begin(node)
                    for th in list(self.containers.threads):
                        th.join()
                    now = self.clock()
                for j, node in plan:
                    if self.containers is not None and node.prep != "ready":
                        continue  # failed to prepare: the error is shown, the case goes back to the normal queue
                    a = self.launch(j, node)
                    pending.remove(j)
                    if a:
                        smoke_keys.add(a.key)
                smoke_deadline = now + self.s.smoke_wait
            if smoke_started and not smoke_done:
                running_smoke = any(k in n.active for n in self.rt.values() for k in smoke_keys)
                if self.summary.done > 0 or not running_smoke or now > smoke_deadline:
                    smoke_done = True
                    if (
                        self.summary.done == 0
                        and not running_smoke
                        and self.summary.failed >= len(smoke_keys) > 0
                        and self.s.smoke_fail_fast
                    ):
                        self.ui.error(
                            "every smoke case failed: starting nothing else",
                            "fix the cause (see the case logs), then run -r",
                        )
                        self._skip(pending, "smoke test failed")
                        pending.clear()
                        continue
            if smoke_done:
                self._launch_ready(pending, resolved, now)
            self._check_stuck(pending, now)
            if pending or self._active_total():
                self.sleep(self.s.poll_interval)

    def _counts(self, key: str, starting: bool = False) -> str:
        """@brief ``[running n, queued m]`` as the bash engine printed it.

        @param key Case ``tag/case`` the line is about; it is never counted as queued.
        @param starting ``True`` for a START line (the case counts as running), else it does not.
        """
        running = sum(1 for n in self.rt.values() for k in n.active if k != key) + (1 if starting else 0)
        queued = sum(1 for j in self._pending_ref if f"{j.tag}/{j.case}" != key)
        return f"[running {running}, queued {queued}]"

    def refresh_estimates(self, pending: list[Job]) -> None:
        """@brief Bring the estimates of the waiting and of the running cases up to date with the model.

        Called whenever the model has changed (a case finished, a calibration was stored ...), so that the next
        launch decision, the predicted end of the running cases and the plan all use what was just learned.

        @param pending Waiting jobs.
        """
        for j in pending:
            e = self.model.estimate(j.tag, j.params, None, ranks=j.ranks)
            j.base, j.known = e.seconds, e.confidence > 0 and e.seconds > 0
        for n in self.rt.values():
            for a in n.active.values():
                e = self.model.estimate(
                    a.tag,
                    a.params,
                    n.name,
                    busy=n.foreign(),
                    cores=n.cores or n.phys,
                    ranks=a.ranks,
                    our_ranks=n.our_ranks(),
                )
                if e.seconds > 0:
                    a.est_now = e.seconds

    def _signature(self) -> tuple[object, ...]:
        """@brief What a plan depends on: the model revision and the state of every node."""
        return (self.model.revision, tuple((n.name, n.state) for n in self.rt.values()))

    def _replan(
        self, pending: list[Job], policy: str, current: str
    ) -> tuple[str, dict[str, float], str] | None:
        """@brief Re-plan when the model or a node state changed since the last decision.

        @param pending Waiting jobs.
        @param policy Policy from the settings (``auto`` is resolved again, anything else only gets new estimates).
        @param current Policy in use.
        @return The new ``(policy, spans, why)`` for ``auto`` when it changed, else ``None``.
        """
        sig = self._signature()
        if sig == self._plan_sig:
            return None
        self._plan_sig = sig
        if not pending:
            return None
        if policy.lower() != "auto":
            self.refresh_estimates(pending)
            return None
        res = self._resolve_policy(pending, policy)
        if res[0] != current:
            self.ui.info(f"scheduler: {current} -> {res[0]} - {res[2]}")
        return res

    def _resolve_policy(self, pending: list[Job], policy: str) -> tuple[str, dict[str, float], str]:
        """@brief Turn ``auto`` into a concrete policy using the current model."""
        now = self.clock()
        self.refresh_estimates(pending)
        views = [self.node_view(n, now) for n in self.rt.values() if n.online]
        for v in views:
            v.free_now = None  # planning ignores momentary load
        return pick_policy(
            policy,
            pending,
            views,
            self.duration_fn(pending),
            self.confidence(pending),
            self.allowed_nodes(),
            self.s.tag_fallback,
        )

    def _can_start(self, n: NodeRT, j: Job, now: float) -> bool:
        """@brief Can this node take the job right now?"""
        return self.node_view(n, now).free_ranks() >= j.ranks

    def _chain_ready(self, j: Job, pending: list[Job]) -> bool:
        """@brief May this job start with respect to its chain? (``True`` for a tag that is not a chain.)

        A chain tag starts its first waiting case only, and only while no case of that tag runs.  With
        ``continueFromPrevious first`` the first case (the parent) starts alone, the others wait until it is DONE
        and then start together.
        """
        tag = self.study.tag(j.tag)
        if not tag.chain:
            return True
        if tag.fan:
            names = sorted((c for c, _ in self.stores[j.tag].matrix()), key=natural_key)
            if not names or j.case == names[0]:
                return True
            return self.stores[j.tag].status(names[0])["state"] == "DONE"
        if any(k.startswith(f"{j.tag}/") for n in self.rt.values() for k in n.active):
            return False
        first = min((p for p in pending if p.tag == j.tag), key=lambda p: natural_key(p.case))
        return j is first

    def _chain_broken(self, tag: str, mine: list[Job]) -> str:
        """@brief Why the chain of ``tag`` cannot go on (``""`` when it can).

        Serial chain: the case before the next one did not end DONE.  Fan-out: the parent (first case) did not.
        """
        if not mine:
            return ""
        names = sorted((c for c, _ in self.stores[tag].matrix()), key=natural_key)
        bad = ("FAILED", "TERMINATED", "SKIPPED")
        if self.study.tag(tag).fan:
            state = self.stores[tag].status(names[0])["state"]
            if state in bad and any(j.case != names[0] for j in mine):
                return f"the parent {names[0]} is {state}"
            return ""
        first = min(mine, key=lambda p: natural_key(p.case))
        i = names.index(first.case) if first.case in names else 0
        if i == 0:
            return ""
        state = self.stores[tag].status(names[i - 1])["state"]
        return f"{names[i - 1]} is {state}" if state in bad else ""

    def _launch_ready(self, pending: list[Job], policy: str, now: float) -> None:
        """@brief Start as many jobs as the scheduler allows."""
        for case, name in list(self._reserved.items()):
            if self.rt[name].prep != "building":
                del self._reserved[case]  # the node is ready (or failed): the scheduler decides again
        guard = 0
        while guard < 1000:
            guard += 1
            # a chain tag runs one case at a time, in order; the other tags are not held back by it
            avail = [j for j in pending if j.case not in self._reserved and self._chain_ready(j, pending)]
            if not avail:
                break
            self._allow_new = self._need_more_nodes(avail, pending)
            views = [self.node_view(n, now) for n in self.rt.values()]
            pick = choose(
                policy,
                avail,
                views,
                self.duration_fn(avail),
                now,
                self.allowed_nodes(),
                self.s.tag_fallback,
            )
            if pick is None:
                break
            job, view = pick
            node = self.rt[view.name]
            if self.containers is not None and node.prep != "ready":
                # the first case sent to a node starts its container (and compiles if the tree is new);
                # the case waits for it and no second node is prepared for the same case
                if node.prep == "":
                    self.ui.info(f"node {node.name}: preparing the container for {job.tag}/{job.case}")
                    self.containers.begin(node)
                self._reserved[job.case] = node.name
                continue
            pending.remove(job)
            if self.launch(job, node) is None:
                continue
            self._wait_reported.discard(job.case)

    def prepare_node_now(self, node: NodeRT) -> str:
        """@brief Container runtime: make the node ready and wait (for commands that launch cases directly).

        @param node The node.
        @return ``""`` when ready, else the reason it cannot be used.
        """
        if self.containers is None or node.prep == "ready":
            return ""
        if node.prep == "":
            self.containers.begin(node)
        for th in list(self.containers.threads):
            th.join()
        return "" if node.prep == "ready" else node.blocked or "container could not be prepared"

    def _need_more_nodes(self, avail: list[Job], pending: list[Job]) -> bool:
        """@brief Container runtime: do the waiting cases need a node that is not prepared yet?

        A new node means a container (and maybe a compile), so it is only taken when the nodes that are
        ready or being prepared cannot hold what waits.  Without container runtime always ``True``.
        """
        if self.containers is None:
            return True
        reserved = {n.name: 0 for n in self.rt.values()}
        by_case = {j.case: j for j in pending}
        for case, name in self._reserved.items():
            reserved[name] += by_case[case].ranks if case in by_case else 0
        capacity = sum(
            max(0, n.safe_ranks - sum(a.ranks for a in n.active.values()) - reserved[n.name])
            for n in self.rt.values()
            if n.prep in ("ready", "building") and n.online and not n.stopped
        )
        return sum(j.ranks for j in avail) > capacity

    def _active_total(self) -> int:
        """@brief Number of running cases."""
        return sum(len(n.active) for n in self.rt.values())

    def _refresh(self, now: float) -> None:
        """@brief Probe nodes that are due; check foreign load."""
        due = []
        for n in self.rt.values():
            interval = self.s.poll_interval if n.active else float(self.s.load_interval)
            if not n.online:
                interval = max(interval, 10.0)
            if now - n.last_probe >= interval or (
                not n.online
                and n.fail_since is not None
                and now - n.fail_since >= 0
                and now - n.last_probe >= 10
            ):
                due.append(n)
        if due:
            with ThreadPoolExecutor(max_workers=len(due)) as ex:
                list(ex.map(self._probe_one, due))
            for n in due:
                self._apply_stop_files(n)
                self.check_foreign_load(n)
                self._note_state(n, now)
                self._log_load(n, now)
            for n in due:
                if not n.online and n.fail_since is None:
                    n.fail_since = now

    def _collect(self, now: float) -> None:
        """@brief Look at the job states reported by the last probes (one thread at a time)."""
        with self._collect_lock:
            self._collect_unlocked(now)

    def _collect_unlocked(self, now: float) -> None:
        """@brief Body of :meth:`_collect`."""
        for n in list(self.rt.values()):
            if not n.active:
                continue
            if not n.online:
                for a in list(n.active.values()):
                    a.silent_since = a.silent_since or now
                    if now - a.silent_since > UNREACHABLE_GRACE:
                        self._finish_lost(
                            n,
                            a,
                            f"node {n.name} unreachable for more than {int(UNREACHABLE_GRACE)} s",
                            unreachable=True,
                        )
                continue
            lines = getattr(n, "job_lines", {})
            for a in list(n.active.values()):
                a.silent_since = None
                if a.boot and n.boot_id and a.boot != n.boot_id:
                    # the node booted again since the job started: the job cannot be running, whatever its folder says
                    self._finish_lost(n, a, f"node {n.name} rebooted while it ran", requeue=True)
                    continue
                f = lines.get(a.job_dir)
                if not f:
                    continue
                state = f[0]
                if state in ("DONE", "FAILED", "TERMINATED"):
                    try:
                        self._complete(n, a, state, f)
                    except DiskFull as exc:
                        self._detach = True
                        self.summary.disk_full = True
                        self.ui.error(str(exc), "free some space on the master, then  allParametric -r")
                        return
                elif state in ("LOST", "MISSING"):
                    a.lost_seen += 1  # one bad reading is not enough: a transient must not kill a case
                    if a.lost_seen >= 2:
                        self._finish_lost(n, a, "the worker on the node died or the job folder vanished")
                else:
                    a.state = state
                    a.lost_seen = 0

    def _finish_lost(
        self, n: NodeRT, a: ActiveJob, reason: str, unreachable: bool = False, requeue: bool = False
    ) -> None:
        """@brief A job whose worker is gone without a result.

        A job that was taken over from an earlier run (the master lost power while it ran) is not a failure of the
        case: the node lost power too, or was wiped.  It goes back to the queue once and runs again.
        """
        n.active.pop(a.key, None)
        again = (a.adopted or requeue) and a.archive_to is None and self._requeues.get(a.key, 0) < 3
        if again:
            self._requeues[a.key] = self._requeues.get(a.key, 0) + 1
            self.ui.warn(
                f"{a.key}: {reason}: it runs again"
                if requeue
                else f"{a.key} was lost with the earlier run ({reason}): it will run again"
            )
            if requeue:
                n.tp.remove_job(a.job_dir)  # the dead job's leftovers must not be pulled or adopted later
            st = self.stores[a.tag]
            st.update(a.case, state="PENDING", reason=None, end=None, node=None)
            self._register(None, remove=a.key)
            job = Job(a.tag, a.case, a.ranks, -1, dict(a.params))
            self.refresh_estimates([job])
            self._pending_ref.insert(0, job)
            return
        self.summary.failed += 1
        self.ui.error(f"{a.key} on {n.name}: {reason}", "run -r to repeat it")
        if a.archive_to is None:
            st = self.stores[a.tag]
            st.update(
                a.case,
                state="FAILED",
                reason=reason + (f" (results may still be on {n.name}:{a.job_dir})" if unreachable else ""),
                end=int(self.clock()),
            )
            st.rebuild_table()
            if unreachable:
                self._register(a, lost=reason)  # kept: the next run fetches the results when the node answers
            else:
                self._register(None, remove=a.key)

    def master_free_kb(self) -> int:
        """@brief Free space on the master's disk in kB (``PARAMETRICSTUDY_FAKE_MASTER_FREE_KB`` overrides, for tests)."""
        fake = os.environ.get("PARAMETRICSTUDY_FAKE_MASTER_FREE_KB", "")
        if fake.isdigit():
            return int(fake)
        return shutil.disk_usage(self.study.root).free // 1024

    def _check_room(self, n: NodeRT, a: ActiveJob) -> None:
        """@brief Stop BEFORE pulling when the master's disk cannot take the results.

        The node's copy is the only complete one until the pull has worked; filling the disk half way would lose
        the status files too.  Nothing is changed: the job stays registered and its results stay on the node.

        @throws DiskFull when the free space is below the size of the results plus ``minFreeDiskGB``.
        """
        need = n.tp.size_kb(a.job_dir)
        free = self.master_free_kb()
        reserve = int(self.s.min_free_disk_gb * 1048576)
        if free < need * 1.1 + reserve:
            raise DiskFull(
                f"the master's disk has {free / 1048576:.2f} GB free; the results of {a.key} need about "
                f"{need / 1048576:.2f} GB plus {reserve / 1048576:.2f} GB reserve: stopping before the pull, "
                f"the results stay on {n.name}:{a.job_dir}"
            )

    def _complete(self, n: NodeRT, a: ActiveJob, state: str, f: list[str]) -> None:
        """@brief Collect the results of a finished job and learn from it."""
        rc = int(f[1]) if f[1].lstrip("-").isdigit() else -1
        start = float(f[2]) if f[2] not in ("-", "") else a.launched
        end = float(f[3]) if f[3] not in ("-", "") else self.clock()
        peak = f[4] if f[4] != "-" else ""
        load = float(f[5]) if len(f) > 5 and f[5] not in ("-", "") else 0.0
        wall = max(0.0, end - start)
        tag = self.study.tag(a.tag)
        store = self.stores[a.tag]
        tmp = (
            self.suite_dir / "pull" / a.tag / a.case
        )  # the same place for every attempt and every run: a pull resumes
        self._check_room(n, a)
        res = None
        for _ in range(3):
            res = n.tp.pull_dir(a.job_dir, tmp, ["processor*/", "dynamicCode/", "worker.sh", "job.env"])
            if res.ok:
                break
            self.sleep(1.0)
        n.active.pop(a.key, None)
        if res is None or not res.ok:
            msg = f"results of {a.key} could not be copied from {n.name} (job folder kept: {a.job_dir})"
            self.ui.error(msg, "run -r after fixing the connection")
            self.summary.failed += 1
            if a.archive_to is None:
                store.update(a.case, state="FAILED", reason=msg, end=int(end))
                store.rebuild_table()
                self._register(a, lost=msg)  # kept: the next run pulls again (a partial pull is resumed)
            return
        reason = ""
        if state == "FAILED":
            reason = f"exit code {rc}"
        elif state == "TERMINATED":
            rf = self.suite_dir / "reasons" / f"{a.case}.txt"
            reason = "terminated manually: " + (rf.read_text().strip() if rf.is_file() else "no reason given")
        self._crash_point("pulled")
        dest = a.archive_to if a.archive_to is not None else tag.study_dir / a.case
        shutil.rmtree(dest, ignore_errors=True)
        dest.parent.mkdir(parents=True, exist_ok=True)
        if (tmp / "case").is_dir():
            shutil.move(str(tmp / "case"), str(dest))
        else:
            dest.mkdir(parents=True, exist_ok=True)
        log_src = tmp / "case.log"
        if log_src.is_file():
            shutil.copy2(log_src, dest / "log.Allrun.full")
            if a.archive_to is None:
                tag.log_dir.mkdir(parents=True, exist_ok=True)
                shutil.copy2(log_src, tag.log_dir / f"{a.case}.log")
        shutil.rmtree(tmp, ignore_errors=True)
        os.sync()  # the results are on the master's disk before anything else is changed: the node still has them
        self._crash_point("archived")
        cells = cells_of(dest)
        if state == "DONE":
            self.walls[a.case] = wall
        else:
            tail = ""
            full = dest / "log.Allrun.full"
            if full.is_file():
                tail = " | ".join(
                    x.strip() for x in full.read_text(errors="replace").splitlines()[-4:] if x.strip()
                )
            self.fail_info[a.case] = f"{reason or state}" + (f": {tail[:400]}" if tail else "")
        elapsed = round(wall)
        if state == "DONE":
            self.summary.done += 1
        elif state == "TERMINATED":
            self.summary.terminated += 1
        else:
            self.summary.failed += 1
        if a.archive_to is None:
            store.update(
                a.case,
                state=state,
                node=n.name,
                start=int(start),
                end=int(end),
                elapsed=elapsed,
                rc=rc,
                reason=reason or None,
                peakKB=peak or None,
                cells=cells or None,
            )
            store.rebuild_table()
        self._crash_point("recorded")  # status written, the node still has its copy
        n.tp.remove_job(a.job_dir)  # last: only now the node's copy may go
        if a.archive_to is None:
            self._register(None, remove=a.key)
        self._crash_point("cleaned")
        if a.archive_to is None or state == "DONE":
            ob = Obs(
                end,
                a.tag,
                a.case,
                n.name,
                wall,
                a.ranks,
                tag.solver,
                cells,
                peak,
                load,
                state,
                a.est,
                "py",
                dict(a.params),
                n.phys,
                a.busy_mean,
            )
            if a.archive_to is None:
                self.model.observe(ob)
            if state == "DONE" and a.est > 0 and wall > 0:
                pct = (a.est - wall) / wall * 100
                self.summary.errors_pct.append(pct)
        role = {"DONE": "done", "FAILED": "failed", "TERMINATED": "terminated"}[state]
        extra = ""
        if state == "DONE" and a.est > 0:
            extra = f"  (estimate {fmt_duration(a.est)}, {(a.est - wall) / max(wall, 1) * 100:+.0f} %)"
        self.ui.line(
            f"  {state:<6} {a.key} on {n.name}  {fmt_duration(wall)}{extra}"
            + (f"  {reason}" if reason else "")
            + f"  {self._counts(a.key)}",
            role,
        )

    # ---- controls from other commands ------------------------------------------
    def _apply_controls(self) -> None:
        """@brief Act on ``--stop-node --terminate`` (file ``terminate.nodes``)."""
        f = self.suite_dir / "terminate.nodes"
        if not f.is_file():
            return
        names = set(f.read_text().split())
        for nm in names:
            n = self.rt.get(nm)
            if not n:
                continue
            for a in list(n.active.values()):
                self.ui.warn(f"stopping {a.key} on {nm} (node taken away)")
                n.tp.signal(a.job_dir, "TERM")
        f.unlink(missing_ok=True)

    def _leave_running(self) -> None:
        """@brief SIGHUP or a full disk: stop watching, leave every job running on its node, keep the registry.

        The status files stay RUNNING and ``jobs.json`` names every job, so the next run (``-r``) takes them over.
        """
        self.summary.detached = True
        n = self._active_total()
        if self.summary.disk_full:
            self.ui.warn(f"{n} job(s) stay on their nodes and are fetched by the next run (allParametric -r)")
        else:
            self.ui.warn(
                f"hangup: {n} running case(s) are left running on their nodes; "
                "the next run (allParametric -r) takes them over"
            )
        self.summary.warnings.append("the run was detached; jobs were left on the nodes")

    def _stop_everything(self) -> None:
        """@brief After Ctrl-C: stop the running cases and mark them."""
        self.ui.warn("interrupted: stopping the running cases (press Ctrl-C again to leave them running)")
        self.summary.interrupted = True
        for n in self.rt.values():
            for a in n.active.values():
                atomic_write(self.suite_dir / "reasons" / f"{a.case}.txt", "interrupted (Ctrl-C of the run)")
                n.tp.signal(a.job_dir, "TERM")
        deadline = self.clock() + 30
        while self._active_total() and self.clock() < deadline and not self._hard_stop:
            self.sleep(1.0)
            for n in self.rt.values():
                if n.active:
                    self._probe_one(n)
            self._collect(self.clock())
        for n in self.rt.values():
            for a in list(n.active.values()):
                self._finish_lost(n, a, "interrupted")

    def _skip(self, pending: list[Job], reason: str, state: str = "FAILED") -> None:
        """@brief Mark waiting cases as not run (``FAILED``, or ``SKIPPED`` for a stopped chain)."""
        for j in pending:
            st = self.stores[j.tag]
            st.update(j.case, state=state, reason=reason, end=int(self.clock()))
            st.rebuild_table()
            self.summary.skipped += 1

    def _check_stuck(self, pending: list[Job], now: float) -> None:
        """@brief Detect cases that can never run, and report waiting for capacity once."""
        if not pending:
            return
        for j in list(pending):
            fits = [n for n in self.rt.values() if n.online and n.safe_ranks >= j.ranks and not n.stopped]
            if (
                not fits
                and not any(n.safe_ranks >= j.ranks for n in self.rt.values() if not n.blocked)
                and all(n.last_probe for n in self.rt.values())
            ):
                st = self.stores[j.tag]
                blocked = "; ".join(f"{n.name}: {n.blocked}" for n in self.rt.values() if n.blocked)
                reason = (
                    f"no usable node: {blocked}"
                    if blocked
                    else f"no node has {j.ranks} safe ranks (utilizationTarget {self.s.utilization})"
                )
                self.ui.error(
                    f"{j.tag}/{j.case}: {reason}",
                    "fix the node (see above), or lower processors / raise cores / add a node",
                )
                st.update(j.case, state="FAILED", reason=reason, end=int(now))
                st.rebuild_table()
                self.summary.failed += 1
                pending.remove(j)
        if (
            self._active_total() == 0
            and pending
            and any(n.online and not n.stopped for n in self.rt.values())
            and not any(n.prep == "building" for n in self.rt.values())
        ):
            if self.s._s("capacityWaitReport", "true") != "false":
                j = pending[0]
                if j.case not in self._wait_reported:
                    self._wait_reported.add(j.case)
                    parts = ", ".join(
                        f"{n.name}: {n.state} ({n.busy:.1f}/{n.phys} busy, others {n.foreign():.1f})"
                        for n in self.rt.values()
                        if n.online
                    )
                    self.ui.warn(f"waiting for capacity for {j.tag}/{j.case} ({j.ranks} ranks) - {parts}")
        elif self._active_total() == 0 and pending and not any(n.online for n in self.rt.values()):
            # all nodes silent: give them the grace period, then give up
            since = min((n.fail_since or now) for n in self.rt.values())
            if now - since > UNREACHABLE_GRACE:
                self.ui.error("no node answers any more", "check the connection, then run -r")
                self._skip(pending, "no node reachable")
                pending.clear()

    def _finalize(self, t0: float) -> None:
        """@brief Write the closing records; refine the default model."""
        self.summary.seconds = self.clock() - t0
        for n in self.rt.values():
            if n.episodes:
                self.summary.warnings.append(
                    f"node {n.name} was over capacity {n.episodes} time(s); other users peaked at "
                    f"{n.peak_foreign:.1f} busy cores (nothing was stopped; later cases were planned around it)"
                )
        try:
            if self.s.update_default_model and self.summary.done:
                self.model.sync_default()
        except OSError as exc:  # a read-only repo must not break a finished run
            self.ui.warn(
                f"default model not updated: {exc}.  The timings of this run are kept in the study (paramTimings) "
                f"and the next plan uses them; only the model shared by every study on this PC ({self.model.default_dir}) "
                "is not writable for this user.  Give this user write access there, or set PARAMETRIC_MODEL_DIR to a "
                "folder it can write (the shared model is only updated when paramDict says  updateDefaultModel true)"
            )

    # ---- signals -----------------------------------------------------------
    def _install_signals(self) -> None:
        """@brief Catch Ctrl-C and SIGTERM (only in the main thread)."""
        if threading.current_thread() is not threading.main_thread():
            return

        def handler(signum: int, frame: object) -> None:
            if self.interrupted:
                self._hard_stop = True
                raise KeyboardInterrupt
            self.interrupted = True

        def hangup(signum: int, frame: object) -> None:
            self._detach = True

        for s in (signal.SIGINT, signal.SIGTERM):
            self._sig_old[s] = signal.signal(s, handler)
        self._sig_old[signal.SIGHUP] = signal.signal(signal.SIGHUP, hangup)

    def _restore_signals(self) -> None:
        """@brief Put the old handlers back."""
        for s, h in self._sig_old.items():
            signal.signal(s, h)  # type: ignore[arg-type]
        self._sig_old.clear()


def local_cores() -> int:
    """@brief Physical cores of this PC (re-exported for the commands)."""
    return physical_cores_local()


_ = params_string  # used by the command layer through this module
