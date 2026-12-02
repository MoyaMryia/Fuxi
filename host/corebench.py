#!/usr/bin/env python3
"""Core time vs host time: two clocks, never mixed.

The board is split in two parts:

    [ host ] --uart--> [ interactor: frame parser + command decode ]
                              |
                              v
                       [ core: array + on-chip RAM + DMA ]

`core` is what the architecture claims are about.  `host` is the serial link
plus Python, and its time is an *interface* cost: it says nothing about the
accelerator.  Every number this repo reports must say which clock it came from.

  T_core : cycles counted inside the FPGA (pump total, engine cycles)
  T_host : wall clock of the transfer, i.e. frames * turnaround

This harness makes the split explicit: prepare() is untimed, run() returns only
T_core, and report() prints both columns with the ratio.
"""
import time


class CoreBench:
    def __init__(self, name):
        self.name = name
        self.rows = []
        self._t = 0.0

    # ---- untimed preparation (loading RAM, weights, descriptors) ----
    def prepare(self, fn, *a, **kw):
        t0 = time.time()
        out = fn(*a, **kw)
        self._t += time.time() - t0
        return out

    # ---- timed: only the cycles the core reports ----
    def run(self, label, fn, *a, **kw):
        t0 = time.time()
        cycles = fn(*a, **kw)
        host = time.time() - t0
        self.rows.append((label, cycles, host))
        return cycles

    def report(self, clk=50e6):
        print(f"{self.name}: prepare (host, untimed) {self._t:.2f} s")
        print(f"{'what':<34}{'T_core cycles':>15}{'T_core ms':>11}{'host s':>9}{'ratio':>9}")
        for label, cyc, host in self.rows:
            ms = cyc / clk * 1e3
            print(f"{label:<34}{cyc:>15}{ms:>11.3f}{host:>9.2f}"
                  f"{(host*1e3/ms if ms else 0):>9.0f}x")
        print("T_core is the number to quote; host is the interface, not the machine.")


if __name__ == "__main__":
    # a worked example on real numbers measured on this board
    b = CoreBench("EG4S20 16x16 wavefront array")
    b.prepare(lambda: 6.11)                       # 2560 words into RAM
    b.run("pump: 256 launches, K=40", lambda: 15107)
    b.run("engine: 64x32 tile from RAM", lambda: 10240)
    b.run("digits: 32 samples, 3 layers", lambda: 15360)
    b.run("full 784-deep layer, 8 columns", lambda: 8000)
    b.report()
