#!/usr/bin/env bash
# Build llama.cpp for AMD GPUs and download the model (first run only), then serve it.
# Works in the baseline VM and in vgpu-proxy VMs.
#   ./load_llamacpp.sh            install if needed, then serve on port 8000
#   ./load_llamacpp.sh install    install only
# Override from the environment, e.g. PORT=8001 ./load_llamacpp.sh
set -euo pipefail
die() { echo "error: $*" >&2; exit 1; }

# This file is copied to other machines on its own, so the settings are all here.
LLAMA_COMMIT="${LLAMA_COMMIT:-a34de8618b25dfc32ee43749db47d767a9f0a25d}"   # tag b12015
GPU_ARCH="${GPU_ARCH:-gfx1201}"                  # R9700; the VM cannot detect it itself
MODEL_REPO="${MODEL_REPO:-unsloth/Qwen3.5-0.8B-GGUF}"
MODEL_FILE="${MODEL_FILE:-Qwen3.5-0.8B-Q8_0.gguf}"
MODEL_REV="${MODEL_REV:-6ab461498e2023f6e3c1baea90a8f0fe38ab64d0}"   # newer GGUFs need a newer llama.cpp; set MODEL_REV=main with another MODEL_REPO
CTX="${CTX:-2048}"                               # tokens per request: prompt + output
PARALLEL="${PARALLEL:-4}"                        # requests served at the same time
PORT="${PORT:-8000}"                             # same as vLLM, so measure_ttft.py needs no --port
DIR="${DIR:-$HOME/llama.cpp}"
BIN="$DIR/build/bin/llama-server"
MODEL="$DIR/models/$MODEL_FILE"

install() {
    if [[ -f $DIR/.installed ]]; then return; fi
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
    cmake --build "$DIR/build" --target llama-server -j"$(nproc)"   # about 10 min on 4 vCPUs
    mkdir -p "$DIR/models"
    [[ -f $MODEL ]] || {
        curl -fL# -o "$MODEL.part" "https://huggingface.co/$MODEL_REPO/resolve/$MODEL_REV/$MODEL_FILE"
        mv "$MODEL.part" "$MODEL"
    }
    touch "$DIR/.installed"                                    # last: marks the install as complete
}

serve() {
    [[ -x $BIN && -f $MODEL ]] || die "not installed; run: $0 install"
    # Without a GPU, llama.cpp quietly runs on the CPU and every number is wrong.
    "$BIN" --list-devices 2>/dev/null | grep -qE "^ +ROCm[0-9]+:" \
        || die "llama.cpp sees no GPU. Check rocm-smi, and that 'id' lists the render group (log in again after the driver install)"
    # No prompt cache: measure_ttft.py sends the same prompts on every run, and a
    # cached prompt skips the work TTFT is meant to measure.
    exec "$BIN" -m "$MODEL" --alias "${MODEL_FILE%.gguf}" --host 0.0.0.0 --port "$PORT" \
        -ngl 99 -np "$PARALLEL" -c $(( CTX * PARALLEL )) --no-cache-prompt --cache-ram 0
}

case "${1:-}" in
    "") install; serve ;;
    install) install; echo "installed in $DIR" ;;
    *) sed -n '2,6p' "$0" | sed 's/^# //'; exit 1 ;;
esac
