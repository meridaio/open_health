"""Train from scratch on the clinic nights (CinC 2018, HMC, CAP)."""

import os
import sys

WORK = os.environ.get("OPEN_SLEEP_WORK", "sleep_work")
import argparse

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from train import *

p = argparse.ArgumentParser()
p.add_argument("name")
p.add_argument("--ep", type=int, default=24)
p.add_argument("--noemg", type=int, default=0)
p.add_argument("--seed", type=int, default=0)
p.add_argument("--pm", type=float, default=0.5)
A = p.parse_args()
torch.set_num_threads(4)
tr = []
va = []
for k in ("cinc", "hmc", "cap"):
    D = load(k, emg=not A.noemg)
    r = np.random.default_rng(3).permutation(len(D))
    h = {"cinc": 60, "hmc": 20, "cap": 0}[k]
    va += [D[i] for i in r[:h]]
    tr += [D[i] for i in r[h:]]
    print(k, len(D), flush=True)
net = Net()
fit(net, tr, A.ep, 3e-3, 16, A.seed, A.pm, va, every=4, log=lambda m: print(m, flush=True), workers=1)
torch.save(net.state_dict(), WORK + f"/ckpt/{A.name}.pt")
