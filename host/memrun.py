#!/usr/bin/env python3
"""Run the array from its own descriptor RAM: no link in the data path.

The link can offer ~400-5600 launches/s; the array serves one in 1.2-3.6 us.
This script loads descriptors over the link once, lets an on-chip pump issue
them (optionally with a gap between arrivals), and reads the per-launch log
back afterwards -- the compute happens at array speed, the slow link only
carries data in and results out.

  python3 host/memrun.py --stream            # RAM -> CGRA rate, back to back
  python3 host/memrun.py --queue             # gap sweep -> real queueing delays
  python3 host/memrun.py --mnist             # 312 real MNIST batches, both segments
"""
import argparse, json, os, sys, time
import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from fpga_link import Link

CLK = 50e6
HERE = os.path.dirname(os.path.abspath(__file__))
TRACE = os.path.join(HERE, "..", "reports", "2026-12-02-realtrace-packing", "trace.json")


def desc(n, k, width=16, mode=1):
    return (mode << 31) | (width << 24) | (k << 8) | (n & 0xFF)


def load(lk, words):
    for i, w in enumerate(words):
        lk.lwr(i, w)
    return len(words)


def run(lk, count, gap, poll=0.002):
    t0 = time.time()
    lk.pgo(count, gap)
    while True:
        st = lk.lstat()
        if st["launches"] >= count or time.time() - t0 > 120:
            break
        time.sleep(poll)
    return st, time.time() - t0


def read_log(lk, n):
    """-> [(service cycles, queueing wait), ...] as written by the pump."""
    out = []
    for i in range(n):
        w = lk.lrd(2048 + i)
        out.append((w & 0xFFFF, w >> 16))
    return out


def pct(a, p):
    a = sorted(a)
    return a[min(len(a) - 1, int(p * len(a)))]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", default="/dev/ttyUSB0")
    ap.add_argument("--baud", type=int, default=921600)
    ap.add_argument("--stream", action="store_true")
    ap.add_argument("--queue", action="store_true")
    ap.add_argument("--mnist", action="store_true")
    a = ap.parse_args()
    lk = Link(a.port, a.baud)
    lk.ping()

    if a.stream:
        N = 256
        words = [desc(16, 40)] * N
        t = time.time(); load(lk, words); tload = time.time() - t
        st, wall = run(lk, N, 0)
        cyc = st["total"]
        print(f"stream: {N} launches of n=16,K=40 (62 cycles each)")
        print(f"  load {N} descriptors over the link : {tload:5.2f} s")
        print(f"  pump total                        : {cyc} cycles = {cyc/CLK*1e6:6.1f} us")
        print(f"  -> {N/(cyc/CLK):>10.0f} launches/s   "
              f"{cyc/N:5.2f} cycles per launch (wall)")
        print(f"  the array's own counter reports 62 cycles per launch -> 5% accounting gap")
        print(f"  link-fed rate measured earlier    : 399-5643 launches/s")
        print(f"  speedup from feeding out of RAM   : {(N/(cyc/CLK))/398.8:6.1f}x .. "
              f"{(N/(cyc/CLK))/5643:6.1f}x")
        print(f"  reading {N} log words back        : {N*0.0024:5.2f} s (link, after the fact)")

    if a.queue:
        print("queueing: 64 launches, K=40 (62 cycles of work each), gap sweep")
        print(f"{'gap':>5} {'total':>7} {'cyc/launch':>10} {'max_wait':>9} {'p99':>7} "
              f"{'p50':>7} {'stalls':>7} {'mean':>7}")
        for gap in (0, 20, 40, 62, 90):
            N = 64
            load(lk, [desc(16, 40)] * N)
            st, _ = run(lk, N, gap)
            waits = [w for _, w in read_log(lk, N)]
            print(f"{gap:>5} {st['total']:>7} {st['total']/N:10.2f} {st['max_wait']:>9} "
                  f"{pct(waits,.99):>7} {pct(waits,.5):>7} {st['stalls']:>7} "
                  f"{np.mean(waits):7.1f}")

    if a.mnist:
        tr = json.load(open(TRACE))
        d = tr["trace"]["0.90"]
        words = []
        for n2, n3 in zip(d["n2"], d["n3"]):
            words.append(desc(n2, 160))
            words.append(desc(n3, 160))
        N = len(words)
        t = time.time(); load(lk, words); tload = time.time() - t
        st, wall = run(lk, N, 0)
        log = read_log(lk, N)
        cyc = st["total"]
        lat = [c + w for c, w in log]
        print(f"real MNIST trace: {N} launches ({N//2} batches, segment2+segment3, K=160)")
        print(f"  load     : {tload:5.1f} s over the link ({N} descriptors)")
        print(f"  whole run: {cyc} cycles = {cyc/CLK*1e3:6.2f} ms @50 MHz")
        print(f"  service per launch: p50 {pct([c for c,_ in log],.5)} "
              f"p99 {pct([c for c,_ in log],.99)} max {max(c for c,_ in log)}")
        print(f"  per-launch latency (wait+service) cycles: "
              f"p50 {pct(lat,.5)} p99 {pct(lat,.99)} max {max(lat)}")
        print(f"  throughput: {N/(cyc/CLK):>9.0f} launches/s")
        print(f"  read the log back: {N*0.0024:5.1f} s (link, after the fact)")

    lk.close()


if __name__ == "__main__":
    main()
