"""@file scheduler.py
@brief Case ordering and node choice, plus a simulator to compare plans.

The same decision function (:func:`choose`) drives the real run and the
simulation, so ``--plan`` shows exactly what a run would do.  A *policy* is a
pair (job order, node rule):

========= ========================= ================================================
name      order                     node rule
========= ========================= ================================================
fifo      queue order               first node with free ranks (never waits)
longest   longest estimate first    node where the case finishes earliest (may wait)
shortest  shortest estimate first   node where the case finishes earliest
area      duration x ranks, largest node where the case finishes earliest
bestFit   longest estimate first    among near-best finishers the tightest fit, which
                                    leaves the fewest idle ranks (less fragmentation)
auto      -                         simulates the others on the learned model and uses
                                    the one with the shortest predicted makespan
========= ========================= ================================================
"""

from __future__ import annotations

import heapq
from collections.abc import Callable
from dataclasses import dataclass, field

#: Policy names accepted on the command line (with their aliases).
POLICIES = ("fifo", "longestFirst", "shortestFirst", "area", "bestFit", "auto")
_ALIASES = {
    "longest": "longestFirst",
    "shortest": "shortestFirst",
    "bestfit": "bestFit",
    "lpt": "longestFirst",
}

#: ``auto`` needs this share of the queue to have a trustworthy estimate.
MIN_KNOWN_SHARE = 0.8
#: ... and this mean confidence.
MIN_CONFIDENCE = 0.25


def canonical(name: str) -> str:
    """@brief Normalise a policy name (``longest`` -> ``longestFirst``).

    @param name User-supplied name.
    @return Canonical name.
    @throws ValueError for an unknown name.
    """
    n = _ALIASES.get(name.lower()) or next((p for p in POLICIES if p.lower() == name.lower()), None)
    if n is None:
        raise ValueError(f"unknown scheduler '{name}' (use one of: {', '.join(POLICIES)})")
    return n


@dataclass
class Job:
    """@brief A case waiting to run."""

    tag: str
    case: str
    ranks: int = 1
    order: int = 0  # position in the queue
    params: dict[str, str] = field(default_factory=dict)
    base: float = 0.0  # estimate on the reference node (0 = unknown)
    known: bool = False


@dataclass
class NodeView:
    """@brief What the scheduler needs to know about a node at one moment."""

    name: str
    safe_ranks: int
    running: list[tuple[float, int]] = field(default_factory=list)  # (predicted end, ranks)
    free_now: int | None = None  # ranks that may start now (load guard applied); ``None`` = by ranks only
    online: bool = True
    stopped: bool = False

    def used(self) -> int:
        """@brief Ranks of our running cases."""
        return sum(r for _, r in self.running)

    def free_ranks(self) -> int:
        """@brief Ranks that can start right now."""
        if not self.online or self.stopped:
            return 0
        by_rank = self.safe_ranks - self.used()
        return min(by_rank, self.free_now) if self.free_now is not None else by_rank

    def available_at(self, ranks: int, now: float) -> float | None:
        """@brief Earliest time at which ``ranks`` ranks are free (``None`` = never).

        @param ranks Ranks wanted.
        @param now Current time.
        """
        if not self.online or self.stopped or ranks > self.safe_ranks:
            return None
        if self.free_ranks() >= ranks:
            return now
        free = self.safe_ranks - self.used()
        for end, r in sorted(self.running):
            free += r
            if free >= ranks:
                return max(now, end)
        return None


#: ``duration(job, node name, copies)`` -> seconds on that node.
Duration = Callable[
    [Job, str, int], float
]  # (job, node, our ranks on the node once the job runs there) -> seconds


@dataclass
class Assignment:
    """@brief One planned start."""

    job: Job
    node: str
    start: float
    end: float


@dataclass
class Plan:
    """@brief Result of a simulation."""

    policy: str
    assignments: list[Assignment]
    makespan: float
    note: str = ""


def order_jobs(policy: str, jobs: list[Job]) -> list[Job]:
    """@brief Sort the waiting jobs for a policy.

    @param policy Canonical policy name (not ``auto``).
    @param jobs Waiting jobs.
    @return New list in start order.
    """
    if policy == "fifo":
        return sorted(jobs, key=lambda j: j.order)
    if policy == "shortestFirst":
        return sorted(jobs, key=lambda j: (j.base, j.order))
    if policy == "area":
        return sorted(jobs, key=lambda j: (-(j.base * j.ranks), j.order))
    return sorted(jobs, key=lambda j: (-j.base, j.order))


def choose(
    policy: str,
    jobs: list[Job],
    nodes: list[NodeView],
    dur: Duration,
    now: float,
    allowed: Callable[[Job], list[str]] | None = None,
    fallback: bool = True,
) -> tuple[Job, NodeView] | None:
    """@brief Pick the next job to start right now.

    Jobs are examined in policy order.  For the finish-time policies a job
    waits (and a later job may start instead) when a node that is busy now
    would finish it earlier than any free node.

    @param policy Canonical policy name (not ``auto``).
    @param jobs Waiting jobs.
    @param nodes Node views.
    @param dur Duration function.
    @param now Current time.
    @param allowed Tag affinity: node names a job prefers (``None`` = all).
    @param fallback Allow nodes outside the preference when none of them has room.
    @return ``(job, node)`` or ``None`` when nothing can start now.
    """
    for job in order_jobs(policy, jobs):
        names = allowed(job) if allowed else [n.name for n in nodes]
        pool = [n for n in nodes if n.name in names]
        if fallback and not any(n.free_ranks() >= job.ranks for n in pool):
            pool = nodes
        free = [n for n in pool if n.free_ranks() >= job.ranks]
        if not free:
            continue
        if policy == "fifo":
            return job, free[0]
        finish: dict[str, float] = {}
        for n in pool:
            t0 = n.available_at(job.ranks, now)
            if t0 is not None:
                finish[n.name] = t0 + dur(job, n.name, n.used() + job.ranks)
        best_any = min(finish.values()) if finish else None
        free_fin = {n.name: finish[n.name] for n in free if n.name in finish}
        if not free_fin or best_any is None:
            continue
        best_free = min(free_fin.values())
        if best_free > best_any * 1.0000001 + 1e-9 and best_free - best_any > 0.05 * best_free:
            continue  # a busy node would be clearly better: wait, try the next job
        if policy == "bestFit":
            near = [n for n in free if free_fin[n.name] <= best_free * 1.05 + 1e-9]
            return job, min(near, key=lambda n: (n.free_ranks() - job.ranks, free_fin[n.name]))
        return job, min(free, key=lambda n: (free_fin[n.name], n.name))
    return None


def simulate(
    policy: str,
    jobs: list[Job],
    nodes: list[NodeView],
    dur: Duration,
    allowed: Callable[[Job], list[str]] | None = None,
    fallback: bool = True,
) -> Plan:
    """@brief Run a policy on the model without starting anything.

    @param policy Canonical policy name (not ``auto``).
    @param jobs Waiting jobs.
    @param nodes Node views (their ``running`` lists are the cases already running).
    @param dur Duration function.
    @param allowed Tag affinity function.
    @param fallback Allow spill-over to other nodes.
    @return The plan with its predicted makespan.
    """
    sim = [NodeView(n.name, n.safe_ranks, list(n.running), None, n.online, n.stopped) for n in nodes]
    by_name = {n.name: n for n in sim}
    waiting = list(jobs)
    out: list[Assignment] = []
    now = 0.0
    ends: list[float] = [e for n in sim for e, _ in n.running]
    heapq.heapify(ends)
    guard = 0
    while waiting:
        guard += 1
        if guard > 10 * (len(jobs) + 5) ** 2:
            break
        pick = choose(policy, waiting, sim, dur, now, allowed, fallback)
        if pick is None:
            nxt = [e for e in ends if e > now + 1e-9]
            if not nxt:
                break  # nothing fits anywhere
            now = min(nxt)
            for n in sim:
                n.running = [(e, r) for e, r in n.running if e > now + 1e-9]
            ends = [e for e in ends if e > now + 1e-9]
            heapq.heapify(ends)
            continue
        job, node = pick
        end = now + dur(job, node.name, node.used() + job.ranks)
        by_name[node.name].running.append((end, job.ranks))
        heapq.heappush(ends, end)
        out.append(Assignment(job, node.name, now, end))
        waiting.remove(job)
    makespan = max([a.end for a in out] + [e for n in nodes for e, _ in n.running] + [0.0])
    note = "" if not waiting else f"{len(waiting)} job(s) fit no node"
    return Plan(policy, out, makespan, note)


def pick_policy(
    requested: str,
    jobs: list[Job],
    nodes: list[NodeView],
    dur: Duration,
    confidence: float,
    allowed: Callable[[Job], list[str]] | None = None,
    fallback: bool = True,
) -> tuple[str, dict[str, float], str]:
    """@brief Resolve ``auto`` to a concrete policy.

    @param requested Policy name from the settings or the command line.
    @param jobs Waiting jobs (with ``base`` and ``known`` filled in).
    @param nodes Node views.
    @param dur Duration function.
    @param confidence Mean confidence of the estimates (0..1).
    @param allowed Tag affinity function.
    @param fallback Allow spill-over.
    @return ``(policy, predicted makespans by policy, why)``.
    """
    req = canonical(requested)
    if req != "auto":
        return req, {}, f"requested: {req}"
    if not jobs:
        return "fifo", {}, "nothing to schedule"
    known = sum(1 for j in jobs if j.known) / len(jobs)
    if known < MIN_KNOWN_SHARE or confidence < MIN_CONFIDENCE:
        return (
            "fifo",
            {},
            f"history too thin ({known:.0%} of the cases have an estimate, confidence {confidence:.2f}): queue order",
        )
    spans: dict[str, float] = {}
    for p in ("longestFirst", "area", "bestFit", "shortestFirst", "fifo"):
        spans[p] = simulate(p, jobs, nodes, dur, allowed, fallback).makespan
    best = min(spans, key=lambda p: (spans[p], list(spans).index(p)))
    worst = max(spans.values())
    gain = (worst - spans[best]) / worst if worst else 0.0
    if gain < 0.01:
        return best, spans, f"every scheduler predicts about the same lead time; {best} used"
    return best, spans, f"shortest predicted lead time ({gain:.0%} better than the worst policy)"
