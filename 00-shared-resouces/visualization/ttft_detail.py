#!/usr/bin/env python3
# /// script
# requires-python = ">=3.10"
# dependencies = ["matplotlib"]
# ///
"""Show where the time to first token goes, block by block, for each environment and N.

    uv run ttft_detail.py RESULT_DIR             reads ttft-detail-baseline.csv,
                                                 ttft-detail-container.csv and
                                                 ttft-detail-vgpu-proxy.csv (those that exist)
    uv run ttft_detail.py RESULT_DIR --max-n 4   leave out N above 4

Writes ttft-detail.png (stacked bars) and ttft-detail.md (every block) to RESULT_DIR.
Each number is the mean over the requests of a server, then over the N servers. The
blocks add up to the TTFT; host_measure_ttft_detail.py describes them. In the chart,
the four small ones (network, receive, sample, send) are one segment.

When a file has several runs of the same N (run.sh adds rows; tries starts again at
1), the latest run is used.
"""
import argparse
import csv
import sys
from collections import defaultdict
from pathlib import Path

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt

# In the order they happen.
BLOCKS = ["network", "receive", "prefill_cpu", "checkpoint", "gpu_wait", "sample", "send"]
EXTRA = ["gpu_total", "hip_launch"]
# Chart segments, bottom to top. Categorical slots 1 to 4 of the dataviz default palette.
SEGMENTS = [("Wait for the GPU", ["gpu_wait"], "#257de0"),
            ("Prefill on the CPU (graph to HIP calls)", ["prefill_cpu"], "#f47230"),
            ("Context checkpoint", ["checkpoint"], "#00b894"),
            ("Network, receive, sample, send", ["network", "receive", "sample", "send"], "#f2a600")]
ENVS = [("baseline", "Baseline (N processes in 1 VM)"), ("container", "Container"), ("vgpu-proxy", "vgpu-proxy")]
INK, INK2, GRID = "#191919", "#666666", "#e6e6e6"


def read(path, max_n):
    """{n: {column: mean ms}}, from the latest run of each server."""
    runs = defaultdict(list)                          # (n, vm) -> [rows of run 1, rows of run 2, ...]
    with open(path, newline="") as f:
        for row in csv.DictReader(f):
            key, t = (int(row["n_vms"]), int(row["vm"])), int(row["tries"])
            if not runs[key] or t <= int(runs[key][-1][-1]["tries"]):
                runs[key].append([])
            runs[key][-1].append(row)
    out = {}
    for n in sorted({n for n, _ in runs}):
        if max_n and n > max_n:
            continue
        missing = [vm for vm in range(1, n + 1) if (n, vm) not in runs]
        if missing:
            print(f"warning: {path}: N={n} has no rows for server(s) {missing}; left out", file=sys.stderr)
            continue
        means = defaultdict(list)
        for vm in range(1, n + 1):
            rows = runs[n, vm][-1]
            for c in ["ttft", *BLOCKS, *EXTRA]:
                v = [float(r[c]) for r in rows if r[c] != ""]
                if v:
                    means[c].append(sum(v) / len(v))
        out[n] = {c: sum(v) / len(v) for c, v in means.items()}
    return out


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("dir", type=Path, help="date folder with the ttft-detail-*.csv files")
    p.add_argument("--max-n", type=int, help="leave out N above this")
    a = p.parse_args()
    data = []
    for env, title in ENVS:
        path = a.dir / f"ttft-detail-{env}.csv"
        if path.exists() and (d := read(path, a.max_n)):
            data.append((env, title, d))
    if not data:
        sys.exit(f"error: no ttft-detail-<environment>.csv with rows in {a.dir}")

    with open(a.dir / "ttft-detail.md", "w") as f:
        f.write("# Where the time to first token goes\n\nMean ms per request, averaged over the N servers. "
                "The blocks add up to TTFT. `gpu_total` and `hip_launch` overlap them.\n")
        for env, title, d in data:
            f.write(f"\n## {title}\n\n| N | " + " | ".join(BLOCKS) + " | **ttft** | " + " | ".join(EXTRA) + " |\n"
                    + "|---:" * (len(BLOCKS) + len(EXTRA) + 2) + "|\n")
            for n, m in d.items():
                f.write(f"| {n} | " + " | ".join(f"{m[b]:.2f}" for b in BLOCKS) + f" | **{m['ttft']:.2f}** | "
                        + " | ".join(f"{m[e]:.2f}" if e in m else "-" for e in EXTRA) + " |\n")

    fig, axes = plt.subplots(1, len(data), figsize=(max(6.5, 4.2 * len(data)), 4.8), dpi=150, sharey=True, squeeze=False)
    top = max(m["ttft"] for _, _, d in data for m in d.values())
    for ax, (env, title, d) in zip(axes[0], data):
        ns = list(d)
        xs = range(len(ns))
        base = [0.0] * len(ns)
        for label, cols, color in SEGMENTS:
            h = [sum(d[n][c] for c in cols) for n in ns]
            ax.bar(xs, h, 0.62, bottom=base, color=color, edgecolor="white", linewidth=1, label=label)
            base = [b + v for b, v in zip(base, h)]
        for x, n in zip(xs, ns):
            ax.text(x, d[n]["ttft"] + top * 0.015, f"{d[n]['ttft']:.0f}", ha="center", color=INK, fontsize=8.5)
        ax.set_title(title, color=INK, loc="left", fontsize=10.5)
        ax.set_xticks(xs, [str(n) for n in ns])
        ax.set_xlim(-0.6, max(len(ns), 3) - 0.4)
        ax.set_xlabel("N", color=INK2, fontsize=9)
        ax.set_ylim(0, top * 1.1)
        ax.grid(axis="y", color=GRID, lw=0.8)
        ax.set_axisbelow(True)
        for s in ("top", "right", "left"):
            ax.spines[s].set_visible(False)
        ax.spines["bottom"].set_color(GRID)
        ax.tick_params(colors=INK2, length=0)
    axes[0][0].set_ylabel("Mean TTFT (ms)", color=INK2)
    fig.suptitle("Where the time to first token goes", color=INK, x=0.01, ha="left", fontsize=12.5)
    handles, labels = axes[0][0].get_legend_handles_labels()
    fig.legend(handles[::-1], labels[::-1], frameon=False, loc="upper left", bbox_to_anchor=(0.0, 0.945),
               ncols=2 if len(data) < 3 else 4, labelcolor=INK, fontsize=8.5)
    fig.tight_layout(rect=(0, 0, 1, 0.86 if len(data) < 3 else 0.91))
    fig.savefig(a.dir / "ttft-detail.png")
    print(f"wrote {a.dir}/ttft-detail.png and ttft-detail.md")


if __name__ == "__main__":
    main()
