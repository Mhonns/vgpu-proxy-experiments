#!/usr/bin/env python3
"""Measure time to first token (TTFT) of several llama.cpp or vLLM servers from one
machine (the host), all at the same time.

  python3 host_measure_ttft.py --targets 192.168.100.2:8000
  python3 host_measure_ttft.py --targets 10.0.0.2:8000,10.0.1.2:8000 --csv - > ttft.csv
  taskset -c 15,31 python3 host_measure_ttft.py --targets 127.0.0.1:8000,127.0.0.1:8001

--targets has no default on purpose: the containers listen on 127.0.0.1:8000 and up
on the host, so a default would measure them by mistake.

One process per server. Each sends one request at a time to its own server, the
same requests as measure_ttft.py (random token ids from --seed, ignore_eos,
temperature 0, streaming /v1/completions). All servers first get their warm-up
requests, then wait for each other, then start the measured requests together.

CSV columns: tries (1, 2, ... per server), ttft (milliseconds), time_stamp (when
the request was sent, UTC, ISO 8601), server (1 for the first target, 2 for the
next, ...). Warm-up requests are not in it. Rows of a server that failed are left
out, and the exit code is then 1. The summary (one "TTFT ms:" line per server,
then how long all servers were measured at the same time) goes to stdout, or to
stderr with --csv -.

Needs only Python, so this file can be copied to a machine on its own.
"""
import argparse, csv, datetime, http.client, json, multiprocessing as mp, random, sys, threading, time

p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
p.add_argument("--targets", required=True, help="servers as HOST:PORT, comma separated")
p.add_argument("--requests", type=int, default=50, help="measured requests per server (default 50)")
p.add_argument("--warmup", type=int, default=5, help="requests per server sent first and not counted (default 5)")
# Defaults below are the same as config.sh.
p.add_argument("--input-tokens", type=int, default=512)
p.add_argument("--output-tokens", type=int, default=128)
p.add_argument("--seed", type=int, default=0)
p.add_argument("--timeout", type=float, default=300, help="seconds without an answer before a server counts as failed (default 300)")
p.add_argument("--csv", help="write every TTFT to this file; - for stdout (the summary then goes to stderr)")
args = p.parse_args()
if args.requests < 1:
    p.error("--requests must be at least 1")

targets = []
for t in args.targets.split(","):
    host, _, port = t.strip().rpartition(":")
    if not host or not port.isdigit():
        p.error(f"--targets: not HOST:PORT: {t!r}")
    targets.append((host, int(port)))
if len(set(targets)) != len(targets):
    p.error("--targets: give each server once")


def request(host, port, method, path, body=None):
    conn = http.client.HTTPConnection(host, port, timeout=args.timeout)   # ignores http_proxy
    conn.request(method, path, body, {"Content-Type": "application/json"})
    resp = conn.getresponse()
    if resp.status != 200:
        raise RuntimeError(f"HTTP {resp.status}: {resp.read().decode(errors='replace')[:500]}")
    return resp


def ttft_ms(host, port, model, prompt):
    body = json.dumps({"model": model, "prompt": prompt, "max_tokens": args.output_tokens,
                       "temperature": 0, "ignore_eos": True, "stream": True})
    sent = datetime.datetime.now(datetime.timezone.utc)
    start = time.perf_counter()
    first = None
    for line in request(host, port, "POST", "/v1/completions", body):   # read to the end, so requests never overlap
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
    """Measure one server. Puts (idx, model, rows, start, end, synced, error) on out."""
    model, rows, start, synced = None, [], None, True
    try:
        model = json.load(request(host, port, "GET", "/v1/models"))["data"][0]["id"]
        rng = random.Random(args.seed)            # every server gets the same prompts
        prompts = lambda n: ([rng.randrange(1000, 50000) for _ in range(args.input_tokens)] for _ in range(n))
        for prompt in prompts(args.warmup):
            ttft_ms(host, port, model, prompt)
        try:
            barrier.wait(timeout=args.timeout)
        except threading.BrokenBarrierError:      # another server failed or is too slow: go on alone
            synced = False
        start = time.monotonic()                  # one clock for all processes on Linux
        for i, prompt in enumerate(prompts(args.requests), 1):
            ms, sent = ttft_ms(host, port, model, prompt)
            rows.append((i, f"{ms:.3f}", sent.isoformat(timespec="milliseconds").replace("+00:00", "Z")))
        out.put((idx, model, rows, start, time.monotonic(), synced, None))
    except Exception as e:                        # OSError, timeouts, HTTP and server errors
        barrier.abort()                           # do not keep the others waiting
        what = f"no answer ({e})" if isinstance(e, OSError) else str(e)
        out.put((idx, model, rows, start, time.monotonic(), synced, what))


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
        except Exception:                         # queue.Empty: check for a worker that died without a word
            for i, pr in enumerate(procs, 1):
                if i not in results and not pr.is_alive():
                    results[i] = (i, None, [], None, time.monotonic(), True, f"worker exited with code {pr.exitcode}")
    for pr in procs:
        pr.join()

    ok = [results[i] for i in sorted(results) if results[i][6] is None]
    failed = [results[i] for i in sorted(results) if results[i][6] is not None]

    def write_csv(f):
        w = csv.writer(f, lineterminator="\n")
        w.writerow(["tries", "ttft", "time_stamp", "server"])
        for idx, _, rows, *_ in ok:
            w.writerows((*row, idx) for row in rows)

    summ = sys.stdout
    if args.csv == "-":
        write_csv(sys.stdout)
        summ = sys.stderr
    elif args.csv:
        with open(args.csv, "w", newline="") as f:
            write_csv(f)

    models = sorted({r[1] for r in ok if r[1]})
    print(f"model:    {', '.join(models) or '?'}", file=summ)
    print(f"requests: {args.requests} per server ({args.input_tokens} tokens in, {args.output_tokens} out, "
          f"one at a time per server), {len(targets)} server(s) at the same time, from this machine", file=summ)
    for idx, _, rows, *_ in ok:
        v = [float(r[1]) for r in rows]
        print(f"server {idx} ({targets[idx - 1][0]}:{targets[idx - 1][1]}):", file=summ)
        print(f"TTFT ms:  mean {sum(v) / len(v):.1f}  p50 {percentile(v, 50):.1f}  p95 {percentile(v, 95):.1f}  "
              f"p99 {percentile(v, 99):.1f}  min {min(v):.1f}  max {max(v):.1f}", file=summ)
    if len(ok) > 1:
        both = min(r[4] for r in ok) - max(r[3] for r in ok)
        span = max(r[4] for r in ok) - min(r[3] for r in ok)
        print(f"overlap:  all {len(ok)} servers measured at the same time for {max(both, 0):.1f} s "
              f"of {span:.1f} s ({100 * max(both, 0) / span:.0f}%)", file=summ)
    if any(not r[5] for r in ok):
        print("warning:  the measured requests did not start together (another server failed or was too slow)", file=summ)
    for idx, _, rows, _, _, _, err in failed:
        print(f"error: server {idx} ({targets[idx - 1][0]}:{targets[idx - 1][1]}): {err} "
              f"(after {len(rows)} measured requests; its rows are left out)", file=sys.stderr)
    sys.exit(1 if failed or not ok else 0)
