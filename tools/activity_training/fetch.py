"""Download part of a PhysioNet dataset: fetch.py <prefix> <regex on the path>. Existing files are kept."""

import sys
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


p, rx = sys.argv[1], re.compile(sys.argv[2])
L = [x for x in ls(p) if rx.search(x[0]) and x[1]]
print(p, len(L), sum(n for _, n in L) / 1e6, "MB", flush=True)
with ThreadPoolExecutor(12) as ex:
    list(ex.map(get, L))
