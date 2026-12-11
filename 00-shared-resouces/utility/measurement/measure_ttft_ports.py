#!/usr/bin/env python3
"""Measure TTFT of several llama.cpp or vLLM servers on this machine, all at the same time.

For the baseline with N > 1: N servers share the GPU of one VM, one per port,
like N vgpu-proxy VMs share one GPU. Runs measure_ttft.py (it must be in the
same folder) once per port, all at once, and gathers their rows.
  python3 measure_ttft_ports.py --ports 8000-8003
  python3 measure_ttft_ports.py --ports 8000,8001 --input-tokens 512 --csv - > ttft.csv

Any other option goes to measure_ttft.py as it is (--requests, --seed, ...).
Every server gets the same options, so the same prompts, as every vgpu-proxy VM does.

CSV columns: measure_ttft.py's (tries, ttft in ms, time_stamp in UTC), then
server: 1 for the first port, 2 for the next, and so on. Rows of a server that
failed are left out, and the exit code is then 1.
"""
import argparse, csv, io, subprocess, sys
from pathlib import Path

p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
p.add_argument("--ports", required=True, help="ports, such as 8000-8007 or 8000,8001")
p.add_argument("--csv", help="write every TTFT to this file; - for stdout (the summary then goes to stderr)")
args, passthrough = p.parse_known_args()

ports = []
for part in args.ports.split(","):
    lo, _, hi = part.partition("-")
    try:
        ports += range(int(lo), int(hi or lo) + 1)
    except ValueError:
        p.error(f"--ports: not a port or range: {part!r}")
if not ports or len(set(ports)) != len(ports):
    p.error("--ports: give each port once")

tool = Path(__file__).with_name("measure_ttft.py")
if not tool.is_file():
    sys.exit(f"error: {tool} is missing; copy it next to this file")

# All at once: each measure_ttft.py sends its requests one at a time, to its own server.
procs = [subprocess.Popen([sys.executable, str(tool), "--port", str(port), *passthrough, "--csv", "-"],
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
         for port in ports]
results = [(proc, *proc.communicate()) for proc in procs]

out = sys.stderr if args.csv == "-" else sys.stdout
header, rows, means, failed = None, [], [], 0
for server, (port, (proc, stdout, stderr)) in enumerate(zip(ports, results), 1):
    print(f"## server {server} (port {port})", file=out)
    print(stderr.rstrip(), file=out)
    table = list(csv.reader(io.StringIO(stdout)))
    if proc.returncode != 0 or len(table) < 2:
        failed += 1
        continue
    header = header or table[0]
    if table[0] != header:
        sys.exit(f"error: server {server} wrote other columns: {table[0]}")
    rows += [row + [str(server)] for row in table[1:]]
    ttfts = [float(row[1]) for row in table[1:]]
    means.append(sum(ttfts) / len(ttfts))

if means:
    all_ttft = [float(row[1]) for row in rows]
    print(f"## all {len(means)} servers: mean of means {sum(means) / len(means):.1f}  "
          f"max {max(all_ttft):.1f}  ({len(rows)} requests)", file=out)
if failed:
    print(f"## {failed} of {len(ports)} servers gave no result", file=out)


def write_csv(f):
    w = csv.writer(f, lineterminator="\n")
    w.writerow(header + ["server"])
    w.writerows(rows)


if header and args.csv == "-":
    write_csv(sys.stdout)
elif header and args.csv:
    with open(args.csv, "w", newline="") as f:
        write_csv(f)
sys.exit(1 if failed else 0)
