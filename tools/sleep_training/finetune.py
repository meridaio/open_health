"""Fine-tune with five-fold cross-validation by person and report out-of-fold accuracy."""

import os
import sys

WORK = os.environ.get("OPEN_SLEEP_WORK", "sleep_work")
import argparse
import pickle

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from concurrent.futures import ProcessPoolExecutor

from train import *

K = 5


def folds(D):
    if D[0]["ds"] == "accel":
        r = np.random.default_rng(7).permutation(len(D))
        return [int(np.where(r == i)[0][0]) % K for i in range(len(D))]
    p = {d["id"]: d["id"][-4:-2] for d in D} if D[0]["ds"] == "bid" else pids()  # Bidslab07_3: person 07, night 3
    u = sorted({p[d["id"]] for d in D}, key=int)
    r = np.random.default_rng(7).permutation(len(u))
    f = {u[j]: i % K for i, j in enumerate(r)}
    return [f[p[d["id"]]] for d in D]


class Mix:
    """BOAS nights repeated, plus a fresh random draw of clinic nights every time it is indexed"""

    def __init__(s, b, c, rep, nc):
        s.b, s.c, s.rep, s.nc = b, c, rep, nc

    def __len__(s):
        return len(s.b) * s.rep + s.nc

    def __getitem__(s, i):
        if i < len(s.b) * s.rep:
            return s.b[i % len(s.b)]
        k = ["cinc", "hmc", "cap"][np.random.choice(3, p=[0.5, 0.3, 0.2])]
        return s.c[k][np.random.randint(len(s.c[k]))]


def clinic():
    out = {}
    for k in ("cinc", "hmc", "cap"):
        D = load(k)
        r = np.random.default_rng(3).permutation(len(D))
        out[k] = [D[i] for i in r[{"cinc": 60, "hmc": 20, "cap": 0}[k] :]]
    return out


def run(a):
    k, A = a
    torch.set_num_threads(1)
    D = load("boas")
    F = folds(D)
    tr = [d for d, f in zip(D, F) if f != k]
    te = [d for d, f in zip(D, F) if f == k]
    for w in A.watch.split():
        D = load(w)
        F = folds(D)
        tr += [d for d, f in zip(D, F) if f != k]
        te += [d for d, f in zip(D, F) if f == k]
    net = Net(p=A.drop)
    if A.init:
        net.load_state_dict(padded(torch.load(A.init)))
    lg = open(WORK + f"/oof/{A.name}_{k}.log", "w")
    fit(
        net,
        Mix(tr, clinic(), A.rep, A.nc) if A.nc else tr,
        A.ep,
        A.lr,
        A.bs,
        A.seed * 10 + k,
        A.pm,
        None,
        log=lambda m: print(m, file=lg, flush=True),
        workers=0,
    )
    torch.save(net.state_dict(), WORK + f"/ckpt/{A.name}_{k}.pt")
    P = predict(net, te)
    return [(d["id"], p) for d, p in zip(te, P)]


def padded(S):
    """Older checkpoints have fewer scoring-convention rows; the missing ones start at zero."""
    S["bias"] = torch.cat([S["bias"], torch.zeros(6 - len(S["bias"]), 5)])
    return S


def report(D, P, t=""):
    k, a, nk, c = score(D, P)
    s = c.diagonal() / c.sum(1)
    pr = c.diagonal() / c.sum(0)
    w = c[0, 0] / c[0].sum()
    sl = c[1:, 1:].sum() / c[1:].sum()
    print(
        f"{t} n={len(D)} kappa={k:.3f} acc={a:.3f} night-kappa={nk:.3f} sens W/L/D/R={np.round(s, 2)} prec={np.round(pr, 2)} | sleep sens={sl:.3f} wake spec={w:.3f}",
        flush=True,
    )


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("name")
    p.add_argument("--init")
    p.add_argument("--ep", type=int, default=40)
    p.add_argument("--lr", type=float, default=2e-3)
    p.add_argument("--bs", type=int, default=8)
    p.add_argument("--seed", type=int, default=0)
    p.add_argument("--pm", type=float, default=0.15)
    p.add_argument("--drop", type=float, default=0.15)
    p.add_argument("--watch", default="", help="watch datasets to add, e.g. 'accel bid'")
    p.add_argument("--nc", type=int, default=0)
    p.add_argument("--rep", type=int, default=3)
    p.add_argument("-j", type=int, default=4)
    A = p.parse_args()
    with ProcessPoolExecutor(A.j) as x:
        R = dict(sum(x.map(run, [(k, A) for k in range(K)]), []))
    D = [d for d in load("boas") if d["id"] in R]
    P = [R[d["id"]] for d in D]
    pickle.dump(R, open(WORK + f"/oof/{A.name}.pkl", "wb"))
    report(D, P, A.name)
    m = [i for i, d in enumerate(D) if d["mot"] is not None]
    report([D[i] for i in m], [P[i] for i in m], A.name + " motion")
    for w in A.watch.split():
        D = load(w)
        report(D, [R[d["id"]] for d in D], f"{A.name} {w}")
