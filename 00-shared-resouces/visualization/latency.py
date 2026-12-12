#!/usr/bin/env python3
# /// script
# requires-python = ">=3.10"
# dependencies = ["matplotlib"]
# ///
"""Plot mean TTFT against N: vgpu-proxy, passthrough, containers, and the 1-VM baseline.

    uv run latency.py RESULT_DIR                 reads ttft-baseline.csv, ttft-vgpu-proxy.csv
                                                 and ttft-container.csv (if it is there)
    uv run latency.py RESULT_DIR --max-n 6       leave out N above 6
    uv run latency.py --baseline A.csv --vgpu B.csv --container C.csv -o out.png

The lines (all from the same algorithm, below):
  vgpu-proxy   blue     N VMs share the GPU, one llama.cpp server in each
  passthrough  orange   N llama.cpp processes in the one passthrough VM (ttft-baseline.csv)
  container    green    N containers share the GPU, one llama.cpp server in each
  baseline     red, dashed, flat: N = 1 of ttft-baseline.csv, one VM with the whole GPU

Every point is the mean of exactly --tries requests (default 50) from each of the
N servers, averaged over the N servers. If a server at some N does not have
exactly that many tries, the script stops and names it, instead of plotting a
point made of other counts. When a day's file has several runs of the same N
(run.sh adds rows; tries starts again at 1), the latest run is used.

If ttft-baseline.csv has only N = 1, there is no passthrough line, only the
red baseline. Rows that are not data (notes, blank lines) are skipped. Writes
RESULT_DIR/latency.png unless -o says otherwise.
"""
import argparse
import csv
import sys
from collections import defaultdict
from pathlib import Path

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt

# Categorical slots 1, 2, 6 and 8 of the dataviz default palette.
BLUE, ORANGE, GREEN, RED = "#257de0", "#f47230", "#008a17", "#ec4647"
INK, INK2, GRID = "#191919", "#666666", "#e6e6e6"


def read(path):
    """{n: {server: [ttft s, ...]}} from a run.sh CSV (tries,ttft,time_stamp,n_vms,vm).

    Rows of one server are split into runs where tries starts again; the last run is kept.
    """
    runs, skipped = defaultdict(list), 0             # (n, vm) -> [[run 1 ttfts], [run 2 ttfts], ...]
    with open(path, newline="") as f:
        for row in csv.DictReader(f):
            try:
                key, t, ms = (int(row["n_vms"]), int(row["vm"])), int(row["tries"]), float(row["ttft"])
            except (KeyError, TypeError, ValueError):
                skipped += 1
                continue
            if not runs[key] or t <= runs[key][-1][-1][0]:
                runs[key].append([])                 # a new run of this server
            runs[key][-1].append((t, ms / 1000))
    if skipped:
        print(f"{path}: skipped {skipped} rows that are not data", file=sys.stderr)
    if not runs:
        sys.exit(f"error: no data rows in {path}")
    by_n = defaultdict(dict)
    for (n, vm), rs in runs.items():
        by_n[n][vm] = [s for _, s in rs[-1]]
    return by_n


def points(name, by_n, tries, keep):
    """{n: mean} where every server has exactly `tries` requests; stop otherwise."""
    out, bad = {}, []
    for n in sorted(by_n):
        if not keep(n):
            continue
        servers = by_n[n]
        missing = sorted(set(range(1, n + 1)) - set(servers))
        if missing:
            bad.append(f"N={n}: no rows for server(s) {missing}")
        bad += [f"N={n} server {vm}: {len(ts)} tries, not {tries}" for vm, ts in sorted(servers.items()) if len(ts) != tries]
        out[n] = sum(sum(ts) / len(ts) for ts in servers.values()) / len(servers)
    if bad:
        sys.exit(f"error: {name}: every point must be the mean of {tries} tries per server:\n  " + "\n  ".join(bad))
    return out


def spread(ys, gap):
    """Move end labels apart so no two are closer than `gap` (data units)."""
    order = sorted(range(len(ys)), key=lambda i: ys[i])
    out = list(ys)
    for a, b in zip(order, order[1:]):
        out[b] = max(out[b], out[a] + gap)
    return out


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("dir", nargs="?", type=Path, help="date folder with the ttft-*.csv files")
    p.add_argument("--baseline", type=Path, help="baseline CSV (default: DIR/ttft-baseline.csv)")
    p.add_argument("--vgpu", type=Path, help="vgpu-proxy CSV (default: DIR/ttft-vgpu-proxy.csv)")
    p.add_argument("--container", type=Path, help="container CSV (default: DIR/ttft-container.csv, if it exists)")
    p.add_argument("--tries", type=int, default=50, help="requests per server in every point (default 50)")
    p.add_argument("--max-n", type=int, help="leave out N above this")
    p.add_argument("-o", "--out", type=Path, help="image file (default: DIR/latency.png)")
    a = p.parse_args()
    if not a.dir and not (a.baseline and a.vgpu):
        p.error("give a result folder, or --baseline and --vgpu")
    base_csv = a.baseline or a.dir / "ttft-baseline.csv"
    vgpu_csv = a.vgpu or a.dir / "ttft-vgpu-proxy.csv"
    ctr_csv = a.container or (a.dir / "ttft-container.csv" if a.dir and (a.dir / "ttft-container.csv").exists() else None)
    out = a.out or (a.dir or vgpu_csv.parent) / "latency.png"

    keep = lambda n: a.max_n is None or n <= a.max_n
    base = points("baseline", read(base_csv), a.tries, keep)
    vgpu = points("vgpu-proxy", read(vgpu_csv), a.tries, keep)
    ctr = points("container", read(ctr_csv), a.tries, keep) if ctr_csv else {}
    if not vgpu or not base:
        sys.exit(f"error: no vgpu-proxy or baseline rows with N <= {a.max_n}")
    if 1 not in base:
        sys.exit(f"error: {base_csv} has no N = 1 run, the 1 VM / 1 GPU baseline")
    ref = base[1]                                      # 1 VM, whole GPU: the red reference line
    passthrough = base if len(base) > 1 else {}        # N processes in that VM, if it was run with N > 1

    print(f"each point: mean of {a.tries} tries per server, averaged over the N servers")
    print(f"baseline    1 VM, 1 GPU: {ref * 1000:7.2f} ms")
    for name, pts in (("passthrough", passthrough), ("vgpu-proxy", vgpu), ("container", ctr)):
        for n, m in pts.items():
            print(f"{name:<11} N={n:<3}: {m * 1000:7.2f} ms  ({m / ref:.2f}x baseline)")

    fig, ax = plt.subplots(figsize=(7.5, 4.4), dpi=150)
    style = dict(lw=2, ms=7, mec="white", mew=2)
    ends = []                                          # (x, y, label) for the direct labels
    ns = sorted(vgpu)
    ax.plot(ns, [vgpu[n] for n in ns], color=BLUE, marker="o", label="vgpu-proxy (N VMs share 1 GPU)", zorder=4, **style)
    ends.append((ns[-1], vgpu[ns[-1]], "vgpu-proxy"))
    if passthrough:
        pns = sorted(passthrough)
        ax.plot(pns, [passthrough[n] for n in pns], color=ORANGE, marker="s",
                label="passthrough (N processes in 1 passthrough VM)", zorder=2, **style)
        ends.append((pns[-1], passthrough[pns[-1]], "passthrough"))
    if ctr:
        cns = sorted(ctr)
        ax.plot(cns, [ctr[n] for n in cns], color=GREEN, marker="^",
                label="container (N containers share 1 GPU)", zorder=3, **style)
        ends.append((cns[-1], ctr[cns[-1]], "container"))
    xs = sorted(set(ns) | set(ctr) | set(passthrough))
    # Flat: the same value at every N. Ends at the last N, so its label sits beside it.
    ax.hlines(ref, min(xs) - 0.3, xs[-1], color=RED, lw=2, ls=(0, (6, 4)),
              label="baseline (1 VM, 1 GPU, passthrough)", zorder=1)
    ends.append((xs[-1], ref, "baseline"))

    allys = list(vgpu.values()) + list(base.values()) + list(ctr.values())
    top = max(allys) * 1.15
    # Direct labels at the line ends, in text ink; the legend keeps identity off color alone.
    # Lines that run to the last N are labelled to the right, spread apart. A line
    # that stops earlier is labelled under its end, off the longer lines beside it.
    last = max(x for x, _, _ in ends)
    right = [e for e in ends if e[0] == last]
    for (x, y, name), ly in zip(right, spread([y for _, y, _ in right], gap=top * 0.045)):
        ax.annotate(f"{name} {y * 1000:.1f} ms", (x, y), xytext=(x + 0.25, ly), textcoords="data",
                    va="center", color=INK, fontsize=8.5)
    for x, y, name in (e for e in ends if e[0] != last):
        ax.annotate(f"{name} {y * 1000:.1f} ms", (x, y), xytext=(x + 0.15, y - top * 0.05), textcoords="data",
                    va="top", color=INK, fontsize=8.5)

    ax.set_title("Mean time to first token by N", color=INK, loc="left", fontsize=12)
    ax.set_xlabel("N: VMs (vgpu-proxy), processes in 1 VM (passthrough), containers", color=INK2, fontsize=9)
    ax.set_ylabel("TTFT (ms)", color=INK2)
    ax.yaxis.set_major_formatter(matplotlib.ticker.FuncFormatter(lambda v, _: f"{v * 1000:.0f}"))
    ax.set_xticks(xs)
    ax.set_xlim(min(xs) - 0.3, max(xs) + 2.2)          # room for the end labels
    ax.set_ylim(0, top)
    ax.grid(axis="y", color=GRID, lw=0.8)
    ax.set_axisbelow(True)
    for s in ("top", "right"):
        ax.spines[s].set_visible(False)
    for s in ("left", "bottom"):
        ax.spines[s].set_color(GRID)
    ax.tick_params(colors=INK2, length=0)
    ax.legend(frameon=False, loc="upper left", labelcolor=INK, fontsize=8.5)
    fig.text(0.01, 0.01, f"Each point: mean of {a.tries} tries per server, averaged over the N servers. "
             f"Data: {vgpu_csv.parent}", color=INK2, fontsize=7)
    fig.tight_layout(rect=(0, 0.03, 1, 1))
    fig.savefig(out)
    print(f"wrote {out}")


if __name__ == "__main__":
    main()
