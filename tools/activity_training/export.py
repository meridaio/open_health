"""Write the bundled weights for crates/oura-activity and a made-up day that pins Python and Rust together."""

import sys
import json
import struct
from personal import *


def half(net):
    net.load_state_dict({k: v.half().float() for k, v in net.state_dict().items()})
    return net.eval()


def blob(net):
    sd = {k: v.detach().numpy() for k, v in net.state_dict().items()}
    dil = [b.c.dilation[0] for b in net.b]
    out = [b"OACT", struct.pack(f"<4I{len(dil)}I", 1, sd["i.weight"].shape[1], sd["i.weight"].shape[0], len(dil), *dil)]
    ks = ["i.weight", "i.bias"]
    for i in range(len(dil)):
        ks += [f"b.{i}.{k}" for k in ("n.weight", "n.bias", "c.weight", "c.bias", "o.weight", "o.bias")]
    ks += ["n.weight", "n.bias", "h.weight", "h.bias"]
    assert set(ks) == set(sd)
    for k in ks:
        v = sd[k].astype("<f2")
        assert np.isfinite(v).all()
        out.append(v.tobytes())
    return b"".join(out)


def day(n=480, seed=4):
    """Ring values as a parity fixture: rest, a walk, a run, gaps, sparse pulse."""
    r = np.random.default_rng(seed)
    g = np.cumsum(r.normal(0, 0.15, (n, 3)), 0) + [0.3, -0.5, 0.8]
    g /= np.linalg.norm(g, axis=1)[:, None]
    s = r.integers(0, 8, n).astype(float)
    met = np.repeat(1 + r.random(n // 2) * 0.6, 2)
    hr = 62 + r.normal(0, 3, n)
    for a, b, k, m, h in [(80, 140, 28, 3.6, 98), (220, 290, 30, 9.5, 152)]:
        s[a:b] = k
        met[a:b] = m
        hr[a:b] = h + r.normal(0, 4, b - a)
        g[a:b] = g[a] * 0.9 + r.normal(0, 0.05, (b - a, 3))
    hr[r.random(n) < 0.7] = np.nan
    hr[330:420] = np.nan
    s[400:415] = np.nan
    met[440:450] = np.nan
    return np.round(g * 125) / 125, s, np.round(met * 10) / 10, np.round(hr)


if __name__ == "__main__":
    ck, out, fx = sys.argv[1:4]
    fold = int(sys.argv[4])
    torch.set_num_threads(1)
    net = half(load(ck))
    ctr, ltr = (None, None) if "quick" in sys.argv else TR.split(fold)[:2]
    mu, M = (
        (np.zeros(96), np.random.default_rng(0).normal(size=(16, 96)))
        if "quick" in sys.argv
        else lda(episodes(net, ctr, ltr, 1, 2))
    )
    b = blob(net)
    W = np.concatenate([mu[None], M]).astype("<f4")
    open(out, "wb").write(struct.pack("<II", len(b), len(mu)) + b + W.tobytes())
    m, s, met, hr = day()
    x = sim.features(m, s, met, hr, 58.0)
    P, Z = read(net, x)
    W = W.astype(float)
    ok = lambda v: None if np.isnan(v) else float(v)
    json.dump(
        dict(
            rest=58,
            motion=[None if np.isnan(s[i]) else [*map(float, m[i]), float(s[i])] for i in range(len(s))],
            met=[ok(v) for v in met],
            pulse=[ok(v) for v in hr],
            features=[[round(float(v), 5) for v in r] for r in x[::20]],
            probabilities=[[round(float(v), 5) for v in r] for r in P[::5]],
            look=[round(float(v), 4) for v in W[1:] @ (Z[220:290].mean(0) - W[0])],
            segments=[[int(q["a"]), int(q["b"])] for q in segments(P)],
        ),
        open(fx, "w"),
        separators=(",", ":"),
    )
    print(len(b), "bytes", segments(P))
