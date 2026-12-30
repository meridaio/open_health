"""Class sets, recordings, and the made-up ring days the network trains on."""

import csv
import glob
import re

import numpy as np

import sim
from common import ROOT

C = ["still", "vehicle", "busy", "walk", "run", "cycle", "strength", "sport", "machine"]
NC = len(C)
I = {c: i for i, c in enumerate(C)}


def bits(*n):
    return sum(1 << I[c] for c in n)


ALL = (1 << NC) - 1
GYM = bits("run", "cycle", "strength", "sport", "machine")
LAB = dict(
    sit=bits("still"),
    lie=bits("still"),
    eat=bits("still"),
    stand=bits("still", "busy"),
    clap=bits("still", "busy"),
    household=bits("busy"),
    vehicle=bits("vehicle"),
    walk=bits("walk"),
    nordicwalk=bits("walk"),
    stairs=bits("walk"),
    run=bits("run"),
    cycle=bits("cycle"),
    gym=bits("strength"),
    jump=bits("strength"),
    soccer=bits("sport"),
    basketball=bits("sport"),
    catch=bits("sport"),
    row=bits("machine"),
    elliptical=bits("machine"),
    stepper=bits("machine"),
)
MET = dict(
    sit=(1.2, 1.5),
    lie=(1, 1.2),
    eat=(1.4, 1.7),
    stand=(1.5, 2),
    clap=(1.6, 2),
    household=(2.3, 3.8),
    vehicle=(1.3, 2.2),
    walk=(2.8, 4.5),
    nordicwalk=(4.5, 6.5),
    stairs=(4, 7),
    run=(7.5, 11.5),
    cycle=(4.5, 9),
    gym=(4, 7),
    jump=(7, 10),
    soccer=(5, 9),
    basketball=(5, 9),
    catch=(2.5, 5),
    row=(5, 9),
    elliptical=(4.5, 8),
    stepper=(5, 9),
)


def cap_bits():
    W = {}
    with open(ROOT + "raw/capture24/meta/annotation-label-dictionary.csv") as f:
        for r in csv.DictReader(f):
            a, s = r["annotation"], r["label:WillettsSpecific2018"]
            if re.search("12150|running;", a) and "playing" not in a:
                b = bits("run")
            elif "hiking" in a:
                b = bits("walk")
            elif s in ("sleep", "sitting"):
                b = bits("still")
            elif s == "vehicle":
                b = bits("vehicle")
            elif s == "bicycling":
                b = bits("cycle")
            elif s == "walking":
                b = bits("walk")
            elif s == "standing":
                b = bits("still", "busy")
            elif s == "sports":
                b = GYM
            elif s == "mixed-activity" and "transportation;walking" in a:
                b = bits("walk")
            elif s == "mixed-activity" and re.search("walking", a):
                b = bits("busy", "walk")
            else:
                b = bits("busy")
            W[a] = b
    return W


def load_capture():
    W = cap_bits()
    out = []
    for f in sorted(glob.glob(ROOT + "cap/P*.npz")):
        z = np.load(f)
        b = np.array([W.get(str(n), ALL) if n else ALL for n in z["names"]], np.int32)[z["lab"]]
        out.append(dict(id=f[-8:-4], ds="capture", sec=z["sec"], bits=b, met=z["met"]))
    return out


def load_lab(names):
    out = []
    for d in names:
        for f in sorted(glob.glob(f"{ROOT}prep/{d}__*.npz")):
            z = np.load(f)
            out.append(dict(id=str(z["subj"]), ds=d, sec=z["sec"], y=z["y"], hr=z["hr"], file=f.split("__")[1][:-4]))
    return out


def folds(ids, k=5, seed=7):
    u = sorted(set(ids))
    r = np.random.default_rng(seed)
    r.shuffle(u)
    return {p: i % k for i, p in enumerate(u)}


class Bouts:
    """Lab recordings cut into runs of one label, so that a workout can be put together."""

    def __init__(s, labs):
        s.by = {}
        s.life = []  # see load_life
        s.real = {"cycle": [], "sit": []}  # recordings with a measured pulse, kept whole
        for r in labs:
            if r["ds"] == "e4bike":
                k = "sit" if r["file"].startswith("STRESS") else "cycle"
                c = np.flatnonzero(r["y"] == k)
                h = r["hr"]
                if len(c) < 120 or not np.isfinite(h).any():
                    continue
                c = slice(c[0], c[-1] + 1)
                q = h[c] - np.nanpercentile(h, 5) + 5
                if np.isfinite(r["sec"][c]).all():
                    s.real[k].append((r["id"], r["sec"][c], q))
                continue
            y = r["y"]
            e = np.flatnonzero(np.r_[True, y[1:] != y[:-1], True])
            for a, b in zip(e[:-1], e[1:]):
                l = str(y[a])
                if l in LAB and b - a >= 8 and np.isfinite(r["sec"][a:b, 0]).mean() > 0.95:
                    s.by.setdefault(l, {}).setdefault(r["id"], []).append(np.nan_to_num(r["sec"][a:b]))

    def piece(s, l, person, n, rng):
        """n seconds of one label from one person, repeating their recording if it is short."""
        P = s.by[l]
        person = person if person in P else rng.choice(list(P))
        q = P[person]
        out = []
        k = 0
        while k < n:
            r = q[rng.integers(len(q))]
            a = rng.integers(max(1, len(r) - 20)) if len(r) > 40 else 0
            r = r[a : a + n - k]
            out.append(r)
            k += len(r)
        return np.concatenate(out)

    def pick(s, l, rng):
        # datasets count equally, then people within one
        P = list(s.by[l])
        D = sorted({p.split(":")[0] for p in P})
        d = D[rng.integers(len(D))]
        P = [p for p in P if p.startswith(d + ":")]
        return P[rng.integers(len(P))]

    def make(s, kind, rng, mins=None):
        """-> seconds x 6, class bits per second, true MET per second"""
        if kind in ("cycle", "decoy") and s.real[k := "cycle" if kind == "cycle" else "sit"] and rng.random() < 0.25:
            _, S, h = s.real[k][rng.integers(len(s.real[k]))]
            return S, np.full(len(S), bits("cycle") if k == "cycle" else LAB["sit"]), np.full(len(S), np.nan), h
        S, B, M = [], [], []

        def add(l, person, n):
            n = max(1, int(n))
            S.append(s.piece(l, person, n, rng))
            B.append(np.full(n, cls if cls else LAB[l]))
            M.append(np.full(n, eff.setdefault(l, rng.uniform(*MET[l]))))

        eff = {}
        cls = 0
        if kind in ("walk", "run", "cycle", "machine"):
            l = {
                "walk": ["walk", "walk", "walk", "stairs", "nordicwalk"],
                "run": ["run"],
                "cycle": ["cycle"],
                "machine": ["row", "elliptical", "stepper"],
            }[kind]
            l = [x for x in l if x in s.by]
            l = l[rng.integers(len(l))]
            p = s.pick(l, rng)
            T = 60 * (mins or np.exp(rng.uniform(np.log(5), np.log(80))))
            cls = bits(kind)
            k = 0
            while k < T:
                n = min(T - k, rng.uniform(120, 1500))
                add(l, p, n)
                k += n
                if k < T and rng.random() < 0.5:
                    g = rng.uniform(10, 120)
                    add(["stand", "walk"][rng.integers(2)], p, g)
                    k += g
        elif kind == "strength":
            p = s.pick("gym", rng)
            T = 60 * (mins or rng.uniform(12, 75))
            cls = bits("strength")
            k = 0
            rest = rng.uniform(20, 150)
            st = rng.uniform(20, 60)
            d = rng.choice(["stand", "sit"])
            while k < T:
                l = "gym" if rng.random() < 0.8 or "jump" not in s.by else "jump"
                n = st * rng.uniform(0.6, 1.5)
                add(l, p, n)
                g = rest * rng.uniform(0.5, 1.6)
                add(d if rng.random() < 0.8 else "walk", p, g)
                k += n + g
        elif kind == "sport":
            l = ["soccer", "basketball", "catch"][rng.choice(3, p=[0.35, 0.45, 0.2])]
            p = s.pick(l, rng)
            T = 60 * (mins or rng.uniform(12, 90))
            cls = bits("sport")
            k = 0
            while k < T:
                n = rng.uniform(20, 300)
                add(l, p, n)
                g = rng.uniform(5, 90)
                add(["stand", "walk", "run"][rng.choice(3, p=[0.35, 0.4, 0.25])], p, g)
                k += n + g
        else:  # something ordinary, so that being spliced in is no hint of exercise
            l = ["sit", "lie", "eat", "stand", "household", "clap", "vehicle"][
                rng.choice(7, p=[0.15, 0.05, 0.2, 0.15, 0.3, 0.05, 0.1])
            ]
            if l not in s.by:
                l = "sit"
            p = s.pick(l, rng)
            add(l, p, 60 * rng.uniform(5, 60))
        S = np.concatenate(S)
        return S, np.concatenate(B), np.concatenate(M), np.full(len(S), np.nan)


def epoch_bits(b):
    """Majority class set of each 30 s (b holds few distinct values)."""
    n = len(b) // 30
    x = b[: n * 30].reshape(n, 30)
    u = np.unique(x)
    c = np.stack([(x == v).sum(1) for v in u], 1)
    k = c.argmax(1)
    r = u[k]
    r = np.where(c.max(1) >= 16, r, ALL)
    return r.astype(np.int32)


def example(sec, b, met, rng, ring=None, real=None, rest=None, over=None, drop=False):
    ring = ring or sim.Ring(rng)
    m, s, e = sim.motion(sec, ring, rng if ring.noise else None)
    n = len(s)
    if real is None:
        t = met[: n * 30].reshape(n, 30)
        t = np.where(np.isfinite(t), t, np.nan)
        import warnings

        with warnings.catch_warnings():
            warnings.simplefilter("ignore")
            t = np.nanmean(t, 1)
        t = np.where(np.isfinite(t), t, np.nan_to_num(e, nan=1.3))
        h = sim.fake_pulse(t, ring, rng)
        rest = ring.rest + rng.normal(0, 3)
        if over is not None:
            o = over[: n * 30].reshape(n, 30)
            o = np.where(np.isfinite(o).any(1), np.nan_to_num(o).sum(1) / np.maximum(np.isfinite(o).sum(1), 1), np.nan)
            h = np.where(np.isfinite(o), ring.rest + o, h)
    else:
        h = real
    if drop:  # ways the ring may leave holes
        if rng.random() < 0.3:
            s = np.where(s <= rng.integers(1, 3), np.nan, s)
        if rng.random() < 0.15:
            s = np.full(n, np.nan)
        for v in (s, e):
            if rng.random() < 0.2:
                for _ in range(rng.integers(1, 5)):
                    a = rng.integers(n)
                    v[a : a + rng.integers(2, 40)] = np.nan
        m = np.where(np.isfinite(s)[:, None], m, np.nan)
    h = sim.sample_pulse(h, s, rng)
    return sim.features(m, s, e, h, rest), epoch_bits(b)


KINDS = ["walk", "run", "cycle", "strength", "sport", "machine", "decoy"]
KP = [0.12, 0.18, 0.15, 0.17, 0.12, 0.12, 0.14]
T = 360


def draw(cap, bouts, rng, insert=None, ring=None):
    """One 3 h training example."""
    if insert is None and bouts.life and rng.random() < 0.15:
        r = bouts.life[rng.integers(len(bouts.life))]
        a = rng.integers(len(r["pulse"]) - T)
        cut = slice(a * 30, (a + T) * 30)
        rest = r["rest"] + rng.normal(0, 3)
        real = r["pulse"][a : a + T]
        return example(
            r["sec"][cut], r["bits"][cut], np.full(T * 30, np.nan), rng, ring, real=real, rest=rest, drop=True
        )
    r = cap[rng.integers(len(cap))]
    n = T * 30
    L = len(r["sec"])
    a = rng.integers(L - n)
    if rng.random() < 0.6 and len(r["act"]):
        a = int(np.clip(r["act"][rng.integers(len(r["act"]))] - rng.integers(n), 0, L - n))
    sec = r["sec"][a : a + n].copy()
    b = r["bits"][a : a + n].copy()
    met = r["met"][a : a + n].copy()
    over = np.full(n, np.nan)
    if insert or (insert is None and rng.random() < 0.6):
        for _ in range(1 if insert else rng.integers(1, 4)):
            k = insert or KINDS[rng.choice(len(KINDS), p=KP)]
            S, B, M, H = bouts.make(k, rng)
            S = S[: n - 600]
            B = B[: n - 600]
            M = M[: n - 600]
            H = H[: n - 600]
            S = S.copy()
            S[:, :3] = S[:, :3] @ sim.rot(rng).T
            S[:, 4] *= np.exp(rng.normal(0, 0.3))
            at = rng.integers(n - len(S))
            over[at : at + len(S)] = H
            sec[at : at + len(S)] = S
            b[at : at + len(S)] = B
            met[at : at + len(S)] = M
    return example(sec, b, met, rng, ring, over=over, drop=insert is None)


def prepare(cap):
    for r in cap:
        r["act"] = np.flatnonzero(
            (r["bits"] & (bits("walk") | GYM) > 0) & (r["bits"] & bits("still") == 0) & (r["bits"] != ALL)
        )[::30]
        r["act"] = np.r_[r["act"], np.flatnonzero(r["bits"] == bits("vehicle"))[::90]]
    return cap


def load_life():
    """Unlabelled daily life with a measured pulse. While the pulse stays near rest it cannot be a workout; the rest of
    the time says nothing."""
    R = load_lab(["bigideas"])
    lows = {}
    for r in R:
        n = len(r["sec"]) // 30
        x = r["hr"][: n * 30].reshape(n, 30)
        seen = np.isfinite(x)
        r["pulse"] = np.where(seen.any(1), np.where(seen, x, 0).sum(1) / np.maximum(seen.sum(1), 1), np.nan)
        lows.setdefault(r["id"], []).append(np.nanpercentile(r["pulse"], 3) if seen.any() else np.nan)
    for r in R:
        r["rest"] = float(np.nanmedian(lows[r["id"]]))
        calm = np.zeros(len(r["pulse"]), bool)
        k = 10  # five minutes to each side
        p = np.pad(r["pulse"], k, constant_values=np.nan)
        w = np.lib.stride_tricks.sliding_window_view(p, 2 * k + 1)
        seen = np.isfinite(w).sum(1)
        calm = (seen > k) & (np.where(np.isfinite(w), w, 0).sum(1) / np.maximum(seen, 1) < r["rest"] + 25)
        r["bits"] = np.repeat(np.where(calm, ALL & ~GYM, ALL), 30).astype(np.int32)
        r["sec"] = r["sec"][: len(r["bits"])]
    return [r for r in R if np.isfinite(r["rest"])]
