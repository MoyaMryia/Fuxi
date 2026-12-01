#!/usr/bin/env python3
"""Real workload: an MNIST MLP with two intermediate exits, evaluated on the
board.  The exit decisions come from the trained model on the real test set;
each batch is then executed on the array and its true cycle count recorded.

  python3 host/mnist_ee.py --train      train and cache the model
  python3 host/mnist_ee.py              evaluate thresholds, then run the board
"""
import argparse, json, os, sys
import numpy as np
import torch
import torch.nn as nn
import torchvision.datasets as tv

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from fpga_link import Link

CACHE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "build", "mnist_ee.pt")
H1 = H2 = 128
W, ROWS = 16, 8            # array geometry: 16 lanes, 8 PE rows -> 128 MACs/cycle
MAC = W * ROWS


class Net(nn.Module):
    """784 -> 128 (exit 1) -> 128 (exit 2) -> 10, shared trunk, three heads."""

    def __init__(self):
        super().__init__()
        self.f1 = nn.Linear(784, H1)
        self.h1 = nn.Linear(H1, 10)
        self.f2 = nn.Linear(H1, H2)
        self.h2 = nn.Linear(H2, 10)
        self.f3 = nn.Linear(H2, 10)

    def forward(self, x):
        a = torch.relu(self.f1(x))
        o1 = self.h1(a)
        b = torch.relu(self.f2(a))
        o2 = self.h2(b)
        o3 = self.f3(b)
        return o1, o2, o3


def train():
    torch.manual_seed(0)
    tr = tv.MNIST("/tmp/mnist", train=True, download=True)
    X = (tr.data.float().view(-1, 784) / 255.0 - 0.1307) / 0.3081
    Y = tr.targets
    net = Net()
    opt = torch.optim.Adam(net.parameters(), lr=1e-3)
    lossf = nn.CrossEntropyLoss()
    for ep in range(8):
        perm = torch.randperm(len(X))
        tot = 0.0
        for i in range(0, len(X), 128):
            idx = perm[i:i + 128]
            opt.zero_grad()
            o1, o2, o3 = net(X[idx])
            loss = lossf(o1, Y[idx]) + lossf(o2, Y[idx]) + lossf(o3, Y[idx])
            loss.backward()
            opt.step()
            tot += float(loss)
        print(f"epoch {ep} loss {tot / (len(X) // 128):.4f}")
    os.makedirs(os.path.dirname(CACHE), exist_ok=True)
    torch.save(net.state_dict(), CACHE)
    print("saved", CACHE)


def load():
    net = Net()
    net.load_state_dict(torch.load(CACHE))
    net.eval()
    te = tv.MNIST("/tmp/mnist", train=False, download=True)
    X = (te.data.float().view(-1, 784) / 255.0 - 0.1307) / 0.3081
    with torch.no_grad():
        o1, o2, o3 = net(X)
    conf = [torch.softmax(o, 1).max(1).values.numpy() for o in (o1, o2, o3)]
    pred = [o.argmax(1).numpy() for o in (o1, o2, o3)]
    return te.targets.numpy(), conf, pred


def depth_of(conf, pred, y, t1, t2):
    """Per sample: exit at 1, 2 or 3 and whether that exit was correct."""
    d = np.where(conf[0] >= t1, 1, np.where(conf[1] >= t2, 2, 3))
    ok = np.where(d == 1, pred[0] == y, np.where(d == 2, pred[1] == y, pred[2] == y))
    return d, ok


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--train", action="store_true")
    ap.add_argument("--port", default="/dev/ttyUSB0")
    ap.add_argument("--baud", type=int, default=921600)
    ap.add_argument("--B", type=int, default=32, help="batch size")
    ap.add_argument("--thr", type=float, default=None, help="force threshold")
    ap.add_argument("--no-board", action="store_true")
    a = ap.parse_args()
    if a.train or not os.path.exists(CACHE):
        train()
    y, conf, pred = load()

    # MAC-derived wave cost per segment, on this array
    K1 = int(np.ceil(784 * H1 / MAC))     # 784
    K2 = int(np.ceil(H1 * H2 / MAC))      # 128
    K3 = int(np.ceil(H2 * 10 / MAC))      # 10
    KG = int(np.ceil(H1 * 10 / MAC))      # exit head, same shapes both exits
    print(f"segments: K1={K1} K2={K2} K3={K3} gate={KG}  (MACs/cycle={MAC})")

    # threshold sweep on the real test set
    print(f"{'thr1':>6} {'thr2':>6} {'acc':>7} {'exit1':>6} {'exit2':>6} {'exit3':>6} {'avg depth':>9}")
    best = None
    for t1 in (0.90, 0.95, 0.98, 0.99, 0.995):
        for t2 in (0.90, 0.95, 0.98):
            d, ok = depth_of(conf, pred, y, t1, t2)
            acc = ok.mean()
            row = (t1, t2, acc, (d == 1).mean(), (d == 2).mean(), (d == 3).mean(), d.mean())
            print(f"{t1:6.3f} {t2:6.3f} {acc*100:6.2f}% {row[3]*100:5.1f}% {row[4]*100:5.1f}% "
                  f"{row[5]*100:5.1f}% {row[6]:9.3f}")
            full = (pred[2] == y).mean()
            if a.thr is None and acc >= full - 0.002:
                if best is None or d.mean() < best[6]:      # most exits, not fewest
                    best = (t1, t2, acc, row[3], row[4], row[5], d.mean())
    t1, t2 = (a.thr, a.thr) if a.thr else (best[0], best[1])
    d, ok = depth_of(conf, pred, y, t1, t2)
    full_acc = (pred[2] == y).mean()
    print(f"chosen thr1={t1} thr2={t2}: acc {ok.mean()*100:.2f}% vs full-depth {full_acc*100:.2f}%")
    # structural bound: even if every sample exited at the first head, seg2+seg3 never run
    all_out = K1 + KG
    every = K1 + K2 + K3 + 2 * KG
    print(f"bound: all exit at head 1 -> {(all_out / every) * 100:.1f}% of full depth; "
          f"so early exit can save at most {(1 - all_out / every) * 100:.1f}% on this model")

    # group the real test set into batches in arrival order
    B = a.B
    nb = len(y) // B
    n_after1 = [(d[i * B:(i + 1) * B] > 1).sum() for i in range(nb)]
    n_after2 = [(d[i * B:(i + 1) * B] > 2).sum() for i in range(nb)]
    print(f"batches B={B}: {nb}; survivors after seg1 mean {np.mean(n_after1):.1f}, "
          f"after seg2 mean {np.mean(n_after2):.1f}")
    if a.no_board:
        return

    lk = Link(a.port, a.baud)
    lk.ping()
    run = lambda n, k: lk.run(1, n, k, W, ROWS, 0, 0) if n else 0
    base = run(B, K1) + run(B, K2) + run(B, K3) + run(B, KG) * 2
    cyc = []
    for i in range(nb):
        t = run(B, K1) + run(B, KG)                 # seg1 + exit head 1
        t += run(n_after1[i], KG) if n_after1[i] else 0
        t += run(n_after1[i], K2) if n_after1[i] else 0
        t += run(n_after2[i], K3) if n_after2[i] else 0
        cyc.append(t)
    lk.close()
    s = sorted(cyc)
    pick = lambda p: s[min(len(s) - 1, int(p * len(s)))]
    print(f"no-exit baseline (measured) = {base}")
    print(f"{'':8} {'cycles':>8} {'gain':>7}")
    for name, v in (("mean", sum(cyc) / len(cyc)), ("p50", pick(0.50)),
                    ("p90", pick(0.90)), ("p99", pick(0.99)), ("max", s[-1])):
        print(f"{name:8} {v:8.0f} {(1 - v / base) * 100:6.1f}%")
    zero = sum(1 for t in cyc if t >= 0.98 * base) / len(cyc)
    print(f"batches with <2% gain: {zero*100:4.1f}%")
    json.dump({"t1": t1, "t2": t2, "acc": float(ok.mean()), "base": base,
               "cyc": cyc}, open(os.path.join(os.path.dirname(CACHE), "mnist_ee.json"), "w"))
    print("MNIST DONE")


if __name__ == "__main__":
    main()
