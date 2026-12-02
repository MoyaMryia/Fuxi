#!/usr/bin/env python3
"""Framed host link to the EG4S20 probe array (SLIP + crc8).

  python3 fpga_link.py --selftest     ping, escape round-trip, wave quantisation
  python3 fpga_link.py --tn            sweep n, print measured cycles vs ceil(n/W)*K
"""
import argparse, statistics, sys, time

try:
    import serial
except ImportError:
    sys.exit("pip install pyserial")

END, ESC, TEND, TESC = 0xC0, 0xDB, 0xDC, 0xDD
W = 16  # max MAC lanes in the FPGA array (AW)


def crc8(data, crc=0):
    for b in data:
        crc ^= b
        for _ in range(8):
            crc = ((crc << 1) ^ 0x07) & 0xFF if crc & 0x80 else (crc << 1) & 0xFF
    return crc


class Link:
    def __init__(self, port="/dev/ttyUSB0", baud=921600, timeout=1.0):
        self.ser = serial.Serial(port, baud, timeout=timeout)
        self.ser.reset_input_buffer()

    def close(self):
        self.ser.close()

    # ---- framing ----
    def _send(self, cmd, payload=b""):
        body = bytes([cmd, len(payload)]) + payload
        raw = body + bytes([crc8(body)])
        out = bytearray([END])
        for b in raw:
            if b == END:
                out += bytes([ESC, TEND])
            elif b == ESC:
                out += bytes([ESC, TESC])
            else:
                out.append(b)
        out.append(END)
        self.ser.write(bytes(out))
        self.ser.flush()

    def _recv(self):
        while True:
            b = self.ser.read(1)
            if not b:
                raise TimeoutError("no frame")
            if b[0] == END:
                continue
            break
        raw = bytearray([b[0]])
        while True:
            b = self.ser.read(1)
            if not b:
                raise TimeoutError("truncated frame")
            if b[0] == END:
                break
            if b[0] == ESC:
                e = self.ser.read(1)
                if not e:
                    raise TimeoutError("truncated escape")
                if e[0] == TEND:
                    raw.append(END)
                elif e[0] == TESC:
                    raw.append(ESC)
                else:
                    raw.append(e[0])
            else:
                raw.append(b[0])
        if len(raw) < 3:
            raise ValueError(f"short frame {raw!r}")
        body, crc = bytes(raw[:-1]), raw[-1]
        if crc8(body) != crc:
            raise ValueError(f"crc mismatch {crc:02x} != {crc8(body):02x}")
        return body[0], body[2:2 + body[1]]

    def xfer(self, cmd, payload=b""):
        self._send(cmd, payload)
        return self._recv()

    # ---- commands ----
    def ping(self):
        c, p = self.xfer(0x01)
        assert c == 0x81, hex(c)
        return p.decode(errors="replace")

    def wr(self, addr, val):
        c, p = self.xfer(0x10, bytes([addr]) + val.to_bytes(4, "little"))
        assert c == 0x90, hex(c)

    def run2(self, na, nb, k, wa, rows=8, remap=0, kb=0):
        kb = kb or k
        c, p = self.xfer(0x21, bytes([na & 0xFF, nb & 0xFF, k & 0xFF, (k >> 8) & 0xFF,
                                      wa, rows, remap, kb & 0xFF, (kb >> 8) & 0xFF]))
        assert c == 0xA1, hex(c)
        return int.from_bytes(p, "little")

    def bdelay(self, waves):
        c, p = self.xfer(0x38, bytes([waves & 0xFF, (waves >> 8) & 0xFF]))
        assert c == 0xB8, hex(c)
        return p[0] | (p[1] << 8)

    # ---- real GEMM path ----
    def wload(self, k, word8):
        c, p = self.xfer(0x30, bytes([k]) + bytes(word8))
        assert c == 0xB0, hex(c)

    def aload(self, aword, bytes8):
        c, p = self.xfer(0x31, bytes([aword]) + bytes(bytes8))
        assert c == 0xB1, hex(c)

    def gemm(self, n, kd, w=8):
        c, p = self.xfer(0x32, bytes([n, kd, w]))
        assert c == 0xA2, hex(c)
        return int.from_bytes(p, "little")

    def res(self, row, half):
        c, p = self.xfer(0x33, bytes([row, half]))
        assert c == 0x93, hex(c)
        return [int.from_bytes(p[i * 4:(i + 1) * 4], "little") for i in range(4)]

    # ---- microinstruction (context) RAM ----
    def cfgwr(self, ctx, addr, byte):
        c, p = self.xfer(0x35, bytes([ctx, addr & 0xFF, (addr >> 8) & 0x7, byte]))
        assert c == 0xB5, hex(c)

    # ---- on-chip launch RAM / pump ----
    def lwr(self, addr, word):
        c, p = self.xfer(0x3C, bytes([addr & 0xFF, (addr >> 8) & 0xF])
                         + int(word).to_bytes(4, "little"))
        assert c == 0xBC, hex(c)

    def wreg(self, pe, byte):
        c, p = self.xfer(0x34, bytes([pe & 0xFF, byte & 0xFF]))
        assert c == 0xB4, hex(c)

    def awr(self, addr, byte):
        c, p = self.xfer(0x3A, bytes([addr & 0xFF, (addr >> 8) & 0x3, byte & 0xFF]))
        assert c == 0xBA, hex(c)

    def xdma(self, kind, src, cnt):
        c, p = self.xfer(0x3B, bytes([kind & 1, src & 0xFF, (src >> 8) & 0x1F,
                                      cnt & 0xFF, (cnt >> 8) & 0x1F]))
        assert c == 0xBB, hex(c)
        return int.from_bytes(p, "little")

    def rvma(self, dst, cnt):
        c, p = self.xfer(0x39, bytes([dst & 0xFF, (dst >> 8) & 0x1F,
                                      cnt & 0xFF, (cnt >> 8) & 0x1F]))
        assert c == 0xB9, hex(c)
        return int.from_bytes(p, "little")

    def lrdw(self, addr, n):
        c, p = self.xfer(0x42, bytes([addr & 0xFF, (addr >> 8) & 0x1F, n & 0xFF]))
        assert c == 0xC2, hex(c)
        return [int.from_bytes(p[4*i:4*i+4], "little") for i in range(n)]

    def cstat(self):
        c, p = self.xfer(0x43)
        assert c == 0xC3, hex(c)
        v = [int.from_bytes(p[i*4:(i+1)*4], "little") for i in range(4)]
        return dict(core_cycles=v[0], bytes_in=v[1], bytes_out=v[2], ops=v[3])

    def pgo(self, count, gap):
        c, p = self.xfer(0x3D, bytes([count & 0xFF, (count >> 8) & 0xF,
                                      gap & 0xFF, (gap >> 8) & 0xFF]))
        assert c == 0xBD, hex(c)

    def lrd(self, addr):
        c, p = self.xfer(0x3E, bytes([addr & 0xFF, (addr >> 8) & 0xF]))
        assert c == 0xBE, hex(c)
        return int.from_bytes(p[2:6], "little")

    def lstat(self):
        c, p = self.xfer(0x3F)
        assert c == 0xBF, hex(c)
        v = [int.from_bytes(p[i*4:(i+1)*4], "little") for i in range(4)]
        return dict(launches=v[0], max_wait=v[1], total=v[2], stalls=v[3])

    def cfgload(self, bw, ctx=0):
        c, p = self.xfer(0x36, bytes([bw, ctx]))
        assert c == 0xA3, hex(c)
        return int.from_bytes(p, "little")

    def ctx(self, n):
        c, p = self.xfer(0x37, bytes([n]))
        assert c == 0xB7, hex(c)

    def rd(self, addr):
        c, p = self.xfer(0x11, bytes([addr]))
        assert c == 0x91 and p[0] == addr, (hex(c), p)
        return int.from_bytes(p[1:5], "little")

    def run(self, mode, n, k, width=16, rows=8, remap=0, refill=0):
        c, p = self.xfer(0x20, bytes([mode, n, k & 0xFF, (k >> 8) & 0xFF,
                                      width, rows, remap, refill]))
        assert c == 0xA0, hex(c)
        return int.from_bytes(p, "little")


def selftest(port, baud):
    ok = True
    lk = Link(port, baud)
    try:
        print("ping  ->", lk.ping())
        ok &= lk.ping().startswith("0003")

        lk.wr(1, 0xC0)                       # exercises the escape path
        v = lk.rd(1)
        print(f"wr/rd escape 0xC0 -> {v:#x}")
        ok &= (v == 0xC0)

        for mode, n, k, w, exp in ((1, 5, 10, 8, 14 + 10), (1, 17, 10, 8, 14 + 30),
                                   (0, 5, 10, 16, 22 + 10), (1, 8, 10, 8, 14 + 10),
                                   (1, 33, 10, 16, 22 + 30)):
            cyc = lk.run(mode, n, k, w, 8, 0)
            print(f"run mode={mode} n={n:2d} k={k:3d} w={w:2d} -> {cyc:5d} cycles (exp {exp})")
            ok &= (cyc == exp)

        acc = lk.rd(5)
        print(f"accsum -> {acc}")
        ok &= acc != 0
    finally:
        lk.close()
    print("SELFTEST", "PASS" if ok else "FAIL")
    return 0 if ok else 1


def tn(port, baud, k=100):
    lk = Link(port, baud)
    print(f"K={k} cycle/wave.  cyc = measured on the EG4S20, exp = ceil(n/w)*K")
    print(f"{'n':>3} | " + " | ".join(f"w={w}: cyc/exp" for w in (1, 2, 4, 8, 16)) + " | pad")
    print("   model = mesh_fill(w-1+7) + ceil(n/w)*K")
    bad = []
    for n in (1, 3, 5, 8, 9, 16, 17, 32, 33, 64):
        cells = []
        for w in (1, 2, 4, 8, 16):
            c = lk.run(1, n, k, w, 8, 0)
            e = (w - 1) + (8 - 1) + ((n + w - 1) // w) * k
            cells.append(f"{c:4d}/{e:4d}" + ("" if c == e else "!!"))
            if c != e:
                bad.append((n, w, c, e))
        cp = lk.run(0, n, k, 16, 8, 0)
        print(f"{n:3d} | " + " | ".join(cells) + f" | {cp:4d}")
    lk.close()
    print("T(n)", "PASS" if not bad else f"FAIL {bad}")


def phase(port, baud, k=100):
    """R (config cost) vs saved work: when does remapping actually pay?"""
    lk = Link(port, baud)
    print("config cost R = CFG_CLKS(4) * width * rows ; rows=8 here")
    print(f"{'w_from':>6} {'w_to':>5} {'R_cfg':>6} {'cyc(dirty)':>11} {'cyc(clean)':>11} {'remaps':>6} {'rclks':>6}")
    for wf, wt in ((16, 8), (16, 4), (8, 4), (8, 2), (4, 2), (2, 1)):
        lk.run(1, 40, k, wf, 8, 1)                # land on shape wf (may cost cfg)
        dirty = lk.run(1, 40, k, wt, 8, 1)        # change shape -> reload
        remaps = lk.rd(7)
        rclks = lk.rd(8)
        clean = lk.run(1, 40, k, wt, 8, 1)        # same shape -> no reload
        print(f"{wf:6d} {wt:5d} {4*wt*8:6d} {dirty:11d} {clean:11d} {remaps:6d} {rclks:6d}")

    print()
    print("amortisation: remap pays iff (extra waves saved)*K > R")
    print(f"{'n':>3} {'w=16':>6} {'w=8':>6} {'w=8+remap':>10} {'better':>10}")
    for n in (8, 16, 24, 32, 48, 64):
        c8 = lk.run(1, n, k, 16, 8, 0)
        c4 = lk.run(1, n, k, 8, 8, 0)
        c4r = lk.run(1, n, k, 8, 8, 1)
        print(f"{n:3d} {c8:6d} {c4:6d} {c4r:10d} {'w8+remap' if c4r < c8 else 'w16':>10}")
    lk.close()


def gemm_matrix(port, baud):
    """Same A/W, different mapping widths: results must be identical, cycles must follow the model."""
    import numpy as np
    lk = Link(port, baud)
    KDST = 32
    print(f"{'n':>3} {'kd':>3} {'w':>2} {'cyc':>6} {'model':>6} {'match':>6} {'passes':>6}")
    bad = 0
    for n, kd in ((8, 16), (16, 16), (16, 32), (32, 32)):
        rng = np.random.default_rng(n * 100 + kd)
        A = rng.integers(0, 256, size=(n, kd), dtype=np.int64)
        W = rng.integers(0, 256, size=(kd, 8), dtype=np.int64)
        C = A @ W
        for k in range(kd):
            lk.wload(k, list(W[k]))
        for r in range(n):
            for wd in range(kd // 8):
                lk.aload(r * (KDST // 8) + wd, list(A[r][wd * 8:(wd + 1) * 8]))
        for w in (8, 4, 2, 1):
            cyc = lk.gemm(n, kd, w)
            got = np.zeros((n, 8), dtype=np.int64)
            for r in range(n):
                got[r, :4] = lk.res(r, 0)
                got[r, 4:] = lk.res(r, 1)
            ok = np.array_equal(got, C)
            model = n * ((8 // w) * kd + 8)
            print(f"{n:3d} {kd:3d} {w:2d} {cyc:6d} {model:6d} {str(ok):>6} {8//w:6d}")
            if not ok or cyc != model:
                bad += 1
    lk.close()
    print("MAPPING-MATRIX", "PASS" if bad == 0 else f"FAIL ({bad})")
    return 0 if bad == 0 else 1


def gemm_test(port, baud, n=8, kd=16):
    """Load A and W over the serial link, run the real GEMM, verify against numpy."""
    import numpy as np
    rng = np.random.default_rng(7)
    A = rng.integers(0, 256, size=(n, kd), dtype=np.int64)
    W = rng.integers(0, 256, size=(kd, 8), dtype=np.int64)
    C = A @ W

    lk = Link(port, baud)
    for k in range(kd):
        lk.wload(k, list(W[k]))                      # transposed: one word per k
    KDST = 32                      # gemm_eng parameter KD: storage stride per row
    for r in range(n):
        for wd in range(kd // 8):
            lk.aload(r * (KDST // 8) + wd, list(A[r][wd * 8:(wd + 1) * 8]))
    cyc = lk.gemm(n, kd)

    bad = 0
    got = np.zeros((n, 8), dtype=np.int64)
    for r in range(n):
        got[r, :4] = lk.res(r, 0)
        got[r, 4:] = lk.res(r, 1)
    lk.close()

    ok = np.array_equal(got, C)
    print(f"GEMM {n}x{kd}x8 over the serial link: {cyc} cycles "
          f"(model n*(kd+8) = {n * (kd + 8)}), macs = {n * kd * 8}")
    if not ok:
        print("first mismatch rows:")
        for r in range(n):
            if not np.array_equal(got[r], C[r]):
                print("  row", r, "got", got[r], "exp", C[r])
                bad += 1
                if bad > 2:
                    break
    print("GEMM", "PASS" if ok else "FAIL")
    return 0 if ok else 1


def dual(port, baud, k=100):
    """Two depth buckets arriving together: pack them into one wave front, or split the lanes?"""
    lk = Link(port, baud)
    print(f"K={k}, 16x8 array.  cyc for: summed (all 16 lanes) | split wA=8 | best split")
    print("interference test: same array, two buckets with different per-wave cost (K)")
    print(f"{'nA':>3} {'nB':>3} {'KA':>4} {'KB':>4} {'separate':>9} {'packed':>7} {'pack wins':>10}")
    for na, nb, ka, kb in ((8, 8, 100, 100), (8, 8, 100, 150), (8, 8, 100, 200),
                           (8, 8, 100, 300), (4, 4, 100, 300), (16, 16, 100, 150),
                           (16, 16, 100, 200), (16, 16, 100, 300), (24, 24, 100, 300)):
        sep = lk.run(1, na, ka, 16, 8, 0) + lk.run(1, nb, kb, 16, 8, 0)
        pk = lk.run2(na, nb, ka, 8, 8, 0, kb)          # 8 lanes each: both resident
        print(f"{na:3d} {nb:3d} {ka:4d} {kb:4d} {sep:9d} {pk:7d} {str(pk <= sep):>10}")
    print()
    print(f"{'nA':>3} {'nB':>3} {'sum':>5} {'wA=8':>6} {'best':>6} {'wA':>4} {'winner':>7}")
    wins = {}
    for na, nb in ((8, 8), (4, 4), (12, 4), (4, 12), (16, 16), (8, 24), (24, 8),
                   (2, 14), (14, 2), (20, 4), (4, 20), (12, 12)):
        cs = lk.run(1, na + nb, k, 16, 8, 0)
        c8 = lk.run2(na, nb, k, 8)
        best, bw = 10 ** 9, 0
        for wa in range(1, 16):
            c = lk.run2(na, nb, k, wa)
            if c < best:
                best, bw = c, wa
        w = "best" if best < min(cs, c8) else ("sum" if cs <= c8 else "wA=8")
        wins[w] = wins.get(w, 0) + 1
        print(f"{na:3d} {nb:3d} {cs:5d} {c8:6d} {best:6d} {bw:4d} {w:>7}")
    print("winners:", wins)
    lk.close()


def diagram(port, baud, k=100):
    """Phase diagram: two buckets co-resident vs run one after the other.

    model:  packed = max(ceil(nA/wA), ceil(nB/wB)) * max(KA,KB)
            split  = ceil(nA/16)*KA + ceil(nB/16)*KB
    """
    lk = Link(port, baud)
    W = 16
    print("co-residency phase diagram (wA=8 / wB=8, 16 lanes) - 'P'=packed wins, 'S'=separate wins")
    print("KB\\nA+nB   " + "".join(f"{na}+{nb:<4d}" for na, nb in ((4,4),(8,8),(12,12),(16,16),(8,24))))
    agree = 0
    total = 0
    for kb in (100, 150, 200, 300):
        row = f"KB={kb:<6d}"
        for na, nb in ((4,4),(8,8),(12,12),(16,16),(8,24)):
            sep = lk.run(1, na, k, W, 8, 0) + lk.run(1, nb, kb, W, 8, 0)
            pack = lk.run2(na, nb, k, 8, 8, 0, kb)
            win = "P" if pack < sep else ("S" if sep < pack else "=")
            # both sides now carry the mesh fill: 22 cycles per single run (w=16,h=8),
            # 38 per dual run (w=32,h=8).  Co-residency pays ONE fill instead of two.
            FILL1, FILL2 = 22, 22
            pred_sep = (FILL1 + (-(-na // W)) * k) + (FILL1 + (-(-nb // W)) * kb)
            # RUN2 uses the full 16-lane array: 8 lanes for A, 8 for B
            pred_pack = FILL2 + max(-(-na // 8), -(-nb // 8)) * max(k, kb)
            pred = "P" if pred_pack < pred_sep else ("S" if pred_sep < pred_pack else "=")
            agree += (win == pred)
            total += 1
            row += f"{win}({pack:4d}/{sep:4d})"
        print(row)
    lk.close()
    print(f"model agreement: {agree}/{total}")



def cfg(port, baud, k=100):
    """Context-load cost vs config bandwidth: R = ceil(PEs / words_per_cycle)."""
    lk = Link(port, baud)
    print("microinstruction RAM: 2 contexts x 256 PEs x 8 bit = 4 kbit")
    print(f"{'bw(words/cyc)':>14} {'load cycles':>12} {'model ceil(256/bw)':>20} {'R/D (K=100)':>12}")
    ok = True
    for bw in (1, 2, 4, 8, 16):
        c = lk.cfgload(bw, 0)
        model = -(-256 // bw)
        ok &= (c == model)
        print(f"{bw:14d} {c:12d} {model:20d} {c / k:11.2f}x")
    lk.cfgload(8, 0)
    lk.ctx(0)
    lk.close()
    print("CFG", "PASS" if ok else "FAIL")


def optw(port, baud, k=100, h=8):
    """Which mapping width is actually best for a given n?  (fill makes the widest not always win)"""
    lk = Link(port, baud)
    print(f"K={k}, h={h}: measured cycles per (n, w) and the argmin")
    print(f"{'n':>4} " + " ".join(f"{'w='+str(w):>6}" for w in (1, 2, 4, 8, 16)) + "   best")
    for n in (4, 8, 16, 24, 32, 64, 128):
        cs = []
        for w in (1, 2, 4, 8, 16):
            cs.append(lk.run(1, n, k, w, h, 0, 0))
        best = (1, 2, 4, 8, 16)[cs.index(min(cs))]
        print(f"{n:4d} " + " ".join(f"{c:6d}" for c in cs) + f"   w={best}")
    lk.close()


def mesh(port, baud, k=100, n=64):
    """Transport cost: filling the mesh costs (w-1)+(h-1) cycles; refilling per wave amortises badly."""
    lk = Link(port, baud)
    print(f"n={n}, K={k}: mesh fill = (w-1)+(h-1) cycles, refill per wave vs hold operands")
    print(f"{'w':>3} {'h':>3} {'fill':>5} {'waves':>6} {'resident':>9} {'refill/wave':>12} {'ratio':>6}")
    for w, h in ((8, 4), (8, 8), (16, 8), (16, 16), (32, 16), (32, 8)):
        fill = (w - 1) + (h - 1)
        waves = -(-n // w)
        c0 = lk.run(1, n, k, w, h, 0, 0)
        c1 = lk.run(1, n, k, w, h, 0, 1)
        print(f"{w:3d} {h:3d} {fill:5d} {waves:6d} {c0:9d} {c1:12d} {c1/c0:5.2f}x")
        assert c0 == fill + waves * k, (w, h, c0, fill + waves * k)
        assert c1 == waves * (fill + k), (w, h, c1, waves * (fill + k))
    lk.close()
    print("MESH PASS (resident = fill + waves*K ; refill = waves*(fill+K))")


def util(port, baud, k=100):
    """area-time utilisation = macs / (cycles * w * h)"""
    lk = Link(port, baud)
    h = 8
    print(f"K={k}, h={h}: duty cycle of the w*h PE array (macs / cyc / (w*h))")
    print(f"{'n':>3} {'w':>3} {'cyc':>5} {'macs':>7} {'duty(w)':>8} {'duty(16x8)':>11}")
    for w in (16, 8, 4):
        for n in (8, 16, 20, 32, 48, 64):
            c = lk.run(1, n, k, w, h, 0)
            m = lk.rd(10)
            u = m / (c * w * h) if c else 0
            up = m / (c * 16 * h) if c else 0
            print(f"{n:3d} {w:3d} {c:5d} {m:7d} {u:7.1%} {up:10.1%}")
    lk.close()


def pack(port, baud, k=100, w=16):
    """Two streams sharing the same w-lane array: separate runs vs one joint run."""
    lk = Link(port, baud)
    print(f"K={k}, w={w}: running two depth buckets separately vs packed into one wave front")
    print(f"{'nA':>3} {'nB':>3} {'separate':>9} {'joint':>6} {'saved':>6} {'save%':>6}")
    rows = []
    for na, nb in ((8, 8), (5, 11), (4, 12), (9, 8), (12, 13), (16, 17), (7, 9), (1, 15)):
        ca = lk.run(1, na, k, w, 8, 0)
        cb = lk.run(1, nb, k, w, 8, 0)
        cj = lk.run(1, na + nb, k, w, 8, 0)
        sep = ca + cb
        print(f"{na:3d} {nb:3d} {sep:9d} {cj:6d} {sep-cj:6d} {100*(sep-cj)/sep:5.1f}%")
        rows.append((na, nb, sep, cj))
    lk.close()
    print("packing", "PASS" if all(r[3] <= r[2] for r in rows) else "FAIL")


def join(port, baud, k=100, na=32, nb=32, w=16, rows=8):
    """Stream B joins after d waves, so it must inject its operands again and
    pays a second mesh fill.  Measured on the board."""
    lk = Link(port, baud)
    fill = (w - 1) + (rows - 1)
    wa, wb = -(-na // 8), -(-nb // (w - 8))
    print(f"nA={na} nB={nb} lanes=8+{w-8} K={k} fill={fill}")
    print(f"{'delay':>5} {'wavesA':>6} {'wavesB':>6} {'measured':>9} {'model':>7}")
    print("   model = fill + max(wA, d+wB)*K + (d>0)*fill")
    bad = []
    for d in (0, 1, 2, 4):
        lk.bdelay(d)
        c = lk.run2(na, nb, k, 8, rows, 0, k)
        e = fill + max(wa, d + wb) * k + (fill if d else 0)
        ok = (c == e)
        if not ok:
            bad.append((d, c, e))
        print(f"{d:5d} {wa:6d} {wb:6d} {c:9d} {e:7d}  {'' if ok else 'MISMATCH'}")
    lk.bdelay(0)
    lk.close()
    print("JOIN", "PASS" if not bad else f"FAIL {bad}")


def queue(port, baud, k1=100, k2=100, w=16, rows=8, q=0.35, batches=4000):
    """REPLAY, not an online measurement: T(n) is measured on the board, then an
    arrival trace is replayed over that measured table."""
    import random
    lk = Link(port, baud)
    T1 = {B: [lk.run(1, n, k1, w, rows, 0, 0) for n in range(B + 1)] for B in (16, 32, 64, 128)}
    T2 = {B: [lk.run(1, n, k2, w, rows, 0, 0) for n in range(B + 1)] for B in (16, 32, 64, 128)}
    lk.close()
    qtl = lambda xs, p: sorted(xs)[min(len(xs) - 1, int(p * len(xs)))]
    print(f"REPLAY over measured T(n) (not an online run): w={w} q={q} batches={batches} K={k1}/{k2}")
    print(f"{'B':>4} {'static':>7} {'mean':>7} {'p50':>6} {'p99':>6} {'mean gain':>10} {'p99 gain':>9} {'no-gain':>8}")
    for B in (16, 32, 64, 128):
        rnd = random.Random(7)
        static = T1[B][B] + T2[B][B]
        ee = []
        for _ in range(batches):
            n = sum(1 for _ in range(B) if rnd.random() < q)
            ee.append(T1[B][B] + (T2[B][n] if n else 0))
        mean_ee = sum(ee) / len(ee)
        zero = sum(1 for t in ee if t >= 0.98 * static) / len(ee)
        print(f"{B:4d} {static:7d} {mean_ee:7.1f} {qtl(ee,0.50):6d} {qtl(ee,0.99):6d}"
              f" {(1-mean_ee/static)*100:9.1f}% {(1-qtl(ee,0.99)/static)*100:8.1f}% {zero*100:7.1f}%")
    print("exit = shallow wave for all + deep waves for survivors; no exit = full path for all")
    print("QUEUE REPLAY DONE")


def gaps(port, baud):
    """The four quantities the report asks for but never gives: exit-head cost,
    weight traffic, deep-weight swap-in, and the real per-wave cost K."""
    import time
    import numpy as np
    lk = Link(port, baud)
    FCLK = 50e6
    rng = np.random.default_rng(11)
    KDST = 32

    def load(n, kd):
        W = rng.integers(0, 256, size=(kd, 8), dtype=np.int64)
        A = rng.integers(0, 256, size=(n, KDST), dtype=np.int64)
        t0 = time.perf_counter()
        for k in range(kd):
            lk.wload(k & 0xFF, list(W[k]))
        t1 = time.perf_counter()
        for r in range(n):
            for wd in range(kd // 8):
                lk.aload(r * (KDST // 8) + wd, list(A[r][wd * 8:(wd + 1) * 8]))
        return t1 - t0

    print("=== 1/4 exit head (gate): one dot product per token over the hidden tile ===")
    print(f"{'n':>3} {'kd':>3} {'gate cyc':>9} {'cyc/row':>8} {'layer wave K=100':>17} {'gate/layer':>11}")
    for n, kd in ((8, 32), (16, 32), (32, 32)):
        load(n, kd)
        cyc = lk.gemm(n, kd)
        print(f"{n:3d} {kd:3d} {cyc:9d} {cyc/n:8.1f} {100:17d} {cyc/n/100*100:10.0f}%")

    print()
    print("=== 2/4 weight traffic vs compute: load one layer's weights, then use them ===")
    print(f"{'kd':>3} {'wload cycles':>13} {'compute n=16':>13} {'ratio':>7} {'verdict':>22}")
    for kd in (8, 16, 32, 64):
        secs = load(16, kd)
        wcyc = secs * FCLK
        ccyc = lk.gemm(16, kd)
        print(f"{kd:3d} {wcyc:13.0f} {ccyc:13d} {wcyc/ccyc:7.2f} "
              f"{'weight-bound' if wcyc > ccyc else 'compute-bound':>22}")

    print()
    print("=== 3/4 deep-weight swap-in: does it fit inside one wave? ===")
    print(f"{'kd':>3} {'swap-in cyc':>12} {'waves at K=100':>15} {'worth it':>10}")
    for kd in (8, 16, 32, 64):
        secs = load(16, kd)
        wcyc = secs * FCLK
        print(f"{kd:3d} {wcyc:12.0f} {wcyc/100:15.2f} "
              f"{'no' if wcyc > 100 else 'yes':>10}")

    print()
    print("=== 4/4 real K: per-wave cost of an actually mapped operator (GEMM engine) ===")
    print(f"{'kd':>3} {'n':>3} {'cyc':>6} {'cyc/row = K_real':>17}")
    for kd in (8, 16, 32, 64):
        load(16, kd)
        cyc = lk.gemm(16, kd)
        print(f"{kd:3d} {16:3d} {cyc:6d} {cyc/16:17.1f}")
    lk.close()
    print("GAPS DONE")

def p99(port, baud, B=32, q=0.35, w=16, rows=8, k1=100, k2=100, batches=3000):
    """ONLINE: every batch is really executed on the board and its true cycle
    count is recorded; p99 is computed from those measured cycles, not a model."""
    import random
    lk = Link(port, baud)
    lk.ping()
    rnd = random.Random(7)
    base = lk.run(1, B, k1, w, rows, 0, 0) + lk.run(1, B, k2, w, rows, 0, 0)
    cyc, ns = [], []
    for _ in range(batches):
        n = sum(1 for _ in range(B) if rnd.random() < q)
        t = lk.run(1, B, k1, w, rows, 0, 0) + (lk.run(1, n, k2, w, rows, 0, 0) if n else 0)
        cyc.append(t)
        ns.append(n)
    lk.close()
    s = sorted(cyc)
    pick = lambda p: s[min(len(s) - 1, int(p * len(s)))]
    mean = sum(cyc) / len(cyc)
    zero = sum(1 for t in cyc if t >= 0.98 * base) / len(cyc)
    print(f"ONLINE, every batch executed on the board: B={B} w={w} q={q} K={k1}/{k2} n={batches}")
    print(f"survivors: mean {sum(ns)/len(ns):.1f}  min {min(ns)}  max {max(ns)}")
    print(f"no-exit baseline (measured) = {base}")
    print(f"{'':8} {'cycles':>8} {'gain':>7}")
    for name, v in (("mean", mean), ("p50", pick(0.50)), ("p90", pick(0.90)),
                    ("p99", pick(0.99)), ("max", s[-1])):
        print(f"{name:8} {v:8.0f} {(1-v/base)*100:6.1f}%")
    print(f"batches with <2% gain: {zero*100:4.1f}%")
    print("P99 MEASURED")

if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", default="/dev/ttyUSB0")
    ap.add_argument("--baud", type=int, default=921600)
    ap.add_argument("--selftest", action="store_true")
    ap.add_argument("--tn", action="store_true")
    ap.add_argument("--phase", action="store_true")
    ap.add_argument("--pack", action="store_true")
    ap.add_argument("--util", action="store_true")
    ap.add_argument("--dual", action="store_true")
    ap.add_argument("--gemm", action="store_true")
    ap.add_argument("--gemm-matrix", action="store_true")
    ap.add_argument("--p99", action="store_true")
    ap.add_argument("--gaps", action="store_true")
    ap.add_argument("--join", action="store_true", help="stream B joins late")
    ap.add_argument("--queue", action="store_true", help="replay a mixed-depth queue")
    ap.add_argument("--diagram", action="store_true")
    ap.add_argument("--mesh", action="store_true")
    ap.add_argument("--cfg", action="store_true")
    ap.add_argument("--optw", action="store_true")
    a = ap.parse_args()
    if a.tn:
        tn(a.port, a.baud)
    elif a.phase:
        phase(a.port, a.baud)
    elif a.pack:
        pack(a.port, a.baud)
    elif a.util:
        util(a.port, a.baud)
    elif a.dual:
        dual(a.port, a.baud)
    elif a.gemm:
        sys.exit(gemm_test(a.port, a.baud))
    elif a.gemm_matrix:
        sys.exit(gemm_matrix(a.port, a.baud))
    elif a.p99:
        p99(a.port, a.baud)
    elif a.gaps:
        gaps(a.port, a.baud)
    elif a.join:
        join(a.port, a.baud)
    elif a.queue:
        queue(a.port, a.baud)
    elif a.diagram:
        diagram(a.port, a.baud)
    elif a.mesh:
        mesh(a.port, a.baud)
    elif a.cfg:
        cfg(a.port, a.baud)
    elif a.optw:
        optw(a.port, a.baud)
    else:
        sys.exit(selftest(a.port, a.baud))
