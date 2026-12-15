#!/usr/bin/env python3
"""Measure how long each block of the time to first token (TTFT) takes, for several
llama.cpp servers at the same time, from one machine (the host).

  python3 host_measure_ttft_detail.py --targets 127.0.0.1:8000,127.0.0.1:8001 \\
      --trace-cmd 'podman exec ctr-1 cat ttft-trace-8000.tsv' \\
      --trace-cmd 'podman exec ctr-2 cat ttft-trace-8001.tsv'

The requests are those of host_measure_ttft.py: the same prompts, one at a time per
server, all servers started together after the warm-up. Each also has an X-TTFT-Id
header. The servers must run with TTFT_TRACE=1 (load_llamacpp.sh), which records the
blocks of each request in a file. --trace-cmd prints that file; give one for each
target, in the same order. They run after the last request.

The blocks follow each other, so they add up to ttft. All columns are ms:
  ttft         send the request -> first token, on the client
  network      ttft minus the server's time: connect, HTTP both ways, the client
  receive      the request arrives -> the first batch is submitted (parse JSON, slot)
  prefill_cpu  the CPU builds the graph and calls HIP, until the sampler starts,
               without the two below
  checkpoint   the server saves its context in the middle of the prompt
  gpu_wait     the CPU waits for the GPU (hipStreamSynchronize)
  sample       pick the first token
  send         first token -> its SSE chunk is sent
Not blocks (they overlap the ones above, so do not add them):
  gpu_total    first to last kernel on the GPU, summed over the batches. With other
               tenants it includes their turns on the GPU. Empty: not measured
  hip_launch   time inside the HIP launch calls, part of prefill_cpu
  launches     how many launch calls
  batches      how many batches the prompt was split into
Then time_stamp (when the request was sent, UTC) and server (1 for the first target).

Exit code 1 if a server failed, or if its trace lacks a request.
"""
import argparse, csv, datetime, http.client, json, multiprocessing as mp, queue, random, subprocess, sys, threading, time, uuid

BLOCKS = ["network", "receive", "prefill_cpu", "checkpoint", "gpu_wait", "sample", "send"]
EXTRA = ["gpu_total", "hip_launch", "launches", "batches"]

p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
p.add_argument("--targets", required=True, help="servers as HOST:PORT, comma separated")
p.add_argument("--trace-cmd", action="append", default=[], help="shell command that prints a target's trace; one per target")
p.add_argument("--requests", type=int, default=50, help="measured requests per server (default 50)")
p.add_argument("--warmup", type=int, default=5, help="requests per server sent first and not counted (default 5)")
# Defaults below are the same as config.sh.
p.add_argument("--input-tokens", type=int, default=512)
p.add_argument("--output-tokens", type=int, default=128)
p.add_argument("--seed", type=int, default=0)
p.add_argument("--timeout", type=float, default=300, help="seconds without an answer before a server counts as failed (default 300)")
p.add_argument("--csv", help="write the rows to this file; - for stdout (the summary then goes to stderr)")
args = p.parse_args()
targets = []
for t in args.targets.split(","):
    host, _, port = t.strip().rpartition(":")
    if not host or not port.isdigit():
        p.error(f"--targets: not HOST:PORT: {t!r}")
    targets.append((host, int(port)))
if len(set(targets)) != len(targets):
    p.error("--targets: give each server once")
if len(args.trace_cmd) != len(targets):
    p.error(f"{len(targets)} target(s) need {len(targets)} --trace-cmd, got {len(args.trace_cmd)}")
if args.requests < 1 or args.output_tokens < 2:
    p.error("--requests must be at least 1 and --output-tokens at least 2")
RUN = uuid.uuid4().hex[:8]                        # ids of this run, so an older trace never matches


def request(host, port, method, path, body=None, rid=None):
    conn = http.client.HTTPConnection(host, port, timeout=args.timeout)   # ignores http_proxy
    headers = {"Content-Type": "application/json"}
    if rid:
        headers["X-TTFT-Id"] = rid
    conn.request(method, path, body, headers)
    resp = conn.getresponse()
    if resp.status != 200:
        raise RuntimeError(f"HTTP {resp.status}: {resp.read().decode(errors='replace')[:500]}")
    return resp


def ttft_ms(host, port, model, prompt, rid):      # timed exactly as in host_measure_ttft.py
    body = json.dumps({"model": model, "prompt": prompt, "max_tokens": args.output_tokens,
                       "temperature": 0, "ignore_eos": True, "stream": True})
    sent = datetime.datetime.now(datetime.timezone.utc)
    start = time.perf_counter()
    first = None
    for line in request(host, port, "POST", "/v1/completions", body, rid):
        if not line.startswith(b"data: ") or line.startswith(b"data: [DONE]"):
            continue
        now = time.perf_counter()
        data = json.loads(line[6:])
        if "error" in data:
            raise RuntimeError(f"server error: {data['error']}")
        if first is None and data.get("choices"):
            first = now
    if first is None:
        raise RuntimeError("the server sent no token")
    return (first - start) * 1000, sent


def worker(idx, host, port, barrier, out):
    """Measure one server. Puts (idx, rows, start, end, synced, error) on out."""
    rows, start, synced = [], None, True
    try:
        model = json.load(request(host, port, "GET", "/v1/models"))["data"][0]["id"]
        rng = random.Random(args.seed)            # every server gets the same prompts
        prompts = lambda n: ([rng.randrange(1000, 50000) for _ in range(args.input_tokens)] for _ in range(n))
        for i, prompt in enumerate(prompts(args.warmup), 1):
            ttft_ms(host, port, model, prompt, f"{RUN}-w{i}")
        try:
            barrier.wait(timeout=args.timeout)
        except threading.BrokenBarrierError:      # another server failed or is too slow: go on alone
            synced = False
        start = time.monotonic()
        for i, prompt in enumerate(prompts(args.requests), 1):
            ms, sent = ttft_ms(host, port, model, prompt, f"{RUN}-{i}")
            rows.append((i, ms, sent.isoformat(timespec="milliseconds").replace("+00:00", "Z")))
        out.put((idx, rows, start, time.monotonic(), synced, None))
    except Exception as e:
        barrier.abort()
        out.put((idx, rows, start, time.monotonic(), synced, f"no answer ({e})" if isinstance(e, OSError) else str(e)))


def join_trace(idx, rows):
    """One dict per request: the client's ttft with the server's blocks."""
    r = subprocess.run(args.trace_cmd[idx - 1], shell=True, capture_output=True, text=True, timeout=60, stdin=subprocess.DEVNULL)
    if r.returncode:
        raise RuntimeError(f"no trace ({r.stderr.strip()[-200:]}); was the server started with TTFT_TRACE=1?")
    trace = {t["id"]: t for t in csv.DictReader(r.stdout.splitlines(), delimiter="\t")}
    out = []
    for i, ms, sent in rows:
        t = trace.get(f"{RUN}-{i}")
        if t is None:
            raise RuntimeError(f"its trace has no request {i} of this run")
        if int(t["launches"]) == 0 or float(t["gpu_wait"]) == 0:
            raise RuntimeError(f"request {i}: no HIP launch or no GPU wait was seen; the blocks would be wrong")
        row = {"tries": i, "ttft": ms, "network": ms - float(t["server_total"]), "time_stamp": sent, "server": idx}
        row.update({k: float(t[k]) for k in BLOCKS[1:] + ["gpu_total", "hip_launch"]})
        row.update({k: int(t[k]) for k in ("launches", "batches")})
        if row["gpu_total"] < 0:
            row["gpu_total"] = ""
        out.append(row)
    return out


def percentile(values, q):                       # linear interpolation, like numpy
    values = sorted(values)
    k = (len(values) - 1) * q / 100
    low = int(k)
    high = min(low + 1, len(values) - 1)
    return values[low] + (values[high] - values[low]) * (k - low)


if __name__ == "__main__":
    ctx = mp.get_context("fork")
    barrier, out = ctx.Barrier(len(targets)), ctx.Queue()
    procs = [ctx.Process(target=worker, args=(i, h, pt, barrier, out), daemon=True)
             for i, (h, pt) in enumerate(targets, 1)]
    for pr in procs:
        pr.start()
    results = {}
    while len(results) < len(procs):              # results before join: a full queue would block the worker
        try:
            r = out.get(timeout=5)
            results[r[0]] = r
        except queue.Empty:                       # check for a worker that died without a word
            for i, pr in enumerate(procs, 1):
                if i not in results and not pr.is_alive():
                    results[i] = (i, [], None, time.monotonic(), True, f"worker exited with code {pr.exitcode}")
    for pr in procs:
        pr.join()

    ok, failed = {}, {}
    for i in sorted(results):
        err = results[i][5]
        if err is None:
            try:
                ok[i] = join_trace(i, results[i][1])
            except Exception as e:
                err = str(e)
        if err is not None:
            failed[i] = err

    cols = ["tries", "ttft", *BLOCKS, *EXTRA, "time_stamp", "server"]

    def write_csv(f):
        w = csv.DictWriter(f, cols, lineterminator="\n")
        w.writeheader()
        for rows in ok.values():
            for r in rows:
                w.writerow({k: f"{v:.3f}" if isinstance(v, float) else v for k, v in r.items()})

    summ = sys.stdout
    if args.csv == "-":
        write_csv(sys.stdout)
        summ = sys.stderr
    elif args.csv:
        with open(args.csv, "w", newline="") as f:
            write_csv(f)

    print(f"requests: {args.requests} per server ({args.input_tokens} tokens in, {args.output_tokens} out, "
          f"one at a time per server), {len(targets)} server(s) at the same time, from this machine", file=summ)
    mean = lambda rows, k: sum(r[k] for r in rows) / len(rows)
    for i, rows in ok.items():
        v = [r["ttft"] for r in rows]
        print(f"server {i} ({targets[i - 1][0]}:{targets[i - 1][1]}):", file=summ)
        print(f"TTFT ms:  mean {mean(rows, 'ttft'):.1f}  p50 {percentile(v, 50):.1f}  p95 {percentile(v, 95):.1f}  "
              f"p99 {percentile(v, 99):.1f}  min {min(v):.1f}  max {max(v):.1f}", file=summ)
    if ok:
        rows = [r for rs in ok.values() for r in rs]
        total = mean(rows, "ttft")
        print(f"blocks, mean of {len(ok)} server(s):", file=summ)
        for b in BLOCKS:
            print(f"  {b:<12}{mean(rows, b):9.3f} ms  {100 * mean(rows, b) / total:5.1f}%", file=summ)
        print(f"  {'= ttft':<12}{total:9.3f} ms", file=summ)
        gpu = [r["gpu_total"] for r in rows if r["gpu_total"] != ""]
        print(f"  gpu_total {sum(gpu) / len(gpu):.3f} ms" if gpu else "  gpu_total not measured", end="", file=summ)
        print(f", hip_launch {mean(rows, 'hip_launch'):.3f} ms in {mean(rows, 'launches'):.0f} launches, "
              f"{mean(rows, 'batches'):.1f} batches (these overlap the blocks)", file=summ)
    done = [results[i] for i in ok]
    if len(done) > 1:
        both, span = min(r[3] for r in done) - max(r[2] for r in done), max(r[3] for r in done) - min(r[2] for r in done)
        print(f"overlap:  all {len(done)} servers measured at the same time for {max(both, 0):.1f} s "
              f"of {span:.1f} s ({100 * max(both, 0) / span:.0f}%)", file=summ)
    if any(not r[4] for r in done):
        print("warning:  the measured requests did not start together (another server failed or was too slow)", file=summ)
    for i, err in failed.items():
        print(f"error: server {i} ({targets[i - 1][0]}:{targets[i - 1][1]}): {err} (its rows are left out)", file=sys.stderr)
    sys.exit(1 if failed or not ok else 0)
