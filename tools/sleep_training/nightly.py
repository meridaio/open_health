"""Night totals and sleep score from predicted vs lab stages, as the app ships them.

usage: nightly.py <finetune-name>   (needs the fold checkpoints and <name>_soup_hmc.pt from merge.py)
"""

import json
import os
import pickle
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from evaluate import *

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
SCORE = ["cargo", "run", "-q", "--release", "-p", "oura-summary", "--example", "score_nights"]
SHIPPED = 1  # the HMC scoring convention


def totals(stages, age):
    """0 wake, 1 light, 2 deep, 3 REM, one per 30 s. Same order as the score_nights example expects."""
    asleep = np.where(stages > 0)[0]
    first, last = asleep[0], asleep[-1]
    awake = stages[first : last + 1] == 0
    long_awakenings = run = 0
    for w in [*awake, False]:
        if not w:
            long_awakenings += run > 10
        run = run + 1 if w else 0
    n = len(stages)
    share = [(stages == s).mean() * 100 for s in (2, 3)]
    return [len(asleep) / 2, len(asleep) / n * 100, first / 2, awake.sum() / 2, int(long_awakenings), *share, age]


def sleep_scores(rows):
    lines = "\n".join(json.dumps([float(v) for v in r]) for r in rows)
    out = subprocess.run(SCORE, input=lines, text=True, capture_output=True, check=True, cwd=ROOT).stdout
    return np.array([float(x) for x in out.split()])


def compare(D, P, title):
    lab, ours = [], []
    for d, p in zip(D, P):
        scored = d["lab"] >= 0
        lab.append(totals(M4[d["lab"][scored]], d["age"] or 40))
        ours.append(totals(to4(p)[scored].argmax(1), d["age"] or 40))
    a, b = sleep_scores(lab), sleep_scores(ours)
    A, B = np.array(lab), np.array(ours)
    bed = np.array([(d["lab"] >= 0).sum() / 2 for d in D]) / 100
    gaps = {
        "asleep": B[:, 0] - A[:, 0],
        "awake after onset": B[:, 3] - A[:, 3],
        "deep": (B[:, 5] - A[:, 5]) * bed,
        "REM": (B[:, 6] - A[:, 6]) * bed,
    }
    text = " | ".join(f"{k} bias {g.mean():+.0f} MAE {np.abs(g).mean():.0f} min" for k, g in gaps.items())
    e = np.abs(a - b)
    print(
        f"{title} n={len(D)}: {text} | score MAE {e.mean():.1f} median {np.median(e):.0f} r={np.corrcoef(a, b)[0, 1]:.2f}"
    )


def rebias(p, old, new):
    """Move probabilities from one dataset's scoring convention to another's."""
    logit = np.log(p + 1e-9) - old + new
    q = np.exp(logit - logit.max(1, keepdims=True))
    return q / q.sum(1, keepdims=True)


if __name__ == "__main__":
    name = sys.argv[1]
    with open(WORK + f"/oof/{name}.pkl", "rb") as f:
        R = pickle.load(f)
    bias = [padded(torch.load(WORK + f"/ckpt/{name}_{k}.pt"))["bias"].detach().numpy() for k in range(K)]
    for ds, row in (("boas", 3), ("accel", 4), ("bid", 5)):
        nights = load(ds)
        fold = dict(zip([d["id"] for d in nights], folds(nights)))
        if not nights or nights[0]["id"] not in R:
            continue
        D = [d for d in nights if d["id"] in R and d["mot"] is not None]
        P = [rebias(R[d["id"]], bias[fold[d["id"]]][row], bias[fold[d["id"]]][SHIPPED]) for d in D]
        report(D, P, f"{ds} as shipped")
        compare(D, P, ds)
    torch.set_num_threads(4)
    net = Net()
    net.load_state_dict(padded(torch.load(WORK + f"/ckpt/{name}_soup_hmc.pt")))
    for h in ("hmcval", "cincval"):
        D = held(h)
        for d in D:
            d["mot"] = None  # the clinic "movement" is a chin-muscle stand-in, so leave it out
        P = predict(net, D, None, False)
        report(D, P, h + " pulse only")
        compare(D, P, h)
