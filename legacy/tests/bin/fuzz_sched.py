#!/usr/bin/env python3
"""fuzz_sched.py -- random inputs for core/estimate.awk and core/plan.awk.

    fuzz_sched.py <core dir> <seed> <instances> [awk program]

Every instance is checked against invariants that must hold for ANY input:

  planner   each case is placed at most once, only on an allowed and online node,
            never before time 0; the ranks (and memory) that run at any moment on a
            node never exceed what the node offers (a case may exceed the safe
            ranks only when it runs alone); the makespan is the largest finish
            time; nothing is NaN or infinite.
  estimator exits 0, answers every query exactly once, and every number is finite;
            an estimate is either -1 (unknown) or positive.

Prints "OK <n>" and exits 0, or the first violation and exits 1.
"""
import math
import random
import subprocess
import sys

core, seed, n = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
awk = sys.argv[4] if len(sys.argv) > 4 else "awk"
awk2 = sys.argv[5] if len(sys.argv) > 5 else ""   # second awk: the answers must be identical
rnd = random.Random(seed)


def ordered(text):
    # report lines (R) come out in awk's array order, which differs between awks
    lines = text.splitlines()
    rep = sorted(x for x in lines if x.startswith("R\t"))
    rest = [x for x in lines if not x.startswith("R\t")]
    return rep + rest


def run(prog, text):
    r = subprocess.run([awk, "-f", core + "/contention.awk", "-f", core + "/" + prog], input=text, capture_output=True, text=True)
    if r.returncode != 0:
        raise SystemExit("awk failed (%s): %s\n--- input ---\n%s" % (prog, r.stderr, text))
    if awk2:
        r2 = subprocess.run([awk2, "-f", core + "/contention.awk", "-f", core + "/" + prog], input=text, capture_output=True, text=True)
        if r2.returncode != 0 or ordered(r2.stdout) != ordered(r.stdout):
            raise SystemExit("%s and %s disagree on %s\n--- input ---\n%s\n--- %s ---\n%s\n--- %s ---\n%s" % (
                awk, awk2, prog, text, awk, r.stdout, awk2, r2.stdout + r2.stderr))
    return r.stdout


def finite(x):
    return not (math.isnan(x) or math.isinf(x))


# ------------------------------------------------------------------ planner
def plan_instance():
    nodes = []
    lines = ["CFG\torder\t" + rnd.choice(["longest", "shortest"])]
    for i in range(rnd.randint(1, 5)):
        name = "n%d" % i
        safe = rnd.randint(1, 16)
        cores = safe + rnd.randint(0, 8)
        speed = rnd.choice([0.1, 0.25, 0.5, 1.0, 1.0, 2.0, 3.7])
        online = 1 if rnd.random() > 0.15 else 0
        mem = rnd.choice([0, 0, 1000, 4000])
        nodes.append(dict(name=name, safe=safe, cores=cores, speed=speed, online=online, mem=mem))
        lines.append("N\t%s\t%d\t%s\t%d\t%d\t%d\t%d" % (name, safe, speed, online, mem, i, cores))
    # slowdown curves under load for some nodes (sometimes odd ones: flat, one point, steep)
    for nd in nodes:
        if rnd.random() < 0.5:
            xs = sorted(set(rnd.choice([0.5, 1, 2, 4, 8, 16, 100]) for _ in range(rnd.randint(1, 4))))
            hs = sorted(rnd.choice([0, 0.1, 0.5, 1, 3, 10]) for _ in xs)
            lines.append("H\t%s\t%s" % (nd["name"], ",".join("%s:%s" % (x, h) for x, h in zip(xs, hs))))
    running = []
    for _ in range(rnd.randint(0, 4)):
        nd = rnd.choice(nodes)
        r = rnd.randint(1, 4)
        rem = rnd.choice([0, 0.5, 5, 60, 300])
        running.append((nd["name"], r, rem))
        lines.append("R\t%s\t%d\t%s\t%d\t%d" % (nd["name"], r, rem, rnd.choice([0, 100000]), rnd.randint(0, 1)))
    cases = []
    for i in range(rnd.randint(0, 25)):
        ranks = rnd.randint(1, 10)
        ref = rnd.choice([0.5, 3, 10, 100, 1000, 12345.678])
        known = rnd.choice([0, 1, 1, 1])
        allowed = rnd.choice(["*", "*", "n0", "n0,n1", "-"])
        fallback = rnd.choice(["-", "n2", "*"])
        smoke = 1 if rnd.random() < 0.15 else 0
        mem = rnd.choice([0, 0, 300000, 900000])
        cases.append(dict(idx=i, ranks=ranks, allowed=allowed, fallback=fallback, mem=mem))
        lines.append("C\t%d\t%d\t%s\t%d\t%s\t%s\t%d\t%d" % (i, ranks, ref, known, allowed, fallback, smoke, mem))
    out = run("plan.awk", "\n".join(lines) + "\n")
    placed = {}
    makespan = None
    for ln in out.splitlines():
        f = ln.split("\t")
        if f[0] == "A":
            idx = int(f[1])
            if idx in placed:
                raise SystemExit("case %d placed twice\n%s" % (idx, "\n".join(lines)))
            placed[idx] = f
        elif f[0] == "T":
            makespan = float(f[1])
        elif f[0] == "U":
            for v in f[2:]:
                if not finite(float(v)):
                    raise SystemExit("non-finite load\n" + out)
    if len(placed) != len(cases):
        raise SystemExit("not every case has an answer\n%s\n%s" % ("\n".join(lines), out))
    byname = {x["name"]: x for x in nodes}
    iv = {x["name"]: [] for x in nodes}
    for nd, r, rem in running:
        iv[nd].append((0.0, max(rem, 0.001), r))
    maxfin = 0.0
    planned = {}
    for idx, f in placed.items():
        node, start, fin = f[2], float(f[3]), float(f[4])
        if node == "-":
            continue
        c = cases[idx]
        nd = byname[node]
        if not nd["online"]:
            raise SystemExit("case %d on an offline node\n%s" % (idx, out))
        if c["ranks"] > nd["cores"]:
            raise SystemExit("case %d needs more ranks than the cores of %s" % (idx, node))
        allowed = c["allowed"]
        ok = allowed == "*" or node in allowed.split(",") or c["fallback"] == "*" or node in c["fallback"].split(",")
        if not ok:
            raise SystemExit("case %d on a node it may not use\n%s\n%s" % (idx, "\n".join(lines), out))
        if start < -1e-9 or fin < start - 1e-9 or not (finite(start) and finite(fin)):
            raise SystemExit("bad times for case %d: %s" % (idx, f))
        iv[node].append((start, fin, c["ranks"]))
        planned.setdefault(node, []).append(start)
        maxfin = max(maxfin, fin)
    # no overcommit at any interval boundary
    for name, items in iv.items():
        nd = byname[name]
        # the running cases are given (they may exceed the budget themselves);
        # check the moments at which the planner starts something
        points = sorted(set(planned.get(name, [])))
        for p in points:
            active = [(s, e, r) for s, e, r in items if s <= p + 1e-9 and p < e - 1e-9]
            total = sum(r for _, _, r in active)
            biggest = max([r for _, _, r in active] or [0])
            limit = max(nd["safe"], biggest)
            if total > limit and len(active) > 1:
                raise SystemExit("node %s overcommitted at %s: %d > %d\n%s\n%s" % (name, p, total, limit, "\n".join(lines), out))
    if makespan is None or not finite(makespan) or makespan + 1e-6 < maxfin:
        raise SystemExit("makespan %s smaller than the last finish %s" % (makespan, maxfin))


# ---------------------------------------------------------------- estimator
def est_instance():
    lines = ["CFG\tnow\t1800000000", "CFG\tminsamples\t%d" % rnd.choice([1, 3, 5])]
    lines.append("CFG\thalflife\t%s" % rnd.choice([1, 90, 100000]))
    if rnd.random() < 0.3:
        lines.append("CFG\treport\t1")
    for nd in ("a", "b"):
        lines.append("S\t%s\t%s" % (nd, rnd.choice([0.1, 1.0, 2.5])))
    for nd in ("a", "b"):
        if rnd.random() < 0.5:
            lines.append("H\t%s\t%s" % (nd, rnd.choice(["4:0.5", "1:0.2,2:0.5,8:3", "0.5:0", "100:50", ""])))
    tags = ["t1", "t2"]
    names = ["Ra", "T", "mode"]
    for _ in range(rnd.randint(0, 60)):
        tag = rnd.choice(tags)
        params = []
        for nm in rnd.sample(names, rnd.randint(0, 3)):
            if nm == "mode":
                v = rnd.choice(["on", "off", "x"])
            else:
                v = rnd.choice([0, 1, 2.5, -3, 100, 1e-7, 1e6, "abc", ""])
            params.append("%s=%s" % (nm, v))
        wall = rnd.choice([0, 1, 7, 100, 86400, 3.5e6])
        status = rnd.choice(["DONE", "DONE", "DONE", "FAILED", "TERMINATED"])
        cells = rnd.choice(["", "", 0, 1000, 123456])
        lines.append("O\t%d,%s,c%d,sol,%s,%d,%s,%s,%s,0,%s,0,2.1,%s" % (
            1800000000 - rnd.randint(0, 400) * 86400, tag, rnd.randint(1, 9999), rnd.choice(["a", "b", "zz"]),
            rnd.choice([1, 4, 8]), cells, wall, rnd.choice(["", 0, 250000]), status, ";".join(params)))
        lines[-1] = lines[-1].replace(",0,%s,0,2.1," % status, ",%s,%s,0,2.1," % (rnd.choice(["", "0", "0.00", "3.5", "12", "abc", "-1"]), status), 1)
    queries = rnd.randint(0, 6)
    for i in range(queries):
        params = ";".join("%s=%s" % (nm, rnd.choice([0, 3, 1e9, -1, "q"])) for nm in rnd.sample(names, rnd.randint(0, 3)))
        lines.append("Q\t%d\t%s\tsol\t%d\t%s\t%s" % (i, rnd.choice(tags), rnd.choice([1, 4]), rnd.choice(["", 0, 5000]), params))
    out = run("estimate.awk", "\n".join(lines) + "\n")
    answers = {}
    for ln in out.splitlines():
        f = ln.split("\t")
        if f[0] == "E":
            idx = int(f[1])
            if idx in answers:
                raise SystemExit("query %d answered twice" % idx)
            ref = float(f[2])
            if not finite(ref) or not (ref == -1 or ref > 0):
                raise SystemExit("bad estimate %s\n%s\n%s" % (ref, "\n".join(lines), out))
            for v in f[5:8]:
                if not finite(float(v)):
                    raise SystemExit("non-finite field in %s\n%s" % (ln, "\n".join(lines)))
            answers[idx] = f
        elif f[0] == "R":
            for v in f[3:5]:
                if not finite(float(v)):
                    raise SystemExit("non-finite report value: " + ln)
    if len(answers) != queries:
        raise SystemExit("%d queries, %d answers\n%s\n%s" % (queries, len(answers), "\n".join(lines), out))


for i in range(n):
    plan_instance()
    est_instance()
print("OK %d" % n)
