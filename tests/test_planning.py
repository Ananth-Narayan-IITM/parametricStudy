"""@file test_planning.py
@brief Tests of the rank-aware model, the duration function and the re-planning."""

import time

from conftest import make_suite

from parametricStudy.config import Study
from parametricStudy.engine import Engine
from parametricStudy.model import Model, Obs
from parametricStudy.scheduler import Job
from parametricStudy.ui import UI
from parametricStudy.util import write_csv


def mk(tmp_path):
    return Model(tmp_path / "model", host="h", default_dir=tmp_path / "default")


def learn(m, ranks, wall=100.0, n=6, node="a"):
    for i in range(n):
        m.observe(Obs(time.time() - (n - i), "t", f"c{i}", node, wall, ranks, params={}), persist=False)


def test_revision_grows_with_every_correction(tmp_path):
    m = mk(tmp_path)
    r0 = m.revision
    learn(m, 1, n=1)
    assert m.revision > r0


def test_rank_speedup_prefers_tag_then_node_then_assumption(tmp_path):
    m = mk(tmp_path)
    s, src = m.rank_speedup(4, "a")
    assert src == "assumed" and 1 < s < 4
    write_csv(
        m.dir / "speedup.csv",
        ["node", "ranks", "speedup", "host"],
        [{"node": "a", "ranks": 4, "speedup": "3.5", "host": "h"}],
    )
    m._refit()
    s, src = m.rank_speedup(4, "a")
    assert src == "node" and abs(s - 3.5) < 1e-6
    m.store_tag_scaling("t", [(1, 1.0), (4, 2.0)], {1: 40, 4: 20})
    s, src = m.rank_speedup(4, "a", "t")
    assert src == "tag" and abs(s - 2.0) < 1e-6
    assert m.rank_speedup(1, "a")[0] == 1.0


def test_cost_learned_at_one_rank_is_converted_to_other_ranks(tmp_path):
    m = mk(tmp_path)
    learn(m, 1, 100.0)
    m.store_tag_scaling("t", [(1, 1.0), (4, 2.0)], {})
    e1 = m.estimate("t", {}, None, ranks=1)
    e4 = m.estimate("t", {}, None, ranks=4)
    assert abs(e1.seconds - 100.0) < 5
    assert abs(e4.seconds - 50.0) < 3 and "1->4" in e4.source


def test_contention_is_one_alone_and_grows_with_busy_cores(tmp_path):
    m = mk(tmp_path)
    write_csv(
        m.dir / "contention.csv",
        ["node", "copies", "slowdown", "host"],
        [{"node": "a", "copies": c, "slowdown": s, "host": "h"} for c, s in ((1, 1.0), (4, 1.2), (8, 1.6))],
    )
    m._refit()
    assert m.contention("a", 1, 1, 8) == 1.0
    assert abs(m.contention("a", 8, 1, 8) - 1.6) < 1e-6
    assert m.contention("a", 4, 4, 8) == 1.0  # its own ranks are already in the learned cost
    assert m.contention("a", 16, 1, 8) > m.contention("a", 8, 1, 8)  # over-subscription


def test_estimate_uses_bias_and_foreign_load(tmp_path):
    m = mk(tmp_path)
    learn(m, 1, 100.0)
    base = m.estimate("t", {}, "a").seconds
    m.bias["a"] = 0.5
    assert m.estimate("t", {}, "a").seconds > base * 1.5
    m.bias["a"] = 0.0
    write_csv(
        m.dir / "contention.csv",
        ["node", "copies", "slowdown", "host"],
        [{"node": "a", "copies": c, "slowdown": s, "host": "h"} for c, s in ((1, 1.0), (8, 2.0))],
    )
    m._refit()
    assert m.estimate("t", {}, "a", busy=7, cores=8, ranks=1, our_ranks=1).seconds > base * 1.9


def test_duration_function_matches_the_model_and_sees_foreign_load(tmp_path):
    s = Study(make_suite(tmp_path / "s", tags=("a",), procs=2))
    m = mk(tmp_path)
    learn(m, 2, 100.0, node="local")
    eng = Engine(s, UI(color=False), m)
    n = eng.rt["local"]
    n.phys = n.cores = 8
    j = Job("t", "c", 2, 0, {})
    j.base, j.known = 100.0, True
    dur = eng.duration_fn([j])
    alone = dur(j, "local", 2)
    m.bias["local"] = 0.3
    assert dur(j, "local", 2) > alone * 1.3  # feedback bias counts
    m.bias["local"] = 0.0
    write_csv(
        m.dir / "contention.csv",
        ["node", "copies", "slowdown", "host"],
        [{"node": "local", "copies": c, "slowdown": v, "host": "h"} for c, v in ((1, 1.0), (8, 2.0))],
    )
    m._refit()
    crowded = dur(j, "local", 8)
    assert crowded > dur(j, "local", 2) * 1.5  # more of our ranks there: slower


def test_refresh_updates_waiting_and_running_cases_after_a_correction(tmp_path):
    s = Study(make_suite(tmp_path / "s", tags=("a",), procs=1))
    m = mk(tmp_path)
    learn(m, 1, 100.0, node="local")
    eng = Engine(s, UI(color=False), m)
    j = Job("t", "c", 1, 0, {})
    eng.refresh_estimates([j])
    assert j.known and abs(j.base - 100.0) < 10
    sig = eng._signature()
    learn(m, 1, 300.0, n=30, node="local")
    assert eng._signature() != sig
    eng.refresh_estimates([j])
    assert j.base > 150
    # nothing pending: re-planning is a no-op, and the signature is remembered
    assert eng._replan([], "auto", "fifo") is None
    assert eng._plan_sig == eng._signature()
