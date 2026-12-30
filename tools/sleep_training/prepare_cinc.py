"""CinC 2018 training set: heartbeats from ECG, stages, chin-EMG bursts."""

import os
import sys

WORK = os.environ.get("OPEN_SLEEP_WORK", "sleep_work")
from concurrent.futures import ProcessPoolExecutor

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from signals import *
from fetch import get

B = "https://physionet-open.s3.amazonaws.com/challenge-2018/1.0.0/"
O = WORK + "/data/npz/cinc/"
T = WORK + "/data/tmp/"
os.makedirs(T, exist_ok=True)


def ann(path):
    """MIT annotation file -> [(sample, aux)]"""
    d = open(path, "rb").read()
    t = 0
    i = 0
    out = []
    while i + 1 < len(d):
        w = d[i] | d[i + 1] << 8
        i += 2
        A = w >> 10
        I = w & 1023
        if w == 0:
            break
        if A == 59:
            v = (int.from_bytes(d[i : i + 2], "little") << 16) + int.from_bytes(d[i + 2 : i + 4], "little")
            t += v - (1 << 32 if v >> 31 else 0)
            i += 4
        elif A in (60, 61, 62):
            pass
        elif A == 63:
            out[-1][1] = d[i : i + I].decode("latin1").strip("\0")
            i += I + (I & 1)
        else:
            t += I
            out.append([t, ""])
    return out


def one(r):
    if os.path.exists(O + r + ".npz"):
        return "skip"
    try:
        f = T + r + ".mat"
        get(B + f"training/{r}/{r}.mat", f)
        get(B + f"training/{r}/{r}.arousal", T + r + ".ar")
        x = np.fromfile(f, "<i2", offset=24).reshape(-1, 13)
        fs = 200
        os.remove(f)
        n = len(x) // 6000
        lab = np.full(n, -1, np.int8)
        M = {"W": 0, "N1": 1, "N2": 2, "N3": 3, "R": 4}
        ev = [(s, M[a]) for s, a in ann(T + r + ".ar") if a in M]
        os.remove(T + r + ".ar")
        for k, (s, c) in enumerate(ev):
            e = ev[k + 1][0] if k + 1 < len(ev) else len(x)
            lab[int(round(s / 6000)) : int(round(e / 6000))] = c
        t = rpeaks(x[:, 12], fs)
        emg = emgmotion(x[:, 7], fs, n)
        np.savez_compressed(O + r + ".npz", t=t.astype(np.float64), lab=lab, emg=emg)
        return f"{r} beats={len(t)} ep={n} lab={np.bincount(lab[lab >= 0], minlength=5)}"
    except Exception as e:
        return f"ERR {r} {e!r}"


if __name__ == "__main__":
    get(B + "RECORDS", T + "R")
    R = sorted(l.split("/")[1] for l in open(T + "R") if l.startswith("training"))
    print(len(R), flush=True)
    lim = int(sys.argv[1]) if len(sys.argv) > 1 else None
    with ProcessPoolExecutor(int(sys.argv[2]) if len(sys.argv) > 2 else 8) as p:
        for m in p.map(one, R[:lim]):
            print(m, flush=True)
