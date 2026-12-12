#!/usr/bin/env bash
# Start N VMs that share one GPU through vgpu-proxy, with one host daemon per VM.
#   ./spawn_vms.sh start N    create what is missing, then start VMs 1 to N
#   ./spawn_vms.sh stop       stop all of them and their daemons
#   ./spawn_vms.sh status     list them
#   ./spawn_vms.sh ssh I      log in to VM I
#   ./spawn_vms.sh ips        addresses of the running VMs, one per line
# VM size, VRAM quota and ring sizes come from ../config.sh; override one start with e.g.
#   VM_MEMORY=16G VRAM_QUOTA_GIB=4 ./spawn_vms.sh start 4
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
source "$HERE/../config.sh"
source "$HERE/../platforms/${PLATFORM:-amd-r9700}.sh"
REPO="$HERE/vgpu-proxy"
VM_SH="$REPO/vm/vm.sh"
die() { echo "error: $*" >&2; exit 1; }
usage() { sed -n '2,9p' "$0" | sed 's/^# //'; exit 1; }
driver_of() { basename "$(readlink "/sys/bus/pci/devices/$1/driver")"; }
# No "status | grep -q" here: with pipefail it can fail even when the VM is listed.
exists() { local s; s="$("$VM_SH" status)" || die "vm.sh status failed"; [[ $'\n'$s == *$'\n'"vm $1 "* ]]; }
running() { [[ $("$VM_SH" status) =~ (^|$'\n')"vm $1 "[^$'\n']*running ]]; }

[[ $EUID -ne 0 ]] || die "run without sudo; it asks for the password if it needs it"
[[ -x $VM_SH ]] || die "missing $VM_SH (clone vgpu-proxy, see README.md)"

check_gpu() {
    [[ $(driver_of "$GPU_PCI") == amdgpu ]] \
        || die "GPU $GPU_PCI is not on amdgpu; stop the baseline VM, then run ./return_gpu.sh"
    # The daemons use the first GPU that ROCm finds, so there must be only one.
    local d
    for d in /sys/bus/pci/drivers/amdgpu/0000:*; do
        [[ ${d##*/} == "$GPU_PCI" ]] || die "GPU ${d##*/} is also on amdgpu, so the daemons could pick the wrong card"
    done
}

start() {
    local n="$1" i ip
    check_gpu
    pin_to_workload_cpus          # daemons, proxies and VMs started below: WORKLOAD_CPUS (config.sh)
    [[ $(git -C "$REPO" rev-parse HEAD) == "$VGPU_PROXY_COMMIT"* ]] \
        || echo "warning: vgpu-proxy is not at $VGPU_PROXY_COMMIT (VGPU_PROXY_COMMIT in config.sh)"

    export VGPU_VM_CPUS="$VM_CPUS" VGPU_VM_MEMORY="$VM_MEMORY" VGPU_VRAM_GIB="$VRAM_QUOTA_GIB" \
        VGPU_VRAM_WAIT_SECS="$VRAM_WAIT_SECS" VGPU_RING_DEPTH="$RING_DEPTH" VGPU_RESP_DEPTH="$RESP_DEPTH"
    for (( i = 1; i <= n; i++ )); do
        if running "$i"; then echo "VM $i: already running, left as it is"; continue; fi
        # Each VM needs its own tap (sudo, once per host boot). vm.sh knows the commands.
        if [[ $("$VM_SH" --vm "$i" net) != *": ready;"* ]]; then
            echo "VM $i: creating its network (sudo)"
            "$VM_SH" --vm "$i" net | grep '^  sudo ip ' | bash -e
        fi
        [[ $(cat "/sys/class/net/vgpu-tap$((i - 1))/carrier") != 1 ]] \
            || die "vgpu-tap$((i - 1)) is in use by another VM; stop it first"
        exists "$i" || "$VM_SH" --vm "$i" setup                # setup erases the disk: only for new VMs
        "$VM_SH" --vm "$i" start
    done

    echo "waiting for the VMs to boot..."
    for (( i = 1; i <= n; i++ )); do
        ip="$(ip_of "$i")"
        for _ in $(seq 90); do
            if timeout 2 bash -c "</dev/tcp/$ip/22" 2>/dev/null; then continue 2; fi
            sleep 2
        done
        die "VM $i does not answer on $ip; see: $VM_SH --vm $i log"
    done
    "$VM_SH" status
    echo "$n VM(s) up on host CPUs ${WORKLOAD_CPUS:-all}: $VM_CPUS vCPUs, $VM_MEMORY RAM and a $VRAM_QUOTA_GIB GiB VRAM quota for each one started now"
}

ip_of() { "$VM_SH" --vm "$1" net | grep -oE 'at [0-9.]+' | cut -c4-; }

stop() {
    local i
    for i in $("$VM_SH" status | awk '{print $2}'); do "$VM_SH" --vm "$i" stop & done
    wait
}

case "${1:-}" in
    start) [[ ${2:-} =~ ^[1-9][0-9]*$ ]] || usage; start "$2" ;;
    stop) stop ;;
    status) "$VM_SH" status ;;
    ips) for i in $("$VM_SH" status | awk '/running/ {print $2}'); do ip_of "$i"; done ;;
    ssh) [[ ${2:-} =~ ^[1-9][0-9]*$ ]] || usage; exec "$VM_SH" --vm "$2" ssh "${@:3}" ;;
    *) usage ;;
esac
