"""Bit-exact integer model of src/probe/touch_detector.v, for replaying recordings.

    py tools/legacy/detmodel.py data/history/touch4_raw.npz

Per bin of BIN windows (25 x 10 ms = 0.25 s), for the 4 pull-down electrodes:
  X    = (sum fall_sum << 16) // sum fall_n            decay time, Q16 clocks
  dd   = X - PREV, ad = |dd|                           bin-to-bin fluctuation
  MADQ = mean |dd| << 6 (EWMA, 1/4 while warming up, 1/64 after, frozen while touched)
  BASEQ= baseline << 8 (EWMA, 1/2 warming, 1/8 after, frozen while touched)
  d    = X - base
  touch on  : any pin d > max(3.5*mad, MIN_ON)        (~4 sigma)
  touch off : all pins d < 1.75*mad                    (~2 sigma)
  poke  = clamp(d_j*32 // mad_j), noise = clamp(ad_j*32 // mad_j), j = argmax d
Thermal: S = sum of all ring-oscillator counts in the bin,
  rate = (S - S_prev) // (S >> 20)   (~ppm per bin, + = chip cooling = faster)
  smoothed: RSQ += ((rate << 4) - RSQ) >> 2, rate_s = RSQ >> 4
  event if rate_s > THERM_EVT, held for 4 bins.
"""
import sys
import numpy as np

BIN, WARM, MIN_ON, THERM_EVT = 25, 24, 164, 45


def clamp8(v):
    return max(0, min(255, v))


class DetModel:
    def __init__(self):
        self.n = 0
        self.prev = [0] * 4
        self.baseq = [0] * 4
        self.madq = [32 << 6] * 4
        self.touched = 0
        self.sprev = 0
        self.rsq = 0
        self.evt_hold = 0

    def bin(self, FS, FN, S):
        X = [((fs << 16) // fn) if fn else self.prev[i] for i, (fs, fn) in enumerate(zip(FS, FN))]
        out = dict(touched=0, poke=0, noise=0, side=0, rate=0, evt=0, x=X)
        if self.n == 0:
            self.prev = X[:]
            self.baseq = [x << 8 for x in X]
            self.sprev = S
            self.n = 1
            return out
        warm = self.n < WARM
        d, ad, mad, up, lo = [], [], [], [], []
        for i in range(4):
            dd = X[i] - self.prev[i]
            a = abs(dd)
            self.prev[i] = X[i]
            if warm:
                self.madq[i] += ((a << 6) - self.madq[i]) >> 2
            elif not self.touched:
                self.madq[i] += ((a << 6) - self.madq[i]) >> 6
            m = max(1, self.madq[i] >> 6)
            di = X[i] - (self.baseq[i] >> 8)
            d.append(di); ad.append(a); mad.append(m)
            up.append(di > max(2 * m + m + (m >> 1), MIN_ON))
            lo.append(di < m + (m >> 1) + (m >> 2))
        if not warm:
            if not self.touched and any(up):
                self.touched = 1
            elif self.touched and all(lo):
                self.touched = 0
        if not self.touched:
            for i in range(4):
                self.baseq[i] += ((X[i] << 8) - self.baseq[i]) >> (1 if warm else 3)
        j = int(np.argmax(d))
        poke = clamp8((d[j] << 5) // mad[j]) if d[j] > 0 else 0
        noise = clamp8((ad[j] << 5) // mad[j])
        r = S - self.sprev
        self.sprev = S
        scale = max(1, S >> 20)
        rate = (abs(r) // scale) * (1 if r >= 0 else -1)
        self.rsq += ((rate << 4) - self.rsq) >> 2          # ~1 s smoothing, x16 fixed point
        rate = self.rsq >> 4
        if rate > THERM_EVT:
            self.evt_hold = 4
        elif self.evt_hold:
            self.evt_hold -= 1
        self.n += 1
        out.update(touched=self.touched, poke=poke, noise=noise, side=j, rate=rate,
                   evt=int(self.evt_hold > 0))
        return out


def replay(path):
    d = np.load(path)
    P = d["pins"].astype(np.int64)
    R = d["ro"].astype(np.int64)
    m, rows = DetModel(), []
    for k in range(0, len(P) - BIN + 1, BIN):
        FS = [int(v) for v in P[k:k + BIN, [0, 2, 4, 6], 0].sum(0)]
        FN = [int(v) for v in P[k:k + BIN, [0, 2, 4, 6], 1].sum(0)]
        S = int(R[k:k + BIN].sum())
        rows.append((d["t"][k], m.bin(FS, FN, S)))
    return rows


if __name__ == "__main__":
    for path in sys.argv[1:]:
        rows = replay(path)
        segs, start = [], None
        for t, o in rows:
            if o["touched"] and start is None:
                start, pk = t, o
            if o["touched"] and o["poke"] > pk["poke"]:
                pk = o
            if not o["touched"] and start is not None:
                segs.append((start, t, pk)); start = None
        print(f"{path}: {len(segs)} touches, thermal events in bins: "
              + ",".join(f"{t:.1f}" for t, o in rows if o["evt"] and o["rate"] > THERM_EVT))
        for s0, s1, o in segs:
            print(f"  {s0:6.2f} -> {s1:6.2f}  peak poke={o['poke']:3d} side={'LBRT'[o['side']]}")
