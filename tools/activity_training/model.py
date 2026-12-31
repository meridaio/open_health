import torch
import torch.nn as nn
import torch.nn.functional as F


class Block(nn.Module):
    def __init__(s, w, d, drop):
        super().__init__()
        s.n = nn.LayerNorm(w)
        s.c = nn.Conv1d(w, w, 5, padding=2 * d, dilation=d)
        s.o = nn.Linear(w, w)
        s.d = nn.Dropout(drop)

    def forward(s, x):
        h = F.relu(s.c(s.n(x).transpose(1, 2))).transpose(1, 2)
        return x + s.d(s.o(h))


class Net(nn.Module):
    def __init__(s, nf=16, nc=9, w=96, dil=(1, 2, 4, 8, 16, 32, 1, 2, 4, 8, 16, 32), drop=0.1):
        super().__init__()
        s.i = nn.Linear(nf, w)
        s.b = nn.ModuleList(Block(w, d, drop) for d in dil)
        s.n = nn.LayerNorm(w)
        s.h = nn.Linear(w, nc)

    def embed(s, x):
        x = s.i(x)
        for b in s.b:
            x = b(x)
        return s.n(x)

    def forward(s, x):
        return s.h(s.embed(x))


def loss_fn(logit, bits, w, nc=9):
    lp = F.log_softmax(logit, -1)
    allow = ((bits[..., None] >> torch.arange(nc)) & 1).bool()
    full = allow.all(-1)
    l = -torch.logsumexp(lp.masked_fill(~allow, -1e9), -1)
    k = allow.sum(-1).clamp(min=1)
    cw = (allow * w).sum(-1) / k * (~full)
    return (l * cw).sum() / cw.sum().clamp(min=1)
