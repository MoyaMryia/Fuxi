#!/usr/bin/env python3
"""Two real questions, one board, real MNIST exit counts.

1) concurrent p99  : two batches sit on the array at the same time (RUN2, 8+8
   lanes).  Compare against the same work as two separate launches.
2) real-trace packing: one batch's segment-2 rows and segment-3 rows packed
   into a single launch, against two separate launches.

Every number comes from a launch that really executes on the board.  The
survivor counts are the real early-exit decisions of the trained model on the
real MNIST test set -- not a synthetic histogram.

  python3 host/cop99.py --trace     regenerate the trace (needs torch)
  python3 host/cop99.py             measure both experiments
"""
import argparse, json, os, sys
import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from fpga_link import Link

HERE = os.path.dirname(os.path.abspath(__file__))
TRACE = os.path.join(HERE, "..", "reports", "2026-12-02-realtrace-packing", "trace.json")
B = 32


def build_trace():
    import torch, torchvision.datasets as tv
    from mnist_ee import Net, CACHE
    net = Net()
    net.load_state_dict(torch.load(CACHE))
    net.eval()
    te = tv.MNIST("/tmp/mnist", train=False, download=True)
    X = (te.data.float().view(-1, 784) / 255.0 - 0.1307) / 0.3081
    with torch.no_grad():
        o1, o2, _ = net(X)
    c1 = torch.softmax(o1, 1).max(1).values.numpy()
    c2 = torch.softmax(o2, 1).max(1).values.numpy()
    out = {"batches": len(X) // B, "B": B, "trace": {}}
    for t1, t2 in ((0.90, 0.90), (0.70, 0.70), (0.60, 0.60)):
        n2, n3 = [], []
        for i in range(len(X) // B):
            s = slice(i * B, (i + 1) * B)
            keep2 = c1[s] < t1
            keep3 = keep2 & (c2[s] < t2)
            n2.append(int(keep2.sum()))
            n3.append(int(keep3.sum()))
        out["trace"][f"{t1:.2f}"] = {"n2": n2, "n3": n3}
    os.makedirs(os.path.dirname(TRACE), exist_ok=True)
    with open(TRACE, "w") as f:
        json.dump(out, f)
    print("trace ->", TRACE)


def measure_k(lk, kd, n=8):
    """Engine cycles per row for a layer of depth kd, built the way it must be:
    ceil(kd/32) tiles of KD=32.  Returns K (cycles per row)."""
    tiles = (kd + 31) // 32
    cyc = 0
    for t in range(tiles):
        for k in range(32):
            lk.wload(k, [ (t * 7 + k) & 0xFF ] * 8)
        for r in range(32):
            for wd in range(4):
                lk.aload(r * 4 + wd, [ (r * 3 + wd) & 0xFF ] * 8)
        cyc += lk.gemm(n, 32, 8)
    return cyc / n, tiles


def pct(a, p):
    a = sorted(a)
    return a[min(len(a) - 1, int(p * len(a)))]


def measure(lk, n_a, n_b, k_a, k_b, wa=8):
    """separate: two launches with the full 16 lanes; packed: both streams at once."""
    sep = lk.run(1, n_a, k_a, 16, 8, 0, 0) + lk.run(1, n_b, k_b, 16, 8, 0, 0)
    con = lk.run2(n_a, n_b, k_a, wa, 8, 0, k_b)
    return sep, con


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--trace", action="store_true")
    ap.add_argument("--port", default="/dev/ttyUSB0")
    ap.add_argument("--baud", type=int, default=921600)
    a = ap.parse_args()
    if a.trace or not os.path.exists(TRACE):
        build_trace()
        if a.trace:
            return
    tr = json.load(open(TRACE))
    lk = Link(a.port, a.baud)
    lk.ping()

    # ---------------- 0) the K of a real MNIST layer ----------------
    print("=" * 70)
    print("0) K per row, measured on the engine (KD=32 tiles, n=8)")
    k_real = {}
    for kd in (128, 784):
        K, tiles = measure_k(lk, kd)
        k_real[kd] = K
        print(f"   kd={kd:>3} -> {tiles:>2} tiles -> K = {K:6.1f} cycles/row")
    print()

    # ---------------- 1) two batches co-resident ----------------
    print("=" * 70)
    print("1) two batches arrive together: 8+8 lanes vs two full-width launches")
    print(f"{'thr':>5} {'K':>4} {'pairs':>6} {'mean':>7} {'p50':>7} {'p99':>7} {'min':>7} {'zero':>6}")
    exp1 = {}
    for thr, d in tr["trace"].items():
        n2 = d["n2"]
        for K in (16, 40, 72, int(k_real[128])):
            gains, zeros = [], 0
            for i in range(len(n2) - 1):
                sep, con = measure(lk, n2[i], n2[i + 1], K, K)
                g = 1 - con / sep
                gains.append(g)
                zeros += (g <= 0)
            print(f"{thr:>5} {K:>4} {len(gains):>6} {np.mean(gains)*100:6.1f}% "
                  f"{pct(gains,.5)*100:6.1f}% {pct(gains,.99)*100:6.1f}% "
                  f"{min(gains)*100:6.1f}% {zeros/len(gains)*100:5.1f}%")
            exp1[f"{thr}_K{K}"] = {"mean": float(np.mean(gains)),
                                   "p50": pct(gains, .5), "p99": pct(gains, .99),
                                   "min": min(gains), "zero_frac": zeros / len(gains)}

    # ---------------- 2) real-trace packing ----------------
    print("=" * 70)
    print("2) same batch, segment 2 + segment 3: packed into one launch vs two")
    print(f"{'thr':>5} {'K2':>4} {'K3':>4} {'batches':>8} {'mean':>7} {'p50':>7} "
          f"{'p99':>7} {'win':>6} {'lose':>6}")
    exp2 = {}
    for thr, d in tr["trace"].items():
        n2, n3 = d["n2"], d["n3"]
        for K2, K3 in ((40, 40), (40, 72), (72, 40),
                       (int(k_real[128]), int(k_real[128])),
                       (int(k_real[128]), int(k_real[784]))):
            gains = []
            for a2, a3 in zip(n2, n3):
                sep, con = measure(lk, a2, a3, K2, K3)
                gains.append(1 - con / sep)
            win = sum(1 for g in gains if g > 0)
            lose = sum(1 for g in gains if g < 0)
            print(f"{thr:>5} {K2:>4} {K3:>4} {len(gains):>8} {np.mean(gains)*100:6.1f}% "
                  f"{pct(gains,.5)*100:6.1f}% {pct(gains,.99)*100:6.1f}% "
                  f"{win/len(gains)*100:5.1f}% {lose/len(gains)*100:5.1f}%")
            exp2[f"{thr}_K{K2}_{K3}"] = {"mean": float(np.mean(gains)),
                                         "p50": pct(gains, .5), "p99": pct(gains, .99),
                                         "win": win / len(gains), "lose": lose / len(gains)}
    lk.close()
    with open(os.path.join(HERE, "..", "reports", "2026-12-02-concurrent-p99",
                           "measurements.json"), "w") as f:
        json.dump({"K_measured": {str(k): v for k, v in k_real.items()},
                   "exp1_two_batches": exp1, "exp2_packing": exp2}, f, indent=1)
    print("=" * 70)
    print("done")


if __name__ == "__main__":
    main()
