#!/usr/bin/env python3
"""Interaction as pure memory access: write RAM, kick, read RAM.

Nothing about the run travels over the link during the run.  The host only
- writes descriptors (+ data) into the on-chip RAM  (0x3C)
- pulses "go"                                       (0x3D)
- polls a status word that lives in the same RAM    (0x3F, or LRD 0x3E)
- bulk-reads the log                                (0x42 LRDW)

  python3 host/memonly.py
"""
import argparse, os, sys, time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from fpga_link import Link


def desc(n, k, width=16, mode=1):
    return (mode << 31) | (width << 24) | (k << 8) | (n & 0xFF)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", default="/dev/ttyUSB0")
    ap.add_argument("--baud", type=int, default=921600)
    ap.add_argument("--n", type=int, default=64)
    a = ap.parse_args()
    lk = Link(a.port, a.baud)
    lk.ping()

    N = a.n
    t0 = time.time()
    for i in range(N):
        lk.lwr(i, desc(16, 40))
    tload = time.time() - t0

    c0 = lk.cstat()
    t0 = time.time()
    lk.pgo(N, 0)                      # one word out; the core runs on its own
    while lk.lstat()["launches"] < N:
        time.sleep(0.002)
    trun = time.time() - t0
    c1 = lk.cstat()

    log = lk.lrdw(2048, min(N, 40))
    d = {k: c1[k] - c0[k] for k in c1}
    print(f"{N} launches, gap 0 (back to back)")
    print(f"  interact: {N} words in ({tload:.2f} s), 1 kick, {len(log)} words out "
          f"({len(log)*0.0024:.2f} s)")
    print(f"  core    : {d['core_cycles']} cycles = {d['core_cycles']/50e6*1e3:6.3f} ms, "
          f"{d['core_cycles']/N:5.2f} cycles/launch")
    print(f"  memory  : in {d['bytes_in']} B, out {d['bytes_out']} B")
    print(f"  log[0..3] (svc,wait): {[(v & 0xFFFF, v >> 16) for v in log[:4]]}")
    print(f"  run wall (host polling): {trun:.2f} s -- this is the interactor, not the core")
    lk.close()


if __name__ == "__main__":
    main()
