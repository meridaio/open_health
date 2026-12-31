"""Does naming a few activities make the next ones better? People and recordings the network never saw."""

import sys

from evaluate import *

FINE = [
    "walk",
    "nordicwalk",
    "stairs",
    "run",
    "cycle",
    "gym",
    "jump",
    "soccer",
    "basketball",
    "catch",
    "row",
    "elliptical",
    "stepper",
    "household",
]
PARENT = dict(
    walk=1,
    nordicwalk=1,
    stairs=1,
    run=2,
    cycle=3,
    gym=4,
    jump=4,
    soccer=5,
    basketball=5,
    catch=5,
    row=6,
    elliptical=6,
    stepper=6,
    household=0,
)


def read(net, x):
    with torch.no_grad():
        h = net.embed(torch.from_numpy(x)[None])
        return torch.softmax(net.h(h), -1)[0].numpy(), h[0].numpy()


def clip(labs, half):
    """First or second half of every labelled recording, so that lesson and test share no second."""
    out = []
    for r in labs:
        y = r["y"].copy()
        e = np.flatnonzero(np.r_[True, y[1:] != y[:-1], True])
        for a, b in zip(e[:-1], e[1:]):
            m = (a + b) // 2
            y[(slice(a, m) if half else slice(m, b))] = "unknown"
        out.append({**r, "y": y})
    return out


def tilt(rng, deg):
    a = rng.normal(size=3)
    a /= np.linalg.norm(a)
    t = np.radians(rng.normal(0, deg))
    K = np.array([[0, -a[2], a[1]], [a[2], 0, -a[0]], [-a[1], a[0], 0]])
    return np.eye(3) + np.sin(t) * K + (1 - np.cos(t)) * K @ K


def episodes(net, cap, lab, seed, per=3):
    """-> per person: list of (fine label, lesson?, descriptor, grouped mean probability)"""
    H = [Bouts([r for r in clip(lab, h) if r["ds"] != "e4bike"]) for h in (0, 1)]

    def one(p):
        rng = np.random.default_rng([seed, *p.encode()])
        kinds = [k for k in FINE if all(p in H[h].by.get(k, {}) for h in (0, 1))]
        if len(kinds) < 3:
            return p, None
        ring = sim.Ring(rng)
        E = []
        for k in kinds:
            eff = rng.uniform(*MET[k])
            for h in (0, 1):
                for _ in range(per):
                    n = 60 * rng.integers(12, 40)
                    r = cap[rng.integers(len(cap))]
                    T_ = n + 3600
                    a = rng.integers(len(r["sec"]) - T_)
                    sec = r["sec"][a : a + T_].copy()
                    met = r["met"][a : a + T_].copy()
                    S = []
                    t = 0
                    st = [x for x in ("stand", "sit") if p in H[h].by.get(x, {})]
                    while t < n:
                        w = int(min(n - t, rng.uniform(40, 300)))
                        S.append(H[h].piece(k, p, w, rng))
                        t += w
                        if t < n and st:
                            g = int(min(n - t, rng.uniform(5, 60)))
                            S.append(H[h].piece(st[0], p, g, rng))
                            t += g
                    S = np.concatenate(S)[:n]
                    S[:, :3] = S[:, :3] @ tilt(rng, 15).T
                    sec[1800 : 1800 + n] = S
                    met[1800 : 1800 + n] = eff
                    x, _ = example(sec, np.full(T_, ALL), met, rng, ring)
                    P, Z = read(net, x)
                    a0, b0 = 60 + 1, 60 + n // 30 - 1
                    E.append((k, h == 0, Z[a0:b0].mean(0), group(P[a0:b0]).mean(0)))
        return p, E

    people = sorted({r["id"] for r in lab if r["ds"] != "e4bike"})
    return {p: E for p, E in spread(one, people) if E}


def lda(E, dim=16, ridge=0.03):
    X = np.array([e[2] for v in E.values() for e in v])
    y = np.array([e[0] for v in E.values() for e in v])
    g = np.array([p for p, v in E.items() for _ in v])
    mu = X.mean(0)
    W = np.zeros((X.shape[1],) * 2)
    n = 0
    Bm = np.zeros_like(W)
    for p in set(g):  # spread of one person's repeats of one activity
        for k in set(y[g == p]):
            q = X[(g == p) & (y == k)]
            q = q - q.mean(0)
            W += q.T @ q
            n += len(q) - 1
    W /= n
    W += ridge * np.trace(W) / len(W) * np.eye(len(W))
    for k in set(y):
        m = X[y == k].mean(0) - mu
        Bm += m[:, None] * m
    for p in set(g):
        for k in set(y[g == p]):
            m = X[(g == p) & (y == k)].mean(0) - X[y == k].mean(0)
            Bm += 0.3 * m[:, None] * m / len(set(g))
    L = np.linalg.inv(np.linalg.cholesky(W))
    w, V = np.linalg.eigh(L @ Bm @ L.T)
    return mu, (V[:, ::-1][:, :dim].T @ L)


TRUST = 4.0  # as in crates/oura-activity/src/personal.rs


def names(g, z, lessons):
    """Mirror of `personal::names`: scores of the seven kinds plus the wearer's own names. `lessons`: [(name, look)]"""
    sc = {c: float(g[c]) for c in range(7)}
    for name, l in lessons:
        sc[name] = sc.get(name, 0) + TRUST * np.exp(-((l - z) ** 2).mean())
    return sc


def verdict(sc):
    """What the app shows: nothing when "none" has half the weight, else the likeliest name."""
    if sc[0] >= 0.5 * sum(sc.values()):
        return 0
    return max((k for k in sc if k != 0), key=sc.get)


def adapt(E, A, shots, rng):
    """Share named exactly right, right kind, and right kind without lessons."""
    mu, M = A
    hit, coarse, base = [], [], []
    for p, v in E.items():
        ks = sorted({e[0] for e in v})
        S = []
        for k in ks:
            q = [e for e in v if e[1] and e[0] == k]
            S += [(k, M @ (q[i][2] - mu)) for i in rng.permutation(len(q))[:shots]]
        for k, lesson, z, g in v:
            if lesson:
                continue
            b = verdict(names(g, M @ (z - mu), S))
            hit.append(b == k or (b == PARENT[k] and k in ("walk", "run", "cycle", "gym", "household")))
            coarse.append((PARENT[b] if isinstance(b, str) else b) == PARENT[k])
            base.append(verdict(names(g, M @ (z - mu), [])) == PARENT[k])
    return np.mean(hit), np.mean(coarse), np.mean(base)


def harm(E, A, shots=2):
    """Teach one activity a new name. Of the same person's other activities that were right, how many break?
    And how often does the taught activity itself get its name?"""
    mu, M = A
    broke, learned = [], []
    for p, v in E.items():
        for k in {e[0] for e in v} - {"household"}:
            S = [("mine", M @ (e[2] - mu)) for e in v if e[1] and e[0] == k][:shots]
            for j, lesson, z, g in v:
                if lesson:
                    continue
                after = verdict(names(g, M @ (z - mu), S))
                if j == k:
                    learned.append(after == "mine")
                elif verdict(names(g, M @ (z - mu), [])) == PARENT[j] != PARENT[k]:
                    broke.append(after != PARENT[j])
    return np.mean(broke), np.mean(learned)


def daily(net, E, A, cap, n=2):
    """Detections per 24 h of ordinary days, before and after someone's lessons, with none of it being that activity."""
    mu, M = A

    def one(r):
        g = np.random.default_rng(int(r["id"][1:]))
        x, b = example(r["sec"], r["bits"], r["met"], g, sim.Ring(g))
        P, Z = read(net, x)
        return len(P) / 2880, [(s["m"], M @ (Z[s["a"] : s["b"]].mean(0) - mu)) for s in candidates(P)]

    days = spread(one, cap)
    total = sum(d for d, _ in days)
    out = {}
    for p, v in E.items():
        S = [
            (e[0], M @ (e[2] - mu))
            for k in {e[0] for e in v} - {"household"}
            for e in [e for e in v if e[1] and e[0] == k][:n]
        ]
        for when, L in (("before", []), ("after", S)):
            V = [verdict(names(g, z, L)) for _, c in days for g, z in c]
            out.setdefault(when, []).append(
                (
                    sum(a != 0 for a in V) / total,
                    sum(a not in (0, 1, "walk", "nordicwalk", "stairs") for a in V) / total,
                )
            )
    return {k: np.mean(v, 0).round(2).tolist() for k, v in out.items()}


if __name__ == "__main__":
    name = sys.argv[1]
    torch.set_num_threads(1)
    T = {}
    for f in [int(c) for c in sys.argv[2]]:
        net = load(f"{ROOT}ckpt/{name}_{f}.pt")
        ctr, ltr, cte, lte = TR.split(f)
        A = lda(episodes(net, ctr, ltr, 1, 2))
        E = episodes(net, cte, lte, 2, 3)
        for s in (0, 1, 2, 3):
            T.setdefault(f"{s} lessons: exact, kind, kind before", []).append(
                np.mean([adapt(E, A, s, np.random.default_rng(i)) for i in range(5)], 0)
            )
        T.setdefault("new name for one: others broken, itself learned", []).append(harm(E, A))
        d = daily(net, E, A, cte)
        T.setdefault("detections, non-walks per ordinary day before/after lessons", []).append(d["before"] + d["after"])
        T.setdefault("people", []).append([len(E)])
    for k, v in T.items():
        print(k, np.mean(v, 0).round(3).tolist(), "per fold", [np.round(x, 2).tolist() for x in v])
