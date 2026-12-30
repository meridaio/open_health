"""UCI Machine Learning Repository: WISDM, PAMAP2, mHealth, REALDISP, Daily and Sports Activities."""

from common import *
import zipfile
import io
import re
import pandas as pd
from multiprocessing import Pool

U = ROOT + "raw/uci/"
W = dict(
    A="walk",
    B="run",
    C="stairs",
    D="sit",
    E="stand",
    F="sit",
    G="stand",
    H="eat",
    I="eat",
    J="eat",
    K="eat",
    L="eat",
    M="soccer",
    O="catch",
    P="basketball",
    Q="sit",
    R="clap",
    S="household",
)


def wisdm(n):
    z = zipfile.ZipFile(U + "wisdm/wisdm-dataset.zip")
    s = n.split("_")[-3]
    R = []
    for l in z.read(n).decode().split("\n"):
        p = l.strip().rstrip(";").split(",")
        if len(p) == 6:
            R.append((p[1], int(p[2]), float(p[3]), float(p[4]), float(p[5])))
    d = pd.DataFrame(R, columns=list("atxyz"))
    for a, g in d.groupby("a", sort=False):
        (g.t - g.t.iloc[0]).to_numpy() / 1e9
        fs = 20.0
        acc = g[["x", "y", "z"]].to_numpy() / 9.81
        sec = seconds(acc, fs)
        if len(sec) >= 30:
            save("wisdm", s, f"{s}_{a}", sec, np.full(len(sec), W[a]))


P = {
    1: "lie",
    2: "sit",
    3: "stand",
    4: "walk",
    5: "run",
    6: "cycle",
    7: "nordicwalk",
    9: "sit",
    10: "sit",
    11: "vehicle",
    12: "stairs",
    13: "stairs",
    16: "household",
    17: "household",
    18: "household",
    19: "household",
    20: "soccer",
    24: "jump",
}


def pamap(n):
    z = zipfile.ZipFile(U + "pamap2/PAMAP2_Dataset.zip")
    d = pd.read_csv(z.open(n), sep=" ", header=None, usecols=[0, 1, 2, 4, 5, 6]).interpolate(limit=50)
    d = d.to_numpy()
    s = seconds(np.nan_to_num(d[:, 3:6]) / 9.81, 100)
    m = len(s)
    y = np.array([P.get(int(v), "unknown") for v in d[: m * 100 : 100, 1]])
    hr = d[: m * 100 : 100, 2]
    r = re.search(r"(\w+)/subject(\d+)", n)
    save("pamap2", r[2], r[1] + r[2], s, y, hr)


M = {
    1: "stand",
    2: "sit",
    3: "lie",
    4: "walk",
    5: "stairs",
    6: "gym",
    7: "gym",
    8: "gym",
    9: "cycle",
    10: "run",
    11: "run",
    12: "jump",
}


def mh(n):
    d = pd.read_csv(
        zipfile.ZipFile(U + "mhealth.zip").open(n), sep="\t", header=None, usecols=[14, 15, 16, 23]
    ).to_numpy()
    s = seconds(d[:, :3] / 9.81, 50)
    b = re.search(r"subject(\d+)", n)[1]
    save("mhealth", b, b, s, [M.get(int(v), "unknown") for v in d[: len(s) * 50 : 50, 3]])


def rd(n):
    L = {0: "unknown", 1: "walk", 2: "run", 3: "run", 31: "row", 32: "elliptical", 33: "cycle"}
    L.update({i: "jump" for i in range(4, 9)})
    L.update({i: "gym" for i in range(9, 31)})
    b = re.match(r"subject(\d+)_(\w+)", n)
    d = pd.read_csv(
        zipfile.ZipFile(U + "realdisp.zip").open(n),
        sep="\t",
        header=None,
        usecols=[2, 3, 4, 54, 55, 56, 119],
        dtype=np.float32,
    ).to_numpy()
    for side, c in (("R", 0), ("L", 3)):
        s = seconds(np.nan_to_num(d[:, c : c + 3]) / 9.81, 50)
        save("realdisp", b[1], f"{b[1]}_{b[2]}_{side}", s, [L[int(v)] for v in d[: len(s) * 50 : 50, 6]])


D = {
    1: "sit",
    2: "stand",
    3: "lie",
    4: "lie",
    5: "stairs",
    6: "stairs",
    7: "stand",
    8: "stand",
    9: "walk",
    10: "walk",
    11: "walk",
    12: "run",
    13: "stepper",
    14: "elliptical",
    15: "cycle",
    16: "cycle",
    17: "row",
    18: "jump",
    19: "basketball",
}


def dsa(k):
    a, p = k
    z = zipfile.ZipFile(U + "dsa.zip")
    d = np.concatenate(
        [np.loadtxt(io.BytesIO(z.read(f"data/a{a:02d}/p{p}/s{i:02d}.txt")), delimiter=",") for i in range(1, 61)]
    )
    for side, c in (("R", 9), ("L", 18)):
        s = seconds(d[:, c : c + 3] / 9.81, 25)
        save("dsa", str(p), f"{p}_{a}_{side}", s, np.full(len(s), D[a]))


def run(j):
    try:
        j[0](j[1])
        return
    except Exception as e:
        return j[0].__name__, j[1], repr(e)


if __name__ == "__main__":
    J = [(rd, n) for n in zipfile.ZipFile(U + "realdisp.zip").namelist() if re.search(r"ideal|self", n)]
    J += [(pamap, n) for n in zipfile.ZipFile(U + "pamap2/PAMAP2_Dataset.zip").namelist() if n.endswith(".dat")]
    J += [(mh, n) for n in zipfile.ZipFile(U + "mhealth.zip").namelist() if n.endswith(".log")]
    J += [
        (wisdm, n)
        for n in zipfile.ZipFile(U + "wisdm/wisdm-dataset.zip").namelist()
        if re.search(r"raw/watch/accel/data_.*txt$", n)
    ]
    J += [(dsa, (a, p)) for a in range(1, 20) for p in range(1, 9)]
    with Pool(4) as p:
        for r in p.imap_unordered(run, J):
            print(r) if r else 0
