#!/usr/bin/env bash
# Build llama.cpp for AMD GPUs and download the model (first run only), then serve it.
# Works in the baseline VM and in vgpu-proxy VMs.
#   ./load_llamacpp.sh            install if needed, then serve on port 8000
#   ./load_llamacpp.sh install    install only
#   ./load_llamacpp.sh version    the build and model in use, and whether they match the pins
# Override from the environment, e.g. PORT=8001 ./load_llamacpp.sh
# TTFT_TRACE=1 also times the blocks of each request (run.sh --m ttft-detail): it needs
# ttft_trace.c in the same folder, and writes ~/ttft-trace-PORT.tsv.
set -euo pipefail
die() { echo "error: $*" >&2; exit 1; }

# This file is copied to other machines on its own, so the settings are all here.
LLAMA_COMMIT="${LLAMA_COMMIT:-a34de8618b25dfc32ee43749db47d767a9f0a25d}"   # tag b12015
GPU_ARCH="${GPU_ARCH:-gfx1201}"                  # R9700; the VM cannot detect it itself
MODEL_REPO="${MODEL_REPO:-unsloth/Qwen3.5-0.8B-GGUF}"
MODEL_FILE="${MODEL_FILE:-Qwen3.5-0.8B-Q8_0.gguf}"
MODEL_REV="${MODEL_REV:-6ab461498e2023f6e3c1baea90a8f0fe38ab64d0}"   # newer GGUFs need a newer llama.cpp; set MODEL_REV=main with another MODEL_REPO
MODEL_SHA256="${MODEL_SHA256-0ad885ffd4bb022fc4f0d33a3308fa108ef8613159d3b3a67e23abca056b7a6c}"   # empty: no check (for another model)
CTX="${CTX:-2048}"                               # tokens per request: prompt + output
PARALLEL="${PARALLEL:-4}"                        # requests served at the same time
PORT="${PORT:-8000}"                             # same as vLLM, so measure_ttft.py needs no --port
DIR="${DIR:-$HOME/llama.cpp}"
BIN="$DIR/build/bin/llama-server"
MODEL="$DIR/models/$MODEL_FILE"
# What an install was made from. A different one means rebuild and download again,
# so every VM, old or new, serves exactly the pinned build and model.
PIN="llama_cpp=$LLAMA_COMMIT gpu=$GPU_ARCH model=$MODEL_REPO/$MODEL_FILE@$MODEL_REV"

install() {
    [[ -f $DIR/.installed && $(cat "$DIR/.installed") == "$PIN" ]] && return
    if [[ -e $DIR/.installed ]]; then
        echo "installed from other pins ($(cat "$DIR/.installed")); installing again" >&2
        rm -rf "$DIR/build" "$MODEL" "$DIR/.installed"
    fi
    (( $(df --output=avail -BG "$HOME" | tail -1 | tr -dc 0-9) >= 5 )) || die "need 5 GB free in $HOME"
    sudo apt-get update
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y build-essential cmake git curl \
        hipcc libamdhip64-dev libhipblas-dev rocm-device-libs-21
    mkdir -p "$DIR"
    git -C "$DIR" init -q
    git -C "$DIR" fetch -q --depth 1 https://github.com/ggml-org/llama.cpp "$LLAMA_COMMIT"
    git -C "$DIR" checkout -q FETCH_HEAD
    # GPU_TARGETS: without it the build silently targets a GPU the R9700 cannot run.
    # LLAMA_USE_PREBUILT_UI=OFF: no browser chat page (the API is unchanged). With
    # this shallow copy the build would download the newest page, which this
    # version of llama.cpp rejects. Also remove a page left by an earlier attempt.
    rm -rf "$DIR/build/tools/ui/dist"
    HIPCXX=/usr/lib/llvm-21/bin/clang++ cmake -S "$DIR" -B "$DIR/build" \
        -DGGML_HIP=ON -DGPU_TARGETS="$GPU_ARCH" -DCMAKE_BUILD_TYPE=Release -DLLAMA_USE_PREBUILT_UI=OFF
    # One compile job per vCPU, but at most one per 2 GB of free RAM: some files take
    # well over 1 GB to compile, and too many at once get killed (cc1plus: Killed).
    local jobs mem_jobs
    jobs="$(nproc)" mem_jobs=$(( $(awk '/^MemAvailable:/ {print $2}' /proc/meminfo) / 2097152 ))
    (( mem_jobs >= 1 )) || mem_jobs=1
    (( jobs <= mem_jobs )) || jobs=$mem_jobs
    echo "building with $jobs jobs"
    cmake --build "$DIR/build" --target llama-server -j"$jobs"   # about 10 min on 4 vCPUs
    mkdir -p "$DIR/models"
    [[ -f $MODEL ]] || {
        curl -fL# -o "$MODEL.part" "https://huggingface.co/$MODEL_REPO/resolve/$MODEL_REV/$MODEL_FILE"
        [[ -z $MODEL_SHA256 ]] || echo "$MODEL_SHA256  $MODEL.part" | sha256sum -c --quiet \
            || { rm -f "$MODEL.part"; die "$MODEL_FILE does not match MODEL_SHA256"; }
        mv "$MODEL.part" "$MODEL"
    }
    echo "$PIN" > "$DIR/.installed"                            # last: marks the install as complete
}

# One line: what is installed. Exit 1 if it is not exactly the pins.
version() {
    [[ -x $BIN && -f $MODEL ]] || die "not installed"
    local commit sha ok=0
    commit="$(git -C "$DIR" rev-parse HEAD)"
    sha="$(sha256sum "$MODEL" | cut -d' ' -f1)"
    echo "llama_cpp=$commit model=$MODEL_REPO/$MODEL_FILE@$MODEL_REV sha256=$sha"
    [[ $commit == "$LLAMA_COMMIT" && $(cat "$DIR/.installed" 2>/dev/null) == "$PIN" ]] || { echo "error: not installed from the current pins ($PIN); run: $0 install" >&2; ok=1; }
    [[ -z $MODEL_SHA256 || $sha == "$MODEL_SHA256" ]] || { echo "error: the model is not the pinned file (sha256 $MODEL_SHA256)" >&2; ok=1; }
    return $ok
}

serve() {
    [[ -x $BIN && -f $MODEL ]] || die "not installed; run: $0 install"
    # Without a GPU, llama.cpp quietly runs on the CPU and every number is wrong.
    "$BIN" --list-devices 2>/dev/null | grep -qE "^ +ROCm[0-9]+:" \
        || die "llama.cpp sees no GPU. Check rocm-smi, and that 'id' lists the render group (log in again after the driver install)"
    # No prompt cache: measure_ttft.py sends the same prompts on every run, and a
    # cached prompt skips the work TTFT is meant to measure.
    local trace=()
    if [[ ${TTFT_TRACE:-0} == 1 ]]; then
        local src; src="$(cd "$(dirname "$0")" && pwd)/ttft_trace.c"
        [[ -f $src ]] || die "TTFT_TRACE=1 needs $src"
        # Its own file for each port: several servers may start at the same time.
        gcc -O2 -Wall -shared -fPIC -o "$HOME/ttft_trace-$PORT.so" "$src" -ldl
        rm -f "$HOME/ttft-trace-$PORT.tsv"
        trace=(env LD_PRELOAD="$HOME/ttft_trace-$PORT.so" TTFT_TRACE_FILE="$HOME/ttft-trace-$PORT.tsv")
    fi
    exec "${trace[@]}" "$BIN" -m "$MODEL" --alias "${MODEL_FILE%.gguf}" --host 0.0.0.0 --port "$PORT" \
        -ngl 99 -np "$PARALLEL" -c $(( CTX * PARALLEL )) --no-cache-prompt --cache-ram 0
}

case "${1:-}" in
    "") install; serve ;;
    install) install; echo "installed in $DIR" ;;
    version) version ;;
    *) sed -n '2,7p' "$0" | sed 's/^# //'; exit 1 ;;
esac
