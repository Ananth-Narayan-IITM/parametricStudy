"""@file model.py
@brief Self-correcting timing model: how long does a case take on a node?

The model is the memory of the scheduler.  Every finished case is an
*observation* (tag, node, wall time, parameters, CPU load).  From them the
model learns two things:

* **case cost** ``C(params)`` - seconds on a reference node (speed 1.0) with no
  load, per tag, by a robust weighted regression on the logarithm of the numeric
  parameters (median when there are too few samples);
* **node multiplier** ``m[node]`` - a correction of the calibrated speed so that
  the model agrees with what the node really delivered.

``estimate = C(params) / (speed(node) * slowdown)`` where
``speed = override | calibrated * m``.  The loop is closed in :meth:`Model.observe`:
the prediction made *before* the case is compared with the actual time, the
error is recorded (``mape``), and the model is refitted.  Old observations
fade with a half life; outliers (a node that was suddenly busy) are
down-weighted by a MAD rule; aborted and failed cases never teach anything.

Files (all CSV, atomic writes, shared lock)::

    <study>/paramTimings/observations.csv   append-only history
    <study>/paramTimings/model.csv          learned multipliers and error statistics
    <study>/paramTimings/nodeSpeed.csv      calibrated speeds   (study-specific)
    <study>/paramTimings/contention.csv     slowdown by copies  (study-specific)
    models/default/nodeSpeed.csv            default model of this PC (in the repo)
    models/default/contention.csv
"""

from __future__ import annotations

import itertools
import math
import os
import socket
from collections.abc import Iterable
from dataclasses import dataclass, field
from pathlib import Path

import numpy as np

from .util import append_line, file_lock, now_epoch, read_csv, repair_csv_tail, write_csv

OBS_HEADER = [
    "epoch",
    "tag",
    "case",
    "solver",
    "node",
    "ranks",
    "cells",
    "wall",
    "peakKB",
    "load",
    "status",
    "est",
    "engine",
    "params",
    "cores",
    "busy",
]
SPEED_HEADER = ["node", "speed", "host", "wall", "benchmark", "source", "updated", "samples"]
CONTENTION_HEADER = ["node", "copies", "slowdown", "host"]  # copies = busy cores (see Model.contention)
SPEEDUP_HEADER = ["node", "ranks", "speedup", "host"]
SCALING_HEADER = ["tag", "ranks", "speedup", "wall"]
DEFAULT_SCALING_EXPONENT = 0.85  # speedup ~ ranks**0.85 when nothing was measured (a guess, flagged as such)
MODEL_HEADER = ["kind", "key", "value", "n", "err"]

#: Repo folder of the default model (overridable for tests).
DEFAULT_MODEL_DIR = Path(__file__).resolve().parent.parent / "models" / "default"

M_MIN, M_MAX = 0.2, 5.0  # bounds of the learned multiplier
RECENCY_HALF = 20.0  # newer observations of a node after which an old one counts half
BIAS_GAIN, BIAS_KEEP, BIAS_MAX, BIAS_MIN = (
    0.6,
    0.9,
    math.log(4.0),
    0.18,
)  # integral feedback on a node's recent errors
SHRINK_K = 3.0  # observations needed to trust a node multiplier half way


def my_host() -> str:
    """@brief Short lower-case name of this PC (default-model rows may be tied to it)."""
    return (os.environ.get("PARAMETRICSTUDY_HOST") or socket.gethostname()).split(".")[0].lower()


def parse_params(text: str) -> dict[str, str]:
    """@brief Parse ``A=1;B=2`` into a dictionary."""
    out: dict[str, str] = {}
    for part in (text or "").split(";"):
        if "=" in part:
            k, v = part.split("=", 1)
            out[k] = v
    return out


def params_string(names: Iterable[str], values: Iterable[str]) -> str:
    """@brief Inverse of :func:`parse_params` (``,`` and ``;`` in values are replaced)."""
    return ";".join(f"{n}={str(v).replace(',', '_').replace(';', '_')}" for n, v in zip(names, values))


def _num(text: str) -> float | None:
    """@brief Parse a float; ``None`` when not numeric."""
    try:
        v = float(text)
    except (TypeError, ValueError):
        return None
    return v if math.isfinite(v) else None


@dataclass
class Obs:
    """@brief One finished case."""

    epoch: float
    tag: str
    case: str
    node: str
    wall: float
    ranks: int = 1
    solver: str = ""
    cells: str = ""
    peak_kb: str = ""
    load: float = 0.0
    status: str = "DONE"
    est: float = 0.0
    engine: str = "py"
    params: dict[str, str] = field(default_factory=dict)
    cores: int = 0
    busy: float = 0.0  # mean busy cores of the node while the case ran (ours and other people's)

    def row(self) -> dict[str, object]:
        """@brief CSV row."""
        return {
            "epoch": int(self.epoch),
            "tag": self.tag,
            "case": self.case,
            "solver": self.solver,
            "node": self.node,
            "ranks": self.ranks,
            "cells": self.cells,
            "wall": f"{self.wall:.3f}",
            "peakKB": self.peak_kb,
            "load": f"{self.load:.2f}",
            "status": self.status,
            "est": f"{self.est:.3f}" if self.est else "",
            "engine": self.engine,
            "params": ";".join(f"{k}={v}" for k, v in self.params.items()),
            "cores": self.cores or "",
            "busy": f"{self.busy:.2f}" if self.busy else "",
        }

    @staticmethod
    def from_row(r: dict[str, str]) -> "Obs | None":
        """@brief Parse a CSV row; ``None`` for a damaged row."""
        wall, epoch = _num(r.get("wall", "")), _num(r.get("epoch", ""))
        if wall is None or epoch is None:
            return None
        return Obs(
            epoch=epoch,
            tag=r.get("tag", ""),
            case=r.get("case", ""),
            node=r.get("node", "") or "local",
            wall=wall,
            ranks=int(_num(r.get("ranks", "")) or 1),
            solver=r.get("solver", ""),
            cells=r.get("cells", ""),
            peak_kb=r.get("peakKB", ""),
            load=_num(r.get("load", "")) or 0.0,
            status=r.get("status", "DONE"),
            est=_num(r.get("est", "")) or 0.0,
            engine=r.get("engine", ""),
            params=parse_params(r.get("params", "")),
            cores=int(_num(r.get("cores", "")) or 0),
            busy=_num(r.get("busy", "")) or 0.0,
        )


@dataclass
class Estimate:
    """@brief A prediction with its reliability."""

    seconds: float
    confidence: float  # 0 (nothing known) .. 1 (many consistent samples)
    samples: int = 0
    source: str = "none"


def _wmedian(values: list[float], weights: list[float]) -> float:
    """@brief Weighted median."""
    order = sorted(range(len(values)), key=lambda i: values[i])
    total = sum(weights)
    acc = 0.0
    for i in order:
        acc += weights[i]
        if acc >= total / 2:
            return values[i]
    return values[order[-1]]


class TagCost:
    """@brief Fitted cost function of one tag (reference node, no load)."""

    def __init__(self, names: list[str], xs: np.ndarray, logc: np.ndarray, w: np.ndarray, min_samples: int):
        """@brief Fit.

        @param names Numeric parameter names used as features.
        @param xs Matrix of ``log(parameter)`` values, one row per sample.
        @param logc ``log(normalized wall time)`` per sample.
        @param w Sample weights (time decay and outlier down-weighting).
        @param min_samples Samples needed before the regression is used.
        """
        self.names = names
        self.n = len(logc)
        self.median = float(np.exp(_wmedian(list(logc), list(w)))) if self.n else 0.0
        self.lo = float(np.exp(logc.min())) if self.n else 0.0
        self.hi = float(np.exp(logc.max())) if self.n else 0.0
        self.beta: np.ndarray | None = None
        self.sigma = 0.0
        if self.n:
            resid = logc - np.log(self.median)
            self.sigma = float(np.sqrt(np.average(resid**2, weights=w)))
        if names and self.n >= max(min_samples, len(names) + 2) and np.ptp(xs, axis=0).max() > 1e-9:
            x = np.hstack([np.ones((self.n, 1)), xs])
            sw = np.sqrt(w)[:, None]
            lam = 1e-3 * np.eye(x.shape[1])
            lam[0, 0] = 0.0
            try:
                beta = np.linalg.solve((x * sw).T @ (x * sw) + lam, (x * sw).T @ (logc * sw[:, 0]))
                res = logc - x @ beta
                self.beta = beta
                self.sigma = float(np.sqrt(np.average(res**2, weights=w)))
            except np.linalg.LinAlgError:
                self.beta = None

    def predict(self, feats: list[float] | None) -> float:
        """@brief Cost of a case on the reference node.

        @param feats ``log`` of the numeric parameters in :attr:`names` order, or ``None``.
        @return Seconds (clipped to a sane multiple of what was ever seen).
        """
        if self.beta is not None and feats is not None:
            v = float(np.exp(self.beta[0] + float(np.dot(self.beta[1:], feats))))
            return min(max(v, self.lo / 3.0), self.hi * 3.0)
        return self.median


class Model:
    """@brief Timing model with feedback."""

    def __init__(
        self,
        directory: Path,
        default_dir: Path | None = None,
        overrides: dict[str, float] | None = None,
        half_life_days: float = 90.0,
        min_samples: int = 5,
        host: str | None = None,
    ):
        """@brief Open (and load) a model.

        @param directory Study folder ``paramTimings``.
        @param default_dir Default model folder of this PC (repo ``models/default``).
        @param overrides User speeds from ``nodeSpeed.conf``; they always win.
        @param half_life_days Age after which an observation counts half.
        @param min_samples Samples per tag before estimates are trusted.
        @param host Name of this PC (default: the real host name).
        """
        self.dir = Path(directory)
        env = os.environ.get("PARAMETRIC_MODEL_DIR")
        self.default_dir = Path(default_dir or env or DEFAULT_MODEL_DIR)
        self.overrides = dict(overrides or {})
        self.half_life = half_life_days
        self.min_samples = max(1, min_samples)
        self.host = host or my_host()
        self.obs: list[Obs] = []
        self.mult: dict[str, float] = {}
        self.bias: dict[str, float] = {}  # node -> log correction learned from recent prediction errors
        self.node_err: dict[str, tuple[float, int]] = {}  # node -> (mape, n)
        self.costs: dict[str, TagCost] = {}
        self._tag_features: dict[str, list[str]] = {}
        self._recent_errors: list[float] = []
        self.revision = 0  # grows with every refit: the scheduler re-plans when it changes
        self.tag_ranks: dict[str, int] = {}  # ranks at which a tag's cost is stated (newest observation)
        self.tag_scaling: dict[str, list[tuple[int, float]]] = {}
        self._tables: dict[str, list[tuple[int, float]]] = {}
        self.load()

    # ---- files -----------------------------------------------------
    @property
    def obs_file(self) -> Path:
        """@brief ``observations.csv``."""
        return self.dir / "observations.csv"

    def load(self) -> None:
        """@brief (Re)read all files and refit.

        A damaged observation row is skipped, never fatal.
        """
        self.repaired = repair_csv_tail(self.obs_file)  # a power cut in the middle of an append
        self.obs = [o for o in (Obs.from_row(r) for r in read_csv(self.obs_file)) if o is not None]
        self.tag_scaling = {}
        for r in read_csv(self.dir / "scaling.csv"):
            p, sp = _num(r.get("ranks", "")), _num(r.get("speedup", ""))
            if r.get("tag") and p and sp:
                self.tag_scaling.setdefault(r["tag"], []).append((int(p), sp))
        self._refit()

    def _calibrated(self) -> dict[str, float]:
        """@brief Calibrated raw speeds: the study's own file wins over the default model, per node."""
        out: dict[str, float] = {}
        for path, own in ((self.default_dir / "nodeSpeed.csv", False), (self.dir / "nodeSpeed.csv", True)):
            for r in read_csv(path):
                v = _num(r.get("speed", ""))
                host = (r.get("host") or "").lower()
                if v and v > 0 and (own or not host or host == self.host):
                    out[r["node"]] = v
        return out

    def _table(self, name: str, node: str, xcol: str, ycol: str) -> list[tuple[int, float]]:
        """@brief ``(x, y)`` points of a calibration table for a node (study first, else default); cached until refit."""
        key = f"{name}|{node}"
        if key in self._tables:
            return self._tables[key]
        out: list[tuple[int, float]] = []
        for path in (self.dir / name, self.default_dir / name):
            pts = []
            for r in read_csv(path):
                host = (r.get("host") or "").lower()
                c, v = _num(r.get(xcol, "")), _num(r.get(ycol, ""))
                if (
                    r.get("node") == node
                    and c
                    and v
                    and (not host or host == self.host or path.parent == self.dir)
                ):
                    pts.append((int(c), max(1e-3, v)))
            if pts:
                out = sorted(pts)
                break
        self._tables[key] = out
        return out

    def _contention_table(self, node: str) -> list[tuple[int, float]]:
        """@brief ``(busy cores, slowdown)`` points of a node (study first, else default)."""
        return [(c, max(1.0, v)) for c, v in self._table("contention.csv", node, "copies", "slowdown")]

    def rank_speedup(self, ranks: int, node: str | None = None, tag: str | None = None) -> tuple[float, str]:
        """@brief Speedup of a ``ranks``-rank run against a 1-rank run (1.0 for one rank).

        Order of trust: the measured scaling of the tag (core screening), then the calibration of the node
        (``-C``: ``speedup.csv``), then ``ranks ** 0.85`` as an assumption.

        @param ranks Ranks of the run.
        @param node Node name (``None`` = no node specific table).
        @param tag Tag name (``None`` = no tag table).
        @return ``(speedup, source)`` with source ``tag``, ``node`` or ``assumed``.
        """
        r = max(1, int(ranks))
        pts = self.tag_scaling.get(tag or "")
        src = "tag"
        if not pts and node:
            pts = self._table("speedup.csv", node, "ranks", "speedup")
            src = "node"
        if pts:
            pts = sorted({(1, 1.0), *pts})
            if r <= pts[-1][0]:
                return max(1.0, _interp(pts, float(r))), src
            last_r, last_s = pts[-1]
            return last_s * (r / last_r) ** 0.7, src  # beyond what was measured: growing more slowly
        return float(r) ** DEFAULT_SCALING_EXPONENT, "assumed"

    # ---- speeds ----------------------------------------------------
    def calibrated_speed(self, node: str) -> float | None:
        """@brief The measured speed of a node (no learning, no override), or ``None``."""
        return self._calibrated().get(node)

    def speed(self, node: str) -> float:
        """@brief Speed factor used for planning (1.0 = reference).

        @param node Node name.
        @return ``override`` if given, else ``calibrated * learned multiplier``.
        """
        if node in self.overrides:
            return self.overrides[node]
        return (self._calibrated().get(node) or 1.0) * self.mult.get(node, 1.0)

    def speed_source(self, node: str) -> str:
        """@brief Where :meth:`speed` comes from: ``nodeSpeed.conf``, ``calibrated``, ``learned`` ..."""
        if node in self.overrides:
            return "nodeSpeed.conf"
        base = "default 1.0"
        for path in (self.dir / "nodeSpeed.csv", self.default_dir / "nodeSpeed.csv"):
            row = next((r for r in read_csv(path) if r.get("node") == node), None)
            if row and _num(row.get("speed", "")):
                if path.parent == self.dir:
                    base = "calibrated"
                else:
                    base = "default model" + (" (learned)" if row.get("source") == "learned" else "")
                break
        if node in self.mult and abs(self.mult[node] - 1.0) > 1e-3:
            return f"{base} + feedback" if base != "default 1.0" else "learned"
        return base

    def contention(self, node: str, total: float, own: float, cores: int = 0) -> float:
        """@brief Factor by which a case of ``own`` ranks is slower with ``total`` busy cores than when it ran alone.

        ``contention.csv`` holds the measured slowdown against busy cores (memory bandwidth, caches, turbo clocks).
        The factor is the value at the busy cores of now divided by the value at the cores of this case alone,
        because the learned cost of a case already contains the contention of its own ranks.  Beyond the physical
        cores the factor grows with the over-subscription.

        @param node Node name.
        @param total Busy cores in total: ours (this case included) and other people's.
        @param own Ranks of this case.
        @param cores Physical cores of the node (0 = unknown, no over-subscription term).
        @return Factor >= 1.
        """
        total = max(1.0, float(total))
        own = max(1.0, float(own))
        f = 1.0
        pts = self._contention_table(node)
        if pts and total > own:
            f = max(1.0, _interp(pts, total) / max(1e-9, _interp(pts, own)))
        if cores > 0 and total > cores:
            f *= total / cores
        return f

    def slowdown(
        self,
        node: str,
        copies: int = 1,
        busy: float = 0.0,
        cores: int = 0,
        ranks: int = 1,
        our_ranks: int | None = None,
    ) -> float:
        """@brief :meth:`contention` for a case that starts next to ``copies`` cases of ``ranks`` ranks.

        @param node Node name.
        @param copies Our cases that run there, including this one.
        @param busy Busy cores caused by *others* (foreign load).
        @param cores Physical cores of the node (0 = unknown, no over-subscription term).
        @param ranks Ranks of this case.
        @param our_ranks Ranks of all our cases there including this one (overrides ``copies * ranks``).
        @return Factor >= 1.
        """
        ours = our_ranks if our_ranks is not None else max(1, copies) * max(1, ranks)
        return self.contention(node, busy + ours, float(max(1, ranks)), cores)

    def node_factor(self, node: str) -> float:
        """@brief Multiplier of the reference time on a node, alone: ``exp(feedback bias) / speed``."""
        return math.exp(self.bias.get(node, 0.0)) / self.speed(node)

    # ---- estimation ------------------------------------------------
    def estimate(
        self,
        tag: str,
        params: dict[str, str],
        node: str | None,
        copies: int = 1,
        busy: float = 0.0,
        cores: int = 0,
        ranks: int | None = None,
        our_ranks: int | None = None,
    ) -> Estimate:
        """@brief Predict the wall time of a case on a node.

        ``cost(tag, params, ranks) * node_factor * contention``.  The cost is stated for the ranks of the newest
        observation of the tag and converted to ``ranks`` with the rank speedup (:meth:`rank_speedup`).

        @param tag Tag name.
        @param params Parameter values of the case.
        @param node Node name (``None``: the reference node, alone).
        @param copies Our cases on the node including this one.
        @param busy Foreign busy cores on the node.
        @param cores Physical cores of the node.
        @param ranks Ranks of the case (default: the ranks the tag was learned with).
        @param our_ranks Ranks of all our cases on the node including this one (overrides ``copies * ranks``).
        @return Estimate; ``confidence`` is 0 when nothing is known.
        """
        c = self.costs.get(tag)
        if c is None or c.n == 0:
            return Estimate(0.0, 0.0, 0, "none")
        feats = self._features(tag, params)
        base = c.predict(feats)
        r_ref = self.tag_ranks.get(tag, ranks or 1)
        r = ranks or r_ref
        scale_src = ""
        if r != r_ref:  # the tag was learned with other ranks: convert with the speedup
            s_ref, src1 = self.rank_speedup(r_ref, node, tag)
            s_new, src2 = self.rank_speedup(r, node, tag)
            base *= s_ref / s_new
            scale_src = src2 if src1 == src2 else "assumed"
        if node is None:  # cost on the reference node, alone
            sec = base
        else:
            sec = base * self.node_factor(node) * self.slowdown(node, copies, busy, cores, r, our_ranks)
        conf = (c.n / (c.n + self.min_samples)) * math.exp(-min(c.sigma, 3.0))
        if c.n < self.min_samples:
            conf *= 0.5
        if self.is_drifting():
            conf *= 0.6
        if scale_src == "assumed":
            conf *= 0.6  # converted with a guess
        src = "regression" if c.beta is not None and feats is not None else "median"
        if scale_src:
            src += f", ranks {r_ref}->{r} ({scale_src})"
        return Estimate(sec, max(0.0, min(1.0, conf)), c.n, src)

    def _features(self, tag: str, params: dict[str, str]) -> list[float] | None:
        """@brief ``log`` of the tag's numeric parameters for one case."""
        names = self._tag_features.get(tag, [])
        feats: list[float] = []
        for n in names:
            v = _num(params.get(n, ""))
            if v is None or v <= 0:
                return None
            feats.append(math.log(v))
        return feats

    # ---- feedback --------------------------------------------------
    def observe(self, o: Obs, persist: bool = True) -> None:
        """@brief Learn from a finished case (the feedback step).

        Only ``DONE`` cases with a positive wall time teach the model.  The
        prediction made now (before this case is added) is compared with the
        truth, the error is stored, then the model is refitted.

        @param o The observation.
        @param persist Write the files (tests may switch it off).
        """
        valid = o.status == "DONE" and o.wall > 0
        if valid:
            e = self.estimate(o.tag, o.params, o.node, busy=0.0)
            if o.est <= 0 and e.seconds > 0:
                o.est = e.seconds
            if o.est > 0:
                err = abs(math.log(o.est / o.wall))
                self._recent_errors = ([*self._recent_errors, err])[-8:]
        if persist:
            if not self.obs_file.is_file():
                write_csv(self.obs_file, OBS_HEADER, [])
            append_line(self.obs_file, _csv_line(o.row()))
        self.obs.append(o)
        self._refit()
        if persist:
            self.save()

    def is_drifting(self) -> bool:
        """@brief ``True`` when the latest predictions were all far off (model is stale).

        Used to lower the confidence so the scheduler does not over-trust it.
        """
        r = self._recent_errors
        return len(r) >= 5 and all(e > math.log(1.5) for e in r[-5:])

    def forget(self, tags: Iterable[str] | None = None, nodes: Iterable[str] | None = None) -> int:
        """@brief Drop observations.

        @param tags Only these tags (``None`` = any).
        @param nodes Only these nodes (``None`` = any).
        @return Number of dropped observations.
        """
        tg = set(tags) if tags else None
        nd = set(nodes) if nodes else None
        keep = [o for o in self.obs if not ((tg is None or o.tag in tg) and (nd is None or o.node in nd))]
        n = len(self.obs) - len(keep)
        self.obs = keep
        write_csv(self.obs_file, OBS_HEADER, [o.row() for o in keep])
        self._refit()
        self.save()
        return n

    def set_status(self, tag: str, case: str, status: str) -> bool:
        """@brief Follow a hand-made status change (``--toggle``) in the history of the case.

        The newest observation of the case gets the new status: a case set to ``FAILED`` stops teaching
        the model, a case set to ``DONE`` starts to (the user judged the run to be valid).

        @param tag Tag of the case.
        @param case Case name.
        @param status ``DONE`` or ``FAILED``.
        @return True when an observation was changed.
        """
        for o in reversed(self.obs):
            if o.tag == tag and o.case == case:
                if o.status == status:
                    return False
                o.status = status
                write_csv(self.obs_file, OBS_HEADER, [x.row() for x in self.obs])
                self._refit()
                self.save()
                return True
        return False

    def rename_cases(self, tag: str, mapping: dict[str, str]) -> None:
        """@brief Follow a case renumbering in the history.

        @param tag Tag whose cases were renamed.
        @param mapping Old to new case name.
        """
        changed = False
        for o in self.obs:
            if o.tag == tag and o.case in mapping:
                o.case = mapping[o.case]
                changed = True
        if changed:
            write_csv(self.obs_file, OBS_HEADER, [o.row() for o in self.obs])

    # ---- fitting -----------------------------------------------------
    def _obs_slowdown(self, o: Obs) -> float:
        """@brief How much slower than alone a case ran: from the busy cores it saw, else from the load average."""
        if o.busy > 0:
            return self.contention(o.node, o.busy, float(max(1, o.ranks)), o.cores)
        return max(1.0, o.load / o.cores) if o.cores and o.load else 1.0

    def _valid(self) -> list[Obs]:
        """@brief Observations that may teach the model."""
        return [o for o in self.obs if o.status == "DONE" and o.wall > 0 and math.isfinite(o.wall)]

    def _weights(self, obs: list[Obs]) -> np.ndarray:
        """@brief Weights: time decay (half life in days) times recency on the same node.

        The recency factor halves every ``RECENCY_HALF`` newer observations of
        the node, so the model follows a lasting change (new CPU governor, a
        noisy neighbour) within a few cases while a single outlier cannot.
        """
        now = now_epoch()
        age = np.array([max(0.0, now - o.epoch) / 86400.0 for o in obs])
        w = np.power(0.5, age / self.half_life)
        by_node: dict[str, list[int]] = {}
        for i, o in enumerate(obs):
            by_node.setdefault(o.node, []).append(i)
        for idx in by_node.values():
            for rank, i in enumerate(sorted(idx, key=lambda k: -obs[k].epoch)):
                w[i] *= 0.5 ** (rank / RECENCY_HALF)
        return w

    def _refit(self) -> None:
        """@brief Estimate node multipliers and the cost function of every tag.

        Alternates (three rounds) between the cost of the cases given the node
        speeds and the node speeds given the cost of the cases.  Only tags that
        were run on at least two nodes say anything about the *relative* speed
        of nodes; a node that is the only witness of its tags keeps ``m = 1``.
        """
        self.revision += 1
        self._tables = {}
        self.tag_ranks = {}
        valid = self._valid()
        self.costs = {}
        self._tag_features = {}
        self.mult = {}
        self.node_err = {}
        self.bias = {}
        if not valid:
            return
        cal = self._calibrated()
        w_all = self._weights(valid)
        by_tag: dict[str, list[int]] = {}
        for i, o in enumerate(valid):
            by_tag.setdefault(o.tag, []).append(i)
        for tag, idx in by_tag.items():
            names = sorted(
                n
                for n in {k for i in idx for k in valid[i].params}
                if all((_num(valid[i].params.get(n, "")) or 0) > 0 for i in idx)
            )
            self._tag_features[tag] = names
        multi_tags = {t for t, idx in by_tag.items() if len({valid[i].node for i in idx}) >= 2}
        multi_nodes = sorted({valid[i].node for t in multi_tags for i in by_tag[t]})
        slow = np.array([self._obs_slowdown(o) for o in valid])
        # a tag is stated for the ranks of its newest observation; older ones are converted
        self.tag_ranks = {}
        for i in sorted(range(len(valid)), key=lambda k: valid[k].epoch):
            self.tag_ranks[valid[i].tag] = max(1, valid[i].ranks)
        rank_scale = np.array(
            [
                self.rank_speedup(valid[i].ranks, valid[i].node, valid[i].tag)[0]
                / self.rank_speedup(self.tag_ranks[valid[i].tag], valid[i].node, valid[i].tag)[0]
                for i in range(len(valid))
            ]
        )
        m: dict[str, float] = {}
        for _ in range(3):
            costs: dict[str, TagCost] = {}
            logres: dict[int, float] = {}
            for tag, idx in by_tag.items():
                c_obs = np.array(
                    [
                        valid[i].wall * self._speed_with(valid[i].node, cal, m) / slow[i] * rank_scale[i]
                        for i in idx
                    ]
                )
                logc = np.log(np.maximum(c_obs, 1e-6))
                w = w_all[idx].copy()
                med = _wmedian(list(logc), list(w))
                dev = np.abs(logc - med)
                mad = float(np.median(dev)) or 1e-9
                # outliers: more than 3.5 robust sigmas (only meaningful with a spread)
                w = np.where(dev > 3.5 * 1.4826 * mad + 0.7, w * 0.1, w)
                nf = len(self._tag_features[tag])
                xs = np.array(
                    [[math.log(float(valid[i].params[n])) for n in self._tag_features[tag]] for i in idx]
                ).reshape(len(idx), nf)
                tc = TagCost(self._tag_features[tag], xs, logc, w, self.min_samples)
                costs[tag] = tc
                if tag in multi_tags:
                    for k, i in enumerate(idx):
                        pred = tc.predict(list(xs[k]) if nf else None)
                        logres[i] = math.log(max(c_obs[k], 1e-6)) - math.log(max(pred, 1e-6))
            self.costs = costs
            # a node whose cases came out cheaper than the consensus was slower than assumed
            for n in multi_nodes:
                ii = [i for i in logres if valid[i].node == n]
                if ii:
                    med = _wmedian([logres[i] for i in ii], [float(w_all[i]) for i in ii])
                    m[n] = float(min(M_MAX, max(M_MIN, m.get(n, 1.0) * math.exp(-med))))
        # only the ratios are known: keep the scale by a geometric mean of 1 (unless a user override
        # of a participating node already fixes the scale)
        free = [n for n in multi_nodes if n not in self.overrides]
        if m and free and not any(n in self.overrides for n in multi_nodes):
            gm = math.exp(sum(math.log(m[n]) for n in free) / len(free))
            m = {n: v / gm for n, v in m.items()}
        counts = {n: sum(1 for o in valid if o.node == n) for n in m}
        m = {n: math.exp(math.log(v) * counts[n] / (counts[n] + SHRINK_K)) for n, v in m.items()}
        self.mult = {n: v for n, v in m.items() if n not in self.overrides}
        # feedback: replay the stored predictions of every node in time order (integral control:
        # the correction grows while the predictions are consistently off and fades when they are not)
        seen: dict[str, int] = {}
        recent: dict[str, list[float]] = {}
        for o in sorted(valid, key=lambda x: x.epoch):
            seen[o.tag] = seen.get(o.tag, 0) + 1
            b = self.bias.get(o.node, 0.0) * BIAS_KEEP
            # a prediction made with fewer than min_samples cases of its tag was a guess: no lesson in it
            if o.est > 0 and seen[o.tag] > self.min_samples:
                last = ([*recent.get(o.node, []), math.log(o.wall / o.est)])[-3:]
                recent[o.node] = last
                # act only on a consistent miss (three in a row, same direction): one outlier is not a trend
                if (len(last) == 3 and all(e > BIAS_MIN for e in last)) or (
                    len(last) == 3 and all(e < -BIAS_MIN for e in last)
                ):
                    b += BIAS_GAIN * sorted(last)[1]
            self.bias[o.node] = max(-BIAS_MAX, min(BIAS_MAX, b))
        # error statistics from the stored predictions
        errs: dict[str, list[float]] = {}
        for o in valid:
            if o.est > 0:
                errs.setdefault(o.node, []).append(abs(o.est - o.wall) / o.wall)
        self.node_err = {n: (float(np.mean(v[-20:])), len(v)) for n, v in errs.items()}

    def _speed_with(self, node: str, cal: dict[str, float], m: dict[str, float]) -> float:
        """@brief Speed using a trial multiplier ``m`` (override wins and is never scaled)."""
        if node in self.overrides:
            return self.overrides[node]
        return cal.get(node, 1.0) * m.get(node, 1.0)

    # ---- persistence ---------------------------------------------------
    def save(self) -> None:
        """@brief Write ``model.csv`` (multipliers, error statistics, tag costs)."""
        rows: list[dict[str, object]] = []
        for n, v in sorted(self.mult.items()):
            err, cnt = self.node_err.get(n, (0.0, 0))
            rows.append({"kind": "node", "key": n, "value": f"{v:.4f}", "n": cnt, "err": f"{err:.3f}"})
        for t, c in sorted(self.costs.items()):
            rows.append(
                {"kind": "tag", "key": t, "value": f"{c.median:.1f}", "n": c.n, "err": f"{c.sigma:.3f}"}
            )
        with file_lock(self.dir / ".lock"):
            write_csv(self.dir / "model.csv", MODEL_HEADER, rows)

    def mape(self, node: str) -> tuple[float, int]:
        """@brief Mean absolute percentage error of recent predictions for a node.

        @return ``(error fraction, samples)``.
        """
        return self.node_err.get(node, (0.0, 0))

    def counts(self) -> dict[str, int]:
        """@brief Valid observations per tag."""
        out: dict[str, int] = {}
        for o in self._valid():
            out[o.tag] = out.get(o.tag, 0) + 1
        return out

    # ---- calibration storage -------------------------------------------
    def store_calibration(
        self,
        speeds: dict[str, tuple[float, float]],
        contention: dict[str, list[tuple[int, float]]],
        benchmark: str,
        default: bool = False,
        speedup: dict[str, list[tuple[int, float]]] | None = None,
    ) -> Path:
        """@brief Store a calibration result.

        @param speeds Node to ``(speed, wall seconds)`` (speed 1.0 = fastest).
        @param contention Node to ``(busy cores, slowdown)`` points.
        @param speedup Node to ``(ranks, speedup)`` points (a run with that many ranks against one rank).
        @param benchmark Name of the benchmark case.
        @param default Write to the default model of this PC instead of the study.
        @return Folder written.
        """
        target = self.default_dir if default else self.dir
        stamp = now_epoch()
        host_for = lambda n: self.host if n == "local" else ""  # noqa: E731
        sp = {r["node"]: r for r in read_csv(target / "nodeSpeed.csv")}
        for n, (s, w) in speeds.items():
            sp[n] = {
                "node": n,
                "speed": f"{s:.4f}",
                "host": host_for(n),
                "wall": f"{w:.1f}",
                "benchmark": benchmark,
                "source": "calibrated",
                "updated": stamp,
                "samples": "",
            }
        ct = [r for r in read_csv(target / "contention.csv") if r["node"] not in contention]
        for n, pts in contention.items():
            ct += [
                {"node": n, "copies": c, "slowdown": f"{max(1.0, s):.3f}", "host": host_for(n)}
                for c, s in pts
            ]
        sup = [r for r in read_csv(target / "speedup.csv") if r["node"] not in (speedup or {})]
        for n, pts in (speedup or {}).items():
            sup += [{"node": n, "ranks": p, "speedup": f"{v:.3f}", "host": host_for(n)} for p, v in pts]
        with file_lock(target / ".lock"):
            write_csv(target / "nodeSpeed.csv", SPEED_HEADER, list(sp.values()))
            write_csv(target / "contention.csv", CONTENTION_HEADER, ct)
            if speedup is not None:
                write_csv(target / "speedup.csv", SPEEDUP_HEADER, sup)
        self._refit()
        return target

    def store_tag_scaling(self, tag: str, points: list[tuple[int, float]], walls: dict[int, float]) -> None:
        """@brief Keep the measured scaling of a tag (core screening): ``(ranks, speedup)`` against one rank.

        The scheduler then converts the cost of a tag to other rank counts with these numbers instead of the
        node calibration (a solver scales differently from the benchmark).

        @param tag Tag name.
        @param points ``(ranks, speedup)`` points, speedup 1.0 at one rank.
        @param walls Seconds measured for each rank count.
        """
        rows = [r for r in read_csv(self.dir / "scaling.csv") if r.get("tag") != tag]
        rows += [
            {"tag": tag, "ranks": p, "speedup": f"{v:.3f}", "wall": f"{walls.get(p, 0.0):.1f}"}
            for p, v in points
        ]
        with file_lock(self.dir / ".lock"):
            write_csv(self.dir / "scaling.csv", SCALING_HEADER, rows)
        self.tag_scaling[tag] = sorted(points)
        self._refit()

    def sync_default(self, min_obs: int = 3) -> list[str]:
        """@brief Fold what was learned into the default model of this PC.

        A node row is updated only when the node has at least ``min_obs`` valid
        observations; the new speed is ``calibrated * multiplier``.  Rows of other
        nodes are not touched.  The change is blended 50/50 with the old value so
        a single bad day cannot ruin the default model.

        @param min_obs Observations per node required.
        @return Names of the nodes that were updated.
        """
        counts: dict[str, int] = {}
        for o in self._valid():
            counts[o.node] = counts.get(o.node, 0) + 1
        target = self.default_dir
        with file_lock(target / ".lock"):
            rows = {r["node"]: r for r in read_csv(target / "nodeSpeed.csv")}
            changed: list[str] = []
            for n, cnt in counts.items():
                if cnt < min_obs or n in self.overrides:
                    continue
                learned = self.speed(n)
                old = _num(rows.get(n, {}).get("speed", ""))
                if old is None and abs(self.mult.get(n, 1.0) - 1.0) < 0.02:
                    continue  # nothing was learned about this node (e.g. a single-node study): no row from thin air
                new = learned if old is None else math.sqrt(old * learned)
                rows[n] = {
                    "node": n,
                    "speed": f"{new:.4f}",
                    "host": self.host if n == "local" else rows.get(n, {}).get("host", ""),
                    "wall": rows.get(n, {}).get("wall", ""),
                    "benchmark": rows.get(n, {}).get("benchmark", ""),
                    "source": "learned",
                    "updated": now_epoch(),
                    "samples": cnt,
                }
                changed.append(n)
            if changed:
                write_csv(target / "nodeSpeed.csv", SPEED_HEADER, list(rows.values()))
        if changed:
            self._refit()
        return changed

    def forget_calibration(self, default: bool, nodes: Iterable[str] | None = None) -> None:
        """@brief Remove calibrated speeds and contention (all nodes or some).

        @param default Act on the default model of this PC instead of the study.
        @param nodes Node names; ``None`` for all.
        """
        target = self.default_dir if default else self.dir
        nd = set(nodes) if nodes else None
        for name, header in (
            ("nodeSpeed.csv", SPEED_HEADER),
            ("contention.csv", CONTENTION_HEADER),
            ("speedup.csv", SPEEDUP_HEADER),
        ):
            rows = [r for r in read_csv(target / name) if nd is not None and r["node"] not in nd]
            if (target / name).exists():
                write_csv(target / name, header, rows)
        self._refit()


def _interp(points: list[tuple[int, float]], x: float) -> float:
    """@brief Linear interpolation (clamped, extrapolating flat) of ``(x, y)`` points."""
    pts = sorted(points)
    if x <= pts[0][0]:
        return pts[0][1]
    if x >= pts[-1][0]:
        return pts[-1][1]
    for (x0, y0), (x1, y1) in itertools.pairwise(pts):
        if x0 <= x <= x1:
            return y0 + (y1 - y0) * (x - x0) / (x1 - x0)
    return pts[-1][1]


def _csv_line(row: dict[str, object]) -> str:
    """@brief One CSV line for an observation row (header order)."""
    import csv
    import io

    buf = io.StringIO()
    csv.writer(buf, lineterminator="").writerow(
        ["" if row.get(h) is None else row.get(h) for h in OBS_HEADER]
    )
    return buf.getvalue()
