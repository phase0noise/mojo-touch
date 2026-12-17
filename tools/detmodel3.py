"""Bit-exact integer model of the touch detector v3 (src/probe/touch_fast.v).

    py tools/detmodel3.py data/taps.npz data/idle.npz ...

Physics learned from the recordings:
  * every pin electrode is also a strong thermometer: the finger cools the die
    (ring oscillators run up to +2300 ppm faster) and that drags all pins down by
    hundreds of Q16 units, more than the touch itself;
  * the ring oscillators see the temperature but not the finger's capacitance, so
    they are used to cancel the thermal part: xc = x + 0.3125 * ro_ppm;
  * the touch itself raises several pins at once, by an amount that differs from
    build to build -> use the mean of the two largest residuals (top2).

Every window (10 ms), on 100 ms sliding sums (W windows):
  x_i   = (SFS_i << 16) // SFN_i                            Q16 clocks
  ppm   = (RS - RS0) // (RS0 >> 20)                         RS = sliding sum of all rings
  xc_i  = x_i + ((ppm * 5) >> 4)
  r_i   = xc_i - (BASEQ_i >> 8)
  score = (two largest r) >> 1
  threshold = max(ON_TH, 12 * smoothed absolute score change)
  ON  after N_ON  windows with score > threshold;  OFF after N_OFF windows with score < OFF_TH
  BASEQ += ((xc << 8) - BASEQ) >> s,  s = 3 warming / 8 untouched / 10 touched (slow creep)
  heater on (and HEAT_HOLD windows after): detector held off, baseline follows fast (s = 3)
  MAX_ON windows (30 s) of continuous touch -> forced release
  poke  = clamp(((score - 100) * 435) >> 10),  side = argmax r
  noise = min(255, |x_j - x_j[W ago]| >> 1)
"""
import sys
import numpy as np

W, WARM, ON_TH, OFF_TH, N_ON, N_OFF, MAX_ON, HEAT_HOLD = 10, 300, 230, 80, 6, 6, 3000, 300
PD = [0, 2, 4, 6]


def clamp8(v):
    return max(0, min(255, v))


def floordiv(a, b):
    """Truncating-toward-zero division of |a| then sign (matches the Verilog divider)."""
    q = abs(a) // b
    return q if a >= 0 else -q


class Det3:
    def __init__(self):
        self.rfs = [[0] * W for _ in range(4)]
        self.rfn = [[0] * W for _ in range(4)]
        self.rx = [[0] * W for _ in range(4)]
        self.rro = [0] * W
        self.sfs, self.sfn = [0] * 4, [0] * 4
        self.rs = 0
        self.rs0 = 0
        self.p = 0
        self.n = 0
        self.baseq = [0] * 4
        self.touched = 0
        self.c_on = self.c_off = self.t_on = 0
        self.hold = 0
        self.prev_score = self.jitter_q5 = 0

    def window(self, fs, fn, ro_sum, heat=0):
        p = self.p
        for i in range(4):
            self.sfs[i] += fs[i] - self.rfs[i][p]; self.rfs[i][p] = fs[i]
            self.sfn[i] += fn[i] - self.rfn[i][p]; self.rfn[i][p] = fn[i]
        self.rs += ro_sum - self.rro[p]; self.rro[p] = ro_sum
        x = [((self.sfs[i] << 16) // self.sfn[i]) if self.sfn[i] else 0 for i in range(4)]
        out = dict(touched=0, poke=0, side=0, noise=0, x=x, score=0)
        if self.n < W:
            for i in range(4):
                self.rx[i][p] = x[i]
            self.n += 1
            self.p = (p + 1) % W
            if self.n == W:
                self.rs0 = self.rs
                self.baseq = [xi << 8 for xi in x]
            return out
        ppm = floordiv(self.rs - self.rs0, max(1, self.rs0 >> 20))
        corr = (ppm * 5) >> 4
        xc = [xi + corr for xi in x]
        r = [xc[i] - (self.baseq[i] >> 8) for i in range(4)]
        s = sorted(r)
        score = (s[2] + s[3]) >> 1
        j = int(np.argmax(r))
        dd = abs(x[j] - self.rx[j][p])
        for i in range(4):
            self.rx[i][p] = x[i]
        step = min(1023, abs(score - self.prev_score))
        self.prev_score = score
        self.jitter_q5 += step - (self.jitter_q5 >> 5)
        threshold = max(ON_TH, 12 * (self.jitter_q5 >> 5))
        warm = self.n < WARM
        if heat:
            self.hold = HEAT_HOLD
        elif self.hold:
            self.hold -= 1
        gate = heat or self.hold > 0
        if gate:
            self.touched, self.c_on, self.c_off = 0, 0, 0
        elif not warm:
            if not self.touched:
                self.c_on = self.c_on + 1 if score > threshold else 0
                if self.c_on >= N_ON:
                    self.touched, self.c_off, self.t_on = 1, 0, 0
            else:
                self.t_on += 1
                self.c_off = self.c_off + 1 if score < OFF_TH else 0
                if self.c_off >= N_OFF or self.t_on >= MAX_ON:
                    self.touched, self.c_on = 0, 0
        sh = 3 if (warm or gate) else (10 if self.touched else 8)
        for i in range(4):
            self.baseq[i] += ((xc[i] << 8) - self.baseq[i]) >> sh
        v = score - 100
        out.update(touched=self.touched, poke=clamp8((v * 435) >> 10) if v > 0 else 0, side=j,
                   noise=min(255, dd >> 1), score=score)
        self.n = min(self.n + 1, 511)
        self.p = (p + 1) % W
        return out


def run(path):
    d = np.load(path)
    P = d["pins"].astype(np.int64)
    R = d["ro"].astype(np.int64).sum(1)
    H = (d["status"] & 15) if "status" in d.files else np.zeros(len(P), int)
    m = Det3()
    rows = [m.window([int(v) for v in P[k, PD, 0]], [int(v) for v in P[k, PD, 1]], int(R[k]), int(H[k] != 0))
            for k in range(len(P))]
    return d["t"], rows


if __name__ == "__main__":
    for path in sys.argv[1:]:
        t, rows = run(path)
        on = [o["touched"] for o in rows]
        segs, s0 = [], None
        for k, v in enumerate(on):
            if v and s0 is None: s0 = k
            if not v and s0 is not None: segs.append((t[s0], t[k])); s0 = None
        if s0 is not None: segs.append((t[s0], t[-1]))
        print(f"{path}: {len(segs)} touches, on-time {sum(b - a for a, b in segs):.1f}s: "
              + " ".join(f"{a:.1f}-{b:.1f}" for a, b in segs))
