#!/usr/bin/env bash
# Install vLLM for AMD GPUs (first run only, about 20 GB), then serve the model.
#   ./load_vllm.sh            install if needed, then serve on port 8000
#   ./load_vllm.sh install    install only
# Override from the environment, e.g. PORT=8001 ./load_vllm.sh
set -euo pipefail
die() { echo "error: $*" >&2; exit 1; }

# This file is copied to other machines on its own, so it repeats these values.
# Keep them the same as config.sh and requirements-rocm.lock.
VLLM_VERSION="${VLLM_VERSION:-0.34.0}"
TORCH_VERSION="${TORCH_VERSION:-2.13.0}"
ROCM_TAG="${ROCM_TAG:-rocm100}"                  # the ROCm build of that vLLM version
GPU_ARCH="${GPU_ARCH:-gfx1201}"                  # R9700
MODEL="${MODEL:-Qwen/Qwen3.5-0.8B}"
MODEL_REV="${MODEL_REV:-2fc06364715b967f1860aea9cf38778875588b17}"   # set MODEL_REV=main with another MODEL
KV_CACHE_BYTES="${KV_CACHE_BYTES:-1073741824}"
MAX_MODEL_LEN="${MAX_MODEL_LEN:-2048}"
PORT="${PORT:-8000}"
VENV="${VENV:-$HOME/vllm-venv}"

install() {
    if [[ -f $VENV/.installed ]]; then return; fi
    (( $(df --output=avail -BG "$HOME" | tail -1 | tr -dc 0-9) >= 25 )) || die "need 25 GB free in $HOME"
    export PATH="$HOME/.local/bin:$PATH"
    command -v uv >/dev/null || curl -LsSf https://astral.sh/uv/install.sh | sh
    uv venv --python 3.12 --seed --clear "$VENV"
    # Without this index, pip and uv install the NVIDIA build.
    uv pip install --python "$VENV/bin/python" \
        --extra-index-url "https://wheels.vllm.ai/rocm/$VLLM_VERSION/$ROCM_TAG/" \
        "vllm==$VLLM_VERSION" "torch[device-$GPU_ARCH]==$TORCH_VERSION"
    touch "$VENV/.installed"                                   # last: marks the install as complete
}

serve() {
    "$VENV/bin/python" -c 'import sys, torch
if not torch.cuda.is_available(): sys.exit(1)
print("GPU:", torch.cuda.get_device_name(0))' \
        || die "PyTorch sees no GPU. Check rocm-smi, and that 'id' lists the render group (log in again after the driver install)"
    exec "$VENV/bin/vllm" serve "$MODEL" --revision "$MODEL_REV" --port "$PORT" \
        --enforce-eager --max-model-len "$MAX_MODEL_LEN" --kv-cache-memory-bytes "$KV_CACHE_BYTES"
}

case "${1:-}" in
    "") install; serve ;;
    install) install; echo "installed in $VENV" ;;
    *) sed -n '2,5p' "$0" | sed 's/^# //'; exit 1 ;;
esac
