#!/usr/bin/env bash
# Take the GPU from the host (amdgpu) for the VM (vfio-pci). Needs sudo.
# power_vm.sh start does this too. Undo with ../03-vgpu-proxy/return_gpu.sh
#   ./steal_gpu.sh
set -euo pipefail
source "$(dirname "$0")/vm.conf"
dev="/sys/bus/pci/devices/$GPU"
[[ -n $GPU && -e $dev ]] || die "no PCI device '$GPU'"
sudo -v || die "needs sudo"
group="/dev/vfio/$(basename "$(readlink "$dev/iommu_group")")"

if [[ $(basename "$(readlink "$dev/driver")") != vfio-pci ]]; then
    ! sudo fuser -s $(ls -d "$dev"/drm/{card,renderD}* 2>/dev/null | sed 's|.*/|/dev/dri/|') 2>/dev/null \
        || die "GPU $GPU is in use; stop the vgpu-proxy VMs first"
    sudo modprobe vfio-pci
    echo vfio-pci | sudo tee "$dev/driver_override" >/dev/null
    [[ ! -e $dev/driver ]] || echo "$GPU" | sudo tee "$dev/driver/unbind" >/dev/null
    echo "$GPU" | sudo tee /sys/bus/pci/drivers_probe >/dev/null
    echo | sudo tee "$dev/driver_override" >/dev/null
    [[ $(basename "$(readlink "$dev/driver")") == vfio-pci ]] || die "vfio-pci did not take $GPU; see: sudo dmesg | tail"
fi
! sudo fuser -s "$group" 2>/dev/null || die "GPU $GPU is in use by a VM"
sudo chown "$(id -un)" "$group"                                # lets this user start the VM
echo "GPU $GPU is on vfio-pci, ready for the VM"
