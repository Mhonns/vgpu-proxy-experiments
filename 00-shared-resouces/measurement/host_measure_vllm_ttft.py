#!/usr/bin/env python3
"""Measure vLLM servers with `vllm bench serve`, from the host, all at the same time.

  python3 host_measure_vllm_ttft.py --targets 192.168.100.2:8000
  python3 host_measure_vllm_ttft.py --targets 127.0.0.1:8000,127.0.0.1:8001 --csv - > out.csv
  taskset -c 15,31 python3 host_measure_vllm_ttft.py --targets ... --raw-dir results/.../raw/vllm-N2

One `vllm bench serve` per server: the same code and options as the command
`vllm bench serve`, started from Python so that all of them can wait for each
other. Each first warms up its own server, then all start the measured requests
together. Each sends one request at a time (--max-concurrency 1) from the random
dataset (--seed, the same prompts for every server), with --ignore-eos and
temperature 0, like host_measure_ttft.py.

vLLM itself comes from a vLLM install on the host (--vllm-venv, default
~/vllm-venv; 00-shared-resouces/vllm/load_vllm.sh install). The client does not
use the GPU: it runs with no GPU visible.

CSV columns, one row per measured request:
  tries          1, 2, ... for each server
  ttft           time to first token, ms
  tpot           time per output token after the first, ms
  itl            mean time between tokens, ms
  e2el           whole request, ms
  input_tokens, output_tokens
  time_stamp     when the request was sent, UTC, ISO 8601
  server         1 for the first target, 2 for the next, ...
A server whose benchmark failed has no rows, and the exit code is then 1. The
summary (one "TTFT ms:" line per server, as host_measure_ttft.py) goes to stdout,
or to stderr with --csv -. vllm bench's own JSON and log for each server are kept
in --raw-dir.
"""
import argparse, csv, datetime, json, os, statistics, subprocess, sys, tempfile, threading, time, urllib.request
from pathlib import Path

p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
p.add_argument("--targets", required=True, help="servers as HOST:PORT, comma separated")
p.add_argument("--requests", type=int, default=50, help="measured requests per server (default 50)")
p.add_argument("--warmup", type=int, default=5, help="requests per server sent first and not counted (default 5)")
# Defaults below are the same as config.sh.
p.add_argument("--input-tokens", type=int, default=512)
p.add_argument("--output-tokens", type=int, default=128)
p.add_argument("--seed", type=int, default=0)
p.add_argument("--timeout", type=float, default=1800, help="seconds for the whole benchmark (default 1800)")
p.add_argument("--vllm-venv", default=os.environ.get("VLLM_CLIENT_VENV", os.path.expanduser("~/vllm-venv")),
               help="the vLLM install that runs vllm bench (default: $VLLM_CLIENT_VENV or ~/vllm-venv)")
p.add_argument("--raw-dir", help="keep vllm bench's JSON and log of each server here (default: a temporary folder)")
p.add_argument("--csv", help="write every request to this file; - for stdout (the summary then goes to stderr)")
args = p.parse_args()
if args.requests < 1:
    p.error("--requests must be at least 1")
python = Path(args.vllm_venv, "bin/python")
if not python.exists():
    sys.exit(f"error: no vLLM at {args.vllm_venv}; install it with: VENV={args.vllm_venv} 00-shared-resouces/vllm/load_vllm.sh install")

targets = []
for t in args.targets.split(","):
    host, _, port = t.strip().rpartition(":")
    if not host or not port.isdigit():
        p.error(f"--targets: not HOST:PORT: {t!r}")
    targets.append((host, int(port)))
if len(set(targets)) != len(targets):
    p.error("--targets: give each server once")
out = sys.stderr if args.csv == "-" else sys.stdout
noproxy = urllib.request.build_opener(urllib.request.ProxyHandler({}))

# Runs in the vLLM install. Parses the arguments exactly as `vllm bench serve`
# does, warms up, says "ready", waits for "go" on stdin, then runs the benchmark.
CHILD = r"""
import json, sys, urllib.request
from contextlib import redirect_stdout
from vllm.benchmarks.serve import add_cli_args, main
from vllm.utils.argparse_utils import FlexibleArgumentParser
p = FlexibleArgumentParser()
add_cli_args(p)
a = p.parse_args(sys.argv[2:])
url, model, n = a.base_url, a.model, int(sys.argv[1])
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
for _ in range(n):
    body = json.dumps({"model": model, "prompt": "hello " * a.random_input_len, "max_tokens": a.random_output_len,
                       "temperature": 0, "ignore_eos": True}).encode()
    opener.open(urllib.request.Request(url + "/v1/completions", body, {"Content-Type": "application/json"}), timeout=600).read()
print("ready", flush=True)
sys.stdin.readline()
with redirect_stdout(sys.stderr):
    main(a)
"""


def model_of(host, port):
    with noproxy.open(f"http://{host}:{port}/v1/models", timeout=10) as r:
        return json.load(r)["data"][0]["id"]


raw = Path(args.raw_dir) if args.raw_dir else Path(tempfile.mkdtemp(prefix="vllm-bench-"))
raw.mkdir(parents=True, exist_ok=True)
env = dict(os.environ, HIP_VISIBLE_DEVICES="", CUDA_VISIBLE_DEVICES="", ROCR_VISIBLE_DEVICES="",
           NO_PROXY="*", no_proxy="*", PYTHONUNBUFFERED="1", TOKENIZERS_PARALLELISM="false")
procs = []
for i, (host, port) in enumerate(targets, 1):
    model = model_of(host, port)
    bench = ["--backend", "vllm", "--base-url", f"http://{host}:{port}", "--endpoint", "/v1/completions",
             "--model", model, "--tokenizer", model,
             "--dataset-name", "random", "--random-input-len", str(args.input_tokens),
             "--random-output-len", str(args.output_tokens), "--random-range-ratio", "0",
             "--num-prompts", str(args.requests), "--max-concurrency", "1", "--request-rate", "inf",
             "--ignore-eos", "--temperature", "0", "--seed", str(args.seed), "--num-warmups", "0",
             "--ready-check-timeout-sec", "0", "--disable-tqdm",
             "--percentile-metrics", "ttft,tpot,itl,e2el", "--metric-percentiles", "50,95,99",
             "--save-result", "--save-detailed", "--result-dir", str(raw), "--result-filename", f"server{i}.json"]
    log = open(raw / f"server{i}.log", "w")
    procs.append((subprocess.Popen([python, "-I", "-c", CHILD, str(args.warmup), *bench], stdin=subprocess.PIPE,
                                   stdout=subprocess.PIPE, stderr=log, text=True, env=env), log))

# Wait until every server is warm, then start all of them.
deadline = time.monotonic() + args.timeout
ready = [False] * len(procs)


def wait_ready(k, proc):
    ready[k] = proc.stdout.readline().strip() == "ready"


threads = [threading.Thread(target=wait_ready, args=(k, pr), daemon=True) for k, (pr, _) in enumerate(procs)]
for t in threads:
    t.start()
for t in threads:
    t.join(max(0, deadline - time.monotonic()))
failed = {k + 1 for k, ok in enumerate(ready) if not ok}
for k, (pr, _) in enumerate(procs):
    if k + 1 in failed:
        pr.kill()
    else:
        pr.stdin.write("go\n")
        pr.stdin.flush()
# start_times are time.perf_counter(), which on Linux is the system-wide
# CLOCK_MONOTONIC: the same clock in every process.
wall = time.time() - time.perf_counter()
for k, (pr, log) in enumerate(procs):
    try:
        if pr.wait(max(1, deadline - time.monotonic())) != 0:
            failed.add(k + 1)
    except subprocess.TimeoutExpired:
        pr.kill()
        failed.add(k + 1)
    log.close()

rows, summary = [], []
for i, (host, port) in enumerate(targets, 1):
    f = raw / f"server{i}.json"
    if i in failed or not f.exists():
        failed.add(i)
        tail = (raw / f"server{i}.log").read_text(errors="replace").strip().splitlines()[-5:]
        summary.append(f"server {i} ({host}:{port}): FAILED\n    " + "\n    ".join(tail))
        continue
    r = json.loads(f.read_text())
    ok = [k for k, e in enumerate(r["errors"]) if not e]
    if len(ok) != args.requests:
        failed.add(i)
        summary.append(f"server {i} ({host}:{port}): only {len(ok)} of {args.requests} requests succeeded: "
                       + next(e for e in r["errors"] if e)[:300])
        continue
    order = sorted(ok, key=lambda k: r["start_times"][k])
    for n, k in enumerate(order, 1):
        ttft, lat, out_len, itl = r["ttfts"][k], r["latencies"][k], r["output_lens"][k], r["itls"][k]
        rows.append({
            "tries": n, "ttft": round(ttft * 1000, 3),
            "tpot": round((lat - ttft) / (out_len - 1) * 1000, 3) if out_len > 1 else "",
            "itl": round(statistics.fmean(itl) * 1000, 3) if itl else "",
            "e2el": round(lat * 1000, 3), "input_tokens": r["input_lens"][k], "output_tokens": out_len,
            "time_stamp": datetime.datetime.fromtimestamp(wall + r["start_times"][k], datetime.timezone.utc)
                          .isoformat(timespec="milliseconds").replace("+00:00", "Z"),
            "server": i})
    v = sorted(r["ttfts"][k] * 1000 for k in ok)
    pct = lambda q: v[min(len(v) - 1, int(q / 100 * len(v)))]
    summary.append(f"server {i} ({host}:{port}):\nTTFT ms: mean {statistics.fmean(v):.1f} p50 {pct(50):.1f} p95 {pct(95):.1f} "
                   f"p99 {pct(99):.1f} max {v[-1]:.1f} n {len(v)}\n"
                   f"    TPOT ms: mean {r['mean_tpot_ms']:.2f}  e2e ms: mean {r['mean_e2el_ms']:.0f}  "
                   f"output tokens/s: {r['output_throughput']:.1f}")

print("\n".join(summary), file=out)
done = [r for r in rows]
if done:
    starts = {}
    for r in done:
        t = datetime.datetime.fromisoformat(r["time_stamp"].replace("Z", "+00:00")).timestamp()
        lo, hi = starts.get(r["server"], (t, t))
        starts[r["server"]] = (min(lo, t), max(hi, t))
    together = min(h for _, h in starts.values()) - max(l for l, _ in starts.values())
    print(f"all {len(starts)} server(s) measured at the same time for {max(0, together):.0f} s", file=out)
print(f"vllm bench results and logs: {raw}", file=out)

if args.csv:
    cols = ["tries", "ttft", "tpot", "itl", "e2el", "input_tokens", "output_tokens", "time_stamp", "server"]
    f = sys.stdout if args.csv == "-" else open(args.csv, "w", newline="")
    w = csv.DictWriter(f, fieldnames=cols)
    w.writeheader()
    w.writerows(rows)
    f.flush()
sys.exit(1 if failed else 0)
