"""Simulate src/probe/touch_fast.v in ISim on a recording and compare with detmodel3.

    py tools/sim_touch.py data/taps.npz [max_windows] [--prime]

For captures starting on a running board, --prime approximates startup by
repeating the first 40 hands-off windows nine times before playback.

Runs in %LOCALAPPDATA%/touch-build/sim (ISE can't use the UNC project dir).
"""
import os
import shutil
import subprocess
import sys

import numpy as np

sys.path.insert(0, os.path.dirname(__file__))
import detmodel3 as m  # noqa: E402

PROJ = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SETTINGS = os.getenv("ISE_SETTINGS", r"C:\Xilinx\14.7\ISE_DS\settings64.bat")
BD = os.path.join(os.environ["LOCALAPPDATA"], "touch-build", "sim")


def main():
    if not os.path.isfile(SETTINGS):
        sys.exit('Set ISE_SETTINGS to the full path of settings64.bat')
    path = sys.argv[1]
    args = [v for v in sys.argv[2:] if v != "--prime"]
    nmax = int(args[0]) if args else 3000
    d = np.load(path)
    P = d["pins"].astype(np.int64)[:nmax]
    R = d["ro"].astype(np.int64)[:nmax]
    start = 0
    if "--prime" in sys.argv:
        if len(P) < 40:
            sys.exit("Priming needs 40 idle windows")
        start = 360
        P = np.concatenate([P[:40]] * 9 + [P])
        R = np.concatenate([R[:40]] * 9 + [R])
    if os.path.isdir(BD):
        shutil.rmtree(BD)
    os.makedirs(BD)
    with open(os.path.join(BD, "win.hex"), "w") as f:
        for k in range(len(P)):
            v = 0
            for i, pin in enumerate(m.PD):
                v |= int(P[k, pin, 0]) << (24 * i)
                v |= int(P[k, pin, 1]) << (96 + 16 * i)
            for r in range(5):
                v |= int(R[k, r]) << (160 + 24 * r)
            f.write(f"{v:070x}\n")
    for src in ("src/common/divu.v", "src/probe/touch_fast.v", "sim/tb_touch_fast.v"):
        shutil.copy(os.path.join(PROJ, src), BD)
    with open(os.path.join(BD, "tb.prj"), "w") as f:
        f.write("verilog work divu.v\nverilog work touch_fast.v\nverilog work tb_touch_fast.v\n")
    with open(os.path.join(BD, "run.tcl"), "w") as f:
        f.write("run all\nquit\n")
    cmd = (f'call "{SETTINGS}" >nul 2>nul && fuse -incremental -prj tb.prj -top work.tb_touch_fast -o tb.exe > fuse.log 2>&1 '
           f'&& "{os.path.join(BD, "tb.exe")}" -tclbatch run.tcl > sim.log 2>&1')
    r = subprocess.run(cmd, shell=True, cwd=BD)
    if r.returncode != 0 or not os.path.exists(os.path.join(BD, "out.txt")):
        for lg in ("fuse.log", "sim.log"):
            p = os.path.join(BD, lg)
            if os.path.exists(p):
                print(open(p).read()[-3000:])
        sys.exit("simulation failed")
    hw = [tuple(int(v) for v in ln.split()) for ln in open(os.path.join(BD, "out.txt")) if ln.strip()]
    if not hw or len(hw) != len(P):
        sys.exit(f"Expected {len(P)} outputs, got {len(hw)}")
    fm = m.Det3()
    mism = 0
    for k, h in enumerate(hw):
        o = fm.window([int(v) for v in P[k, m.PD, 0]], [int(v) for v in P[k, m.PD, 1]], int(R[k].sum()), 0)
        if k < m.W:
            continue                              # model returns placeholders while filling
        ref = (o["touched"], o["poke"], o["noise"], o["side"], o["x"][1])
        if ref != h:
            mism += 1
            if mism <= 10:
                print(f"window {k}: verilog {h}  model {ref}")
    print(f"{len(hw)} windows simulated, {mism} mismatches, verilog touches: "
          f"{sum(1 for a, b in zip(hw[start:], hw[start+1:]) if b[0] and not a[0])}")
    if mism:
        sys.exit(1)


if __name__ == "__main__":
    main()
