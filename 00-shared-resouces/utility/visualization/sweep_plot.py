#!/usr/bin/env python3
# /// script
# requires-python = ">=3.10"
# dependencies = ["matplotlib"]
# ///
"""Plot mean TTFT against the number of VMs: vgpu-proxy vs the baseline.

    uv run sweep_plot.py RESULT_DIR                 reads ttft-baseline.csv and ttft-vgpu-proxy.csv
    uv run sweep_plot.py RESULT_DIR --max-n 7       leave out N above 7
    uv run sweep_plot.py --baseline A.csv --vgpu B.csv -o out.png

The baseline is a dashed line. With only N = 1 (one server with the whole GPU)
it is flat, at that mean. With more N (run.sh baseline --n "1 2 4": N servers
in the one VM), it is the mean at each N. vgpu-proxy is the mean over every
request of every VM at each N.
Rows that are not data (notes, blank lines) are skipped. Writes
RESULT_DIR/ttft-sweep.png unless -o says otherwise.
"""
import argparse
import csv
import sys
from collections import defaultdict
from pathlib import Path

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt

BLUE, ORANGE = "#257de0", "#f47230"            # categorical slots 1 and 2
INK, INK2, GRID = "#191919", "#666666", "#e6e6e6"


def read(path):
    """TTFT in seconds by n_vms, from a run.sh CSV (tries,ttft,time_stamp,n_vms,vm)."""
    by_n, skipped = defaultdict(list), 0
    with open(path, newline="") as f:
        for row in csv.DictReader(f):
            try:
                by_n[int(row["n_vms"])].append(float(row["ttft"]) / 1000)
            except (KeyError, TypeError, ValueError):
                skipped += 1
    if skipped:
        print(f"{path}: skipped {skipped} rows that are not data", file=sys.stderr)
    if not by_n:
        sys.exit(f"error: no data rows in {path}")
    return by_n


def mean(xs):
    return sum(xs) / len(xs)


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("dir", nargs="?", type=Path, help="date folder with ttft-baseline.csv and ttft-vgpu-proxy.csv")
    p.add_argument("--baseline", type=Path, help="baseline CSV (default: DIR/ttft-baseline.csv)")
    p.add_argument("--vgpu", type=Path, help="vgpu-proxy CSV (default: DIR/ttft-vgpu-proxy.csv)")
    p.add_argument("--max-n", type=int, help="leave out N above this")
    p.add_argument("-o", "--out", type=Path, help="image file (default: DIR/ttft-sweep.png)")
    a = p.parse_args()
    if not a.dir and not (a.baseline and a.vgpu):
        p.error("give a result folder, or --baseline and --vgpu")
    base_csv = a.baseline or a.dir / "ttft-baseline.csv"
    vgpu_csv = a.vgpu or a.dir / "ttft-vgpu-proxy.csv"
    out = a.out or (a.dir or vgpu_csv.parent) / "ttft-sweep.png"

    keep = lambda n: a.max_n is None or n <= a.max_n
    base = {n: ts for n, ts in read(base_csv).items() if keep(n)}
    vgpu = read(vgpu_csv)
    ns = sorted(n for n in vgpu if keep(n))
    if not ns or not base:
        sys.exit(f"error: no vgpu-proxy or baseline rows with N <= {a.max_n}")
    means = [mean(vgpu[n]) for n in ns]
    bns = sorted(base)
    flat = bns == [1]                                  # one server: a flat line
    bmeans = [mean(base[n]) for n in bns]
    base_at = lambda n: bmeans[0] if flat else dict(zip(bns, bmeans)).get(n)

    for n, m in zip(bns, bmeans):
        print(f"baseline N={n:<3}: {m:.4f} s mean of {len(base[n])} requests")
    for n, m in zip(ns, means):
        b = base_at(n)
        vs = f"  ({m / b:.1f}x baseline)" if b else ""
        print(f"vgpu     N={n:<3}: {m:.4f} s mean of {len(vgpu[n])} requests{vs}")

    fig, ax = plt.subplots(figsize=(7, 4.2), dpi=150)
    ax.plot(ns, means, color=BLUE, lw=2, marker="o", ms=7, mec="white", mew=2,
            label="vgpu-proxy (N VMs share 1 GPU)", zorder=3)
    if flat:
        # Ends at the last N, so the end label beside it does not sit on the line.
        ax.hlines(bmeans[0], min(ns) - 0.3, ns[-1], color=ORANGE, lw=2, ls=(0, (6, 4)),
                  label="baseline (1 VM, GPU passthrough)", zorder=2)
        bx, by = ns[-1], bmeans[0]
    else:
        ax.plot(bns, bmeans, color=ORANGE, lw=2, ls=(0, (6, 4)), marker="o", ms=7, mec="white", mew=2,
                label="baseline (N servers in 1 passthrough VM)", zorder=2)
        bx, by = bns[-1], bmeans[-1]

    # Direct labels at the line ends, in text ink; the legend keeps identity off color alone.
    ax.annotate(f"{means[-1]:.3f} s", (ns[-1], means[-1]), xytext=(8, 0),
                textcoords="offset points", va="center", color=INK, fontsize=9)
    ax.annotate(f"baseline {by:.3f} s", (bx, by), xytext=(8, 0),
                textcoords="offset points", va="center", color=INK, fontsize=9)

    ax.set_title("Mean time to first token by number of VMs", color=INK, loc="left", fontsize=12)
    ax.set_xlabel("Number of VMs", color=INK2)
    ax.set_ylabel("TTFT (s)", color=INK2)
    xs = sorted(set(ns) | (set() if flat else set(bns)))
    ax.set_xticks(xs)
    ax.set_xlim(min(xs) - 0.3, max(xs) + 1.2)          # room for the end labels
    ax.set_ylim(0, max(means + bmeans) * 1.12)
    ax.grid(axis="y", color=GRID, lw=0.8)
    ax.set_axisbelow(True)
    for s in ("top", "right"):
        ax.spines[s].set_visible(False)
    for s in ("left", "bottom"):
        ax.spines[s].set_color(GRID)
    ax.tick_params(colors=INK2, length=0)
    ax.legend(frameon=False, loc="upper left", labelcolor=INK, fontsize=9)
    fig.text(0.01, 0.01, f"Mean over every request of every VM. Data: {vgpu_csv}",
             color=INK2, fontsize=7)
    fig.tight_layout(rect=(0, 0.03, 1, 1))
    fig.savefig(out)
    print(f"wrote {out}")


if __name__ == "__main__":
    main()
