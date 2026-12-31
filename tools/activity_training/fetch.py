"""Download every recording used here, about 10 GB. All are open links with no account. Existing files are kept."""

import shutil
import zipfile
import re
import os
import urllib.request
import urllib.parse
from concurrent.futures import ThreadPoolExecutor

from common import ROOT

B = "https://physionet-open.s3.amazonaws.com/"


def ls(p):
    out = []
    tok = None
    while True:
        u = (
            B
            + "?list-type=2&prefix="
            + urllib.parse.quote(p)
            + (("&continuation-token=" + urllib.parse.quote(tok)) if tok else "")
        )
        s = urllib.request.urlopen(u, timeout=60).read().decode()
        out += [(a, int(b)) for a, b in re.findall(r"<Key>(.*?)</Key>.*?<Size>(\d+)</Size>", s)]
        m = re.search(r"<NextContinuationToken>(.*?)</", s)
        if not m:
            return out
        tok = m[1]


def get(a):
    k, n = a
    d = ROOT + "raw/" + k
    assert ".." not in k
    if os.path.exists(d) and os.path.getsize(d) == n:
        return
    os.makedirs(os.path.dirname(d), exist_ok=True)
    for i in range(4):
        try:
            urllib.request.urlretrieve(B + urllib.parse.quote(k), d)
            return
        except Exception as e:
            err = e
    print("FAIL", k, err)


def physionet(prefix, rx):
    L = [x for x in ls(prefix) if re.search(rx, x[0]) and x[1]]
    print(prefix, len(L), "files", round(sum(n for _, n in L) / 1e6), "MB", flush=True)
    with ThreadPoolExecutor(12) as ex:
        list(ex.map(get, L))


def archive(url, path, member=None):
    """Download a zip; `member` is the zip inside it that holds the data."""
    d = ROOT + "raw/" + path
    os.makedirs(os.path.dirname(d), exist_ok=True)
    if not os.path.exists(d):
        print(path, flush=True)
        req = urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0"})
        with urllib.request.urlopen(req, timeout=120) as r, open(d + ".part", "wb") as f:
            shutil.copyfileobj(r, f, 1 << 20)
        os.rename(d + ".part", d)
    if member:
        with zipfile.ZipFile(d) as z:
            z.extract(member, d[:-4])


if __name__ == "__main__":
    physionet("accelerometry-walk-climb-drive/1.0.0/", r"raw_accelerometry_data/id.*csv$")
    physionet("scientisst-move-biosignals/1.0.1/", r"empatica\.edf$")
    physionet("wearable-device-dataset/1.0.1/", r"(ACC|HR|tags)\.csv$")
    physionet("wrist/1.0.0/", r"\.(dat|hea)$")
    U = "https://archive.ics.uci.edu/static/public/"
    archive(
        U + "507/wisdm+smartphone+and+smartwatch+activity+and+biometrics+dataset.zip",
        "uci/wisdm.zip",
        "wisdm-dataset.zip",
    )
    archive(U + "231/pamap2+physical+activity+monitoring.zip", "uci/pamap2.zip", "PAMAP2_Dataset.zip")
    archive(U + "319/mhealth+dataset.zip", "uci/mhealth.zip")
    archive(U + "305/realdisp+activity+recognition+dataset.zip", "uci/realdisp.zip")
    archive(U + "256/daily+and+sports+activities.zip", "uci/dsa.zip")
    ora = "https://ora.ox.ac.uk/objects/uuid:99d7c092-d865-4a19-b096-cc16440cd001/files/rpr76f381b"
    archive(ora, "capture24/capture24.zip")
    with zipfile.ZipFile(ROOT + "raw/capture24/capture24.zip") as z:
        name = next(n for n in z.namelist() if n.endswith("annotation-label-dictionary.csv"))
        os.makedirs(ROOT + "raw/capture24/meta", exist_ok=True)
        with open(ROOT + "raw/capture24/meta/annotation-label-dictionary.csv", "wb") as f:
            f.write(z.read(name))
