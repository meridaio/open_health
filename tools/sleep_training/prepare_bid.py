"""BIDSleep: seven nights per person of Apple Watch heart rate and wrist motion, scored from a Dreem headband.

The archive is 6 GB, so each night is read straight out of the remote zip and only its features are kept.
usage: prepare_bid.py [workers] [nights per person]   (re-run to continue; finished nights are skipped)
"""

import datetime
import io
import os
import re
import subprocess
import sys
import zipfile
from concurrent.futures import ThreadPoolExecutor
from zoneinfo import ZoneInfo

import numpy as np
import pandas as pd
from scipy.io import loadmat

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from signals import motion

WORK = os.environ.get("OPEN_SLEEP_WORK", "sleep_work")
OUT = WORK + "/data/npz/bid/"
URL = "https://physionet.org/content/bidsleep-dataset/get-zip/1.0.1/"


def span(a, b):
    """Bytes a..=b of the archive."""
    for _ in range(4):
        r = subprocess.run(["curl", "-sSf", "--retry", "3", "-r", f"{a}-{b}", URL], capture_output=True)
        if len(r.stdout) == b - a + 1:
            return r.stdout
    raise IOError(f"bytes {a}-{b}")


class Remote(io.RawIOBase):
    """Just enough of a file for zipfile to read the archive's table of contents."""

    def __init__(s, size):
        s.size, s.pos = size, 0

    def seekable(s):
        return True

    def readable(s):
        return True

    def tell(s):
        return s.pos

    def seek(s, off, whence=0):
        s.pos = [0, s.pos, s.size][whence] + off
        return s.pos

    def read(s, n=-1):
        n = s.size - s.pos if n < 0 else min(n, s.size - s.pos)
        if n <= 0:
            return b""
        out = span(s.pos, s.pos + n - 1)
        s.pos += n
        return out


def member(info):
    """One file: its local header, then its data, in a single request."""
    raw = span(info.header_offset, info.header_offset + 30 + 1024 + info.compress_size)
    skip = 30 + int.from_bytes(raw[26:28], "little") + int.from_bytes(raw[28:30], "little")
    data = raw[skip : skip + info.compress_size]
    if info.compress_type == zipfile.ZIP_STORED:
        return data
    return zipfile.zlib.decompress(data, -15)


def night(files, name):
    try:
        z = loadmat(io.BytesIO(member(files["labels.mat"])))
        lab = z["expert_label"].ravel().astype(np.int8)
        lab[(lab < 0) | (lab > 4)] = -1
        start = datetime.datetime.strptime(str(z["recStart"][0]).strip()[:19], "%Y-%m-%d %H:%M:%S")
        t0, n = start.replace(tzinfo=ZoneInfo("America/New_York")).timestamp(), len(lab)
        H = pd.read_csv(io.BytesIO(member(files["hr.csv"])), header=None)
        H = H.apply(pd.to_numeric, errors="coerce").dropna().values
        M = pd.read_csv(io.BytesIO(member(files["motion.csv"]))).values.astype(float)
        H, M = H[np.argsort(H[:, 0])], M[np.argsort(M[:, 0])]
        H, M = H[(H[:, 0] >= t0 - 60) & (H[:, 0] <= t0 + n * 30 + 60)], M[(M[:, 0] >= t0) & (M[:, 0] < t0 + n * 30)]
        if len(H) < 100 or len(M) < 1000:
            return f"SKIP {name}: {len(H)} heart rates, {len(M)} motion rows in the scored window"
        # irregular ~50 Hz: resample to a uniform grid, NaN across gaps over 1 s
        g = np.arange(0, n * 30, 0.02)
        X = np.stack([np.interp(g, M[:, 0] - t0, M[:, k]) for k in (1, 2, 3)], 1)
        j = np.clip(np.searchsorted(M[:, 0] - t0, g), 1, len(M) - 1)
        X[(M[j, 0] - M[j - 1, 0]) > 1] = np.nan
        mot = motion(X, 50, n)
        np.savez_compressed(OUT + name + ".npz", lab=lab, hr=np.stack([H[:, 0] - t0, H[:, 1]], 1), mot=mot)
        return f"{name} n={n} hr={len(H)} {np.bincount(lab[lab >= 0], minlength=5)} no motion={np.isnan(mot[:, 0]).mean():.2f}"
    except Exception as e:
        return f"ERR {name} {e!r}"


if __name__ == "__main__":
    os.makedirs(OUT, exist_ok=True)
    workers = int(sys.argv[1]) if len(sys.argv) > 1 else 4
    most = int(sys.argv[2]) if len(sys.argv) > 2 else 99
    head = subprocess.run(["curl", "-sSfI", URL], capture_output=True, text=True, check=True).stdout
    size = int(re.findall(r"(?i)content-length: (\d+)", head)[-1])
    nights = {}
    for i in zipfile.ZipFile(Remote(size)).infolist():
        m = re.search(r"(Bidslab\d+)/(\d+)/(hr\.csv|labels\.mat|motion\.csv)$", i.filename)
        if m:
            nights.setdefault((int(m[2]), m[1]), {})[m[3]] = i
    todo = [(k, v) for k, v in sorted(nights.items()) if len(v) == 3 and k[0] <= most]
    todo = [(v, f"{k[1]}_{k[0]}") for k, v in todo if not os.path.exists(OUT + f"{k[1]}_{k[0]}.npz")]
    print(len(nights), "nights,", len(todo), "to do", flush=True)
    with ThreadPoolExecutor(workers) as p:
        for m in p.map(lambda a: night(*a), todo):
            print(m, flush=True)
