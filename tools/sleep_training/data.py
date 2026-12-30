"""Load prepared nights, augment them, and score predictions."""

import os
import sys

WORK = os.environ.get("OPEN_SLEEP_WORK", "sleep_work")
import glob
import csv
import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from feats import *

R = WORK + "/data/npz/"


def ages():
    A = {}
    p = WORK + "/data/meta/age-sex.csv"
    if os.path.exists(p):
        for l in list(csv.reader(open(p)))[1:]:
            try:
                A[("cinc", l[0])] = float(l[1])
            except:
                pass
    for l in open(WORK + "/data/meta/boas_participants.tsv").read().splitlines()[1:]:
        a = l.split("\t")
        A[("boas", a[0])] = float(a[1]) if a[1] not in ("n/a", "") else None
    return A


def pids():
    return {
        l.split("\t")[0]: l.split("\t")[4]
        for l in open(WORK + "/data/meta/boas_participants.tsv").read().splitlines()[1:]
    }


def load(ds, emg=True):
    A = ages()
    out = []
    for f in sorted(glob.glob(R + ds + "/*.npz")):
        z = np.load(f)
        lab = z["lab"]
        n = len(lab)
        s = os.path.basename(f)[:-4]
        d = dict(ds=ds, id=s, lab=lab, n=n, age=A.get((ds, s)), mot=None, alt=None, hronly=False)
        if (lab >= 0).sum() < 240 or len(set(lab[lab >= 0])) < 3:
            continue
        if ds in ("accel", "bid"):
            h = z["hr"]
            ok = (h[:, 1] > 30) & (h[:, 1] < 180)
            h = h[ok]
            h = h[np.concatenate([[True], np.diff(h[:, 0]) > 0])]
            g = np.arange(h[0, 0], h[-1, 0], 2.0)
            j = np.clip(np.searchsorted(h[:, 0], g), 1, len(h) - 1)
            near = (h[j, 0] - h[j - 1, 0]) <= 15
            # the watch reports a rate every 5-10 s, not beats: interpolate it so the 5 s gap rule does not blank it
            d["mt"], d["ibi"] = g[near], 60000 / np.interp(g, h[:, 0], h[:, 1])[near]
            d["mot"] = z["mot"]
            d["hronly"] = True
        else:
            C = []
            for k in ("t", "t_psg", "t_hb"):
                if k in z and len(z[k]) > 1000:
                    a, b = beats_from_times(z[k])
                    a2, b2 = clean(a, b)
                    C.append((len(b2) * np.median(b2) / 1000 / (n * 30) if len(b2) else 0, a2, b2, k))
            if not C:
                continue
            C.sort(key=lambda c: -c[0])
            d["cov"], d["mt"], d["ibi"], d["src"] = C[0]
            if len(C) > 1 and C[1][0] > 0.5:
                d["alt"] = C[1][1:3]
            if d["cov"] < 0.4:
                continue
            if "mot" in z and np.isfinite(z["mot"][:, 0]).mean() > 0.5:
                d["mot"] = z["mot"]
            elif emg and "emg" in z and ds != "boas":
                # chin-EMG bursts as a stand-in for movement; tonic level removed so REM atonia is not visible
                e = z["emg"]
                med = np.array([np.median(e[max(0, i - 20) : i + 21, 0]) for i in range(n)]) + 1e-9
                b = np.clip(e / med[:, None] - 2.0, 0, 30)
                d["mot"] = np.concatenate([b * 0.004, b * 1.0], 1)
        out.append(d)
    return out


def crop(mt, ibi, mot, lab, a, b):
    k = (mt >= a * 30 - 5) & (mt < b * 30 + 5)
    return mt[k] - a * 30, ibi[k], (None if mot is None else mot[a:b]), lab[a:b]


def sample(d, rng, aug=True, pm=0.3):
    mt, ibi, mot, lab, age = d["mt"], d["ibi"], d["mot"], d["lab"], d["age"]
    n = len(lab)
    fl = (0.0, 0.0)
    if aug:
        if d["alt"] is not None and rng.random() < 0.4:
            mt, ibi = d["alt"]
        sl = np.where(lab > 0)[0]
        a, b = 0, n
        if len(sl) and rng.random() < 0.6:
            a = max(0, sl[0] - int(rng.integers(0, 60)))
            b = min(n, sl[-1] + 1 + int(rng.integers(0, 40)))
        if rng.random() < 0.15:
            L = int(rng.integers(360, 1000))
            a2 = int(rng.integers(a, max(a + 1, b - L)))
            a, b = a2, min(b, a2 + L)
        mt, ibi, mot, lab = crop(mt, ibi, mot, lab, a, b)
        n = len(lab)
        ibi = ibi * rng.uniform(0.85, 1.18)
        u = rng.random()
        if u < 0.3:
            ibi = ibi + rng.normal(0, rng.uniform(2, 15), len(ibi))  # PPG timing noise / quantisation
        if rng.random() < 0.3:  # dropouts
            k = np.ones(len(ibi), bool)
            for _ in range(int(rng.integers(1, 8))):
                s = rng.uniform(0, n * 30)
                k &= ~((mt > s) & (mt < s + rng.uniform(20, 900)))
            mt, ibi = mt[k], ibi[k]
        if not d["hronly"] and rng.random() < 0.2 and len(ibi) > 200:  # HR-only device: ~5 s smoothed samples
            g = np.arange(mt[0], mt[-1], 2.0)
            w = int(rng.integers(5, 30))
            s = np.convolve(ibi, np.ones(w) / w, "same")
            j = np.clip(np.searchsorted(mt, g), 0, len(mt) - 1)
            mt, ibi = g, 60000 / np.round(60000 / np.clip(s[j], 300, 2000))
        if mot is not None and rng.random() < pm:
            mot = None
        if mot is not None:
            fl = (rng.uniform(0, 0.01), rng.uniform(0, 1.0)) if rng.random() < 0.6 else fl
            mot = mot * np.repeat(np.exp(rng.normal(0, 0.5, 2)), 3) * np.exp(rng.normal(0, 0.15, 6))
        if rng.random() < 0.4:
            age = None
    if len(mt) < 30:
        mt, ibi = d["mt"][:0], d["ibi"][:0]
    q, f = features(mt, ibi, mot, n, age, fl)
    return q, f, lab


def kappa(c):
    c = np.asarray(c, float)
    n = c.sum()
    po = np.trace(c) / n
    pe = (c.sum(0) * c.sum(1)).sum() / n**2
    return (po - pe) / (1 - pe)


DSI = {"cinc": 0, "hmc": 1, "cap": 2, "boas": 3, "accel": 4, "bid": 5}
M4 = np.array([0, 1, 1, 2, 3])  # W L D R


def conf(y, p, k=4):
    m = y >= 0
    return np.bincount(M4[y[m]] * k + p[m], minlength=k * k).reshape(k, k)


def to4(P):
    return np.stack([P[:, 0], P[:, 1] + P[:, 2], P[:, 3], P[:, 4]], 1)
