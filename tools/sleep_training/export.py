"""Write the network weights (half floats) for crates/oura-sleep and a synthetic parity night."""

import os
import sys
import json
import struct

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import numpy as np
import torch

from feats import *
from model import Net


def blob(net):
    sd = {k: v.detach().numpy() for k, v in net.state_dict().items()}
    out = [b"OSLP", struct.pack("<III", 1, sd["f1.weight"].shape[1], sd["f2.weight"].shape[0])]

    def put(*ks):
        for k in ks:
            a = sd[k].astype("<f2")
            assert np.isfinite(a).all()
            out.append(a.tobytes())

    for i in (1, 2, 3):
        put(f"c{i}.weight", f"c{i}.bias", f"n{i}.g", f"n{i}.b")
    put("f1.weight", "f1.bias", "f2.weight", "f2.bias")
    for i in range(12):
        put(f"r.{i}.n.g", f"r.{i}.n.b", f"r.{i}.a.weight", f"r.{i}.a.bias", f"r.{i}.b.weight", f"r.{i}.b.bias")
    put("n.g", "n.b", "o.weight", "o.bias")
    return b"".join(out)


def halved(net):
    net.load_state_dict({k: v.half().float() for k, v in net.state_dict().items()})
    return net.eval()


def synthetic(n=400, seed=5):
    """A made-up night: slow heart-rate swings, breathing, noise, a pulse hole, some movement and missing motion."""
    r = np.random.default_rng(seed)
    t = 0.0
    b = []
    while t < n * 30:
        ibi = 1000 + 120 * np.sin(2 * np.pi * t / 5400) + 35 * np.sin(2 * np.pi * t * 0.24) + r.normal(0, 12)
        ibi *= 0.6 if r.random() < 0.01 else 1
        if not 5000 < t < 5400:
            b.append((round(t + ibi / 2000, 3), round(ibi, 1)))
        t += ibi / 1000
    m = np.abs(r.normal(0, 1, (n, 6))) * [0.0005, 0.001, 0.0004, 0.05, 0.2, 0.05] + [
        0.007,
        0.008,
        0.0004,
        0.02,
        0.04,
        0.02,
    ]
    k = r.random(n) < 0.12
    m[k] *= r.uniform(3, 60, (k.sum(), 1))
    m = m.round(5)
    m[100:110] = np.nan
    return np.array(b), m


def probs(net, b, m, n, age):
    mt, ib = clean(b[:, 0], b[:, 1])
    q, f = features(mt, ib, m, n, age)
    with torch.no_grad():
        return q, f, torch.softmax(net(torch.from_numpy(q)[None], torch.from_numpy(f)[None]), 2)[0].numpy()


if __name__ == "__main__":
    ck, out, fx = sys.argv[1:4]
    net = Net()
    S = torch.load(ck)
    S["bias"] = torch.zeros(6, 5)
    net.load_state_dict(S)
    net = halved(net)
    open(out, "wb").write(blob(net))
    n = 400
    b, m = synthetic(n)
    q, f, p = probs(net, b, m, n, 41.0)
    p4 = np.stack([p[:, 3], p[:, 1] + p[:, 2], p[:, 4], p[:, 0]], 1)
    json.dump(
        dict(
            epochs=n,
            age=41,
            beats=b.tolist(),
            motion=[None if np.isnan(r).any() else r.tolist() for r in m],
            features=[[round(float(v), 5) for v in r] for r in f[::20]],
            pulse=[round(float(v), 5) for v in q[0, ::400]],
            probabilities=[[round(float(v), 5) for v in r] for r in p4[::5]],
        ),
        open(fx, "w"),
        separators=(",", ":"),
    )
    print(len(open(out, "rb").read()), "bytes")
