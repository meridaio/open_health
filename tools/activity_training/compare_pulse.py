"""How far the pulse rises above rest at each effort: measured in daily life against the made-up one in sim.py."""

from data import *


def table(title, rows):
    m, h = (np.concatenate(x) for x in zip(*rows))
    ok = np.isfinite(m) & np.isfinite(h)
    print(title, "5th, 25th, 50th, 75th and 95th percentile")
    for a, b in ((0.9, 1.15), (1.15, 1.5), (1.5, 2), (2, 3), (3, 4), (4, 6), (6, 20)):
        x = h[ok & (m >= a) & (m < b)]
        print(f"  {a} to {b} MET", len(x), np.percentile(x, [5, 25, 50, 75, 95]).round() if len(x) > 30 else "")


if __name__ == "__main__":
    table("measured", [(sim.motion(r["sec"], sim.Ring())[2], r["pulse"] - r["rest"]) for r in load_life()])
    made = []
    for r in load_capture()[:50]:
        g = np.random.default_rng(int(r["id"][1:]))
        ring = sim.Ring(g)
        met = sim.motion(r["sec"], sim.Ring())[2]
        told = r["met"][: len(met) * 30 : 30]
        made.append(
            (met, sim.fake_pulse(np.where(np.isfinite(told), told, np.nan_to_num(met, nan=1.3)), ring, g) - ring.rest)
        )
    table("made up", made)
