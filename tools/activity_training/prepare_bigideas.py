"""BIG IDEAs: a week of unlabelled daily life from 16 people."""

from common import *
import pandas as pd
import os
import urllib.request
from multiprocessing import Pool

B = "https://physionet-open.s3.amazonaws.com/big-ideas-glycemic-wearable/1.0.0/"


def one(i):
    p = f"{i:03d}"
    d = f"{ROOT}raw/big/{p}/"
    os.makedirs(d, exist_ok=True)
    try:
        if len([f for f in os.listdir(ROOT + "prep") if f.startswith(f"bigideas__{p}_")]):
            return p, "have"
        for k in ("ACC", "HR"):
            for attempt in range(3):
                try:
                    urllib.request.urlretrieve(f"{B}{p}/{k}_{p}.csv", d + k + ".csv")
                    break
                except Exception:
                    if attempt == 2:
                        raise
        hr = pd.read_csv(d + "HR.csv", header=0, names=["t", "hr"])
        hr["t"] = pd.to_datetime(hr.t.astype(str).str.strip(), format="mixed", errors="coerce")
        hr = hr.dropna()
        hs = pd.Series(
            pd.to_numeric(hr.hr, errors="coerce").values, index=hr.t.values.astype("datetime64[s]").astype(np.int64)
        )
        hs = hs[~hs.index.duplicated()]
        parts = []
        for c in pd.read_csv(d + "ACC.csv", header=0, names=["t", "x", "y", "z"], chunksize=2_000_000):
            t = (
                pd.to_datetime(c.t.astype(str).str.strip(), format="mixed", errors="coerce")
                .values.astype("datetime64[ms]")
                .astype(np.int64)
            )
            a = c[["x", "y", "z"]].to_numpy(np.float32) / 64
            ok = t > 0
            s = t[ok] // 1000
            a = a[ok]
            u, ix, n = np.unique(s, return_inverse=True, return_counts=True)
            m = np.sqrt((a**2).sum(1))
            g = lambda v: np.bincount(ix, v) / n
            mx = np.stack([g(a[:, k]) for k in range(3)], 1)
            vv = sum(g(a[:, k] ** 2) - mx[:, k] ** 2 for k in range(3))
            r = np.concatenate(
                [
                    mx,
                    np.sqrt(np.maximum(g(m**2) - g(m) ** 2, 0))[:, None],
                    g(np.maximum(m - 1, 0))[:, None],
                    np.sqrt(np.maximum(vv, 0))[:, None],
                ],
                1,
            )
            parts.append((u, r))
        u = np.concatenate([x[0] for x in parts])
        r = np.concatenate([x[1] for x in parts])
        u, k = np.unique(u, return_index=True)
        r = r[k]
        for day in np.unique(u // 86400):
            m = u // 86400 == day
            if m.sum() < 4 * 3600:
                continue
            sec = np.full((86400, 6), np.nan, np.float32)
            sec[u[m] - day * 86400] = r[m]
            h = hs.reindex(np.arange(day * 86400, (day + 1) * 86400)).to_numpy()
            save("bigideas", p, f"{p}_{day}", sec, np.full(86400, "unlabelled"), h)
        return p, len(np.unique(u // 86400))
    except Exception as e:
        for f in os.listdir(ROOT + "prep"):
            if f.startswith(f"bigideas__{p}_"):
                os.remove(ROOT + "prep/" + f)
        return p, repr(e)
    finally:
        for k in ("ACC", "HR"):
            if os.path.exists(d + k + ".csv"):
                os.remove(d + k + ".csv")


if __name__ == "__main__":
    with Pool(2) as p:
        for r in p.imap_unordered(one, range(1, 17)):
            print(r, flush=True)
