"""@file test_scheduler.py
@brief Tests of the scheduling policies and the plan simulator."""

import pytest

from parametricStudy.scheduler import (
    Job,
    NodeView,
    canonical,
    choose,
    order_jobs,
    pick_policy,
    simulate,
)


def jobs(costs, ranks=1):
    return [
        Job("t", f"c{i + 1}", ranks if isinstance(ranks, int) else ranks[i], i, {}, c, True)
        for i, c in enumerate(costs)
    ]


def nodes(*specs):
    return [NodeView(n, r) for n, r in specs]


def speed(table):
    return lambda job, node, copies: job.base / table.get(node, 1.0)


def test_canonical_names():
    assert canonical("longest") == "longestFirst" and canonical("lpt") == "longestFirst"
    assert canonical("BESTFIT") == "bestFit" and canonical("auto") == "auto"
    with pytest.raises(ValueError, match="unknown scheduler"):
        canonical("zigzag")


def test_ordering_rules():
    js = jobs([5, 20, 1, 20], ranks=[1, 1, 4, 2])
    assert [j.case for j in order_jobs("fifo", js)] == ["c1", "c2", "c3", "c4"]
    assert [j.case for j in order_jobs("longestFirst", js)] == ["c2", "c4", "c1", "c3"]
    assert [j.case for j in order_jobs("shortestFirst", js)] == ["c3", "c1", "c2", "c4"]
    assert order_jobs("area", js)[0].case == "c4"  # 20 s x 2 ranks beats 20 s x 1 rank


def test_fifo_never_waits_and_takes_first_free_node():
    ns = nodes(("a", 1), ("b", 1))
    js = jobs([10, 10])
    j, n = choose("fifo", js, ns, speed({"a": 1, "b": 5}), 0.0)
    assert (j.case, n.name) == ("c1", "a")


def test_longest_first_uses_the_fast_node_for_the_big_case():
    ns = nodes(("slow", 1), ("fast", 1))
    js = jobs([5, 100])
    j, n = choose("longestFirst", js, ns, speed({"slow": 1, "fast": 4}), 0.0)
    assert (j.case, n.name) == ("c2", "fast")


def test_a_case_waits_for_a_much_better_busy_node():
    fast = NodeView("fast", 1, running=[(10.0, 1)])
    slow = NodeView("slow", 1)
    js = jobs([100])
    # slow: 100 s now; fast: free at t=10, then 25 s -> 35 s: wait
    assert choose("longestFirst", js, [fast, slow], speed({"fast": 4, "slow": 1}), 0.0) is None
    # when fast is nearly as slow, start on the free node
    assert choose("longestFirst", js, [fast, slow], speed({"fast": 1.05, "slow": 1}), 0.0)[1].name == "slow"


def test_backfill_a_later_job_starts_while_the_big_one_waits():
    fast = NodeView("fast", 1, running=[(10.0, 1)])
    slow = NodeView("slow", 1)
    js = jobs([100, 1])  # the small one is no better on fast either, so it takes the free slow node
    sp = speed({"fast": 4, "slow": 1})
    j, n = choose("longestFirst", js, [fast, slow], sp, 0.0)
    assert (j.case, n.name) == ("c2", "slow")


def test_ranks_must_fit_and_load_guard_is_respected():
    n = NodeView("a", 8, running=[(50.0, 4)], free_now=2)
    assert n.free_ranks() == 2 and n.available_at(4, 0.0) == 50.0
    assert n.available_at(9, 0.0) is None
    assert choose("fifo", jobs([1], ranks=4), [n], speed({}), 0.0) is None
    assert (
        NodeView("b", 8, online=False).free_ranks() == 0 and NodeView("c", 8, stopped=True).free_ranks() == 0
    )


def test_tag_affinity_with_and_without_fallback():
    ns = nodes(("a", 1), ("b", 1))
    js = jobs([10])
    only_a = lambda j: ["a"]  # noqa: E731
    ns[0].running = [(99.0, 1)]
    assert choose("fifo", js, ns, speed({}), 0.0, only_a, fallback=False) is None
    assert choose("fifo", js, ns, speed({}), 0.0, only_a, fallback=True)[1].name == "b"


def test_simulation_makespan_lpt_beats_fifo_on_a_classic_case():
    js = jobs([2, 2, 3, 3, 4, 6, 7])  # 2 nodes; LPT packs 14/14, a bad order is longer
    ns = nodes(("a", 1), ("b", 1))
    f = simulate("fifo", js, ns, speed({}))
    lpt = simulate("longestFirst", js, ns, speed({}))
    assert lpt.makespan <= f.makespan
    assert lpt.makespan == 14.0
    assert len(lpt.assignments) == 7


def test_simulation_respects_capacity_in_ranks():
    js = jobs([10, 10, 10], ranks=4)
    plan = simulate("fifo", js, nodes(("a", 8)), speed({}))
    assert plan.makespan == 20.0  # two at once, the third after them
    starts = sorted(a.start for a in plan.assignments)
    assert starts == [0.0, 0.0, 10.0]


def test_simulation_reports_cases_that_fit_nowhere():
    plan = simulate("fifo", jobs([1], ranks=16), nodes(("a", 8)), speed({}))
    assert plan.assignments == [] and "fit no node" in plan.note


def test_simulation_counts_cases_already_running():
    ns = [NodeView("a", 1, running=[(30.0, 1)])]
    plan = simulate("fifo", jobs([10]), ns, speed({}))
    assert plan.assignments[0].start == 30.0 and plan.makespan == 40.0


def test_best_fit_packs_tightly_when_finish_times_tie():
    big = NodeView("big", 8)
    small = NodeView("small", 2)
    plan = simulate("bestFit", jobs([10, 10], ranks=2), [big, small], speed({}))
    first = min(plan.assignments, key=lambda a: a.job.order)
    assert first.node == "small"  # leaves the big node's cores free for a bigger case


def test_auto_without_history_is_fifo_and_says_why():
    js = jobs([10, 20])
    for j in js:
        j.known = False
    pol, spans, why = pick_policy("auto", js, nodes(("a", 1)), speed({}), 0.0)
    assert pol == "fifo" and spans == {} and "history too thin" in why


def test_auto_picks_the_best_predicted_policy():
    js = jobs([2, 2, 3, 3, 4, 6, 7])
    pol, spans, why = pick_policy("auto", js, nodes(("a", 1), ("b", 1)), speed({}), 0.9)
    assert spans[pol] == min(spans.values()) and pol != "fifo" or spans[pol] == spans["fifo"]
    assert spans[pol] <= spans["fifo"]
    assert "shortest predicted lead time" in why or "about the same lead time" in why


def test_explicit_policy_is_respected():
    pol, spans, why = pick_policy("shortestFirst", jobs([1]), nodes(("a", 1)), speed({}), 1.0)
    assert pol == "shortestFirst" and spans == {} and "requested" in why


def test_auto_never_worse_than_fifo_on_random_queues():
    import random

    rnd = random.Random(7)
    for _ in range(25):
        js = jobs(
            [rnd.uniform(1, 50) for _ in range(rnd.randint(3, 14))],
            ranks=[rnd.choice([1, 2, 4]) for _ in range(14)],
        )
        ns = nodes(("a", rnd.choice([4, 8])), ("b", rnd.choice([4, 8])))
        sp = speed({"a": 1.0, "b": rnd.uniform(0.5, 3)})
        pol, spans, _ = pick_policy("auto", js, ns, sp, 1.0)
        assert spans[pol] <= spans["fifo"] + 1e-9
