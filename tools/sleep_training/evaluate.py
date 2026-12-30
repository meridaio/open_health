"""Score checkpoints on held-out sets. usage: evaluate.py <set> ckpt[,ckpt...]   (set = accel | bid | hmcval | cincval)"""

import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from finetune import *


def held(k):
    if k in ("accel", "bid"):
        return load(k)
    s = k[:-3]
    D = load(s)
    r = np.random.default_rng(3).permutation(len(D))
    return [D[i] for i in r[: {"cinc": 60, "hmc": 20}[s]]]


def ens(cks, D, ds):
    P = None
    for c in cks:
        net = Net()
        net.load_state_dict(padded(torch.load(c)))
        q = predict(net, D, None, ds is not None)
        P = q if P is None else [a + b for a, b in zip(P, q)]
    return [p / len(cks) for p in P]


if __name__ == "__main__":
    torch.set_num_threads(4)
    D = held(sys.argv[1])
    for g in sys.argv[2:]:
        report(D, ens(g.split(","), D, None), sys.argv[1] + " " + g[:60])
