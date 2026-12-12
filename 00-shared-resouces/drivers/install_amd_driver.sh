#!/usr/bin/env bash
# Install the AMD GPU driver on Ubuntu 26.04: firmware, rocm-smi and GPU access.
# The amdgpu kernel module comes with Ubuntu's kernel; ROCm itself comes with vLLM.
# For a machine that owns the GPU (the baseline VM), not for a vgpu-proxy guest.
#   ./install_amd_driver.sh
set -euo pipefail
die() { echo "error: $*" >&2; exit 1; }

user="${SUDO_USER:-$(id -un)}"
grep -qx 0x1002 /sys/bus/pci/devices/*/vendor || die "no AMD PCI device on this machine"

pkgs=(linux-firmware-amd-graphics rocm-smi)
modinfo amdgpu >/dev/null 2>&1 || pkgs+=(linux-generic)        # kernel without amdgpu
sudo apt-get update
sudo apt-get install -y "${pkgs[@]}"
sudo usermod -aG render,video "$user"

sudo modprobe amdgpu || true
sleep 3
if [[ -e /dev/kfd ]] && compgen -G "/dev/dri/renderD*" >/dev/null; then
    sudo rocm-smi
    echo "done. Log out and back in so $user can use the GPU."
else
    echo "installed, but the GPU is not up yet. Run 'sudo reboot', then 'rocm-smi'."
    echo "If it is still missing after that: sudo dmesg | grep amdgpu"
fi
