"""Night -> model inputs. Mirrored in Rust (oura-sleep/src/features.rs); keep in step.

Inputs: beats as (mid_time_s, ibi_ms) + motion (n,6) [mad tmean,max,iqr | angle tmean,max,iqr], NaN = missing.
Outputs: seq (2, n*60) 2 Hz relative log-IBI + mask, feat (n, F)."""

import numpy as np

HZ = 2
SP = 60
W = 256


def beats_from_times(t):
    ibi = np.diff(t) * 1000
    return (t[:-1] + t[1:]) / 2, ibi


def clean(mt, ibi):
    ok = (ibi >= 300) & (ibi <= 2000) & np.isfinite(ibi)
    mt, ibi = mt[ok], ibi[ok]
    if len(ibi) < 30:
        return mt[:0], ibi[:0]
    p = np.concatenate([np.full(5, np.nan), ibi, np.full(5, np.nan)])
    w = np.lib.stride_tricks.sliding_window_view(p, 11)
    med = np.nanmedian(w, 1)
    ok = np.abs(ibi - med) <= 0.25 * med
    return mt[ok], ibi[ok]


def nmed(v):
    v = v[np.isfinite(v)]
    return float(np.median(v)) if len(v) else 0.0


def rz(v, clip=5.0):
    """robust z over the night, missing -> 0"""
    f = v[np.isfinite(v)]
    if len(f) < 10:
        return np.zeros_like(v)
    q1, q2, q3 = np.percentile(f, [25, 50, 75])
    return np.nan_to_num(np.clip((v - q2) / max((q3 - q1) / 1.349, 1e-3), -clip, clip), nan=0.0)


def boxmean(v, m, h):
    """masked mean of v over [i-h, i+h] on the sample grid"""
    c = np.concatenate([[0], np.cumsum(np.where(m, v, 0))])
    k = np.concatenate([[0], np.cumsum(m.astype(np.float64))])
    n = len(v)
    a = np.clip(np.arange(n) - h, 0, n)
    b = np.clip(np.arange(n) + h + 1, 0, n)
    d = k[b] - k[a]
    return np.where(d > 0, (c[b] - c[a]) / np.maximum(d, 1), np.nan)


HANN = 0.5 - 0.5 * np.cos(2 * np.pi * np.arange(W) / W)


def features(mt, ibi, mot, n, age=None, floor=(0.0, 0.0)):
    # one common noise floor (g, degrees) so a quieter sensor does not read as more movement
    floor = (np.hypot(0.005, floor[0]), np.hypot(0.3, floor[1]))
    N = n * SP
    g = (np.arange(N) + 0.5) / HZ
    if len(ibi) >= 30:
        li = np.log(ibi)
        y = np.interp(g, mt, li)
        j = np.clip(np.searchsorted(mt, g), 1, len(mt) - 1)
        m = ((mt[j] - mt[j - 1]) <= 5) & (g >= mt[0] - 1) & (g <= mt[-1] + 1)
        base = nmed(y[m]) if m.any() else 0.0
        y = np.where(m, y - base, 0.0)
        d = np.diff(ibi)
        cons = np.diff(mt) <= 2.0  # consecutive beats
        dt = (mt[:-1] + mt[1:]) / 2
        d2 = np.where(cons, d * d, 0.0)
        C = np.concatenate([[0], np.cumsum(d2)])
        K = np.concatenate([[0], np.cumsum(cons.astype(float))])
    else:
        y = np.zeros(N)
        m = np.zeros(N, bool)
        dt = np.zeros(0)
        C = K = np.zeros(1)
    ce = np.arange(n) * 30.0 + 15

    def rmssd(h):
        a = np.searchsorted(dt, ce - h)
        b = np.searchsorted(dt, ce + h)
        k = K[b] - K[a]
        return np.where(k >= 10, 0.5 * np.log(np.maximum((C[b] - C[a]) / np.maximum(k, 1), 1.0)), np.nan)

    r1, r5 = rmssd(30.0), rmssd(150.0)
    ci = np.arange(n) * SP + SP // 2
    m30, m300, m1200 = (boxmean(y, m, h)[ci] for h in (30, 300, 1200))
    s30, s300 = (np.sqrt(np.maximum(boxmean(y * y, m, h)[ci] - a * a, 0)) for h, a in ((30, m30), (300, m300)))
    cov = boxmean(m.astype(float), np.ones(N, bool), 30)[ci]
    # spectrum over 128 s; masked samples sit at the local mean
    yp = np.concatenate([np.zeros(W // 2), y, np.zeros(W // 2)])
    mp = np.concatenate([np.zeros(W // 2, bool), m, np.zeros(W // 2, bool)])
    ix = ci[:, None] + np.arange(W)
    Y = yp[ix]
    M = mp[ix]
    k = M.sum(1)
    mu = (Y * M).sum(1) / np.maximum(k, 1)
    Y = np.where(M, Y - mu[:, None], 0) * HANN
    P = np.abs(np.fft.rfft(Y, axis=1)) ** 2
    ok = k >= W // 2
    L = lambda v: np.where(ok, np.log(v + 1e-6), np.nan)
    vlf, lf, hfb = P[:, 1:6].sum(1), P[:, 6:19].sum(1), P[:, 19:55]  # bin = 1/128 Hz
    hf = hfb.sum(1)
    pk = hfb.argmax(1)
    Pp = P[np.arange(n)[:, None], 19 + pk[:, None] + np.arange(-1, 2)].sum(1)
    pf = np.where(ok, (19 + pk) / 128.0, np.nan)
    conc = np.where(ok, Pp / (hf + 1e-6), np.nan)
    hrs = [r1, r5, np.log(s30 + 1e-3), np.log(s300 + 1e-3), L(vlf), L(lf), L(hf), L(lf) - L(hf), pf, conc]
    F = [np.clip(np.nan_to_num(v * 5), -5, 5) for v in (m30, m300, m30 - m300, m300 - m1200)] + [rz(v) for v in hrs]
    F += [
        np.nan_to_num((r5 - 3.4)),
        np.nan_to_num((L(lf) - L(hf)) / 2),
        np.nan_to_num((pf - 0.25) * 10),
        np.nan_to_num((conc - 0.4) * 3),
        cov,
    ]
    # motion
    if mot is None:
        mot = np.full((n, 6), np.nan)
    mok = np.isfinite(mot).all(1)
    fl = np.array([floor[0]] * 2 + [floor[0] * 0.1] + [floor[1]] * 2 + [floor[1] * 0.7])
    lg = np.log(np.sqrt(np.maximum(mot, 0) ** 2 + fl**2) + np.array([0.002] * 3 + [0.05] * 3))
    if mok.sum() >= 20:
        q = np.percentile(lg[mok], 30, axis=0)
        rel = np.clip(np.where(mok[:, None], lg - q, 0), -1, 6)
    else:
        rel = np.zeros((n, 6))
        mok = np.zeros(n, bool)
    act = (rel[:, 1] > 1.0) | (rel[:, 4] > 1.5)  # an epoch with movement
    since = np.zeros(n)
    u = 20.0
    for i in range(n):
        u = 0.0 if act[i] else min(u + 1, 60.0)
        since[i] = u
    until = np.zeros(n)
    u = 20.0
    for i in range(n - 1, -1, -1):
        u = 0.0 if act[i] else min(u + 1, 60.0)
        until[i] = u
    a5 = boxmean(act.astype(float), mok, 10)
    a30 = boxmean(act.astype(float), mok, 30)
    F += (
        [rel[:, k] for k in range(6)]
        + [
            np.where(mok, v, 0)
            for v in (np.log1p(since) / 2, np.log1p(until) / 2, np.nan_to_num(a5), np.nan_to_num(a30))
        ]
        + [mok.astype(float)]
    )
    i = np.arange(n)
    F += [i / 1000.0, np.minimum((n - i) / 200.0, 2.0), np.full(n, n / 1000.0)]
    F += [np.full(n, 0.0 if age is None else (age - 45) / 20), np.full(n, 0.0 if age is None else 1.0)]
    return np.stack([np.clip(y * 5, -5, 5), m.astype(float)]).astype(np.float32), np.stack(F, 1).astype(np.float32)
