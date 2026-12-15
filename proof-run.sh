#!/usr/bin/env bash
# Proof: why is the context checkpoint faster on vgpu-proxy than on the baseline?
# Runs the same llama-server in the baseline VM and changes only how it copies the
# checkpoint from the GPU to the CPU (the modes: 00-shared-resouces/measurement/checkpoint_copy.c).
#
#   ./proof-run.sh                                   # about 25 min
#   N_LIST=8 ROUNDS=1 MODES="pageable pinned-each" ./proof-run.sh
#
# First start the baseline VM and build llama.cpp in it: ./run.sh ... --m ttft baseline
# Results: results/<platform>/<dd-mm-yyyy>-<x>-proof/ (x: the next free number)
#   proof.csv    mean ms of each block, one line per N and mode
#   raw.csv      every request
# It uses its own servers (ports from 8100) and stops only those. Other servers in the
# VM stay up; stop them first for cleaner numbers.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
N_LIST="${N_LIST:-1 8}"                          # servers measured at the same time
ROUNDS="${ROUNDS:-2}"                            # every round runs all modes in turn
REQUESTS="${REQUESTS:-12}"                       # per server, mode and round
MODES="${MODES:-pageable same-stream pinned-each pinned-once}"
PLATFORM="${PLATFORM:-amd-r9700}"
source 01-baseline/vm.conf                       # GUEST_IP, and config.sh
TOOLS=00-shared-resouces/measurement
vm() { 01-baseline/ssh_vm.sh "$@"; }

MAX_N=0; for n in $N_LIST; do (( n <= MAX_N )) || MAX_N=$n; done
PORTS=($(seq 8100 $((8099 + MAX_N))))
vm 'test -x llama.cpp/build/bin/llama-server' </dev/null || die "no baseline VM with llama.cpp; run ./run.sh ... --m ttft baseline first"
vm 'test ! -e proof' </dev/null || die "~/proof exists in the VM: another proof-run is running, or one was killed"
echo "other llama-servers in the VM: $(vm 'pgrep -c llama-server || true' </dev/null)"

# ---- result folder ----
day="$(TZ="$RESULTS_TZ" date +%d-%m-%Y)"
x=0; while compgen -G "results/$PLATFORM/$day-$x-*" >/dev/null; do x=$((x + 1)); done
OUT="results/$PLATFORM/$day-$x-proof"
mkdir -p "$OUT"
echo "results: $OUT"

# ---- start the servers ----
trap 'vm "cd proof && kill \$(cat pids); sleep 5; rm -rf ~/proof" </dev/null || true' EXIT
tar -C "$TOOLS" -c ttft_trace.c checkpoint_copy.c | vm 'mkdir proof && tar -C proof -x && touch proof/pids'
vm "bash -s ${PORTS[*]}" <<'VM'
set -e
cd ~/proof
gcc -O2 -shared -fPIC -o trace.so ttft_trace.c -ldl
gcc -O2 -shared -fPIC -o copy.so checkpoint_copy.c -ldl
echo pageable > mode
for port; do
    LD_PRELOAD="$PWD/trace.so:$PWD/copy.so" TTFT_TRACE_FILE="$PWD/$port.tsv" COPY_MODE_FILE="$PWD/mode" \
        setsid nohup ~/llama.cpp/build/bin/llama-server -m ~/llama.cpp/models/Qwen3.5-0.8B-Q8_0.gguf \
        --host 0.0.0.0 --port "$port" -ngl 99 -np 4 -c 8192 --no-cache-prompt --cache-ram 0 > "$port.log" 2>&1 < /dev/null &
    echo $! >> pids
    for _ in $(seq 60); do curl -sf --noproxy '*' "http://127.0.0.1:$port/health" >/dev/null && continue 2; sleep 1; done
    tail -5 "$port.log"; echo "error: the server on port $port did not start" >&2; exit 1
done
VM

# ---- measure ----
for n in $N_LIST; do
    targets=(); traces=()
    for port in "${PORTS[@]:0:n}"; do
        targets+=("$GUEST_IP:$port")
        traces+=(--trace-cmd "01-baseline/ssh_vm.sh cat proof/$port.tsv")
    done
    for round in $(seq "$ROUNDS"); do
        for mode in $MODES; do
            echo "== N=$n round $round: $mode"
            vm "echo $mode > proof/mode" </dev/null
            ${CLIENT_CPUS:+taskset -c "$CLIENT_CPUS"} python3 "$TOOLS/host_measure_ttft_detail.py" \
                --targets "$(IFS=,; echo "${targets[*]}")" "${traces[@]}" --requests "$REQUESTS" \
                --input-tokens "$INPUT_TOKENS" --output-tokens "$OUTPUT_TOKENS" --seed "$SEED" \
                --csv "$OUT/part.csv" | grep '^TTFT'
            [[ -s $OUT/raw.csv ]] || sed -n '1s/^/n,mode,round,/p' "$OUT/part.csv" > "$OUT/raw.csv"
            sed "1d; s/^/$n,$mode,$round,/" "$OUT/part.csv" >> "$OUT/raw.csv"
            rm "$OUT/part.csv"
        done
    done
done

# ---- proof.csv: the mean of each block ----
python3 - "$OUT" <<'PY'
import csv, sys
blocks = ["ttft", "network", "receive", "prefill_cpu", "checkpoint", "gpu_wait", "sample", "send"]
groups = {}
for r in csv.DictReader(open(f"{sys.argv[1]}/raw.csv")):
    groups.setdefault((r["n"], r["mode"]), []).append(r)
with open(f"{sys.argv[1]}/proof.csv", "w", newline="") as f:
    w = csv.writer(f, lineterminator="\n")
    w.writerow(["n", "mode", "requests", *blocks])
    for (n, mode), rows in groups.items():
        w.writerow([n, mode, len(rows), *(f"{sum(float(r[b]) for r in rows) / len(rows):.2f}" for b in blocks)])
PY
echo; column -s, -t "$OUT/proof.csv"
echo; echo "saved: $OUT/proof.csv, $OUT/raw.csv"
