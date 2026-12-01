#!/usr/bin/env python3
"""Rewrite CFG_BITCLKS in link_pkg.vh for a given baud rate (50 MHz clock)."""
import re, sys

baud = int(sys.argv[1]) if len(sys.argv) > 1 else 115200
div = round(50e6 / baud)
p = "link_pkg.vh"
s = open(p).read()
s = re.sub(r"localparam integer CFG_BITCLKS\s*=\s*\d+;",
           f"localparam integer CFG_BITCLKS = {div};", s)
open(p, "w").write(s)
print(f"CFG_BITCLKS = {div} for {baud} baud "
      f"(error {abs(50e6 / div - baud) / baud * 100:.3f}%) -- now: make bit && make prog")
