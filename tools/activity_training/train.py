import sys
from data import *
import torch
import time
import argparse
from multiprocessing import Process, Queue
from model import *

TRAIN_LAB = ["wisdm", "pamap2", "mhealth", "realdisp", "dsa", "e4bike"]
a = argparse.ArgumentParser()
a.add_argument("fold", type=int)
a.add_argument("--steps", type=int, default=2500)
a.add_argument("--bs", type=int, default=32)
a.add_argument("--name", default="m")
a.add_argument("--lr", type=float, default=2e-3)
a.add_argument("--threads", type=int, default=2)
a.add_argument("--procs", type=int, default=2)
a.add_argument("--w", type=int, default=96)


def split(fold):
    cap = prepare(load_capture())
    lab = load_lab(TRAIN_LAB)
    fc = folds([r["id"] for r in cap])
    fl = folds([r["id"] for r in lab])
    tr = lambda f, i: f[i] != fold
    return (
        [r for r in cap if tr(fc, r["id"])],
        [r for r in lab if tr(fl, r["id"])],
        [r for r in cap if not tr(fc, r["id"])],
        [r for r in lab if not tr(fl, r["id"])],
    )


def worker(q, cap, bouts, seed, bs):
    r = np.random.default_rng(seed)
    while True:
        E = [draw(cap, bouts, r) for _ in range(bs)]
        q.put((np.stack([e[0] for e in E]), np.stack([e[1] for e in E])))


def life(fold):
    L = load_life()
    f = folds([r["id"] for r in L])
    return [r for r in L if f[r["id"]] != fold], [r for r in L if f[r["id"]] == fold]


if __name__ == "__main__":
    A = a.parse_args()
    torch.set_num_threads(A.threads)
    torch.manual_seed(A.fold)
    cap, lab, _, _ = split(A.fold)
    bouts = Bouts(lab)
    bouts.life = life(A.fold)[0]
    q = Queue(24)
    W = [Process(target=worker, args=(q, cap, bouts, 1000 * (99 if A.fold < 0 else A.fold) + i, A.bs), daemon=True) for i in range(A.procs)]
    [w.start() for w in W]
    net = Net(w=A.w)
    ema = Net(w=A.w)
    ema.load_state_dict(net.state_dict())
    print("params", sum(p.numel() for p in net.parameters()))
    opt = torch.optim.AdamW(net.parameters(), lr=A.lr, weight_decay=0.02)
    sch = torch.optim.lr_scheduler.OneCycleLR(opt, A.lr, total_steps=A.steps, pct_start=0.1)
    cw = torch.tensor([0.5, 1.2, 0.8, 1.2, 1.6, 1.5, 1.5, 1.4, 1.6])
    t = time.time()
    run = 0
    for i in range(A.steps):
        x, b = q.get(timeout=300)
        x = torch.from_numpy(x)
        b = torch.from_numpy(b).long()

        with torch.autocast("cpu", torch.bfloat16):
            y = net(x)
        l = loss_fn(y.float(), b, cw)
        opt.zero_grad()
        l.backward()
        nn.utils.clip_grad_norm_(net.parameters(), 1.0)
        opt.step()
        sch.step()
        with torch.no_grad():
            d = min(0.995, (i + 1) / (i + 10))
            for p, e in zip(net.parameters(), ema.parameters()):
                e.lerp_(p, 1 - d)
        run = 0.98 * run + 0.02 * l.item() if i else l.item()
        if i % 200 == 199:
            print(i + 1, round(run, 4), round(time.time() - t), "s", q.qsize(), flush=True)
    torch.save(dict(w=A.w, state=ema.state_dict()), f"{ROOT}ckpt/{A.name}_{A.fold}.pt")
    [w.terminate() for w in W]
