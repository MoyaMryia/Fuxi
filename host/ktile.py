#!/usr/bin/env python3
"""Can a 784-input layer live on the array? Measure the tiled reality first.

  1. engine cycles vs reduction depth kd (single call, kd <= KD=32)
  2. one 784-deep output group done the way it has to be done today: 25 k-tiles
  3. the weight footprint of each option, against what the board actually has

  python3 host/ktile.py
"""
import argparse, os, sys, time
import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from fpga_link import Link

KD, NROW = 32, 32          # gemm_eng: 32 rows, kd <= 32, 8 output columns


def load(lk, n, kd):
    """Push a full tile of weights and activations (host -> board)."""
    w = np.random.RandomState(kd).randint(0, 255, (KD, 8))
    for k in range(KD):
        lk.wload(k, [int(v) for v in w[k]])
    a = np.random.RandomState(n).randint(0, 255, (NROW, KD))
    for r in range(NROW):
        for wd in range(KD // 8):
            lk.aload(r * (KD // 8) + wd, [int(v) for v in a[r, wd * 8:(wd + 1) * 8]])
    return KD + NROW * (KD // 8)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", default="/dev/ttyUSB0")
    ap.add_argument("--baud", type=int, default=921600)
    a = ap.parse_args()
    lk = Link(a.port, a.baud)
    lk.ping()

    print("1) engine cycles vs reduction depth (n=8, 8 output columns)")
    print(f"{'kd':>4} {'cycl':>6} {'cycl/kd':>8} {'cycl/n':>7}")
    for kd in (8, 16, 32):
        frames = load(lk, 8, kd)
        cyc = lk.gemm(8, kd, 8)
        print(f"{kd:>4} {cyc:>6} {cyc/kd:>8.2f} {cyc/8:>7.2f}")

    print()
    print("2) one 784-deep layer, one 8-column output group, 25 k-tiles of 32")
    for n in (8, 32):
        t0 = time.time()
        frames, cyc = 0, 0
        for t in range(25):
            frames += load(lk, n, 32)
            cyc += lk.gemm(n, 32, 8)
            for r in range(n):
                lk.res(r, 0)
                lk.res(r, 1)
                frames += 2
        wall = time.time() - t0
        print(f"n={n:>2}: engine {cyc:>6} cycles ({cyc/50e6*1e3:6.3f} ms @50 MHz)  "
              f"frames {frames:>6}  wall {wall:5.1f} s  link/engine {wall*1e3/(cyc/50e6*1e3):8.0f}x")

    print()
    print("3) weight footprint")
    kb = 1024
    print(f"engine wmem today          : {KD*8:>6} B  (KD=32 words x 8 columns)")
    print(f"784 x 8 columns, int8      : {784*8:>6} B")
    print(f"784 x 128 columns, int8    : {784*128/kb:>6.1f} KB   <- whole 784->128 layer resident")
    print(f"784 x 128 columns, int4    : {784*128/2/kb:>6.1f} KB")
    print(f"board ERAM, 64 blocks x 9 kbit = {64*9216/8/kb:>5.1f} KB")
    lk.close()


if __name__ == "__main__":
    main()
