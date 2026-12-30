"""The staging network. Mirrored in crates/oura-sleep/src/net.rs."""

import torch
import torch.nn as nn
import torch.nn.functional as F


class LN(nn.Module):
    """layer norm over channels at each time step"""

    def __init__(s, c):
        super().__init__()
        s.g = nn.Parameter(torch.ones(c))
        s.b = nn.Parameter(torch.zeros(c))

    def forward(s, x):
        m = x.mean(1, keepdim=True)
        v = ((x - m) ** 2).mean(1, keepdim=True)
        return (x - m) / torch.sqrt(v + 1e-5) * s.g[:, None] + s.b[:, None]


class Res(nn.Module):
    def __init__(s, c, d, p):
        super().__init__()
        s.n = LN(c)
        s.a = nn.Conv1d(c, c, 5, padding=2 * d, dilation=d)
        s.b = nn.Conv1d(c, c, 1)
        s.p = nn.Dropout(p)

    def forward(s, x):
        return x + s.p(s.b(F.relu(s.a(s.n(x)))))


class Net(nn.Module):
    def __init__(s, nf=35, c=96, p=0.15):
        super().__init__()
        s.c1 = nn.Conv1d(2, 32, 9, stride=3, padding=3)
        s.n1 = LN(32)
        s.c2 = nn.Conv1d(32, 48, 6, stride=4, padding=1)
        s.n2 = LN(48)
        s.c3 = nn.Conv1d(48, 64, 5, stride=5)
        s.n3 = LN(64)
        s.f1 = nn.Conv1d(nf, 64, 1)
        s.f2 = nn.Conv1d(128, c, 1)
        s.r = nn.ModuleList([Res(c, d, p) for d in (1, 2, 4, 8, 16, 32, 1, 2, 4, 8, 16, 32)])
        s.n = LN(c)
        s.o = nn.Conv1d(c, 5, 1)
        s.bias = nn.Parameter(torch.zeros(5, 5))
        s.p = nn.Dropout(p)

    def forward(s, q, f, ds=None):
        x = F.relu(s.n1(s.c1(q)))
        x = F.relu(s.n2(s.c2(x)))
        x = F.relu(s.n3(s.c3(x)))
        z = torch.cat([x, F.relu(s.f1(f.transpose(1, 2)))], 1)
        z = s.p(F.relu(s.f2(z)))
        for r in s.r:
            z = r(z)
        y = s.o(s.n(z)).transpose(1, 2)
        return y if ds is None else y + s.bias[ds][:, None]
