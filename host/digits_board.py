#!/usr/bin/env python3
"""Real end-to-end digit recognition on the board: 8x8 digits (UCI pen digits,
sklearn), model 64 -> 32 (exit head) -> 10, int8 weights actually loaded.

The GEMM engine multiplies unsigned bytes, so both operands are encoded with a
+128 offset and the cross terms are removed exactly on the host:

    sum (a-128)(w-128) = sum a*w - 128*sum a - 128*sum w + 128^2*k

  python3 host/digits_board.py --samples 16
"""
import argparse, os, sys, time
import numpy as np
from sklearn.datasets import load_digits

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from fpga_link import Link

KD, NROW, HID = 32, 32, 32


def train(seed=0):
    d = load_digits()
    X = d.data / 16.0                       # 0..1, 64 features
    X = (X - X.mean(0)) / (X.std(0) + 1e-6)  # standardise: much faster convergence
    y = d.target
    rng = np.random.RandomState(seed)
    idx = rng.permutation(len(X))
    tr, te = idx[:1500], idx[1500:]
    W1 = rng.randn(64, HID) * np.sqrt(1 / 64)
    Hh = rng.randn(HID, 10) * np.sqrt(1 / HID)
    W2 = rng.randn(HID, 10) * np.sqrt(1 / HID)
    b1 = np.zeros(HID); bh = np.zeros(10); b2 = np.zeros(10)
    lr = 0.3
    for ep in range(3000):
        h = np.maximum(X[tr] @ W1 + b1, 0)
        l1 = h @ Hh + bh
        l2 = np.maximum(h, 0) @ W2 + b2
        p1 = np.exp(l1 - l1.max(1, keepdims=True)); p1 /= p1.sum(1, keepdims=True)
        p2 = np.exp(l2 - l2.max(1, keepdims=True)); p2 /= p2.sum(1, keepdims=True)
        g1 = p1.copy(); g1[np.arange(len(tr)), y[tr]] -= 1
        g2 = p2.copy(); g2[np.arange(len(tr)), y[tr]] -= 1
        W2 -= lr * (h.T @ g2) / len(tr); b2 -= lr * g2.mean(0)
        Hh -= lr * (h.T @ g1) / len(tr); bh -= lr * g1.mean(0)
        gh = (g1 @ Hh.T + g2 @ W2.T) * (h > 0)
        W1 -= lr * (X[tr].T @ gh) / len(tr); b1 -= lr * gh.mean(0)
    return dict(W1=W1, H=Hh, W2=W2, b1=b1, bh=bh, b2=b2), X, y, te


def enc(x, s):
    q = np.clip(np.round(x / s), -127, 127).astype(np.int64) + 128
    return q & 0xFF, s


def enc_rows(A):
    """Per-row activation scale (dynamic quantisation)."""
    s = np.abs(A).max(1) / 127.0
    s[s == 0] = 1.0
    q = np.clip(np.round(A / s[:, None]), -127, 127).astype(np.int64) + 128
    return q & 0xFF, s


def enc_cols(W):
    """Per-column weight scale."""
    s = np.abs(W).max(0) / 127.0
    s[s == 0] = 1.0
    q = np.clip(np.round(W / s[None, :]), -127, 127).astype(np.int64) + 128
    return q & 0xFF, s


def board_mm(lk, A, Wt, n):
    """A[n][kd], Wt[kd][m] offset-encoded -> exact int32 C[n][m]."""
    kd, m = Wt.shape
    C = np.zeros((n, m), dtype=np.int64)
    frames = 0
    cycles = 0
    for cg in range(0, m, 8):
        mc = min(8, m - cg)
        for kt in range(0, kd, KD):
            kc = min(KD, kd - kt)
            pad = np.zeros((KD, 8), dtype=np.int64)
            pad[:kc, :mc] = Wt[kt:kt + kc, cg:cg + mc]
            for k in range(KD):
                lk.wload(k, [int(v) for v in pad[k]])
            afr = np.zeros((NROW, KD), dtype=np.int64)
            afr[:n, :kc] = A[:, kt:kt + kc]
            for r in range(NROW):
                for wd in range(KD // 8):
                    lk.aload(r * (KD // 8) + wd, [int(v) for v in afr[r, wd * 8:(wd + 1) * 8]])
            frames += NROW + KD
            cycles += lk.gemm(n, kc, 8)
            frames += 1
            raw = np.zeros((n, 8), dtype=np.int64)
            for r in range(n):
                raw[r] = lk.res(r, 0) + lk.res(r, 1)
                frames += 2
            rowA = A[:, kt:kt + kc].sum(1)
            colW = pad[:kc, :mc].sum(0)
            corr = (raw[:n, :mc] - 128 * rowA[:, None] - 128 * colW[None, :]
                    + 16384 * kc)
            C[:, cg:cg + mc] += corr
    return C, frames, cycles


def softmax(z):
    e = np.exp(z - z.max(1, keepdims=True))
    return e / e.sum(1, keepdims=True)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--samples", type=int, default=320)
    ap.add_argument("--port", default="/dev/ttyUSB0")
    ap.add_argument("--baud", type=int, default=921600)
    a = ap.parse_args()
    P, X, y, te = train()
    n = min(a.samples, len(te))
    sel = te[:n]
    x = X[sel]
    yy = y[sel]

    h_f = np.maximum(x @ P["W1"] + P["b1"], 0)
    l1f = h_f @ P["H"] + P["bh"]
    l2f = h_f @ P["W2"] + P["b2"]
    print(f"float model, {n} held-out: exit-head {(l1f.argmax(1)==yy).mean()*100:.1f}%, "
          f"full {(l2f.argmax(1)==yy).mean()*100:.1f}%")

    qw1, s1 = enc_cols(P["W1"])
    qwh, sh = enc_cols(P["H"])
    qw2, s2 = enc_cols(P["W2"])
    batches = [(i, min(32, n - i)) for i in range(0, n, 32)]

    lk = Link(a.port, a.baud)
    lk.ping()
    t0 = time.time()
    heads, hidden, c12, frames, ccyc = [], [], [], 0, 0
    for i, nb in batches:
        qx, sx = enc_rows(x[i:i + nb])
        C1, f1, c1 = board_mm(lk, qx, qw1, nb)
        h = np.maximum(C1 * sx[:, None] * s1[None, :] + P["b1"], 0)
        qh, shh = enc_rows(h)
        Ch, f2, c2 = board_mm(lk, qh, qwh, nb)
        heads.append(Ch * shh[:, None] * sh[None, :] + P["bh"])
        hidden.append((qh, shh, nb, i))
        c12.append(c1 + c2)
        frames += f1 + f2
        ccyc += c1 + c2

    # no-exit path: layer 2 for every row of every batch, also measured
    pred2, f3, c3 = [], 0, 0
    for k, (i, nb) in enumerate(batches):
        qh, shh, _, _ = hidden[k]
        C2, fs, cs = board_mm(lk, qh, qw2, nb)
        pred2.append((C2 * shh[:, None] * s2[None, :] + P["b2"]).argmax(1))
        f3 += fs; c3 += cs
    # cost of layer 2 for k survivors, measured for every k
    T2 = {}
    for kk in range(0, 33):
        if kk == 0:
            T2[kk] = 0
        else:
            _, _, cc = board_mm(lk, hidden[0][0][:kk], qw2, kk)
            T2[kk] = cc
    lk.close()
    pred2 = np.concatenate(pred2)

    conf = np.concatenate([softmax(z).max(1) for z in heads])
    head_pred = np.concatenate([z.argmax(1) for z in heads])
    print(f"{'exit rate':>10} {'tau':>6} {'accuracy':>9} {'cycles/batch':>13} "
          f"{'no exit':>8} {'gain':>7}")
    for rate in (0.5, 0.7, 0.9, 0.95, 1.0):
        tau = np.quantile(conf, 1 - rate) if rate < 1 else 0.0
        tot_exit, tot_base, ok = [], [], []
        for k, (i, nb) in enumerate(batches):
            ex = softmax(heads[k]).max(1) >= tau
            kept = int((~ex).sum())
            pred = np.where(ex, head_pred[i:i + nb], pred2[i:i + nb])
            ok.append(pred == yy[i:i + nb])
            tot_exit.append(c12[k] + T2[kept])
            tot_base.append(c12[k] + T2[nb])
        s_e = sorted(tot_exit); s_b = sorted(tot_base)
        qq = lambda z, p: z[min(len(z) - 1, int(p * len(z)))]
        print(f"{rate*100:9.0f}% {tau:6.3f} {np.concatenate(ok).mean()*100:8.1f}% "
              f"{np.mean(tot_exit):13.0f} {np.mean(tot_base):8.0f} "
              f"{(1-np.mean(tot_exit)/np.mean(tot_base))*100:6.1f}%")
        if rate == 0.9:
            print(f"   at 90% exit: p50 {qq(s_e,.5):.0f} / p99 {qq(s_e,.99):.0f} "
                  f"vs no-exit p50 {qq(s_b,.5):.0f} / p99 {qq(s_b,.99):.0f}")
    print(f"frames {frames+f3}, wall {time.time()-t0:.1f}s ({frames*2.4/1000:.0f}s link turnaround)")
    print(f"real array cycles: {ccyc+c3} ({(ccyc+c3)/50e6*1000:.2f} ms at 50 MHz)")
    print("DIGITS DONE")


if __name__ == "__main__":
    main()
