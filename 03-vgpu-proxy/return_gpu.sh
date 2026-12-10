#!/usr/bin/env bash
# Give the GPU back to the host for vgpu-proxy: vfio-pci -> amdgpu. Needs sudo.
# Stop the baseline VM first (../01-baseline/power_vm.sh stop).
# Undo with ../01-baseline/steal_gpu.sh
#   ./return_gpu.sh
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
source "$HERE/../config.sh"
source "$HERE/../platforms/${PLATFORM:-amd-r9700}.sh"         # GPU_PCI
GPU="${GPU:-$GPU_PCI}"
die() { echo "error: $*" >&2; exit 1; }
dev="/sys/bus/pci/devices/$GPU"
[[ -n $GPU && -e $dev ]] || die "no PCI device '$GPU'"

if [[ $(basename "$(readlink "$dev/driver")") != amdgpu ]]; then
    sudo -v || die "needs sudo"
    ! sudo fuser -s "/dev/vfio/$(basename "$(readlink "$dev/iommu_group")")" 2>/dev/null \
        || die "GPU $GPU is in use by a VM; ../01-baseline/power_vm.sh stop"
    sudo modprobe amdgpu
    echo amdgpu | sudo tee "$dev/driver_override" >/dev/null
    [[ ! -e $dev/driver ]] || echo "$GPU" | sudo tee "$dev/driver/unbind" >/dev/null
    echo "$GPU" | sudo tee /sys/bus/pci/drivers_probe >/dev/null
    echo | sudo tee "$dev/driver_override" >/dev/null
    for _ in $(seq 30); do ! compgen -G "$dev/drm/renderD*" >/dev/null || break; sleep 1; done
    compgen -G "$dev/drm/renderD*" >/dev/null || die "amdgpu did not bring up $GPU; see: sudo dmesg | grep amdgpu"
fi
echo "GPU $GPU is on amdgpu, check with rocm-smi"
