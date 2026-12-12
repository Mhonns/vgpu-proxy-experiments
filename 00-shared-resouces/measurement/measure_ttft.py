#!/usr/bin/env python3
"""Measure time to first token (TTFT) of the vLLM or llama.cpp server on this machine.

Run it in the VM, while load_vllm.sh or load_llamacpp.sh is serving in another shell:
  python3 measure_ttft.py
  python3 measure_ttft.py --requests 200 --csv ttft.csv
  python3 measure_ttft.py --csv - > ttft.csv      # CSV on stdout, summary on stderr

CSV columns: tries (1, 2, ...), ttft (milliseconds), time_stamp (when the request
was sent, UTC, ISO 8601). Warm-up requests are not in it.

Sends one request at a time and times from sending it to the first streamed token.
Needs only Python, so this file can be copied to a machine on its own.
"""
import argparse, csv, datetime, http.client, json, random, sys, time

p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
p.add_argument("--port", type=int, default=8000)
p.add_argument("--requests", type=int, default=50, help="measured requests (default 50)")
p.add_argument("--warmup", type=int, default=5, help="requests sent first and not counted (default 5)")
# Defaults below are the same as config.sh.
p.add_argument("--input-tokens", type=int, default=512)
p.add_argument("--output-tokens", type=int, default=128)
p.add_argument("--seed", type=int, default=0)
p.add_argument("--csv", help="write every TTFT to this file; - for stdout (the summary then goes to stderr)")
args = p.parse_args()
if args.requests < 1:
    p.error("--requests must be at least 1")


def request(method, path, body=None):
    conn = http.client.HTTPConnection("127.0.0.1", args.port, timeout=300)   # ignores http_proxy
    conn.request(method, path, body, {"Content-Type": "application/json"})
    resp = conn.getresponse()
    if resp.status != 200:
        raise SystemExit(f"error: HTTP {resp.status}: {resp.read().decode(errors='replace')[:500]}")
    return resp


def ttft_ms(model, prompt):
    body = json.dumps({"model": model, "prompt": prompt, "max_tokens": args.output_tokens,
                       "temperature": 0, "ignore_eos": True, "stream": True})
    sent = datetime.datetime.now(datetime.timezone.utc)
    start = time.perf_counter()
    first = None
    for line in request("POST", "/v1/completions", body):      # read to the end, so requests never overlap
        if not line.startswith(b"data: ") or line.startswith(b"data: [DONE]"):
            continue
        now = time.perf_counter()
        data = json.loads(line[6:])
        if "error" in data:
            raise SystemExit(f"error: {data['error']}")
        if first is None and data.get("choices"):
            first = now
    if first is None:
        raise SystemExit("error: the server sent no token")
    return (first - start) * 1000, sent


def percentile(values, q):                                     # linear interpolation, like numpy
    values = sorted(values)
    k = (len(values) - 1) * q / 100
    low = int(k)
    high = min(low + 1, len(values) - 1)
    return values[low] + (values[high] - values[low]) * (k - low)


try:
    model = json.load(request("GET", "/v1/models"))["data"][0]["id"]
    rng = random.Random(args.seed)
    results, stamps = [], []
    for i in range(args.warmup + args.requests):
        # Random token ids: an exact length, and no two prompts share vLLM's prefix cache.
        ms, sent = ttft_ms(model, [rng.randrange(1000, 50000) for _ in range(args.input_tokens)])
        if i >= args.warmup:
            results.append(ms)
            stamps.append(sent.isoformat(timespec="milliseconds").replace("+00:00", "Z"))
except OSError as e:
    raise SystemExit(f"error: no answer from the server on port {args.port} ({e}); is load_vllm.sh or load_llamacpp.sh running?")

def write_csv(f):
    w = csv.writer(f, lineterminator="\n")
    w.writerow(["tries", "ttft", "time_stamp"])
    w.writerows((i, f"{ms:.3f}", ts) for i, (ms, ts) in enumerate(zip(results, stamps), 1))


out = sys.stdout
if args.csv == "-":
    write_csv(sys.stdout)
    out = sys.stderr
elif args.csv:
    with open(args.csv, "w", newline="") as f:
        write_csv(f)

print(f"model:    {model}", file=out)
print(f"requests: {len(results)} ({args.input_tokens} tokens in, {args.output_tokens} out, one at a time)", file=out)
print(f"TTFT ms:  mean {sum(results) / len(results):.1f}  p50 {percentile(results, 50):.1f}  "
      f"p95 {percentile(results, 95):.1f}  p99 {percentile(results, 99):.1f}  "
      f"min {min(results):.1f}  max {max(results):.1f}", file=out)
