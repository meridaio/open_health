"""CAPTURE-24: a day of wrist acceleration from each of 151 people, labelled from a body camera."""

from common import *
import pandas as pd
import zipfile
import gzip
import re
import os
from multiprocessing import Pool

Z = ROOT + "raw/capture24/capture24.zip"


def one(n):
    p = re.search(r"P\d+", n)[0]
    o = f"{ROOT}cap/{p}.npz"
    if os.path.exists(o):
        return p, "have"
    try:
        T = []
        A = []
        L = []
        for c in pd.read_csv(
            gzip.open(zipfile.ZipFile(Z).open(n)),
            chunksize=3_000_000,
            dtype={"annotation": str, "x": np.float32, "y": np.float32, "z": np.float32, "time": str},
        ):
            T.append(c.time.iloc[::100].to_numpy())
            A.append(c[["x", "y", "z"]].to_numpy())
            L.append(c.annotation.iloc[::100].fillna("").to_numpy())
        a = np.concatenate(A)
        s = seconds(a, 100)
        l = np.concatenate(L)[: len(s)].astype(str)
        t0 = T[0][0]
        met = np.array([float(m[1]) if (m := re.search(r"MET ([\d.]+)", x)) else np.nan for x in l], np.float32)
        u, ix = np.unique(l, return_inverse=True)
        np.savez_compressed(o, sec=s, names=u, lab=ix.astype(np.int16), met=met, t0=t0)
        return p, len(s) / 3600, t0
    except Exception as e:
        return p, repr(e)


if __name__ == "__main__":
    N = sorted(n for n in zipfile.ZipFile(Z).namelist() if n.endswith(".csv.gz"))
    with Pool(4) as p:
        for r in p.imap_unordered(one, N):
            print(*r, flush=True)
