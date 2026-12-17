"""PC side for src/probe (probe_top, frame type 0x02).

    py tools/probe.py live                       # rolling summary
    py tools/probe.py cmd heat 15                # heater mask (watchdog 60 s)
    py tools/probe.py rec data/x.npz --secs 60 --cue 10:1,20:0,30:1,40:0 --heat 0:0
    py tools/probe.py show data/x.npz            # per-segment summary

--cue t:v,...   at time t (s) set the touch cue: v=1 -> all LEDs on ("touch now"),
                v=0 -> LEDs off ("hands off"). Recorded as a label per frame.
--heat t:m,...  at time t set heater mask m (0..15). Refreshed automatically.
"""
import argparse
import os
import struct
import sys
import time

import numpy as np

sys.path.insert(0, os.path.dirname(__file__))
from mojo import open_port  # noqa: E402

CLK = 50e6
NRO, NPIN, PLEN = 5, 8, 70
RO_NAMES = ["TL", "TR", "BL", "BR", "C"]
PIN_NAMES = ["P10L", "P29L", "P66B", "P67B", "P82R", "P99R", "P121T", "P137T"]  # even = pulldown
CMDS = {"window": 1, "heat": 2, "led": 3, "ledovr": 4, "pinmode": 5, "reldiv": 6, "gap": 8, "flush": 9}
FTYPE = 0x02


def crc16(data):
    """CRC-16/CCITT-FALSE."""
    c = 0xFFFF
    for b in data:
        c ^= b << 8
        for _ in range(8):
            c = ((c << 1) ^ 0x1021) & 0xFFFF if c & 0x8000 else (c << 1) & 0xFFFF
    return c


class Stream:
    def __init__(self, ser):
        self.ser, self.buf, self.bad = ser, bytearray(), 0
        # drop the backlog that built up while nobody was listening
        send_cmd(ser, "gap", 8)      # measured: 8 us -> 0 lost / 0 bad at 100 fps
        send_cmd(ser, "flush", 0)
        time.sleep(0.15)
        ser.reset_input_buffer()
        ser.timeout = 0.02

    def frames(self):
        """Return list of decoded frames currently available."""
        self.buf += self.ser.read(65536)
        out, b = [], self.buf
        while True:
            i = b.find(b"\xA5\x5A")
            if i < 0:
                del b[:-1]
                break
            del b[:i]
            if len(b) < 4:
                break
            if b[2] != FTYPE or b[3] != PLEN:
                del b[:2]
                continue
            n = PLEN + 6
            if len(b) < n:
                break
            if crc16(b[2:n - 2]) != (b[n - 2] << 8 | b[n - 1]):
                self.bad += 1
                del b[:2]
                continue
            out.append(decode(bytes(b[4:n - 2])))
            del b[:n]
        return out


def u24(p, o):
    return p[o] | p[o + 1] << 8 | p[o + 2] << 16


def decode(p):
    seq, status, drops, win, junk = struct.unpack_from("<HBBBB", p, 0)
    ro = [u24(p, 6 + 3 * i) for i in range(NRO)]
    pins = []
    for i in range(NPIN):
        o = 21 + 5 * i
        pins.append((u24(p, o), p[o + 3] | p[o + 4] << 8, 0, 0))   # (fall_sum, fall_n, -, -)
    fl, poke, noise, rate = struct.unpack_from("<BBBh", p, 61)
    det = (fl & 1, fl >> 1 & 1, fl >> 2 & 3, poke, noise, rate, u24(p, 66))  # touch evt side poke noise rate x
    return dict(seq=seq, status=status, drops=drops, win=win, ro=ro, pins=pins, det=det)


def ro_mhz(counts, win_ms):
    gate = win_ms * 50_000 - 20          # clocks the rings run per window
    return np.asarray(counts, float) / (gate / CLK) / 1e6


def pin_means(pins):
    a = np.asarray(pins, float)          # (..., 4) fs, fn, rs, rn
    with np.errstate(invalid="ignore", divide="ignore"):
        return a[..., 0] / a[..., 1], a[..., 2] / a[..., 3]


def send_cmd(ser, name, val):
    ser.write(bytes([0x80 | CMDS[name], int(val) & 0x7F]))
    ser.flush()


def parse_sched(s):
    if not s:
        return []
    return sorted((float(t), int(v)) for t, v in (x.split(":") for x in s.split(",")))


def cmd_live(a):
    with open_port(a.port) as ser:
        st, t0, last, seq0, acc = Stream(ser), time.time(), time.time(), None, []
        while not a.secs or time.time() - t0 < a.secs:
            for f in st.frames():
                acc.append(f)
            if time.time() - last >= a.every and acc:
                last = time.time()
                f = acc[-1]
                mhz = ro_mhz(np.mean([x["ro"] for x in acc], 0), f["win"])
                fm, rm = pin_means(np.sum([x["pins"] for x in acc], 0))
                lost = 0
                if seq0 is not None:
                    lost = (acc[0]["seq"] - seq0 - 1) % 65536
                seq0 = acc[-1]["seq"]
                print(f"t={time.time() - t0:6.1f} n={len(acc):3d} lost={lost} bad={st.bad} drops={f['drops']} "
                      f"heat={f['status'] & 15:x} | RO MHz " + " ".join(f"{n}={v:8.4f}" for n, v in zip(RO_NAMES, mhz)))
                print("      pins fall/rise(clk): " + " ".join(f"{n}={x:6.2f}/{y:6.1f}" for n, x, y in zip(PIN_NAMES, fm, rm)))
                acc = []


PD_PINS = [0, 2, 4, 6]   # pull-down electrodes: P10L P66B P82R P121T


class Detector:
    """Step detector on the pull-down pin electrodes (capacitive channel).

    Per bin (dt s): x = mean decay time per pin (clocks).
    Baseline tracks x quickly (tau_b) while untouched and freezes while touched,
    so slow thermal drift of the 'off' level is followed but a poke is not.
    Noise sigma per pin from successive differences while untouched.
    Touch when any pin rises > max(k_on*sigma, min_on) above baseline;
    release when every pin is back below k_off*sigma."""

    def __init__(self, dt=0.25, tau_b=2.0, k_on=4.0, k_off=2.0, min_on=0.0025, learn=6.0):
        self.dt, self.kb = dt, min(1.0, dt / tau_b)
        self.k_on, self.k_off, self.min_on, self.learn = k_on, k_off, min_on, learn
        self.base = self.prev = None
        self.var = None
        self.n = 0
        self.touched = False

    def update(self, x):
        x = np.asarray(x, float)
        self.n += 1
        if self.base is None:
            self.base, self.prev, self.var = x.copy(), x.copy(), np.full(len(x), 1e-6)
            return self.touched, np.zeros_like(x)
        dd = x - self.prev
        self.prev = x.copy()
        warm = self.n * self.dt < self.learn
        if not self.touched:
            kv = 0.2 if warm else 0.02
            self.var += kv * (0.5 * dd * dd - self.var)
        sig = np.sqrt(self.var)
        z = (x - self.base) / sig
        up = (x - self.base > np.maximum(self.k_on * sig, self.min_on))
        if not warm:
            if not self.touched and up.any():
                self.touched = True
            elif self.touched and (z < self.k_off).all():
                self.touched = False
        if not self.touched:
            self.base += (0.5 if warm else self.kb) * (x - self.base)
        return self.touched, z


def bin_frames(frames):
    P = np.sum([f["pins"] for f in frames], 0).astype(float)
    ro = np.mean([f["ro"] for f in frames], 0)
    return P[PD_PINS, 0] / np.maximum(1, P[PD_PINS, 1]), ro


def cmd_replay(a):
    d = np.load(a.file)
    t, P = d["t"], d["pins"].astype(float)
    det, segs, start = Detector(dt=a.dt), [], None
    for b0 in np.arange(0, t[-1], a.dt):
        m = (t >= b0) & (t < b0 + a.dt)
        if not m.any():
            continue
        s = P[m].sum(0)
        x = s[PD_PINS, 0] / np.maximum(1, s[PD_PINS, 1])
        was = det.touched
        on, z = det.update(x)
        if on and not was:
            start, zmax = b0, z
        if on:
            zmax = np.maximum(zmax, z)
        if was and not on:
            segs.append((start, b0, zmax))
    if det.touched:
        segs.append((start, t[-1], zmax))
    print(f"{a.file}: {len(segs)} touches")
    for s0, s1, zm in segs:
        side = ["L", "B", "R", "T"][int(np.argmax(zm))]
        print(f"  {s0:6.2f} -> {s1:6.2f}  ({s1 - s0:4.2f}s)  peak z " + " ".join(f"{v:+5.1f}" for v in zm) + f"  strongest side: {side}")


def cmd_touch(a):
    """Live touch detector (PC in the loop) on the pull-down pin electrodes.
    Every `dt` s: mean decay time per pin; slow baseline + noise estimate while
    untouched; z = (x - base) / sigma. Touch if z > on, release if z < off.
    LEDs 1-7 light up while touched. Also logs everything to --out if given."""
    pins = [0, 2, 4, 6]
    dt, tau = a.dt, 20.0
    with open_port(a.port) as ser:
        st = Stream(ser)
        send_cmd(ser, "led", 0); send_cmd(ser, "ledovr", 1)
        acc, base, var, touched, t0, nb = [], None, None, False, time.time(), 0
        log, raw = [], {k: [] for k in ("t", "seq", "status", "win", "ro", "pins", "cue")}
        try:
            while not a.secs or time.time() - t0 < a.secs:
                new = st.frames()
                for f in new:
                    raw["t"].append(time.time() - t0); raw["seq"].append(f["seq"]); raw["status"].append(f["status"])
                    raw["win"].append(f["win"]); raw["ro"].append(f["ro"]); raw["pins"].append(f["pins"])
                    raw["cue"].append(int(touched))
                acc += new
                if len(acc) < round(dt * 100):
                    continue
                P = np.sum([f["pins"] for f in acc], 0).astype(float)
                ro = ro_mhz(np.mean([f["ro"] for f in acc], 0), acc[-1]["win"])
                acc = []
                x = P[pins, 0] / np.maximum(1, P[pins, 1])
                nb += 1
                if base is None:
                    base, var, ro0 = x.copy(), np.full(len(pins), 1e-6), ro.copy()
                    continue
                d = x - base
                z = d / np.sqrt(var)
                zs = z[a.pin] if a.pin is not None else np.max(np.abs(z))
                if not touched and zs > a.on:
                    touched = True
                elif touched and zs < a.off:
                    touched = False
                if not touched:              # learn baseline/noise only while untouched
                    k = dt / tau if nb > 20 else 0.3
                    base += k * d
                    var += k * (d * d - var)
                ppm = (ro.mean() / ro0.mean() - 1) * 1e6
                t = time.time() - t0
                log.append((t, *x, *z, ppm, touched))
                send_cmd(ser, "led", 0x7F if touched else 0)
                bar = "#" * int(min(40, max(0, zs * 2)))
                print(f"t={t:6.1f} {'TOUCH' if touched else '     '} z=" + " ".join(f"{v:+6.1f}" for v in z)
                      + f"  RO {ppm:+6.0f}ppm  {bar}", flush=True)
        finally:
            send_cmd(ser, "ledovr", 0)
            if a.out:
                np.save(a.out, np.asarray(log))
                np.savez_compressed(a.out.replace("_log.npy", "") + "_raw.npz",
                                    **{k: np.asarray(v) for k, v in raw.items()},
                                    ro_names=RO_NAMES, pin_names=PIN_NAMES)


def cmd_watch(a):
    """Show what the FPGA's own detector decides (LEDs run from it, no PC logic).
    Records everything to --out (npz) if given."""
    rows = {k: [] for k in ("t", "seq", "status", "win", "ro", "pins", "cue", "det")}
    with open_port(a.port) as ser:
        send_cmd(ser, "ledovr", 0)
        st, t0, last, prev = Stream(ser), time.time(), None, None
        try:
            while not a.secs or time.time() - t0 < a.secs:
                for f in st.frames():
                    t = time.time() - t0
                    for k, v in (("t", t), ("seq", f["seq"]), ("status", f["status"]), ("win", f["win"]),
                                 ("ro", f["ro"]), ("pins", f["pins"]), ("cue", 0), ("det", f["det"])):
                        rows[k].append(v)
                    det = f["det"]
                    if a.events:
                        if prev is None or det[0] != prev[0]:
                            state = "TOUCH" if det[0] else "IDLE"
                            print(f"{t:7.2f}s  {state}", flush=True)
                        prev = det
                    elif det != prev:
                        prev = det
                        tch, evt, side, poke, noise, rate, x = det
                        print(f"t={t:6.2f} {'TOUCH' if tch else '     '} {'HEAT' if evt else '    '} "
                              f"side={'LBRT'[side] if tch else '-'} poke={poke:3d} {'#' * (poke // 16):16s} "
                              f"noise={noise:3d} rate={rate:+4d}ppm x66={x / 65536:.4f}", flush=True)
        finally:
            if a.out:
                np.savez_compressed(a.out, **{k: np.asarray(v) for k, v in rows.items()},
                                    ro_names=RO_NAMES, pin_names=PIN_NAMES)
                print(f"saved {a.out}: {len(rows['t'])} frames, bad {st.bad}")


def cmd_cmd(a):
    with open_port(a.port) as ser:
        send_cmd(ser, a.name, a.val)


def cmd_rec(a):
    cue, heat = parse_sched(a.cue), parse_sched(a.heat)
    os.makedirs(os.path.dirname(os.path.abspath(a.out)), exist_ok=True)
    rows = {k: [] for k in ("t", "seq", "status", "win", "ro", "pins", "cue", "det")}
    with open_port(a.port) as ser:
        if a.window:
            send_cmd(ser, "window", a.window)
        send_cmd(ser, "led", 0)
        send_cmd(ser, "ledovr", 1 if cue else 0)
        st, t0 = Stream(ser), time.time()
        cur_cue, cur_heat, last_heat_tx, ci, hi = 0, 0, 0.0, 0, 0
        try:
            while (t := time.time() - t0) < a.secs:
                while ci < len(cue) and cue[ci][0] <= t:
                    cur_cue = cue[ci][1]; ci += 1
                    send_cmd(ser, "led", 0x7F if cur_cue else 0)
                    print(f"[{t:5.1f}s] cue -> {'TOUCH' if cur_cue else 'hands off'}")
                while hi < len(heat) and heat[hi][0] <= t:
                    cur_heat = heat[hi][1]; hi += 1
                    send_cmd(ser, "heat", cur_heat); last_heat_tx = t
                    print(f"[{t:5.1f}s] heater mask -> {cur_heat:x}")
                if cur_heat and t - last_heat_tx > 20:
                    send_cmd(ser, "heat", cur_heat); last_heat_tx = t
                for f in st.frames():
                    rows["t"].append(time.time() - t0); rows["seq"].append(f["seq"])
                    rows["status"].append(f["status"]); rows["win"].append(f["win"])
                    rows["ro"].append(f["ro"]); rows["pins"].append(f["pins"]); rows["cue"].append(cur_cue)
                    rows["det"].append(f["det"])
        finally:
            send_cmd(ser, "heat", 0)
            send_cmd(ser, "ledovr", 0)
    arr = {k: np.asarray(v) for k, v in rows.items()}
    np.savez_compressed(a.out, **arr, ro_names=RO_NAMES, pin_names=PIN_NAMES)
    seq = arr["seq"].astype(int)
    lost = int(np.sum((np.diff(seq) - 1) % 65536)) if len(seq) > 1 else 0
    print(f"saved {a.out}: {len(seq)} frames, lost {lost}, bad {st.bad}")
    if len(seq):
        active = arr["det"][:, 0].astype(bool)
        starts = arr["t"][1:][~active[:-1] & active[1:]]
        print(f"Touch onsets: {len(starts)} (already active at start: {bool(active[0])})")
        if len(starts):
            print("First 20 onset times (s):", " ".join(f"{t:.2f}" for t in starts[:20]))
    else:
        sys.exit("No valid probe frames received. Check the loaded design and USB link.")


def cmd_show(a):
    d = np.load(a.file)
    mhz = ro_mhz(d["ro"], d["win"][:, None])
    fm, rm = pin_means(d["pins"])
    heat = d["status"] & 15
    seg = np.r_[0, np.flatnonzero((np.diff(d["cue"]) != 0) | (np.diff(heat) != 0)) + 1, len(d["t"])]
    base = mhz[: max(1, seg[1] // 2)].mean(0)
    print(f"{'t0':>6} {'t1':>6} cue heat | RO ppm vs start (" + " ".join(RO_NAMES) + ") | " +
          " ".join(f"{name:>5}" for name in PIN_NAMES))
    for s, e in zip(seg[:-1], seg[1:]):
        ppm = (mhz[s:e].mean(0) / base - 1) * 1e6
        means = np.ma.masked_invalid(fm[s:e]).mean(axis=0)
        print(f"{d['t'][s]:6.1f} {d['t'][e - 1]:6.1f}  {d['cue'][s]}   {heat[s]:x}  | "
              + " ".join(f"{v:+7.0f}" for v in ppm) + " | " +
              " ".join("    -" if np.ma.is_masked(v) else f"{v:5.2f}" for v in means))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port")
    sub = ap.add_subparsers(dest="c", required=True)
    p = sub.add_parser("live"); p.add_argument("--secs", type=float, default=0); p.add_argument("--every", type=float, default=1.0)
    p = sub.add_parser("cmd"); p.add_argument("name", choices=CMDS); p.add_argument("val", type=int)
    p = sub.add_parser("rec"); p.add_argument("out"); p.add_argument("--secs", type=float, default=60)
    p.add_argument("--cue", default=""); p.add_argument("--heat", default=""); p.add_argument("--window", type=int, default=0)
    p = sub.add_parser("show"); p.add_argument("file")
    p = sub.add_parser("touch"); p.add_argument("--secs", type=float, default=0); p.add_argument("--dt", type=float, default=0.2)
    p.add_argument("--on", type=float, default=6.0); p.add_argument("--off", type=float, default=3.0)
    p.add_argument("--pin", type=int, default=1, help="index into pull-down pins [P10L,P66B,P82R,P121T]; default P66B")
    p.add_argument("--out", default="")
    p = sub.add_parser("replay"); p.add_argument("file"); p.add_argument("--dt", type=float, default=0.25)
    p = sub.add_parser("watch"); p.add_argument("--secs", type=float, default=0); p.add_argument("--out", default="")
    p.add_argument("--events", action="store_true", help="print only initial state and touch transitions")
    a = ap.parse_args()
    {"live": cmd_live, "cmd": cmd_cmd, "rec": cmd_rec, "show": cmd_show, "touch": cmd_touch,
     "replay": cmd_replay, "watch": cmd_watch}[a.c](a)


if __name__ == "__main__":
    main()
