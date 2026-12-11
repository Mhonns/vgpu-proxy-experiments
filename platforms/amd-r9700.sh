# AMD Radeon AI PRO R9700
GPU_VENDOR=amd
GPU_NAME="AMD Radeon AI PRO R9700"
GPU_ARCH=gfx1201
GPU_VRAM_GIB=32
GPU_PCI=0000:04:00.0             # both environments use this card
HOST_DRIVER=amdgpu               # for vgpu-proxy; the baseline uses vfio-pci
REQUIREMENTS=requirements-rocm.lock
ENVIRONMENTS="baseline container vgpu-proxy"
