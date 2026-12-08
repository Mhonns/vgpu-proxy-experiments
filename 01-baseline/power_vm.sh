#!/usr/bin/env bash
# Start or stop the passthrough VM. The first start creates it.
#   ./power_vm.sh start | stop
set -euo pipefail
source "$(dirname "$0")/vm.conf"

create() {
    echo "creating the VM..."
    mkdir -p "$VM_DIR"
    curl -fL# -o "$VM_DIR/firmware.fd" "$FIRMWARE_URL"
    curl -fL# -o "$VM_DIR/cloud.img" "$IMAGE_URL"
    cat > "$VM_DIR/meta-data" <<EOF
instance-id: baseline-$(date +%s)
local-hostname: baseline
EOF
    cat > "$VM_DIR/network-config" <<EOF
version: 2
ethernets:
  eth0:
    match: { name: "e*" }
    addresses: [$GUEST_IP/24]
    optional: true
EOF
    cat > "$VM_DIR/user-data" <<EOF
#cloud-config
password: ubuntu
chpasswd: { expire: false }
ssh_pwauth: true
ssh_authorized_keys: ["$(cat ~/.ssh/id_ed25519.pub 2>/dev/null)"]
write_files:
  - path: /etc/environment
    append: true
    content: |
      http_proxy=http://$HOST_IP:3128
      https_proxy=http://$HOST_IP:3128
      no_proxy=localhost,127.0.0.1,$HOST_IP
  - path: /etc/apt/apt.conf.d/90proxy
    content: |
      Acquire::http::Proxy "http://$HOST_IP:3128";
      Acquire::https::Proxy "http://$HOST_IP:3128";
# The image has the amdgpu driver but not its firmware; reboot to load both.
package_update: true
packages: [linux-firmware-amd-graphics]
runcmd:
  - usermod -aG render,video ubuntu
  - systemctl mask systemd-networkd-wait-online.service    # no gateway: would delay every boot by 2 min
power_state: { mode: reboot }
EOF
    rm -f "$VM_DIR/seed.img"
    mkdosfs -n CIDATA -C "$VM_DIR/seed.img" 8192 >/dev/null
    mcopy -i "$VM_DIR/seed.img" "$VM_DIR"/{user-data,meta-data,network-config} ::
    qemu-img convert -O raw "$VM_DIR/cloud.img" "$VM_DIR/disk.tmp"
    qemu-img resize -q -f raw "$VM_DIR/disk.tmp" "$DISK_SIZE"
    mv "$VM_DIR/disk.tmp" "$VM_DIR/disk.raw"                   # last: marks the VM as created
}

# Give the GPU to vfio-pci and let this user open it (needs sudo).
prepare_gpu() {
    local dev="/sys/bus/pci/devices/$GPU" group
    [[ -e $dev ]] || die "no PCI device $GPU"
    group="/dev/vfio/$(basename "$(readlink "$dev/iommu_group")")"
    if [[ $(basename "$(readlink "$dev/driver")") != vfio-pci ]]; then
        ! sudo fuser -s $(ls -d "$dev"/drm/{card,renderD}* 2>/dev/null | sed 's|.*/|/dev/dri/|') \
            || die "GPU $GPU is in use; stop the vgpu-proxy VMs first"
        sudo modprobe vfio-pci
        echo vfio-pci | sudo tee "$dev/driver_override" >/dev/null
        [[ ! -e $dev/driver ]] || echo "$GPU" | sudo tee "$dev/driver/unbind" >/dev/null
        echo "$GPU" | sudo tee /sys/bus/pci/drivers_probe >/dev/null
        echo | sudo tee "$dev/driver_override" >/dev/null
    fi
    ! sudo fuser -s "$group" || die "GPU $GPU is in use by another VM"
    sudo chown "$USER" "$group"
    sudo prlimit --pid $$ --memlock=unlimited                  # VFIO locks all VM memory
}

start() {
    ! running || die "already running"
    [[ -n $HOST_IP ]] || die "$TAP does not exist or has no address"
    [[ $(cat "/sys/class/net/$TAP/carrier" 2>/dev/null) != 1 ]] || die "$TAP is in use by another VM; stop it first"
    [[ -f $PROXY ]] || die "missing $PROXY (clone vgpu-proxy, see 03-vgpu-proxy/README.md)"
    [[ -z $GPU ]] || prepare_gpu
    [[ -f $VM_DIR/disk.raw ]] || create
    rm -f "$SOCK"
    nohup python3 -I "$PROXY" "$HOST_IP" 3128 "${HOST_IP%.*}." > "$VM_DIR/proxy.log" 2>&1 &
    nohup "$CH" --api-socket path="$SOCK" --firmware "$VM_DIR/firmware.fd" \
        --cpus boot="$VM_CPUS" --memory size="$VM_MEMORY" \
        --disk path="$VM_DIR/disk.raw",image_type=raw path="$VM_DIR/seed.img",image_type=raw,readonly=on \
        --net tap="$TAP" ${GPU:+--device path="/sys/bus/pci/devices/$GPU"} \
        --serial file="$VM_DIR/serial.log" --console off > "$VM_DIR/ch.log" 2>&1 &
    sleep 2
    running || { cat "$VM_DIR/ch.log" >&2; stop; die "the VM did not start"; }
    echo "started at $GUEST_IP (GPU: ${GPU:-none}). First boot installs the GPU firmware and reboots (a few minutes), then ./ssh_vm.sh"
}

stop() {
    if running; then
        curl -s --unix-socket "$SOCK" -X PUT http://localhost/api/v1/vm.power-button || true
        for _ in $(seq 30); do running || break; sleep 1; done
        if running; then echo "no shutdown after 30 s, killing it"; pkill -9 -u "$UID" -f -- "--api-socket path=$SOCK"; sleep 1; fi
    fi
    pkill -u "$UID" -f -- "$PROXY" || true
    echo "stopped"
}

case "${1:-}" in
    start|stop) "$1" ;;
    *) sed -n '2,3p' "$0" | sed 's/^# //'; exit 1 ;;
esac
