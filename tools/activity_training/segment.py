"""Turn per-epoch probabilities into activities. Mirrored in crates/oura-activity/src/segment.rs."""

import numpy as np
from data import GYM, bits

ACT = ["walk", "run", "cycle", "strength", "sport", "machine"]
NONE = ["still", "vehicle", "busy"]
SWITCH = 6.0
GAP = 6
SHORT = 8
DOUBT = 0.2
MINLEN = {0: 0, 1: 20, 2: 14, 3: 16, 4: 20, 5: 20, 6: 16}
MINP = 0.5


def group(p):
    return np.concatenate([p[:, :3].sum(1, keepdims=True), p[:, 3:]], 1)  # none + six activities


def viterbi(g, switch=SWITCH, doubt=1.0):
    lp = np.log(np.clip(g * np.r_[doubt, np.ones(g.shape[1] - 1)], 1e-4, 1))
    n, k = lp.shape
    D = lp[0].copy()
    B = np.zeros((n, k), int)
    for t in range(1, n):
        j = D.argmax()
        s = D[j] - switch
        stay = D >= s
        B[t] = np.where(stay, np.arange(k), j)
        D = np.maximum(D, s) + lp[t]
    o = np.zeros(n, int)
    o[-1] = D.argmax()
    for t in range(n - 1, 0, -1):
        o[t - 1] = B[t][o[t]]
    return o


def runs(s):
    e = np.flatnonzero(np.r_[True, s[1:] != s[:-1], True])
    return [[int(s[a]), int(a), int(b)] for a, b in zip(e[:-1], e[1:])]


def tidy(s, gap=GAP, short=SHORT):
    """Fill short interruptions of one activity: a pause, or a few walked minutes in a run."""
    s = s.copy()
    while True:
        R = runs(s)
        done = True
        for i in range(1, len(R) - 1):
            c, a, b = R[i]
            if R[i - 1][0] == R[i + 1][0] > 0 and R[i - 1][0] != c and b - a <= (gap if c <= 0 else short):
                s[a:b] = R[i - 1][0]
                done = False
                break
        if done:
            return s


def cut(g, switch, doubt):
    out = []
    for c, a, b in runs(tidy(viterbi(g, switch, doubt))):
        if c == 0:
            continue
        m = g[a:b].mean(0)
        k = int(m[1:].argmax()) + 1
        if b - a >= MINLEN[k]:
            out.append(dict(a=a, b=b, k=k, p=float(1 - m[0]), q=m[1:] / m[1:].sum(), m=m))
    return out


def candidates(p, switch=SWITCH, doubt=DOUBT):
    """What the network finds likely, then what it doubts, which mostly only a wearer's corrections bring to light."""
    g = group(p)
    out = cut(g, switch, 1.0)
    more = [s for s in cut(g, switch, doubt) if all(s["b"] <= o["a"] or o["b"] <= s["a"] for o in out)] if doubt else []
    return sorted(out + more, key=lambda s: s["a"])


def segments(p, minp=MINP, **kw):
    return [s for s in candidates(p, **kw) if s["p"] >= minp]


ANY = 7


def truth(bt):
    s = np.full(len(bt), -1)
    W = bits("walk")
    s[(bt & (GYM | W)) == 0] = 0
    for i, c in enumerate(ACT):
        s[bt == bits(c)] = i + 1
    s[bt == GYM] = ANY
    u = s.copy()
    s = tidy(np.where(s < 0, 0, s))
    ml = {**MINLEN, ANY: 20}
    return [dict(a=a, b=b, k=c) for c, a, b in runs(s) if c > 0 and b - a >= ml[c]], u


def score(P, Tr, u):
    """-> per truth: (kind, found, right type, start error, end error); per prediction: (kind, false?)"""
    ov = lambda x, y: max(0, min(x["b"], y["b"]) - max(x["a"], y["a"]))
    R = []
    F = []
    for t in Tr:
        o = [(ov(p, t), p) for p in P if ov(p, t) > 0]
        tot = sum(x for x, _ in o)
        found = tot >= 0.5 * (t["b"] - t["a"])
        k = max(o, key=lambda x: x[0])[1] if o else None
        R.append(
            (
                t["k"],
                found,
                found and (k["k"] == t["k"] or (t["k"] == ANY and k["k"] > 1)),
                k["k"] if found else 0,
                k["a"] - t["a"] if found else np.nan,
                k["b"] - t["b"] if found else np.nan,
            )
        )
    for p in P:
        x = u[p["a"] : p["b"]]
        act = (x > 0).mean()
        unk = (x < 0).mean()
        F.append((p["k"], bool(act + unk < 0.4), bool(unk >= 0.6), p["b"] - p["a"], p["p"]))
    return R, F
