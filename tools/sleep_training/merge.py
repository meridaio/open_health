"""Average the fold models' weights (all fine-tuned from one checkpoint) and fold a fixed scoring convention into the output bias."""

import os
import sys

WORK = os.environ.get("OPEN_SLEEP_WORK", "sleep_work")

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from evaluate import *


def soup(name, ks, conv):
    S = [torch.load(WORK + f"/ckpt/{name}_{k}.pt") for k in ks]
    s = {k: sum(x[k] for x in S) / len(S) for k in S[0]}
    s["o.bias"] = s["o.bias"] + s["bias"][conv].mean(0)
    return s


if __name__ == "__main__":
    torch.set_num_threads(4)
    name = sys.argv[1]
    ks = [int(c) for c in sys.argv[2]]
    for c, t in (([1], "hmc"), ([0, 1], "cinc+hmc"), ([3], "boas")):
        net = Net()
        s = soup(name, ks, c)
        net.load_state_dict(s)
        torch.save(s, WORK + f"/ckpt/{name}_soup_{t}.pt")
        for h in sys.argv[3:]:
            D = held(h)
            report(D, predict(net, D, None, False), f"soup {t} {h}")
            for d in D:
                d["mot"] = None
            if t != "boas":
                report(D, predict(net, D, None, False), f"soup {t} {h} NO MOTION")
    for h in sys.argv[3:]:
        D = held(h)
        net = Net()
        net.load_state_dict(padded(torch.load(WORK + f"/ckpt/{name}_0.pt")))
        report(D, predict(net, D), f"single0 {h}")
