"""Every dataset becomes one array per recording, one row per second:
mean x,y,z (g) | sd of |a| | mean |  |a|-1  | clipped at 0 (ENMO, g) | sd of the vector (g).
The ring's own 30 s / 1 min summaries are simulated from these at training time."""

import os

import numpy as np

ROOT = os.environ.get("OPEN_ACTIVITY_WORK", "activity_work").rstrip("/") + "/"
for folder in ("raw", "prep", "cap", "ckpt"):
    os.makedirs(ROOT + folder, exist_ok=True)


def seconds(acc, fs):
    acc = np.asarray(acc, np.float32)
    fs = float(fs)
    n = int(len(acc) / fs)
    out = np.full((n, 6), np.nan, np.float32)
    if abs(fs - round(fs)) < 1e-6:
        k = int(round(fs))
        a = acc[: n * k].reshape(n, k, 3)
        m = np.sqrt((a**2).sum(2))
        out[:, :3] = a.mean(1)
        out[:, 3] = m.std(1)
        out[:, 4] = np.maximum(m - 1, 0).mean(1)
        out[:, 5] = np.sqrt(a.var(1).sum(1))
        return out
    e = (np.arange(n + 1) * fs).astype(int)
    for i in range(n):
        a = acc[e[i] : e[i + 1]]
        m = np.sqrt((a**2).sum(1))
        out[i] = [*a.mean(0), m.std(), np.maximum(m - 1, 0).mean(), np.sqrt(a.var(0).sum())]
    return out


def save(ds, subj, rec, sec, y, hr=None):
    y = np.asarray(y)
    assert len(y) == len(sec)
    hr = np.full(len(sec), np.nan, np.float32) if hr is None else np.asarray(hr, np.float32)
    np.savez_compressed(
        f"{ROOT}prep/{ds}__{rec}.npz", sec=sec.astype(np.float32), y=y.astype("U12"), hr=hr, subj=f"{ds}:{subj}", ds=ds
    )
