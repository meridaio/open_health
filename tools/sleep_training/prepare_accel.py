"""sleep-accel: Apple Watch heart rate and wrist motion."""

import os
import sys

WORK = os.environ.get("OPEN_SLEEP_WORK", "sleep_work")
import re
import subprocess

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from signals import *
from fetch import get
from concurrent.futures import ProcessPoolExecutor
import pandas as pd

P = "https://physionet-open.s3.amazonaws.com/sleep-accel/1.0.0/"
T = WORK + "/data/tmp/"


def one(s):
    a = []
    for d, x in (("labels", "labeled_sleep"), ("heart_rate", "heartrate"), ("motion", "acceleration")):
        f = T + f"{s}_{x}"
        get(P + f"{d}/{s}_{x}.txt", f)
        a.append(
            pd.read_csv(f, sep=r"[ ,]", engine="c" if d == "motion" and False else "python", header=None).values
            if d != "motion"
            else pd.read_csv(f, sep=" ", header=None).values
        )
        os.remove(f)
    L, H, M = a
    n = len(L)
    lab = np.array([{0: 0, 1: 1, 2: 2, 3: 3, 4: 3, 5: 4}.get(int(v), -1) for v in L[:, 1]], np.int8)
    t0 = L[0, 0]
    H = H[(H[:, 0] >= t0 - 60) & (H[:, 0] <= t0 + n * 30 + 60)]
    M = M[(M[:, 0] >= t0) & (M[:, 0] < t0 + n * 30)]
    H = H[np.argsort(H[:, 0])]
    M = M[np.argsort(M[:, 0])]
    # irregular ~50 Hz: resample to a uniform grid, NaN across gaps over 1 s
    g = np.arange(0, n * 30, 0.02)
    X = np.stack([np.interp(g, M[:, 0] - t0, M[:, k]) for k in (1, 2, 3)], 1)
    j = np.clip(np.searchsorted(M[:, 0] - t0, g), 1, len(M) - 1)
    X[(M[j, 0] - M[j - 1, 0]) > 1] = np.nan
    mo = motion(X, 50, n)
    np.savez_compressed(WORK + f"/data/npz/accel/{s}.npz", lab=lab, hr=np.stack([H[:, 0] - t0, H[:, 1]], 1), mot=mo)
    return f"{s} n={n} hr={len(H)} {np.bincount(lab[lab >= 0], minlength=5)} {np.nanpercentile(mo, [10, 50, 90], 0).round(4).tolist()} nan={np.isnan(mo[:, 0]).mean():.3f}"


if __name__ == "__main__":
    r = subprocess.run(
        ["curl", "-s", "https://physionet-open.s3.amazonaws.com/?list-type=2&prefix=sleep-accel/1.0.0/labels/"],
        capture_output=True,
        text=True,
    ).stdout
    with ProcessPoolExecutor(3) as p:
        for m in p.map(one, sorted(set(re.findall(r"labels/(\d+)_", r)))):
            print(m, flush=True)
