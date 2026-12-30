"""Training loop shared by pretrain.py and finetune.py."""

import os
import sys
import time

import numpy as np
import torch
import torch.nn.functional as F

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from data import *
from model import Net  # noqa: F401  (used by the scripts that star-import this one)
from torch.utils.data import Dataset, DataLoader


class DS(Dataset):
    def __init__(s, D, seed, pm):
        s.D, s.seed, s.pm, s.e = D, seed, pm, 0

    def __len__(s):
        return len(s.D)

    def __getitem__(s, i):
        d = s.D[i]
        return sample(d, np.random.default_rng(np.random.randint(2**31) + i), True, s.pm) + (DSI[d["ds"]],)


def coll(B):
    T = max(len(b[2]) for b in B)
    q = np.zeros((len(B), 2, T * 60), np.float32)
    f = np.zeros((len(B), T, B[0][1].shape[1]), np.float32)
    y = np.full((len(B), T), -1)
    for i, (a, b, c, _) in enumerate(B):
        n = len(c)
        q[i, :, : n * 60] = a
        f[i, :n] = b
        y[i, :n] = c
    return torch.from_numpy(q), torch.from_numpy(f), torch.from_numpy(y).long(), torch.tensor([b[3] for b in B])


def winit(k):
    np.random.seed(torch.initial_seed() % 2**32)
    torch.set_num_threads(1)


def predict(net, D, pre=None, ds=True):
    net.eval()
    out = []
    with torch.no_grad():
        for i, d in enumerate(D):
            q, f, _ = pre[i] if pre else sample(d, None, False)
            out.append(
                torch.softmax(
                    net(
                        torch.from_numpy(q)[None],
                        torch.from_numpy(f)[None],
                        torch.tensor([DSI[d["ds"]]]) if ds and d["ds"] in DSI else None,
                    ),
                    2,
                )[0].numpy()
            )
    return out


def score(D, P):
    C = [conf(d["lab"], to4(p).argmax(1)) for d, p in zip(D, P)]
    c = np.sum(C, 0)
    return kappa(c), np.trace(c) / c.sum(), float(np.mean([kappa(x) for x in C])), c


def fit(net, D, ep, lr, bs=16, seed=0, pm=0.3, val=None, every=3, log=print, smooth=0.05, workers=1):
    torch.manual_seed(seed)
    np.random.seed(seed)
    opt = torch.optim.AdamW(net.parameters(), lr, weight_decay=0.02)
    dl = DataLoader(
        DS(D, seed, pm),
        bs,
        shuffle=True,
        collate_fn=coll,
        num_workers=workers,
        worker_init_fn=winit,
        persistent_workers=workers > 0,
        drop_last=len(D) > bs,
    )
    T = ep * len(dl)
    sch = torch.optim.lr_scheduler.OneCycleLR(opt, lr, total_steps=T, pct_start=0.15)
    pre = [sample(d, None, False) for d in val] if val else None
    for e in range(ep):
        net.train()
        t = time.time()
        L = 0
        for q, f, y, ds in dl:
            o = net(q, f, ds)
            l = F.cross_entropy(o.reshape(-1, 5), y.reshape(-1), ignore_index=-1, label_smoothing=smooth)
            opt.zero_grad()
            l.backward()
            torch.nn.utils.clip_grad_norm_(net.parameters(), 1.0)
            opt.step()
            sch.step()
            L += l.item()
        m = ""
        if val and (e % every == every - 1 or e == ep - 1):
            r = score(val, predict(net, val, pre))
            m = f"val k={r[0]:.3f} acc={r[1]:.3f} night-k={r[2]:.3f}"
        log(f"ep{e} loss={L / len(dl):.4f} {m} {time.time() - t:.0f}s")
    return net
