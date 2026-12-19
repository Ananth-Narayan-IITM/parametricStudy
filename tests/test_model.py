"""@file test_model.py
@brief Tests of the self-correcting timing model."""

import random
import time

import pytest

from parametricStudy.model import Model, Obs, params_string, parse_params
from parametricStudy.util import read_csv, write_csv


def mk(tmp_path, **kw):
    kw.setdefault("default_dir", tmp_path / "default")
    return Model(tmp_path / "model", host="testhost", **kw)


def cost(m):
    return 100.0 * m**1.5


def feed(model, nodes, n=40, seed=1, tag="t", noise=0.03, ranks=1, persist=False):
    """Observations for a cost law, spread over nodes with true speeds ``nodes``."""
    rnd = random.Random(seed)
    names = list(nodes)
    for i in range(n):
        m = rnd.choice([1, 2, 3, 4, 6, 8, 10, 12])
        node = names[i % len(names)]
        wall = cost(m) / nodes[node] * (1 + rnd.uniform(-noise, noise))
        model.observe(
            Obs(time.time() - (n - i), tag, f"c{i}", node, wall, ranks, params={"M": str(m)}), persist=persist
        )


def test_empty_model_knows_nothing(tmp_path):
    e = mk(tmp_path).estimate("t", {"M": "3"}, "a")
    assert e.confidence == 0 and e.seconds == 0 and e.source == "none"


def test_recovers_node_speed_ratio_and_cost_law(tmp_path):
    m = mk(tmp_path)
    feed(m, {"slow": 1.0, "fast": 2.0})
    ratio = m.speed("fast") / m.speed("slow")
    assert ratio == pytest.approx(2.0, rel=0.12)
    # prediction on a node for a size that was seen
    est = m.estimate("t", {"M": "6"}, "fast").seconds
    assert est == pytest.approx(cost(6) / 2.0, rel=0.15)


def test_regression_extrapolates_a_size_never_seen(tmp_path):
    m = mk(tmp_path)
    feed(m, {"a": 1.0}, n=30)
    e = m.estimate("t", {"M": "20"}, "a")
    assert e.source == "regression"
    assert e.seconds == pytest.approx(cost(20), rel=0.15)


def test_few_samples_use_the_median(tmp_path):
    m = mk(tmp_path, min_samples=5)
    feed(m, {"a": 1.0}, n=3)
    e = m.estimate("t", {"M": "6"}, "a")
    assert e.source == "median" and e.confidence < 0.4


def test_single_outlier_does_not_ruin_the_estimate(tmp_path):
    m = mk(tmp_path)
    feed(m, {"a": 1.0}, n=30, noise=0.02)
    before = m.estimate("t", {"M": "4"}, "a").seconds
    m.observe(Obs(time.time(), "t", "bad", "a", cost(4) * 12, 1, params={"M": "4"}), persist=False)
    after = m.estimate("t", {"M": "4"}, "a").seconds
    assert after == pytest.approx(before, rel=0.2)


def test_old_observations_fade(tmp_path):
    m = mk(tmp_path, half_life_days=30)
    old = time.time() - 400 * 86400
    for i in range(10):
        m.observe(Obs(old, "t", f"o{i}", "a", 100.0, 1, params={"M": "1"}), persist=False)
    for i in range(10):
        m.observe(Obs(time.time(), "t", f"n{i}", "a", 200.0, 1, params={"M": "1"}), persist=False)
    assert m.estimate("t", {"M": "1"}, "a").seconds == pytest.approx(200.0, rel=0.05)


def test_failed_and_terminated_cases_teach_nothing(tmp_path):
    m = mk(tmp_path)
    m.observe(Obs(time.time(), "t", "c1", "a", 50, 1, status="FAILED", params={"M": "1"}), persist=False)
    m.observe(Obs(time.time(), "t", "c2", "a", 60, 1, status="TERMINATED", params={"M": "1"}), persist=False)
    m.observe(Obs(time.time(), "t", "c3", "a", 0, 1, params={"M": "1"}), persist=False)
    assert m.counts() == {}
    assert m.estimate("t", {"M": "1"}, "a").confidence == 0


def test_persistence_roundtrip_and_damaged_rows(tmp_path):
    m = mk(tmp_path)
    feed(m, {"a": 1.0, "b": 1.5}, n=20, persist=True)
    est = m.estimate("t", {"M": "6"}, "b").seconds
    with open(m.obs_file, "a") as fh:
        fh.write("garbage,,,\n")
        fh.write("1,t,c,a,x,notnumber\n")
    m2 = mk(tmp_path)
    assert len(m2.obs) == 20
    assert m2.estimate("t", {"M": "6"}, "b").seconds == pytest.approx(est, rel=0.01)
    assert (tmp_path / "model" / "model.csv").is_file()


def test_feedback_records_prediction_error(tmp_path):
    m = mk(tmp_path)
    feed(m, {"a": 1.0}, n=12, persist=True)
    m.observe(Obs(time.time(), "t", "x", "a", cost(4) * 1.5, 1, params={"M": "4"}), persist=True)
    row = read_csv(m.obs_file)[-1]
    assert float(row["est"]) == pytest.approx(cost(4), rel=0.15)
    assert m.mape("a")[1] >= 1


def test_level_shift_is_corrected_by_feedback(tmp_path):
    """The node suddenly became 3x slower: the integral feedback closes the gap in a few cases."""
    m = mk(tmp_path)
    feed(m, {"a": 1.0}, n=20)
    assert m.bias.get("a", 0.0) == pytest.approx(0.0, abs=0.2)
    errors = []
    for i in range(10):
        e = m.estimate("t", {"M": "4"}, "a").seconds
        errors.append(abs(e - cost(4) * 3) / (cost(4) * 3))
        m.observe(Obs(time.time(), "t", f"d{i}", "a", cost(4) * 3, 1, params={"M": "4"}), persist=False)
    assert errors[0] > 0.6 and errors[-1] < 0.25
    assert m.bias["a"] > 0.5


def test_unpredictable_node_is_flagged_and_loses_confidence(tmp_path):
    m = mk(tmp_path)
    feed(m, {"a": 1.0}, n=20)
    base = m.estimate("t", {"M": "4"}, "a").confidence
    assert not m.is_drifting()
    for i in range(8):  # alternately 4x slower and 4x faster: nothing can predict that
        wall = cost(4) * (4 if i % 2 else 0.25)
        m.observe(Obs(time.time(), "t", f"d{i}", "a", wall, 1, params={"M": "4"}), persist=False)
    assert m.is_drifting()
    assert m.estimate("t", {"M": "4"}, "a").confidence < base


def test_bias_is_ignored_while_the_model_is_still_guessing(tmp_path):
    m = mk(tmp_path, min_samples=5)
    for i in range(4):
        m.observe(
            Obs(time.time(), "t", f"c{i}", "a", 100 * (i + 1) ** 2, 1, params={"M": str(i + 1)}),
            persist=False,
        )
    assert all(v == 0.0 for v in m.bias.values())


def test_override_wins_and_is_not_scaled(tmp_path):
    m = mk(tmp_path, overrides={"fast": 5.0})
    feed(m, {"slow": 1.0, "fast": 2.0})
    assert m.speed("fast") == 5.0 and m.speed_source("fast") == "nodeSpeed.conf"
    assert "fast" not in m.mult


def test_speed_sources(tmp_path):
    m = mk(tmp_path)
    assert m.speed("zzz") == 1.0 and m.speed_source("zzz") == "default 1.0"
    m.store_calibration({"a": (1.0, 100.0)}, {}, "c1")
    assert m.speed_source("a") == "calibrated"


def test_default_model_is_used_study_wins_and_host_is_checked(tmp_path):
    d = tmp_path / "default"
    write_csv(
        d / "nodeSpeed.csv",
        ["node", "speed", "host"],
        [
            {"node": "a", "speed": "2.0", "host": ""},
            {"node": "local", "speed": "3.0", "host": "otherpc"},
            {"node": "b", "speed": "1.5", "host": "testhost"},
        ],
    )
    m = mk(tmp_path)
    assert m.speed("a") == 2.0 and m.speed("b") == 1.5
    assert m.speed("local") == 1.0  # row belongs to another master
    m.store_calibration({"a": (4.0, 10.0)}, {}, "c", default=False)
    assert m.speed("a") == 4.0 and m.speed("b") == 1.5


def test_store_calibration_replaces_only_the_measured_node(tmp_path):
    m = mk(tmp_path)
    m.store_calibration({"a": (1.0, 10.0), "b": (0.5, 20.0)}, {"a": [(1, 1.0), (2, 1.2)]}, "c1", default=True)
    m.store_calibration({"b": (0.8, 12.0)}, {}, "c1", default=True)
    rows = {r["node"]: r for r in read_csv(m.default_dir / "nodeSpeed.csv")}
    assert rows["a"]["speed"] == "1.0000" and rows["b"]["speed"] == "0.8000"
    assert len(read_csv(m.default_dir / "contention.csv")) == 2


def test_contention_interpolation_and_foreign_load(tmp_path):
    m = mk(tmp_path)
    m.store_calibration({"a": (1.0, 10.0)}, {"a": [(1, 1.0), (3, 1.4), (5, 2.0)]}, "c")
    assert m.slowdown("a", 1) == 1.0
    assert m.slowdown("a", 2) == pytest.approx(1.2)
    assert m.slowdown("a", 9) == 2.0
    # somebody else uses 10 of 12 cores: 14 busy cores in total (curve 2.0 against 1.7 for our 4 ranks alone),
    # and our 4 ranks over-subscribe the node
    assert m.slowdown("a", 1, busy=10, cores=12, ranks=4) == pytest.approx((2.0 / 1.7) * 14 / 12)
    # 2 foreign cores below the physical cores still cost memory bandwidth: 6 busy cores against 4
    assert m.slowdown("a", 1, busy=2, cores=12, ranks=4) == pytest.approx(2.0 / 1.7)
    assert m.slowdown("a", 1, busy=0, cores=12, ranks=4) == 1.0
    assert m.slowdown("none", 3) == 1.0


def test_sync_default_updates_only_nodes_with_enough_data(tmp_path):
    m = mk(tmp_path)
    m.store_calibration(
        {"a": (1.0, 100.0), "b": (1.0, 100.0), "untouched": (0.7, 1.0)}, {}, "c", default=True
    )
    # b really is twice as fast as it was calibrated, a is as calibrated
    feed(m, {"a": 1.0, "b": 2.0}, n=40)
    changed = m.sync_default(min_obs=5)
    assert set(changed) == {"a", "b"}
    rows = {r["node"]: r for r in read_csv(m.default_dir / "nodeSpeed.csv")}
    assert float(rows["untouched"]["speed"]) == 0.7
    assert rows["b"]["source"] == "learned"
    # the ratio b/a moved from 1.0 (calibration) towards the true 2.0, blended with the old value
    assert float(rows["b"]["speed"]) / float(rows["a"]["speed"]) > 1.2
    assert m.sync_default(min_obs=500) == []


def test_forget_by_tag_and_node(tmp_path):
    m = mk(tmp_path)
    feed(m, {"a": 1.0, "b": 1.0}, n=10, tag="x", persist=True)
    feed(m, {"a": 1.0, "b": 1.0}, n=10, tag="y", persist=True)
    assert m.forget(tags=["x"]) == 10 and set(m.counts()) == {"y"}
    assert m.forget(nodes=["a"]) == 5
    assert len(read_csv(m.obs_file)) == 5
    assert m.forget() == 5 and m.counts() == {}


def test_rename_cases_in_history(tmp_path):
    m = mk(tmp_path)
    m.observe(Obs(time.time(), "t", "c5", "a", 10, 1, params={"M": "1"}), persist=True)
    m.rename_cases("t", {"c5": "c1"})
    assert read_csv(m.obs_file)[0]["case"] == "c1"


def test_params_roundtrip():
    s = params_string(["A", "B"], ["1,5", "x;y"])
    assert parse_params(s) == {"A": "1_5", "B": "x_y"}


def test_non_numeric_and_nonpositive_parameters_fall_back_to_median(tmp_path):
    m = mk(tmp_path)
    for i in range(12):
        m.observe(
            Obs(time.time(), "t", f"c{i}", "a", 100 + i, 1, params={"M": str(i), "mode": "x"}), persist=False
        )
    e = m.estimate("t", {"M": "5", "mode": "x"}, "a")  # M=0 occurred: no log feature
    assert e.source == "median" and e.seconds == pytest.approx(105, rel=0.1)


def test_multiple_tags_are_independent(tmp_path):
    m = mk(tmp_path)
    feed(m, {"a": 1.0}, n=15, tag="t1")
    for i in range(15):
        m.observe(Obs(time.time(), "t2", f"z{i}", "a", 7.0, 1, params={"M": "1"}), persist=False)
    assert m.estimate("t2", {"M": "1"}, "a").seconds == pytest.approx(7.0, rel=0.05)
    assert m.estimate("t1", {"M": "4"}, "a").seconds == pytest.approx(cost(4), rel=0.15)


def test_node_multiplier_is_bounded(tmp_path):
    m = mk(tmp_path)
    for i in range(10):
        m.observe(Obs(time.time(), "t", f"a{i}", "a", 1.0, 1, params={"M": "1"}), persist=False)
        m.observe(Obs(time.time(), "t", f"b{i}", "b", 1e6, 1, params={"M": "1"}), persist=False)
    assert 0.2 <= m.mult["b"] <= 5.0 and 0.2 <= m.mult["a"] <= 5.0


def test_sync_default_writes_no_row_when_nothing_was_learned(tmp_path):
    m = mk(tmp_path)
    feed(m, {"only": 1.0}, n=20)  # one node: its speed cannot be learned, only the case cost
    assert m.sync_default(min_obs=3) == []
    assert not (m.default_dir / "nodeSpeed.csv").exists()
