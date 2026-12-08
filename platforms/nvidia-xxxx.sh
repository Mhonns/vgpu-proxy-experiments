# PLACEHOLDER: rename to the real card (and results/nvidia-xxxx with it), then
# fill in the empty values. run.sh refuses to use this file until then.
GPU_VENDOR=nvidia
GPU_NAME=
GPU_ARCH=
GPU_VRAM_GIB=
GPU_PCI=
HOST_DRIVER=nvidia
REQUIREMENTS=requirements-cuda.lock
# vgpu-proxy guests cannot launch CUDA kernels yet; add it here when they can.
ENVIRONMENTS="baseline"
