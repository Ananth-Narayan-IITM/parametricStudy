"""@file guard.py
@brief The node guard: how the load of a node is smoothed, checked and turned into a state the scheduler obeys.

One place decides, from the same numbers, whether a node may take a new case:

* ``AVAILABLE``  there is room for at least one more rank: ``safe cores - busy cores (ours and other people's)``;
* ``FULL``       our own cases fill the safe ranks, nobody else is the cause;
* ``BUSY``       other people's work leaves no room (the node is *not ours alone* right now);
* ``STALE``      the load data is too old to be trusted;
* ``UNKNOWN``    no valid load reading yet;
* ``PREPARING``  container runtime: the container is being made;
* ``STOPPED``    taken away with ``--stop-node``;
* ``BLOCKED``    a failure that will not go away by itself (container build, ...);
* ``OFFLINE``    no answer from the node;
* ``UNUSABLE``   the node answers but cannot take a case: too little free disk, temp folder not writable.

Running cases are never touched by any state.
"""

from __future__ import annotations

import math
from dataclasses import dataclass, field

AVAILABLE = "AVAILABLE"
FULL = "FULL"
BUSY = "BUSY"
STALE = "STALE"
UNKNOWN = "UNKNOWN"
PREPARING = "PREPARING"
STOPPED = "STOPPED"
BLOCKED = "BLOCKED"
OFFLINE = "OFFLINE"
UNUSABLE = "UNUSABLE"

STATES = (AVAILABLE, FULL, BUSY, PREPARING, STALE, UNKNOWN, STOPPED, BLOCKED, OFFLINE, UNUSABLE)
NO_NEW_CASE = (
    BUSY,
    STALE,
    UNKNOWN,
    STOPPED,
    BLOCKED,
    OFFLINE,
    UNUSABLE,
)  # states in which nothing new is started

WINDOW_SECONDS = 30.0  # readings of this age still count
MAX_SAMPLES = 16
RELEASE_FRACTION = 0.9  # a BUSY node is released when the load is below this fraction of its safe ranks


@dataclass
class LoadWindow:
    """@brief The last readings of other people's load on a node."""

    samples: list[tuple[float, float]] = field(default_factory=list)  # (time, foreign cores)
    peak: float = 0.0

    def add(self, now: float, busy: float, ours: int) -> None:
        """@brief Add a reading.

        @param now Time of the reading.
        @param busy Busy cores measured on the node.
        @param ours Ranks of our own cases running there at that moment.
        """
        foreign = max(0.0, busy - ours)
        self.samples.append((now, foreign))
        self.peak = max(self.peak, foreign)
        cut = now - WINDOW_SECONDS
        self.samples = [s for s in self.samples if s[0] >= cut][-MAX_SAMPLES:]

    def clear(self) -> None:
        """@brief Forget the readings (the node was away, they are no longer true)."""
        self.samples = []

    @property
    def n(self) -> int:
        """@brief Number of readings in the window."""
        return len(self.samples)

    def sustained(self, k: int = 3) -> float:
        """@brief The smallest of the last ``k`` readings (0 while fewer than ``k`` exist).

        A load that is above a limit in *every* one of the last readings is not a burst.
        """
        if len(self.samples) < k:
            return 0.0
        return min(v for _, v in self.samples[-k:])

    def effective(self) -> float:
        """@brief Other people's cores for planning: the larger of the latest reading and the window mean.

        A spike counts for the whole window (a node that just got loaded is not trusted at once), and a drop is
        believed only after the window agrees: a node does not flap between BUSY and AVAILABLE.
        """
        if not self.samples:
            return 0.0
        vals = [v for _, v in self.samples]
        return max(vals[-1], sum(vals) / len(vals))


@dataclass
class Assessment:
    """@brief Result of one assessment of a node."""

    state: str
    free: int  # ranks that may start now (0 unless AVAILABLE)
    room: int  # ranks left inside the safe ranks, before the load guard
    reason: str = ""


def assess(
    *,
    online: bool,
    blocked: str,
    stopped: bool,
    preparing: bool,
    error: str,
    last_good: float,
    now: float,
    stale_after: float,
    cores: int,
    safe_ranks: int,
    ours: int,
    foreign: float,
    margin: int,
    guard_on: bool,
    previous: str,
    unusable: str = "",
) -> Assessment:
    """@brief Decide the state of a node from its numbers.

    @param online Node answered and is usable.
    @param blocked Reason of a lasting failure (empty = none).
    @param stopped Taken away with ``--stop-node``.
    @param preparing Its container is being made.
    @param error Why it is offline.
    @param last_good Time of the last valid load reading (0 = none).
    @param now Time now.
    @param stale_after Readings older than this are stale.
    @param cores Physical cores usable (probe, and the nodes list when it gives fewer).
    @param safe_ranks Ranks the node may run (cores x utilizationTarget).
    @param ours Ranks of our running cases (all of them are reserved, whatever they use right now).
    @param foreign Other people's busy cores (smoothed).
    @param margin ``nodeLoadMargin``: cores kept free.
    @param guard_on ``nodeLoadGuard``.
    @param previous State at the last assessment (for the hysteresis).
    @param unusable Why a node that answers cannot take a case (disk, folder); empty = fine.
    @return The assessment.
    """
    if blocked:
        return Assessment(BLOCKED, 0, 0, blocked)
    if unusable:
        return Assessment(UNUSABLE, 0, 0, unusable)
    if not online:
        return Assessment(OFFLINE, 0, 0, error or "no answer")
    if stopped:
        return Assessment(STOPPED, 0, 0, "taken away with --stop-node")
    if last_good <= 0:
        return Assessment(UNKNOWN, 0, 0, "no valid load reading yet")
    if now - last_good > stale_after:
        return Assessment(STALE, 0, 0, f"last valid reading {now - last_good:.0f} s ago")
    room = max(0, safe_ranks - ours)
    # cores a new case may use: the safe cores minus everything that is busy (ours, reserved in full, and other
    # people's, in whole cores: 0.3 of a core is noise), as the bash engine did; never more than the physical cores allow
    free = (
        max(0, math.floor(min(safe_ranks, cores) - margin - math.floor(foreign + 0.5) - ours))
        if guard_on
        else room
    )
    room_now = min(room, free)
    if preparing:
        return Assessment(PREPARING, 0, room, "container is being prepared")
    if guard_on:
        others_limit = foreign >= 1.0 and free <= room
        if previous == BUSY:
            released = foreign < 1.0 or (room_now >= 1 and foreign + ours <= RELEASE_FRACTION * safe_ranks)
            if not released:
                return Assessment(BUSY, 0, room, f"others use {foreign:.1f} cores")
        elif room_now < 1 and others_limit:
            return Assessment(BUSY, 0, room, f"others use {foreign:.1f} cores")
    if room_now < 1:
        return Assessment(FULL, 0, room, f"our {ours} ranks fill the safe ranks ({safe_ranks})")
    return Assessment(AVAILABLE, room_now, room, "")
