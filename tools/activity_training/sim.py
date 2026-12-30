"""From one-second wrist statistics to what the ring would have stored, then to network inputs.

Ring streams: motion_event (30 s: mean x/y/z in 8 mg steps, seconds in motion 0..30),
activity_information (MET per minute, 0.1 steps) and pulse (sparse). The exact firmware
thresholds and scales are unknown, so each training example draws its own."""

import numpy as np

NF = 16


def met_of(enmo):
    """Hildebrand 2014 (adults, wrist ENMO in mg -> VO2), bent to reach 1 MET at rest."""
    h = (7.28 + 0.032 * enmo) / 3.5
    return 1 + (h - 1) * (1 - np.exp(-enmo / 25))


def rot(rng):
    q = rng.normal(size=4)
    q /= np.linalg.norm(q)
    w, x, y, z = q
    return np.array(
        [
            [1 - 2 * (y * y + z * z), 2 * (x * y - z * w), 2 * (x * z + y * w)],
            [2 * (x * y + z * w), 1 - 2 * (x * x + z * z), 2 * (y * z - x * w)],
            [2 * (x * z - y * w), 2 * (y * z + x * w), 1 - 2 * (x * x + y * y)],
        ]
    )


class Ring:
    """One wearer/ring: thresholds, gains and physiology held fixed over an example."""

    def __init__(s, rng=None):
        if rng is None:
            s.thr, s.gain, s.off, s.noise, s.R = 0.03, 1.0, 0.0, 0.0, np.eye(3)
        else:
            s.thr = 0.03 * np.exp(rng.normal(0, 0.5))
            s.gain = np.exp(rng.normal(0, 0.25))
            s.off = rng.normal(0, 0.08)
            s.noise = abs(rng.normal(0, 0.08))
            s.R = rot(rng)
        r = rng or np.random.default_rng(0)
        s.rest = r.uniform(46, 74) if rng else 60
        age = r.uniform(20, 65) if rng else 40
        s.max = 208 - 0.7 * age + (r.normal(0, 7) if rng else 0)
        s.fit = np.clip(r.normal(11, 2), 7, 16) if rng else 11


def motion(sec, ring, rng=None):
    """-> dict of per-epoch ring values (30 s); NaN where the sensor has nothing."""
    n = len(sec) // 30
    x = sec[: n * 30].reshape(n, 30, 6)
    ok = np.isfinite(x[:, :, 0]).sum(1) >= 15
    with np.errstate(all="ignore"):
        import warnings

        warnings.simplefilter("ignore")
        mean = np.nanmean(x[:, :, :3], 1) @ ring.R.T
        ms = np.nanmean(x[:, :, 5] > ring.thr, 1) * 30
        ms = np.where(np.isfinite(x[:, :, 5]).any(1), ms, np.nan)
        e = np.nanmean(x[:, :, 4], 1) * 1000
        e2 = np.repeat(np.nanmean(np.pad(e, (0, n % 2), constant_values=np.nan).reshape(-1, 2), 1), 2)[:n]
    met = 1 + (met_of(np.maximum(e2 - 4, 0)) - 1) * ring.gain + ring.off
    if rng is not None and ring.noise:
        met = 1 + (met - 1) * np.exp(np.repeat(rng.normal(0, ring.noise, (n + 1) // 2), 2)[:n])
    met = np.clip(np.round(met * 10) / 10, 0.9, 20)
    mean = np.clip(np.round(mean * 125) / 125, -1.024, 1.016)
    ms = np.clip(np.round(ms), 0, 30)
    for a in (mean, ms, met):
        a[~ok] = np.nan
    return mean, ms, met


def fake_pulse(truemet, ring, rng):
    """Heart rate from the effort behind the label: %HR reserve ~ %VO2 reserve, with lag. The effort is only half the
    story: stress, posture and bad readings were set to give the spread real wrist pulse has at each effort (compare_pulse.py).
    """
    tgt = ring.rest + 8 + (ring.max - ring.rest) * np.clip((truemet - 1) / (ring.fit - 1), 0, 1)
    a = 1 - np.exp(-30 / rng.uniform(45, 100))
    n = len(tgt)
    spread, keep, off = rng.uniform(3, 11), np.exp(-1 / rng.uniform(10, 60)), 0.0  # minutes to half an hour
    kick = rng.normal(0, spread * np.sqrt(1 - keep**2), n)
    out = np.empty(n)
    h = tgt[0]
    for i, t in enumerate(tgt):
        h += (t - h) * a
        off = off * keep + kick[i]
        out[i] = h + off * (1.3 if off > 0 else 0.6)
    out += rng.normal(0, rng.uniform(1, 5), n)
    for _ in range(rng.poisson(n / 120 * rng.uniform(0, 0.9))):  # the sensor locks on to something else
        i, k = rng.integers(n), rng.integers(1, 30)
        out[i : i + k] = ring.rest + rng.uniform(10, 110) + rng.normal(0, 5, len(out[i : i + k]))
    return np.clip(out, 35, 215)


def sample_pulse(hr, ms, rng):
    """The ring measures now and then and loses the pulse when the hand moves."""
    n = len(hr)
    every = rng.choice([1, 2, 4, 10, 20])
    keep = (np.arange(n) + rng.integers(every)) % every == 0
    if rng.random() < 0.6:
        keep &= rng.random(n) > rng.uniform(0, 0.8) * np.nan_to_num(ms) / 30
    if rng.random() < 0.25:
        keep[:] = False
    return np.where(keep, hr, np.nan)


def features(mean, ms, met, hr, rest):
    """n x NF float32. Mirrored in crates/oura-activity/src/features.rs."""
    n = len(ms)
    have = np.isfinite(ms)
    m = np.where(have[:, None], mean, 0.0)
    s = np.where(have, ms, 0.0)
    norm = np.sqrt((m**2).sum(1))
    u = m / np.maximum(norm, 1e-3)[:, None]

    def turn(k):
        c = np.zeros(n)
        g = np.zeros(n, bool)
        if n > k:
            c[k:] = (u[k:] * u[:-k]).sum(1)
            g[k:] = have[k:] & have[:-k]
        return np.where(g, 1 - np.clip(c, -1, 1), 0.0)

    hm = np.isfinite(met)
    e = np.where(hm, met, 1.0)
    lm = np.log(np.clip(e, 0.9, 20))

    def roll(v, k):  # centred mean over 2k+1 epochs
        c = np.concatenate([[0], np.cumsum(v)])
        i = np.arange(n)
        a = np.maximum(i - k, 0)
        b = np.minimum(i + k + 1, n)
        return (c[b] - c[a]) / (b - a)

    mu5 = roll(lm, 5)
    sd5 = np.sqrt(np.maximum(roll(lm**2, 5) - mu5**2, 0))
    mm = np.stack([roll(u[:, i] * have, 5) for i in range(3)], 1)
    steady = np.sqrt((mm**2).sum(1))
    hh = np.isfinite(hr)
    last = np.full(n, np.nan)
    age = np.full(n, 99.0)
    v = np.nan
    a = 99.0  # last pulse seen
    nxt = np.full(n, np.nan)
    nage = np.full(n, 99.0)
    for i in range(n):
        if hh[i]:
            v = hr[i]
            a = 0.0
        else:
            a += 1
        last[i] = v
        age[i] = min(a, 99)
    v = np.nan
    a = 99.0
    for i in range(n - 1, -1, -1):
        if hh[i]:
            v = hr[i]
            a = 0.0
        else:
            a += 1
        nxt[i] = v
        nage[i] = min(a, 99)
    near = 20.0
    wa = np.where(np.isfinite(last) & (age <= near), 1 / (1 + age), 0)
    wb = np.where(np.isfinite(nxt) & (nage <= near), 1 / (1 + nage), 0)
    p = (np.nan_to_num(last) * wa + np.nan_to_num(nxt) * wb) / np.maximum(wa + wb, 1e-9)
    hp = (wa + wb) > 0
    pulse = np.where(hp, (p - rest) / 50, 0.0)
    return np.stack(
        [
            have * 1.0,
            s / 15 - 1,
            norm * 2 - 1,
            turn(1) * 2,
            turn(2) * 2,
            turn(10) * 2,
            steady * 2 - 1,
            hm * 1.0,
            lm,
            np.maximum(lm - 1.6, 0),
            mu5,
            sd5 * 3,
            hp * 1.0,
            np.clip(pulse, -1, 3),
            np.maximum(wa, wb),
            roll(s, 5) / 15 - 1,
        ],
        1,
    ).astype(np.float32)
