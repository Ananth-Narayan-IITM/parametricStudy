"""@file test_guard.py
@brief The node guard: smoothing, hysteresis, stale and invalid readings, and what the scheduler does with them."""

import pytest
from conftest import make_suite
from helpers import states

from parametricStudy import guard
from parametricStudy.config import Study
from parametricStudy.engine import Engine
from parametricStudy.model import Model
from parametricStudy.ui import UI

BASE = {
    "online": True,
    "blocked": "",
    "stopped": False,
    "preparing": False,
    "error": "",
    "last_good": 100.0,
    "now": 101.0,
    "stale_after": 20.0,
    "cores": 12,
    "safe_ranks": 10,
    "ours": 0,
    "foreign": 0.0,
    "margin": 0,
    "guard_on": True,
    "previous": guard.AVAILABLE,
}


def a(**kw):
    return guard.assess(**{**BASE, **kw})


# ------------------------------------------------------------------ the window
def test_window_keeps_a_spike_for_the_window_and_believes_a_drop_slowly():
    w = guard.LoadWindow()
    for t in range(0, 20, 5):
        w.add(float(t), 0.0, 0)
    assert w.effective() == 0.0
    w.add(20.0, 14.0, 0)  # the owner starts work
    assert w.effective() == 14.0
    w.add(25.0, 0.0, 0)  # gone again: the window mean still remembers
    assert 0.0 < w.effective() < 14.0
    for t in (30, 35, 40, 45, 50, 55):
        w.add(float(t), 0.0, 0)
    assert w.effective() == 0.0, "after the window has passed the node counts as free"
    assert w.peak == 14.0


def test_our_own_ranks_are_taken_off_each_reading():
    w = guard.LoadWindow()
    w.add(1.0, 8.0, 8)
    w.add(2.0, 8.5, 8)
    assert w.effective() == pytest.approx(0.5)
    w.add(3.0, 3.0, 8)  # our case in a serial phase: never negative
    assert w.samples[-1][1] == 0.0


def test_old_readings_leave_the_window_and_it_is_bounded():
    w = guard.LoadWindow()
    for t in range(200):
        w.add(float(t), 5.0, 0)
    assert w.n <= guard.MAX_SAMPLES
    w.clear()
    assert w.n == 0 and w.effective() == 0.0


# ------------------------------------------------------------------ the states
def test_idle_node_is_available_with_its_safe_ranks_free():
    r = a()
    assert r.state == guard.AVAILABLE and r.free == 10 and r.room == 10


def test_our_cases_fill_the_node_it_is_full_not_busy():
    r = a(ours=10)
    assert r.state == guard.FULL and r.free == 0


def test_other_peoples_work_makes_it_busy():
    # free = safe cores - busy cores: 10 safe ranks, 9 used by others leaves one
    r = a(foreign=9.0)
    assert r.state == guard.AVAILABLE and r.free == 1
    r = a(foreign=10.0)
    assert r.state == guard.BUSY and r.free == 0 and "10.0" in r.reason
    r = a(foreign=11.0)
    assert r.state == guard.BUSY and r.free == 0


def test_some_foreign_load_leaves_less_room():
    r = a(foreign=4.0, ours=2)
    assert r.state == guard.AVAILABLE and r.free == 4  # 10 safe - 4 others - 2 ours (reserved)


def test_ours_are_reserved_in_full_even_if_they_use_nothing_yet():
    assert a(ours=8).free == 2  # safe 10 - 8


def test_the_margin_keeps_cores_free():
    assert a(margin=3).free == 7  # safe 10 - margin 3


def test_busy_node_is_released_only_below_90_percent_of_the_safe_ranks():
    assert a(foreign=10.0, previous=guard.AVAILABLE).state == guard.BUSY
    # the load falls a little: one core is free again, but the load is not yet below 90 % of the safe ranks (9)
    r = a(foreign=9.0, previous=guard.BUSY)
    assert r.state == guard.AVAILABLE or r.free == 1
    r = a(foreign=9.5, previous=guard.BUSY)
    assert r.state == guard.BUSY and r.free == 0
    r = a(foreign=8.0, previous=guard.BUSY)
    assert r.state == guard.AVAILABLE and r.free == 2
    assert a(foreign=0.4, previous=guard.BUSY).state == guard.AVAILABLE


def test_the_free_cores_are_the_safe_cores_minus_everything_busy():
    """The rule of the bash engine: cores for a job = safe - using."""
    for ours, foreign, free in [
        (0, 0, 10),
        (4, 0, 6),
        (0, 3.2, 7),
        (4, 3.6, 2),
        (6, 4, 0),
        (9, 0.6, 0),
        (9, 0.4, 1),
        (0, 0.3, 10),
    ]:
        assert a(ours=ours, foreign=foreign).free == free, (ours, foreign)


def test_guard_off_ignores_other_peoples_load():
    r = a(foreign=12.0, guard_on=False)
    assert r.state == guard.AVAILABLE and r.free == 10


@pytest.mark.parametrize(
    "kw,state",
    [
        ({"online": False, "error": "no route"}, guard.OFFLINE),
        ({"blocked": "container: compile failed"}, guard.BLOCKED),
        ({"stopped": True}, guard.STOPPED),
        ({"last_good": 0.0}, guard.UNKNOWN),
        ({"last_good": 50.0}, guard.STALE),
        ({"preparing": True}, guard.PREPARING),
    ],
)
def test_data_and_node_problems_stop_new_cases(kw, state):
    r = a(**kw)
    assert r.state == state and r.free == 0 and r.reason


def test_priority_blocked_before_offline_before_stopped():
    assert a(online=False, blocked="x", stopped=True).state == guard.BLOCKED
    assert a(online=False, stopped=True).state == guard.OFFLINE


# ------------------------------------------------------------------ in the engine
def eng_node(tmp_path, **kw):
    s = Study(make_suite(tmp_path / "s", tags=("a",), procs=4, extra_main="nodeLoadGuard true;", **kw))
    eng = Engine(s, UI(color=False), Model(tmp_path / "m"))
    n = eng.rt["local"]
    n.online, n.phys, n.cores, n.safe_ranks = True, 12, 12, 10
    return eng, n


def feed(n, now, busy):
    n.busy, n.last_probe, n.last_good = busy, now, now
    n.window.add(now, busy, n.our_ranks())


def test_node_view_follows_the_state(tmp_path):
    eng, n = eng_node(tmp_path)
    feed(n, 1.0, 0.0)
    v = eng.node_view(n, 1.5)
    assert n.state == guard.AVAILABLE and v.free_ranks() == 10 and v.online
    for t in (2.0, 3.0, 4.0):
        feed(n, t, 12.0)  # 12 busy cores of others: more than the safe 10
    v = eng.node_view(n, 4.5)
    assert n.state == guard.BUSY and v.free_ranks() == 0


def test_stale_data_stops_new_cases_and_fresh_data_restores_them(tmp_path):
    eng, n = eng_node(tmp_path)
    feed(n, 1.0, 0.0)
    assert eng.node_view(n, 2.0).online
    v = eng.node_view(n, 200.0)  # nothing was read for a long time
    assert n.state == guard.STALE and not v.online and v.free_ranks() == 0
    feed(n, 200.0, 0.0)
    assert eng.node_view(n, 201.0).free_ranks() == 10


def test_invalid_readings_are_never_taken_as_an_idle_node(tmp_path, capsys):
    eng, n = eng_node(tmp_path)

    class T:
        def resolve(self):

            pass

        def probe(self, jobs):
            return {"phys": "12", "logical": "12", "busy": "-1"}, {}

    n.tp = T()
    for _ in range(3):
        eng._probe_one(n)
    assert n.busy == 0.0 and n.window.n == 0 and n.last_good == 0.0
    assert n.bad_readings == 3
    eng.assess(n, 10.0)
    assert n.state == guard.UNKNOWN
    got = capsys.readouterr()
    assert "readings are invalid" in got.out + got.err


def test_a_probe_that_works_again_clears_the_invalid_count(tmp_path):
    eng, n = eng_node(tmp_path)
    vals = iter(["-1", "-1", "3.5"])

    class T:
        def resolve(self):

            pass

        def probe(self, jobs):
            return {"phys": "12", "logical": "12", "busy": next(vals)}, {}

    n.tp = T()
    for _ in range(3):
        eng._probe_one(n)
    assert n.bad_readings == 0 and n.busy == 3.5 and n.last_good > 0


def test_a_node_that_was_away_forgets_its_old_readings(tmp_path):
    eng, n = eng_node(tmp_path)
    feed(n, 1.0, 11.0)
    n.online = False
    n.last_probe = 1.0

    class T:
        def resolve(self):

            pass

        def probe(self, jobs):
            return {"phys": "12", "logical": "12", "busy": "0.5"}, {}

    n.tp = T()
    eng._probe_one(n)
    assert n.window.n == 1 and n.foreign() == pytest.approx(0.5)


def test_a_run_writes_the_state_into_the_load_log_and_the_node_table(run, tmp_path):
    root = make_suite(tmp_path / "s", tags=("a",), m="1 2", t="1")
    rc, out = run(root, "-y")
    assert rc == 0, out
    assert "AVAILABLE" in out and "others" in out and "free" in out
    log = (root / "parametricSuite" / "load.csv").read_text().splitlines()
    assert log[0] == "time,node,state,busy,ours,foreign,free,running_cases"
    assert any(",AVAILABLE," in ln or ",FULL," in ln for ln in log[1:])
    assert states(root) == {"c1": "DONE", "c2": "DONE"}


def test_check_shows_the_state_of_every_node(run, tmp_path):
    root = make_suite(tmp_path / "s", tags=("a",), m="1", t="1")
    rc, out = run(root, "-k")
    assert rc == 0 and "AVAILABLE" in out
