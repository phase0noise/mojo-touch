"""Bit-exact integer model of the fast touch detector (src/probe/touch_fast.v).

    py tools/legacy/detmodel2.py data/history/poke_vary.npz data/history/idle6.npz ...

Runs every window (10 ms) on the 4 pull-down electrodes:
  sliding sums over the last W windows: SFS, SFN       (W = 10 -> 100 ms)
  x    = (SFS << 16) // SFN                            decay time, Q16 clocks
  dd   = x - x[W windows ago]  (non-overlapping difference), ad = |dd|
  MADQ = mean|dd| << 8   EWMA: >>4 warming up, >>10 after, frozen while touched
  BASEQ= baseline << 8   EWMA: >>3 warming up, >>8 after (~2.5 s), frozen while touched
  d_i  = x_i - base_i
  dc   = (two smallest d_i summed) >> 1    common drift: die cooling under the finger and
                                           re-warming after it moves every pin; a finger
                                           covers at most 2 of the 4 electrodes
  e_i  = d_i - dc
  up_i = e_i > max(5 mad_i, ON_MIN),  lo_i = e_i < max(2 mad_i, OFF_MIN)
  ON  after N_ON  consecutive windows with any(up)
  OFF after N_OFF consecutive windows with all(lo), or N_EDGE consecutive windows with a
      sharp fall on any pin (min dd < -STEP_OFF: lifting the finger is fast, thermal
      drift is slow), or after MAX_ON windows; then re-baseline every pin to x
      (the pins drift by different amounts while the die cools, so a frozen baseline
      can hold a touch on forever)
  poke = clamp(((e_j - ON_MIN/2) * 435) >> 10), j = argmax e   (pressure 0..255, ~ /600*255)
  noise = min(255, |dd_j| >> 1)                                (raw fluctuation, |dd| sat 65535)
Measured on this build at W=10: idle sigma 32..67, idle 99.9% |dev| 100..185,
pokes +260..+500, die-cooling drift up to -330 (all Q16 clock units).
"""
import sys
import numpy as np

W, WARM, ON_MIN, OFF_MIN, N_ON, N_OFF, MAX_ON = 10, 300, 200, 100, 2, 8, 12000
STEP_OFF, N_EDGE = 180, 2
PD = [0, 2, 4, 6]


def clamp8(v):
    return max(0, min(255, v))


class Fast:
    def __init__(self):
        self.rfs = [[0] * W for _ in range(4)]
        self.rfn = [[0] * W for _ in range(4)]
        self.rx = [[0] * W for _ in range(4)]
        self.sfs, self.sfn = [0] * 4, [0] * 4
        self.p = 0
        self.n = 0
        self.baseq = [0] * 4
        self.madq = [32 << 8] * 4
        self.touched = 0
        self.on_cnt = self.off_cnt = self.t_on = self.edge_cnt = 0

    def window(self, fs, fn):
        p = self.p
        for i in range(4):
            self.sfs[i] += fs[i] - self.rfs[i][p]; self.rfs[i][p] = fs[i]
            self.sfn[i] += fn[i] - self.rfn[i][p]; self.rfn[i][p] = fn[i]
        x = [((self.sfs[i] << 16) // self.sfn[i]) if self.sfn[i] else 0 for i in range(4)]
        out = dict(touched=self.touched, poke=0, side=0, x=x)
        if self.n < W:                                  # filling the ring
            for i in range(4):
                self.rx[i][p] = x[i]
                self.baseq[i] = x[i] << 8
            self.n += 1
            self.p = (p + 1) % W
            return out
        warm = self.n < WARM
        d, mad, ads, ddmin = [], [], [], 0
        for i in range(4):
            dd = x[i] - self.rx[i][p]; self.rx[i][p] = x[i]
            ddmin = min(ddmin, dd)
            ad = min(abs(dd), 65535)
            if warm:
                self.madq[i] += ((ad << 8) - self.madq[i]) >> 4
            elif not self.touched:
                self.madq[i] += ((ad << 8) - self.madq[i]) >> 10
            mad.append(max(1, self.madq[i] >> 8))
            d.append(x[i] - (self.baseq[i] >> 8))
            ads.append(ad)
        s = sorted(d)
        dc = (s[0] + s[1]) >> 1
        e = [di - dc for di in d]
        up = any(e[i] > max((mad[i] << 2) + mad[i], ON_MIN) for i in range(4))
        lo = all(e[i] < max(mad[i] << 1, OFF_MIN) for i in range(4))
        if not warm:
            if not self.touched:
                self.on_cnt = self.on_cnt + 1 if up else 0
                if self.on_cnt >= N_ON:
                    self.touched, self.off_cnt, self.t_on = 1, 0, 0
            else:
                self.t_on += 1
                self.off_cnt = self.off_cnt + 1 if lo else 0
                self.edge_cnt = self.edge_cnt + 1 if ddmin < -STEP_OFF else 0
                if self.off_cnt >= N_OFF or self.edge_cnt >= N_EDGE or self.t_on >= MAX_ON:
                    self.touched, self.on_cnt, self.edge_cnt = 0, 0, 0
                    self.baseq = [xi << 8 for xi in x]          # finger just left: re-baseline
        if not self.touched:
            for i in range(4):
                self.baseq[i] += ((x[i] << 8) - self.baseq[i]) >> (3 if warm else 8)
        j = int(np.argmax(e))
        v = e[j] - (ON_MIN >> 1)
        out.update(touched=self.touched, poke=clamp8((v * 435) >> 10) if v > 0 else 0, side=j,
                   noise=min(255, ads[j] >> 1))
        self.n += 1
        self.p = (p + 1) % W
        return out


def run(path):
    d = np.load(path)
    P = d["pins"].astype(np.int64)
    m = Fast()
    rows = [m.window([int(v) for v in P[k, PD, 0]], [int(v) for v in P[k, PD, 1]]) for k in range(len(P))]
    return d["t"], rows, d


def segments(t, rows):
    segs, start = [], None
    for k, o in enumerate(rows):
        if o["touched"] and start is None:
            start, pk, sides = k, 0, [0] * 4
        if o["touched"]:
            pk = max(pk, o["poke"]); sides[o["side"]] += 1
        if not o["touched"] and start is not None:
            segs.append((t[start], t[k], pk, sides)); start = None
    if start is not None:
        segs.append((t[start], t[-1], pk, sides))
    return segs


if __name__ == "__main__":
    for path in sys.argv[1:]:
        t, rows, d = run(path)
        segs = segments(t, rows)
        print(f"{path}: {len(segs)} touches")
        for s0, s1, pk, sides in segs:
            print(f"  {s0:6.2f} -> {s1:6.2f} ({s1 - s0:5.2f}s) peak poke={pk:3d} side={'LBRT'[int(np.argmax(sides))]}")
        if "det" in d.files and len(d["det"]):
            old = segments(t, [dict(touched=int(v[0]), poke=int(v[3]), side=int(v[2])) for v in d["det"]])
            print(f"  (FPGA slow detector saw {len(old)}: " + ", ".join(f"{a:.2f}-{b:.2f}" for a, b, _, _ in old) + ")")
