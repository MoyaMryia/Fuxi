#!/usr/bin/env python3
"""Can this board ever see a queue?  Measure the ingress, not the model.

  1. launch throughput with a response wait (what the host normally does)
  2. launch throughput pipelined (send many, then read the answers)
  3. what happens to a launch that arrives while the array is busy

The array serves one launch in 1-4 us; the only ingress is a 921600-baud link.
This script measures both sides so the utilizations are numbers, not claims.

  python3 host/arrivals.py
"""
import argparse, os, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from fpga_link import Link

CLK = 50e6


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", default="/dev/ttyUSB0")
    ap.add_argument("--baud", type=int, default=921600)
    ap.add_argument("--n", type=int, default=200)
    a = ap.parse_args()
    lk = Link(a.port, a.baud)
    lk.ping()

    # 1) with a response wait
    t0 = time.time()
    cyc = 0
    for _ in range(a.n):
        cyc += lk.run(1, 16, 160, 16, 8, 0, 0)
    wall = time.time() - t0
    rate1 = a.n / wall
    svc = cyc / a.n / CLK * 1e6            # us
    print("1) launch + wait for the answer")
    print(f"   {a.n} launches in {wall:.2f} s -> {rate1:6.1f} launches/s")
    print(f"   service time {svc:6.2f} us  -> array utilization {svc*1e-6*rate1*100:5.2f}%")

    # 2) pipelined: send everything first, then drain the answers
    body = bytes([1, 16, 160 & 0xFF, (160 >> 8) & 0xFF, 16, 8, 0, 0])
    t0 = time.time()
    for _ in range(a.n):
        lk._send(0x20, body)
    send_wall = time.time() - t0
    got, cyc2 = 0, 0
    try:
        for _ in range(a.n):
            c, p = lk._recv()
            got += 1
            cyc2 += int.from_bytes(p, "little")
    except (TimeoutError, ValueError) as e:
        print(f"   drain stopped after {got} answers: {e}")
    drain_wall = time.time() - t0
    print()
    print("2) pipelined: send all, then read all")
    print(f"   sending {a.n} frames took {send_wall:.2f} s ({a.n/send_wall:.1f} frames/s)")
    print(f"   {got} answers in {drain_wall:.2f} s -> offered load {got/drain_wall:6.1f} launches/s")
    if got:
        print(f"   array utilization at that rate: {svc*1e-6*(got/drain_wall)*100:5.2f}%")

    # 3) an arrival while the array is busy
    print()
    print("3) launch while busy: does the second launch survive?")
    for i, (n0, k0) in enumerate(((255, 1000), (4, 40))):
        lk._send(0x20, bytes([1, n0, k0 & 0xFF, (k0 >> 8) & 0xFF, 16, 8, 0, 0]))
    out = []
    for _ in range(2):
        try:
            c, p = lk._recv()
            out.append((hex(c), int.from_bytes(p, "little")))
        except (TimeoutError, ValueError) as e:
            out.append(("timeout", type(e).__name__))
    for i, o in enumerate(out):
        print(f"   answer {i}: {o}")
    print("   expected without a queue: answer 0 = 22 + 16*1000 = 16022;")
    print("   if answer 0 is smaller and answer 1 never arrives, the second launch")
    print("   overwrote the running launch's n/k and produced no answer of its own.")
    lk.close()


if __name__ == "__main__":
    main()
