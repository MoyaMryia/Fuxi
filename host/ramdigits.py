#!/usr/bin/env python3
"""The 8x8 digit model, computed from on-chip RAM alone.

Weights and activations are written into the 32 KB on-chip RAM once; every tile
is then refilled by an on-chip DMA (no link frames), the results are copied back
into the same RAM by a reverse DMA, and the whole thing is read back in bulk.

  python3 host/ramdigits.py --samples 64
"""
import argparse, os, sys, time
import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from fpga_link import Link
from digits_board import train, enc_rows, enc_cols
from ramgemm import words8

KD, NROW = 32, 32
BASE = 512          # where the packed tiles live in the on-chip RAM
RBASE = 4000        # where the results are dumped


def pack_layer(A, W, lk, base):
    """A: (NROW, kd) bytes, W: (kd, m) bytes -> tile descriptors in lram."""
    kd, m = W.shape
    plan = []
    for kt in range(0, kd, KD):
        kc = min(KD, kd - kt)
        for cg in range(0, m, 8):
            mc = min(8, m - cg)
            wb = bytearray()
            for k in range(KD):
                for c in range(8):
                    wb.append(int(W[kt + k, cg + c]) if (kt + k < kd and cg + c < m) else 0)
            ab = bytearray()
            for r in range(NROW):
                for k in range(KD):
                    ab.append(int(A[r, kt + k]) if (kt + k < kd) else 0)
            addr = base + len(plan) * 320
            for i, w in enumerate(words8(wb)):
                lk.lwr(addr + i, w)
            for i, w in enumerate(words8(ab)):
                lk.lwr(addr + 64 + i, w)
            plan.append((addr, kt, cg, mc))
    return plan


def run_layer(lk, plan, m, kd, A=None, W=None):
    """Engine gives sum((a+128)(w+128)); subtract the offset terms here."""
    C = np.zeros((NROW, m), dtype=np.int64)
    cyc = 0
    for idx, (addr, kt, cg, mc) in enumerate(plan):
        lk.xdma(0, addr, 32)          # weights -> wmem
        lk.xdma(1, addr + 64, 128)    # activations -> amem
        cyc += lk.gemm(NROW, 32, 8)
        lk.rvma(RBASE + idx * 256, 256)  # 32 rows x 8 cols = 256 words
    # bulk read the results back
    n = len(plan) * 256
    got = []
    for a in range(0, n, 12):
        got += lk.lrdw(RBASE + a, min(12, n - a))
    for idx, (_, kt, cg, mc) in enumerate(plan):
        blk = np.array(got[idx*256:(idx+1)*256], dtype=np.int64).reshape(NROW, 8)
        C[:, cg:cg + mc] += blk[:, :mc]
    if A is not None:
        ra = A.astype(np.int64).sum(1)                    # per row over kd
        cw = W.astype(np.int64).sum(0)                    # per column over kd
        C = C - 128 * ra[:, None] - 128 * cw[None, :] + 16384 * kd
    return C, cyc


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--samples", type=int, default=64)
    ap.add_argument("--port", default="/dev/ttyUSB0")
    ap.add_argument("--baud", type=int, default=921600)
    a = ap.parse_args()
    P, X, y, te = train()

    W1, s1 = enc_cols(P["W1"])
    Wh, sh = enc_cols(P["H"])
    W2, s2 = enc_cols(P["W2"])
    lk = Link(a.port, a.baud)
    lk.ping()

    # one batch of NROW samples, everything on chip
    idx = te[:NROW]
    x = X[idx]
    qx, sx = enc_rows(x)
    t0 = time.time()
    cyc = 0
    plan1 = pack_layer(qx, W1, lk, BASE)
    C1, c1 = run_layer(lk, plan1, 32, 64, qx, W1);  cyc += c1
    h = np.maximum(C1 * sx[:, None] * s1[None, :] + P["b1"], 0)
    qh, shh = enc_rows(h)
    plan2 = pack_layer(qh, Wh, lk, BASE)
    Ch, c2 = run_layer(lk, plan2, 10, 32, qh, Wh);  cyc += c2
    plan3 = pack_layer(qh, W2, lk, BASE)
    C2, c3 = run_layer(lk, plan3, 10, 32, qh, W2);  cyc += c3
    wall = time.time() - t0

    p1 = (Ch * shh[:, None] * sh[None, :] + P["bh"]).argmax(1)
    p2 = (C2 * shh[:, None] * s2[None, :] + P["b2"]).argmax(1)
    with np.errstate(all="ignore"):
        hf = np.maximum(x @ P["W1"] + P["b1"], 0)
    f1 = (hf @ P["H"] + P["bh"]).argmax(1)
    f2 = (hf @ P["W2"] + P["b2"]).argmax(1)
    print(f"batch of {NROW} digits, all data from on-chip RAM")
    print(f"  board acc: exit-head {(p1==y[idx]).mean()*100:.1f}%  full {(p2==y[idx]).mean()*100:.1f}%")
    print(f"  float ref: exit-head {(f1==y[idx]).mean()*100:.1f}%  full {(f2==y[idx]).mean()*100:.1f}%")
    print(f"  agree with float: {(p2==f2).mean()*100:.1f}%")
    print(f"  engine cycles {cyc} = {cyc/50e6*1e3:.3f} ms ; wall {wall:.2f} s")
    lk.close()


if __name__ == "__main__":
    main()
