#!/usr/bin/env bash
# Install vLLM for AMD GPUs and download the model (first run only, about 20 GB),
# then serve the model. Works in the baseline VM, vgpu-proxy VMs, containers and on the host.
#   ./load_vllm.sh            install if needed, then serve on port 8000
#   ./load_vllm.sh install    install only
#   ./load_vllm.sh version    the vLLM and model in use, and whether they match the pins
# Override from the environment, e.g. PORT=8001 ./load_vllm.sh
set -euo pipefail
die() { echo "error: $*" >&2; exit 1; }

# This file is copied to other machines on its own, so the settings are all here.
# Keep them the same as config.sh and requirements-rocm.lock.
VLLM_VERSION="${VLLM_VERSION:-0.34.0}"
TORCH_VERSION="${TORCH_VERSION:-2.13.0}"
ROCM_TAG="${ROCM_TAG:-rocm100}"                  # the ROCm build of that vLLM version (wheels.vllm.ai/rocm/)
PYTHON_VERSION="${PYTHON_VERSION:-3.12}"         # the only Python that ROCm build exists for
GPU_ARCH="${GPU_ARCH:-gfx1201}"                  # R9700
MODEL="${MODEL:-Qwen/Qwen3.5-0.8B}"
MODEL_REV="${MODEL_REV:-2fc06364715b967f1860aea9cf38778875588b17}"   # set MODEL_REV=main with another MODEL
KV_CACHE_BYTES="${KV_CACHE_BYTES:-1073741824}"
MAX_MODEL_LEN="${MAX_MODEL_LEN:-2048}"           # tokens per request: prompt + output
PARALLEL="${PARALLEL:-4}"                        # requests served at the same time, as llama.cpp's -np
# vLLM refuses to start unless this share of the GPU's memory is free, even with
# KV_CACHE_BYTES set. Its default (0.92) lets only one server start on a shared
# GPU. The memory a server takes is set by KV_CACHE_BYTES and PARALLEL instead:
# about 3.5 GiB with the defaults.
GPU_MEMORY_UTILIZATION="${GPU_MEMORY_UTILIZATION:-0.05}"
PORT="${PORT:-8000}"
VENV="${VENV:-$HOME/vllm-venv}"
# What an install was made from. A different one means install again.
PIN="vllm=$VLLM_VERSION+$ROCM_TAG torch=$TORCH_VERSION gpu=$GPU_ARCH model=$MODEL@$MODEL_REV"

# Triton, which compiles vLLM's GPU kernels, builds a small C helper the first time
# it runs, so it needs gcc. PyTorch needs libgomp, libnuma and libatomic. Ubuntu's
# cloud image has the libraries but not gcc; the container image has neither.
system_packages() {
    command -v gcc >/dev/null && /sbin/ldconfig -p | grep -q 'libgomp.so.1 ' \
        && /sbin/ldconfig -p | grep -q 'libnuma.so.1 ' && /sbin/ldconfig -p | grep -q 'libatomic.so.1 ' && return
    sudo apt-get update
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends gcc libc6-dev libgomp1 libnuma1 libatomic1
}

install() {
    system_packages
    [[ -f $VENV/.installed && $(cat "$VENV/.installed") == "$PIN" ]] && return
    [[ ! -e $VENV/.installed ]] || echo "installed from other pins ($(cat "$VENV/.installed")); installing again" >&2
    (( $(df --output=avail -BG "$HOME" | tail -1 | tr -dc 0-9) >= 25 )) || die "need 25 GB free in $HOME"
    export PATH="$HOME/.local/bin:$PATH"
    command -v uv >/dev/null || curl -LsSf https://astral.sh/uv/install.sh | sh
    uv venv --python "$PYTHON_VERSION" --seed --clear "$VENV"
    # Without this index, pip and uv install the NVIDIA build.
    uv pip install --python "$VENV/bin/python" \
        --extra-index-url "https://wheels.vllm.ai/rocm/$VLLM_VERSION/$ROCM_TAG/" \
        "vllm==$VLLM_VERSION" "torch[device-$GPU_ARCH]==$TORCH_VERSION"
    # The model now, so serving needs no internet and every server has the same files.
    "$VENV/bin/python" -c 'import sys
from huggingface_hub import snapshot_download
print(snapshot_download(sys.argv[1], revision=sys.argv[2]))' "$MODEL" "$MODEL_REV"
    echo "$PIN" > "$VENV/.installed"                           # last: marks the install as complete
}

# One line: what is installed. Exit 1 if it is not exactly the pins.
version() {
    [[ -x $VENV/bin/vllm ]] || die "not installed"
    local v
    v="$("$VENV/bin/python" -c 'from importlib.metadata import version as v; print("vllm=" + v("vllm"), "torch=" + v("torch"))')"
    echo "$v model=$MODEL@$MODEL_REV"
    [[ $(cat "$VENV/.installed" 2>/dev/null) == "$PIN" ]] || die "not installed from the current pins ($PIN); run: $0 install"
}

serve() {
    [[ -f $VENV/.installed ]] || die "not installed; run: $0 install"
    # Without a GPU, nothing works; say so before vLLM's long error.
    "$VENV/bin/python" -c 'import sys, torch
if not torch.cuda.is_available(): sys.exit(1)
print("GPU:", torch.cuda.get_device_name(0))' \
        || die "PyTorch sees no GPU. Check rocm-smi, and that 'id' lists the render group (log in again after the driver install)"
    # No prefix cache: the measurement sends the same prompts on every run, and a
    # cached prompt skips the work TTFT is meant to measure (llama.cpp: --no-cache-prompt).
    # Text only (--language-model-only), as llama.cpp without an mmproj: the vision
    # encoder, and the memory vLLM sets aside for it, would not fit in a 4 GB VM.
    HF_HUB_OFFLINE=1 exec "$VENV/bin/vllm" serve "$MODEL" --revision "$MODEL_REV" --host 0.0.0.0 --port "$PORT" \
        --enforce-eager --max-model-len "$MAX_MODEL_LEN" --max-num-seqs "$PARALLEL" --disable-prefix-caching \
        --kv-cache-memory-bytes "$KV_CACHE_BYTES" --gpu-memory-utilization "$GPU_MEMORY_UTILIZATION" --language-model-only
}

case "${1:-}" in
    "") install; serve ;;
    install) install; echo "installed in $VENV" ;;
    version) version ;;
    *) sed -n '2,7p' "$0" | sed 's/^# //'; exit 1 ;;
esac
