#!/usr/bin/env python3
# /// script
# requires-python = ">=3.10"
# dependencies = ["matplotlib"]
# ///
"""How evenly do N VMs, containers or processes share one GPU? Jain's fairness index by N.

    uv run fairness.py RESULT_DIR                  reads ttft-baseline.csv, ttft-container.csv
                                                   and ttft-vgpu-proxy.csv (those that exist)
    uv run fairness.py RESULT_DIR --from-host      reads the ttft-*-from-host.csv files instead
    uv run fairness.py RESULT_DIR --top 5          list more of the worst pairs

Writes RESULT_DIR/fairness.png and RESULT_DIR/fairness.md (-o NAME for other names),
and prints the report.

Jain's index of x1..xN is (x1 + ... + xN)^2 / (N * (x1^2 + ... + xN^2)). It is 1 when
all servers get the same, and 1/N when one server gets everything. Here x is the work
done by each server: its requests per second, counted only while all N servers were
busy (from the last server's first request to the first server's last one). All servers
ask for the same work, so this is each one's share of the GPU.

Jain's index averages over all N servers, so one badly treated server can hide in it
when N is large. The report therefore also gives the worst pair at each N: the best
server against the worst, e.g. "VM 3 / VM 2 = 3.49x".

When a day's file has several runs of the same N, the latest run is used. Every
server must have --tries requests (default 50), or the script stops.
"""
import argparse
import csv
import sys
from collections import defaultdict
from datetime import datetime
from pathlib import Path

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt

# The same color and marker for each environment as in latency.py.
ENVS = {  # file name: (name, what one server is, color, marker)
    "baseline": ("passthrough", "process", "#f47230", "s"),
    "container": ("container", "container", "#008a17", "^"),
    "vgpu-proxy": ("vgpu-proxy", "VM", "#257de0", "o"),
}
INK, INK2, GRID = "#191919", "#666666", "#e6e6e6"


def jain(xs):
    return sum(xs) ** 2 / (len(xs) * sum(x * x for x in xs))


def read(path):
    """{n: {server: [(try, sent in s), ...]}}, the latest run of each N."""
    runs = defaultdict(list)
    with open(path, newline="") as f:
        for row in csv.DictReader(f):
            try:
                key = int(row["n_vms"]), int(row["vm"])
                rec = (int(row["tries"]),
                       datetime.fromisoformat(row["time_stamp"].replace("Z", "+00:00")).timestamp())
            except (KeyError, TypeError, ValueError):
                continue                             # notes, blank lines
            if not runs[key] or rec[0] <= runs[key][-1][-1][0]:
                runs[key].append([])                 # tries starts again: a new run
            runs[key][-1].append(rec)
    by_n = defaultdict(dict)
    for (n, vm), rs in sorted(runs.items()):
        by_n[n][vm] = rs[-1]
    return by_n


def progress(recs, t):
    """Requests started by time t, counting the one in progress as a fraction."""
    for (i, a), (_, b) in zip(recs, recs[1:]):
        if a <= t <= b:
            return i + (t - a) / (b - a) if b > a else i
    return recs[0][0] if t < recs[0][1] else recs[-1][0]


def analyse(path, tries):
    out = {}
    for n, servers in read(path).items():
        if n < 2:
            continue                                 # one server is always fair
        if set(servers) != set(range(1, n + 1)) or any(len(r) != tries for r in servers.values()):
            sys.exit(f"error: {path}, N={n}: expected {tries} tries from each of {n} servers, "
                     f"got {({vm: len(r) for vm, r in servers.items()})}")
        start = max(r[0][1] for r in servers.values())
        end = min(r[-1][1] for r in servers.values())
        if end <= start:
            sys.exit(f"error: {path}, N={n}: the servers were never all busy at the same time")
        whole = max(r[-1][1] for r in servers.values()) - min(r[0][1] for r in servers.values())
        work = {vm: (progress(r, end) - progress(r, start)) / (end - start) for vm, r in servers.items()}
        hi, lo = max(work, key=work.get), min(work, key=work.get)
        out[n] = {
            "jain": jain(list(work.values())), "num": hi, "den": lo, "ratio": work[hi] / work[lo],
            "values": f"{work[hi]:.2f} vs {work[lo]:.2f} requests/s",
            "shared": end - start, "overlap": (end - start) / whole,
        }
    return out


def pair(env, m):
    unit = ENVS[env][1]
    return f"{unit} {m['num']} / {unit} {m['den']}"


def report(data, src, top):
    L = ["# Fairness between servers sharing one GPU", "", f"Data: `{src}`. Made by `fairness.py`.", "",
         "Jain's index: 1 = all servers get the same, 1/N = one server gets everything.", "",
         "Measured on work: requests/s of each server while all N were busy. Pair = most work / least work.", "",
         "## Least fair", "", "| Environment | N | Worst pair | Ratio | Values | Jain |", "|---|---|---|---|---|---|"]
    for env, d in data.items():
        for n in sorted(d, key=lambda n: -d[n]["ratio"])[:top]:
            m = d[n]
            L.append(f"| {ENVS[env][0]} | {n} | {pair(env, m)} | **{m['ratio']:.2f}x** | {m['values']} | {m['jain']:.3f} |")
    L += ["", "## Every N", "", "| Environment | N | Jain | Worst pair | All busy together |", "|---|---|---|---|---|"]
    for env, d in data.items():
        for n, m in sorted(d.items()):
            L.append(f"| {ENVS[env][0]} | {n} | {m['jain']:.3f} | {pair(env, m)} = {m['ratio']:.2f}x | {m['shared']:.0f} s ({m['overlap']:.0%}) |")
    return "\n".join(L) + "\n"


def plot(data, src, out):
    """Top: Jain's index. Bottom: the worst pair."""
    fig, axes = plt.subplots(2, 1, figsize=(7, 7), dpi=150, sharex=True)
    ns = sorted({n for d in data.values() for n in d})
    for ax, field in zip(axes, ("jain", "ratio")):
        for env, d in data.items():
            name, unit, color, marker = ENVS[env]
            xs = sorted(d)
            ax.plot(xs, [d[n][field] for n in xs], color=color, marker=marker, lw=2, ms=8, mec="white", mew=2,
                    label=f"{name} (N {'processes' if unit == 'process' else unit + 's'})", zorder=3)
        ax.axhline(1, color=INK2, lw=1.5, ls=(0, (6, 4)), zorder=1)
        # Label only the least fair point of the panel.
        v, n, env = (min if field == "jain" else max)(((d[n][field], n, env) for env, d in data.items() for n in d), key=lambda x: x[0])
        text = f"{v:.2f}" if field == "jain" else f"{v:.2f}x: {pair(env, data[env][n])}"
        ax.annotate(text, (n, v), xytext=(0, -9 if field == "jain" else 9), textcoords="offset points",
                    ha="center", va="top" if field == "jain" else "bottom", color=INK, fontsize=8.5)
        ax.grid(axis="y", color=GRID, lw=0.8)
        ax.set_axisbelow(True)
        for s in ("top", "right"):
            ax.spines[s].set_visible(False)
        for s in ("left", "bottom"):
            ax.spines[s].set_color(GRID)
        ax.tick_params(colors=INK2, length=0, labelsize=9)
        ax.set_xticks(ns)
    axes[0].set_title("Work done (requests/s)", color=INK, loc="left", fontsize=11)
    axes[1].set_xlabel("N servers sharing the GPU", color=INK2, fontsize=9)
    lowest = min(d[n]["jain"] for d in data.values() for n in d)
    axes[0].set_ylim(max(0, lowest - 0.05), 1.02)
    highest = max(d[n]["ratio"] for d in data.values() for n in d)
    axes[1].set_ylim(1 - 0.06 * (highest - 1), 1 + (highest - 1) * 1.12)
    axes[0].set_ylabel("Jain's index (1 = fair)", color=INK2, fontsize=9)
    axes[1].set_ylabel("Worst pair of servers (1x = fair)", color=INK2, fontsize=9)
    axes[1].yaxis.set_major_formatter(matplotlib.ticker.FuncFormatter(lambda v, _: f"{v:g}x"))
    fig.text(0.015, 0.965, "Fairness between servers sharing one GPU", color=INK, fontsize=13)
    h, lab = axes[0].get_legend_handles_labels()
    fig.legend(h, lab, loc="upper left", bbox_to_anchor=(0.005, 0.955), ncol=3, frameon=False, labelcolor=INK, fontsize=8.5, columnspacing=1.2)
    fig.text(0.015, 0.01, f"Dashed line: all servers get the same. Jain's axis does not start at 0. One run per point.\nData: {src}",
             color=INK2, fontsize=7.5)
    fig.tight_layout(rect=(0, 0.045, 1, 0.92))
    fig.savefig(out)


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("dir", type=Path, help="date folder with the ttft-*.csv files")
    p.add_argument("--from-host", action="store_true", help="read ttft-<environment>-from-host.csv")
    p.add_argument("--tries", type=int, default=50, help="requests per server at every N (default 50)")
    p.add_argument("--top", type=int, default=3, help="worst N to list per environment (default 3)")
    p.add_argument("-o", "--out", type=Path, help="output name without extension (default: DIR/fairness)")
    a = p.parse_args()
    suffix = "-from-host" if a.from_host else ""
    out = a.out or a.dir / f"fairness{suffix}"
    data = {}
    for env in ENVS:
        path = a.dir / f"ttft-{env}{suffix}.csv"
        if path.exists():
            d = analyse(path, a.tries)
            if d:
                data[env] = d
    if not data:
        sys.exit(f"error: no ttft-<environment>{suffix}.csv with N > 1 in {a.dir}")
    text = report(data, a.dir, a.top)
    png, md = Path(f"{out}.png"), Path(f"{out}.md")
    md.write_text(text)
    plot(data, a.dir, png)
    print(text)
    print(f"wrote {png} and {md}")


if __name__ == "__main__":
    main()
