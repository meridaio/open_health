"""HMC, CAP (ECG) and BOAS (pulse sensor plus head motion) nights."""

import os
import sys

WORK = os.environ.get("OPEN_SLEEP_WORK", "sleep_work")
import re
from concurrent.futures import ProcessPoolExecutor

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from signals import *
from fetch import get

P = "https://physionet-open.s3.amazonaws.com/"
N = "https://s3.amazonaws.com/openneuro.org/"
T = WORK + "/data/tmp/"
O = WORK + "/data/npz/"


def edf(url, tag):
    f = T + tag + ".edf"
    get(url, f)
    return f


def txt(url, tag):
    f = T + tag + ".txt"
    get(url, f)
    s = open(f, errors="replace").read()
    os.remove(f)
    return s


def chans(f, want):
    import datetime

    fh = open(f, "rb")
    H = fh.read(256).decode("latin1")
    ns = int(H[252:256])
    hb = int(H[184:192])
    nr = int(H[236:244])
    du = float(H[244:252])
    h = fh.read(ns * 256).decode("latin1")
    fh.close()
    fld = lambda o, w: [h[ns * o + i * w : ns * o + (i + 1) * w].strip() for i in range(ns)]
    L = fld(0, 16)
    num = lambda v: float(re.sub(r"[^0-9eE.+-]", "", v) or 0)
    pmin, pmax, dmin, dmax = [list(map(num, fld(o, 8))) for o in (104, 112, 120, 128)]
    spr = [int(v) for v in fld(216, 8)]
    rec = sum(spr)
    mm = np.memmap(f, "<i2", mode="r", offset=hb)
    nr = min(nr if nr > 0 else 10**9, len(mm) // rec)
    mm = mm[: nr * rec].reshape(nr, rec)
    off = np.cumsum([0] + spr)
    out = {}
    for k, pats in want.items():
        for p in pats:
            i = [j for j, l in enumerate(L) if re.search(p, l, re.I)]
            if i:
                i = i[0]
                x = np.array(mm[:, off[i] : off[i + 1]], np.float32).ravel()
                g = (pmax[i] - pmin[i]) / ((dmax[i] - dmin[i]) or 1) or 1
                out[k] = ((x - dmin[i]) * g + pmin[i], spr[i] / du)
                break
    st = datetime.datetime.strptime(H[176:184], "%H.%M.%S")
    return out, L, st


def hmc(s):
    b = P + "hmc-sleep-staging/1.0.0/recordings/" + s
    f = edf(b + ".edf", s)
    c, L, _ = chans(f, {"ecg": ["ECG"], "emg": ["EMG"]})
    os.remove(f)
    x, fs = c["ecg"]
    n = int(len(x) / fs // 30)
    lab = np.full(n, -1, np.int8)
    M = {"W": 0, "N1": 1, "N2": 2, "N3": 3, "R": 4}
    for l in txt(b + "_sleepscoring.txt", s).splitlines():
        m = re.search(r", *([\d.]+), *([\d.]+), *Sleep stage (\w+)", l)
        if m and m[3] in M:
            a = int(round(float(m[1]) / 30))
            lab[a : a + max(1, int(round(float(m[2]) / 30)))] = M[m[3]]
    np.savez_compressed(O + f"hmc/{s}.npz", t=rpeaks(x, fs), lab=lab, emg=emgmotion(*c["emg"], n))
    return lab


def cap(s):
    b = P + "capslpdb/1.0.0/" + s
    f = edf(b + ".edf", s)
    c, L, st = chans(f, {"ecg": ["ECG", "EKG"], "emg": ["EMG1", "EMG", "CHIN"]})
    os.remove(f)
    if "ecg" not in c:
        return "no ecg " + str(L)
    x, fs = c["ecg"]
    n = int(len(x) / fs // 30)
    lab = np.full(n, -1, np.int8)
    M = {"SLEEP-S0": 0, "SLEEP-S1": 1, "SLEEP-S2": 2, "SLEEP-S3": 3, "SLEEP-S4": 3, "SLEEP-REM": 4}
    t0 = st.hour * 3600 + st.minute * 60 + st.second
    ph = []
    for l in txt(b + ".txt", s).splitlines():
        m = re.search(r"(\d+)[:.](\d+)[:.](\d+)\t(SLEEP-\w+)\t(\d+)", l)
        if m and m[4] in M:
            d = (int(m[1]) * 3600 + int(m[2]) * 60 + int(m[3]) - t0) % 86400
            ph.append(d % 30)
            a = int(round(d / 30))
            if a < n:
                lab[a] = M[m[4]]
    np.savez_compressed(
        O + f"cap/{s}.npz", t=rpeaks(x, fs), lab=lab, emg=emgmotion(*c["emg"], n) if "emg" in c else np.zeros((n, 3))
    )
    return lab


def boas(s):
    b = N + f"ds005555/{s}/eeg/{s}_task-Sleep_acq-"
    ev = [l.split("\t") for l in txt(b + "psg_events.tsv", s).splitlines()]
    h = ev[0]
    ev = ev[1:]
    M = {"0": 0, "1": 1, "2": 2, "3": 3, "4": 4}
    f = edf(b + "psg_eeg.edf", s + "p")
    c, L, _ = chans(f, {"pulse": ["PSG_PULSE"], "emg": ["EMG"], "beat": ["PSG_BEAT"]})
    os.remove(f)
    f = edf(b + "headband_eeg.edf", s + "h")
    d, L2, _ = chans(f, {"hp": ["HB_PULSE"], "x": ["HB_IMU_1$"], "y": ["HB_IMU_2$"], "z": ["HB_IMU_3$"]})
    os.remove(f)
    n = len(ev)
    on = np.array([float(e[0]) for e in ev])
    assert np.allclose(on, np.arange(n) * 30), on[:5]
    out = dict(
        lab=np.array([M.get(e[h.index("stage_hum")], -1) for e in ev], np.int8),
        ai=np.array([M.get(e[h.index("stage_ai")], -1) for e in ev], np.int8),
        emg=emgmotion(*c["emg"], n),
    )
    q = {}
    for k, src in (("t_psg", c.get("pulse")), ("t_hb", d.get("hp"))):
        if src is not None and np.std(src[0]) > 0:
            out[k], q[k] = ppgpeaks(*src)
    if "x" in d:
        out["mot"] = motion(np.stack([d[k][0] for k in "xyz"], 1), d["x"][1], n)
    if "beat" in c:
        x, fs = c["beat"]
        m = int(30 * fs)
        x = x[: len(x) // m * m].reshape(-1, m)
        out["beat"] = np.median(x, 1)
    np.savez_compressed(O + f"boas/{s}.npz", **out)
    return f"{q} {np.bincount(out['lab'][out['lab'] >= 0], minlength=5)} {None if 'mot' not in out else np.nanpercentile(out['mot'], [10, 50, 90], 0).round(4).tolist()}"


def run(a):
    k, s = a
    if os.path.exists(O + f"{k}/{s}.npz"):
        return f"{k} {s} skip"
    try:
        r = globals()[k](s)
        return f"{k} {s} " + (str(np.bincount(r[r >= 0], minlength=5)) if isinstance(r, np.ndarray) else str(r))
    except Exception as e:
        return f"ERR {k} {s} {e!r}"


if __name__ == "__main__":
    k = sys.argv[1]
    J = int(sys.argv[2])
    lim = int(sys.argv[3]) if len(sys.argv) > 3 else None
    if k == "boas":
        R = [f"sub-{i}" for i in range(1, 129)]
    elif k == "hmc":
        R = sorted(set(re.findall(r"SN\d+", txt(P + "hmc-sleep-staging/1.0.0/RECORDS", "hr"))))
    else:
        R = [l.strip()[:-4] for l in txt(P + "capslpdb/1.0.0/RECORDS", "cr").splitlines() if l.strip()]
    if lim:
        R = R[-lim:]
    with ProcessPoolExecutor(J) as p:
        for m in p.map(run, [(k, s) for s in R]):
            print(m, flush=True)
