"""PhysioNet recordings: walking and driving, ScientISST MOVE, stress and cycling (Empatica E4), wrist PPG."""

from common import *
import glob
import os
import re
import csv
import datetime as D
from multiprocessing import Pool

R = ROOT + "raw/"


def walkdrive(f):
    a = np.loadtxt(f, delimiter=",", skiprows=1, usecols=(0, 1, 2, 3, 4))
    s = seconds(a[:, 2:5], 100)
    lab = a[: len(s) * 100 : 100, 0].astype(int)
    y = np.array([{1: "walk", 2: "stairs", 3: "stairs", 4: "vehicle"}.get(v, "unknown") for v in lab])
    b = os.path.basename(f)[:-4]
    save("walkdrive", b, b, s, y)


def edf(f):
    b = open(f, "rb").read()
    ns = int(b[252:256])
    h = b[256 : 256 + ns * 256]
    nr = int(b[236:244])
    F = lambda o, w: [h[ns * o + i * w : ns * o + i * w + w].decode("latin1").strip() for i in range(ns)]
    lab = F(0, 16)
    pmin = list(map(float, F(104, 8)))
    pmax = list(map(float, F(112, 8)))
    dmin = list(map(float, F(120, 8)))
    dmax = list(map(float, F(128, 8)))
    n = list(map(int, F(216, 8)))
    body = np.frombuffer(b[256 + ns * 256 :], "<i2")[: nr * sum(n)].reshape(nr, -1)
    off = np.cumsum([0] + n)
    sig = {}
    ann = b""
    for i, l in enumerate(lab):
        x = body[:, off[i] : off[i + 1]]
        if "Annot" in l:
            ann = x.tobytes()
        else:
            sig[l] = ((x.reshape(-1) - dmin[i]) * (pmax[i] - pmin[i]) / (dmax[i] - dmin[i]) + pmin[i], n[i])
    ev = [
        (float(a), float(d), t.decode())
        for a, d, t in re.findall(rb"\+([\d.]+)\x15([\d.]+)\x14([^\x14\x00]+)\x14", ann)
    ]
    return sig, ev


def scient(f):
    sig, ev = edf(f)
    a = np.stack([sig["acc_e4:" + c][0] for c in "xyz"], 1)
    fs = sig["acc_e4:x"][1]
    med = np.median(np.sqrt((a**2).sum(1)))
    a = a / med  # units differ between files; still wrist = 1 g
    s = seconds(a, fs)
    y = np.full(len(s), "unknown", dtype="U12")
    M = {
        "run": "run",
        "walk_before": "walk",
        "walk_after": "walk",
        "baseline": "sit",
        "lift": "strengthlift",
        "greetings": "stand",
        "gesticulate": "stand",
        "jumps": "jump",
    }
    for t, d, l in ev:
        y[int(t) : int(t + d)] = M.get(l, "unknown")
    y[y == "strengthlift"] = "unknown"
    b = f.split("/")[-2]
    save("scientisst", b, b, s, y)
    return b, med, {l for _, _, l in ev}


def e4(d):
    kind, rec = d.rstrip("/").split("/")[-2:]
    rd = lambda n: [r for r in csv.reader(open(d + n))]
    A = rd("ACC.csv")
    fs = float(A[1][0])
    a = np.array(A[2:], float) / 64
    if kind == "STRESS" and rec == "S02":
        a = a[:49543]
    t0 = D.datetime.fromisoformat(A[0][0])
    s = seconds(a, fs)
    H = rd("HR.csv")
    h0 = int((D.datetime.fromisoformat(H[0][0]) - t0).total_seconds())
    hv = np.array([float(r[0]) for r in H[2:]])
    hr = np.full(len(s), np.nan)
    if kind != "STRESS" or rec != "f07":
        for i, v in enumerate(hv):
            if 0 <= i + h0 < len(hr):
                hr[i + h0] = v
    tg = (
        [int((D.datetime.fromisoformat(r[0]) - t0).total_seconds()) for r in rd("tags.csv") if r]
        if os.path.exists(d + "tags.csv")
        else []
    )
    y = np.full(len(s), "unknown", dtype="U12")
    if kind == "STRESS":
        y[:] = "sit"
    elif len(tg) >= 2:
        y[max(tg[0], 0) : tg[-1]] = "cycle"
    save("e4bike", rec.split("_")[0], kind + "_" + rec, s, y, hr)
    return kind, rec, tg[:1], tg[-1:], len(s)


def wfdb(hea):
    L = [l for l in open(hea) if l.strip() and l[0] != "#"]
    p = L[0].split()
    ns, fs = int(p[1]), float(p[2])
    sp = [l.split() for l in L[1 : 1 + ns]]
    raw = np.fromfile(os.path.dirname(hea) + "/" + sp[0][0], np.uint8)
    if sp[0][1].startswith("16"):
        d = raw.view("<i2").reshape(-1, ns).astype(float)
    else:
        r = raw[: len(raw) // 3 * 3].reshape(-1, 3).astype(int)
        o = np.empty(len(r) * 2, int)
        o[0::2] = r[:, 0] | ((r[:, 1] & 15) << 8)
        o[1::2] = r[:, 2] | ((r[:, 1] & 240) << 4)
        o[o > 2047] -= 4096
        d = o[: len(o) // ns * ns].reshape(-1, ns).astype(float)
    out = {}
    for i, q in enumerate(sp):
        m = re.match(r"([\d.eE+-]+)(?:\((-?\d+)\))?", q[2])
        out[" ".join(q[8:])] = (d[:, i] - float(m[2] or 0)) / float(m[1])
    return out, fs


def wrist(f):
    r = os.path.basename(f)[:-4]
    o, fs = wfdb(f)
    k = [x for x in o if "wide_range" in x]
    a = np.stack([o[x] for x in sorted(k)], 1) / 9.81
    s = seconds(a, fs)
    lab = "cycle" if "bike" in r else r.split("_")[-1]
    save("wristppg", r.split("_")[0], r, s, np.full(len(s), lab))
    return r, float(np.median(np.linalg.norm(s[:, :3], axis=1)))


def run(j):
    try:
        return j[0].__name__, j[0](j[1])
    except Exception as e:
        return j[0].__name__, "ERR", j[1], repr(e)


if __name__ == "__main__":
    J = [(walkdrive, f) for f in glob.glob(R + "accel*/1.0.0/raw_accelerometry_data/id*.csv")] + [
        (scient, f) for f in glob.glob(R + "scient*/1.0.1/*/empatica.edf")
    ]
    J += [
        (e4, d) for d in glob.glob(R + "wearable-device*/1.0.1/Wearable_Dataset/*/*/") if os.path.exists(d + "ACC.csv")
    ]
    J += [(wrist, f) for f in glob.glob(R + "wrist/1.0.0/*.hea")]
    with Pool(4) as p:
        for r in p.imap_unordered(run, J):
            print(*r) if r[1] is not None else 0
