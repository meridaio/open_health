"""Shared signal processing: R/pulse peaks and 30 s motion statistics."""

import numpy as np
from scipy import signal


def rpeaks(x, fs):
    x = np.nan_to_num(x.astype(np.float32))
    x -= np.median(x)
    sos = signal.butter(3, [5, min(25, fs / 2 - 1)], "band", fs=fs, output="sos")
    b = signal.sosfiltfilt(sos, x).astype(np.float32)
    e = b * b
    w = max(3, int(0.1 * fs))
    e = np.convolve(e, np.ones(w, np.float32) / w, "same")
    e = np.sqrt(np.maximum(e, 0))
    # local scale: median over 10 s blocks of the 1.5 s block maxima
    bl = int(1.5 * fs)
    n = len(e) // bl
    if n < 20:
        return np.array([])
    m = e[: n * bl].reshape(n, bl).max(1)
    m = signal.medfilt(m, 15)
    m = np.maximum(m, np.median(m) * 0.1)
    thr = np.interp(np.arange(len(e)), (np.arange(n) + 0.5) * bl, m) * 0.45
    p, _ = signal.find_peaks(e, height=thr, distance=int(0.33 * fs))
    # refine on |b| with a fixed night polarity, parabolic interpolation
    h = int(0.06 * fs)
    p = p[(p > h + 1) & (p < len(b) - h - 2)]
    seg = b[p[:, None] + np.arange(-h, h + 1)]
    pol = 1 if np.median(seg.max(1)) >= np.median(-seg.min(1)) else -1
    k = p - h + (pol * seg).argmax(1)
    k = np.clip(k, 1, len(b) - 2)
    a, c, d = pol * b[k - 1], pol * b[k], pol * b[k + 1]
    den = a - 2 * c + d
    off = np.where(np.abs(den) > 1e-9, 0.5 * (a - d) / np.where(np.abs(den) > 1e-9, den, 1), 0)
    return np.unique((k + np.clip(off, -0.5, 0.5)) / fs)


def ppgpeaks(x, fs):
    x = np.nan_to_num(x.astype(np.float64))
    q = max(1, int(fs // 64))
    if q > 1:
        x = signal.decimate(x, q, ftype="fir")
        fs = fs / q
    b = signal.sosfiltfilt(signal.butter(2, [0.6, 5], "band", fs=fs, output="sos"), x)
    best = None
    for pol in (1, -1):
        d = np.gradient(pol * b)
        bl = int(2 * fs)
        n = len(d) // bl
        m = signal.medfilt(d[: n * bl].reshape(n, bl).max(1), 15)
        thr = np.interp(np.arange(len(d)), (np.arange(n) + 0.5) * bl, m) * 0.45
        p, _ = signal.find_peaks(d, height=thr, distance=int(0.4 * fs))
        p = p[(p > 0) & (p < len(d) - 1)]
        a, c, e = d[p - 1], d[p], d[p + 1]
        den = a - 2 * c + e
        t = (p + np.clip(0.5 * (a - e) / np.where(np.abs(den) > 1e-12, den, 1), -0.5, 0.5)) / fs
        i = np.diff(t)
        v = np.mean(np.abs(np.diff(i)) < 0.15) if len(i) > 100 else 0
        h = np.mean(d[p]) if len(p) else 0
        if best is None or h > best[0]:
            best = (h, t, v)  # systolic upstroke is the steeper edge
    return best[1], best[2]


def stats6(v):
    """v: (epochs, 6) sub-window values -> tmean, max, iqr"""
    s = np.sort(v, 1)
    return np.stack([s[:, 1:5].mean(1), s[:, 5], s[:, 4] - s[:, 1]], 1)


def motion(acc, fs, n_ep):
    """acc in g (n,3), epoch grid at 0. 5 s MAD and |dAngle| -> 6 columns per 30 s."""
    w = int(round(5 * fs))
    n = n_ep * 6
    need = n * w
    a = acc[:need]
    if len(a) < need:
        a = np.concatenate([a, np.full((need - len(a), 3), np.nan)])
    a = a.reshape(n, w, 3)
    r = np.sqrt((a**2).sum(2))
    mad = np.abs(r - r.mean(1, keepdims=True)).mean(1)
    m = a.mean(1)
    ang = np.degrees(np.arctan2(m[:, 2], np.hypot(m[:, 0], m[:, 1])))
    d = np.abs(np.diff(ang, prepend=ang[:1]))
    return np.concatenate([stats6(mad.reshape(-1, 6)), stats6(d.reshape(-1, 6))], 1).astype(np.float32)


def emgmotion(x, fs, n_ep):
    b = signal.sosfilt(
        signal.butter(3, [20, min(90, fs / 2 - 1)], "band", fs=fs, output="sos"), np.nan_to_num(x.astype(np.float32))
    )
    w = int(round(5 * fs))
    n = n_ep * 6
    b = b[: n * w]
    b = np.pad(b, (0, n * w - len(b)))
    return stats6(np.sqrt((b.reshape(n, w) ** 2).mean(1)).reshape(-1, 6)).astype(np.float32)
