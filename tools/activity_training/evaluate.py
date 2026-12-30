import sys
from data import *
from segment import *
from model import *
import torch
import collections
import multiprocessing
import train as TR


def load(path):
    k = torch.load(path)
    n = Net(w=k["w"])
    n.load_state_dict(k["state"])
    return n.eval()


def _call(i):
    return _job(i)


def spread(fn, items):
    """`[fn(x) for x in items]` on every core. The workers are forks, so `fn` may be a closure."""
    global _job
    items = list(items)
    _job = lambda i: fn(items[i])
    with multiprocessing.get_context("fork").Pool(initializer=torch.set_num_threads, initargs=(1,)) as p:
        return p.map(_call, range(len(items)), chunksize=1)


def prob(n, x):
    with torch.no_grad():
        return torch.softmax(n(torch.from_numpy(x)[None]), -1)[0].numpy()


def natural(net, cap, rng=None, pulse=True):
    """Whole CAPTURE-24 days of unseen people."""

    def one(r):
        g = np.random.default_rng(int(r["id"][1:]) + (1000 if rng else 0))
        ring = sim.Ring(g)
        if not rng:
            d = sim.Ring()
            ring.thr, ring.gain, ring.off, ring.noise = d.thr, d.gain, d.off, d.noise
        x, b = example(r["sec"], r["bits"], r["met"], g, ring)
        if not pulse:
            x[:, 12:15] = 0
        return r["id"], prob(net, x), b

    return spread(one, cap)


def workouts(net, cap, bouts, n=40, seed=5, pulse=True):
    """Lab workouts of unseen people placed inside unseen people's days."""

    def one(job):
        k, i = job
        x, b = draw(cap, bouts, np.random.default_rng([seed, KINDS.index(k), i]), insert=k)
        if not pulse:
            x[:, 12:15] = 0
        return k, prob(net, x), b

    return spread(one, [(k, i) for k in KINDS for i in range(n)])


def epoch_table(O):
    M = np.zeros((7, 7))
    for _, p, b in O:
        g = group(p).argmax(1)
        _, u = truth(b)
        for c in range(7):
            M[c] += np.bincount(g[u == c], minlength=7)
    return M


def seg_table(O, **kw):
    R = []
    F = []
    h = 0
    for _, p, b in O:
        t, u = truth(b)
        r, f = score(segments(p, **kw), t, u)
        R += r
        F += f
        h += (u >= 0).sum() / 120
    return R, F, h


N = ["none"] + ACT + ["gym?"]


def show(O, title, **kw):
    M = epoch_table(O)
    print("##", title)
    print(
        "epoch recall",
        {N[i]: round(M[i, i] / M[i].sum(), 2) for i in range(7) if M[i].sum() > 20},
        "precision",
        {N[i]: round(M[i, i] / M[:, i].sum(), 2) for i in range(7) if M[:, i].sum() > 20},
    )
    po = np.trace(M) / M.sum()
    pe = (M.sum(0) * M.sum(1)).sum() / M.sum() ** 2
    print("kappa", round((po - pe) / (1 - pe), 3))
    R, F, h = seg_table(O, **kw)
    for k in range(1, 8):
        r = [x for x in R if x[0] == k]
        if r:
            print(
                f"  {N[k]:9s} n={len(r):4d} found {np.mean([x[1] for x in r]):.2f} right type {np.mean([x[2] for x in r]):.2f}  start/end err min {np.nanmedian(np.abs([x[4] for x in r])) / 2:.1f}/{np.nanmedian(np.abs([x[5] for x in r])) / 2:.1f}  as",
                dict(collections.Counter(N[x[3]] for x in r).most_common(4)),
            )
    for k in range(1, 7):
        f = [x for x in F if x[0] == k]
        if f:
            print(f"  predicted {N[k]:9s} {len(f):4d} false {sum(x[1] for x in f)} unlabelled {sum(x[2] for x in f)}")
    print(
        "  false per 24 labelled h: walk %.2f, workouts %.2f"
        % (sum(x[1] for x in F if x[0] == 1) / h * 24, sum(x[1] for x in F if x[0] > 1) / h * 24)
    )
    return R, F


def external(net, ds, seed=3, only=None):
    """Recordings from datasets that never enter training, embedded in nothing: their own timeline."""

    def one(r):
        b = np.array([LAB.get(str(v), ALL) for v in r["y"]], np.int32)
        g = np.random.default_rng(seed)
        ring = sim.Ring(g)
        d = sim.Ring()
        ring.thr, ring.gain, ring.off, ring.noise = d.thr, d.gain, d.off, d.noise
        n = len(b) // 30
        h = np.nanmean(r["hr"][: n * 30].reshape(n, 30), 1) if np.isfinite(r["hr"]).any() else np.full(n, np.nan)
        rest = np.nanpercentile(h, 5) - 5 if np.isfinite(h).any() else 60
        x, eb = example(r["sec"], b, np.full(len(b), np.nan), g, ring, real=h, rest=rest)
        return r["file"], prob(net, x), eb

    return spread(one, [r for r in load_lab([ds]) if only is None or r["id"] in only])


def ordinary(net, life):
    def one(r):
        n = len(r["pulse"])
        g = np.random.default_rng(3)
        ring = sim.Ring(g)
        d = sim.Ring()
        ring.thr, ring.gain, ring.off, ring.noise = d.thr, d.gain, d.off, d.noise
        x, _ = example(r["sec"], r["bits"], np.full(n * 30, np.nan), g, ring, real=r["pulse"], rest=r["rest"])
        return prob(net, x)

    return spread(one, life)


if __name__ == "__main__":
    name = sys.argv[1]
    F = [int(c) for c in sys.argv[2]]
    A = []
    B = []
    AR = []
    AN = []
    torch.set_num_threads(1)
    for f in F:
        net = load(f"{ROOT}ckpt/{name}_{f}.pt")
        _, _, cap, lab = TR.split(f)
        bo = Bouts(lab)
        A += natural(net, cap)
        AR += natural(net, cap, 1)
        AN += natural(net, cap, None, False)
        B += workouts(net, cap, bo, 40, f)
    show(A, "whole days, unseen people")
    show(AR, "whole days, odd rings")
    show(AN, "whole days, no pulse")
    show(B, "lab workouts placed in days")
    for d in ["e4bike", "walkdrive", "scientisst", "wristppg"]:
        O = []
        if d == "e4bike":
            for f in F:
                O += external(load(f"{ROOT}ckpt/{name}_{f}.pt"), d, only={r["id"] for r in TR.split(f)[3]})
        else:
            O += external(load(f"{ROOT}ckpt/{name}_{F[0]}.pt"), d)
        M = epoch_table(O)
        print(
            "external",
            d,
            "recall",
            {N[i]: (round(M[i, i] / M[i].sum(), 2), int(M[i].sum() / 2)) for i in range(7) if M[i].sum() > 5},
        )
        print(M.astype(int)[M.sum(1) > 0].tolist())
    O = []  # daily life with a measured pulse, no labels
    for f in F:
        O += ordinary(load(f"{ROOT}ckpt/{name}_{f}.pt"), TR.life(f)[1])
    days = sum(len(p) for p in O) / 2880
    n = collections.Counter(N[s["k"]] for p in O for s in segments(p))
    print(f"unlabelled daily life: {days:.0f} days, detections a day", {k: round(v / days, 2) for k, v in n.items()})
