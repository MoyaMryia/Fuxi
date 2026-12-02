#!/usr/bin/env python3
"""Run a 64x32 tile entirely from on-chip RAM (no link in the loop).

Weights and activations are packed into the 32 KB on-chip RAM once; each k-tile
and column group is then copied into the engine's own memories by an on-chip DMA
(XDMA), computed, and compared bit-exactly against numpy.

  python3 host/ramgemm.py
"""
import argparse, os, sys, time
import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from fpga_link import Link

KD, NROW = 32, 32
CLK = 50e6


def pack(seed=0):
    rng = np.random.RandomState(seed)
    W = rng.randint(0, 256, (64, 32))     # kd=64, 32 output columns
    A = rng.randint(0, 256, (NROW, 64))   # 32 rows
    return A, W


def words8(bs):
    """8 bytes -> one 32-bit lram word pair, little endian."""
    out = []
    for i in range(0, len(bs), 4):
        out.append(int.from_bytes(bytes(bs[i:i+4]).ljust(4, b"\0"), "little"))
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", default="/dev/ttyUSB0")
    ap.add_argument("--baud", type=int, default=921600)
    a = ap.parse_args()
    A, W = pack()
    lk = Link(a.port, a.baud)
    lk.ping()

    # ---- memory plan: one region per tile (2 k-tiles x 4 column groups) ----
    # each tile: 64 words of weights (32 x 8 bytes) + 256 words of activations
    # (1024 bytes), so 320 words per tile, 8 tiles -> 2560 words
    t0 = time.time()
    base = 512
    plan = []
    for kt in range(2):                       # k tiles of 32
        for cg in range(4):                   # column groups of 8
            wb = bytearray()
            for k in range(KD):
                for c in range(8):
                    col = cg * 8 + c
                    wb.append(int(W[kt * KD + k, col]) if col < 32 else 0)
            ab = bytearray()
            for r in range(NROW):
                for k in range(KD):
                    ab.append(int(A[r, kt * KD + k]))
            addr = base + len(plan) * 320
            for i, w in enumerate(words8(wb)):
                lk.lwr(addr + i, w)
            for i, w in enumerate(words8(ab)):
                lk.lwr(addr + 64 + i, w)
            plan.append((addr, kt, cg))
    tload = time.time() - t0

    # ---- compute, all data coming from the on-chip RAM ----
    C = np.zeros((NROW, 32), dtype=np.int64)
    cyc = 0
    t0 = time.time()
    for addr, kt, cg in plan:
        lk.xdma(0, addr, 32)            # weights -> wmem (32 x 8 bytes)
        lk.xdma(1, addr + 64, 128)      # activations -> amem (1024 bytes)
        cyc += lk.gemm(NROW, 32, 8)
        for r in range(NROW):
            lo = lk.res(r, 0)
            hi = lk.res(r, 1)
            row = lo + hi
            lo_k = kt * KD
            C[r, cg*8:cg*8+8] += row[:8]
    tcomp = time.time() - t0

    ref = (A.astype(np.int64) @ W.astype(np.int64)) % (1 << 32)
    ok = np.array_equal(C[:, :32], ref[:, :32])
    print(f"64x32 tile from on-chip RAM: {'MATCH' if ok else 'MISMATCH'} "
          f"({C.shape[0]}x32 outputs)")
    print(f"  load {len(plan)*320} words into RAM : {tload:.2f} s (link, once)")
    print(f"  engine {cyc} cycles = {cyc/CLK*1e3:.2f} ms ; wall {tcomp:.2f} s")
    print(f"  per tile: 2 XDMA + 1 GEMM + {NROW} result reads")
    lk.close()


if __name__ == "__main__":
    main()
