#!/usr/bin/env bash
# Run one environment on one platform.
#
#   ./run.sh --platform amd-r9700 init                  # record host, VM and driver specs
#   ./run.sh --platform amd-r9700 --m ttft baseline --n "1"
#   ./run.sh --platform amd-r9700 --m ttft baseline --n "1 2 4 8"
#   ./run.sh --platform amd-r9700 --m ttft vgpu-proxy --n "1 2 4 8"
#   ./run.sh --platform amd-r9700 --m ttft container --n "1 2 4 8"
#   ./run.sh --platform amd-r9700 vgpu-proxy --n "1 2 4 8" --dry-run
#   ./run.sh --platform amd-r9700 --measure-from host baseline --n "1 2 4 8"
#   ./run.sh --platform amd-r9700 --m vllm-ttft vgpu-proxy --n "1 2 4 8"
#   ./run.sh --platform amd-r9700 --m ttft-detail container --n "1 2 4 8"
#
# --m NAME: the measurement. It is the tool
# 00-shared-resouces/measurement/measure_<NAME>.py (default: ttft), or
# host_measure_<NAME>.py with --measure-from host ("-" in NAME is "_" in the file name).
# A NAME that starts with vllm (vllm-ttft) serves vLLM instead of llama.cpp in every
# VM and container, from 00-shared-resouces/vllm/load_vllm.sh, and measures with
# "vllm bench serve" on the host, always (--measure-from is ignored). See
# "Measuring with vLLM" in README.md.
# ttft-detail times each block of the TTFT (llama.cpp only, always from the host);
# see "Measuring where the TTFT goes" in README.md.
#
# --measure-from vm|host: where the measurement runs (default: vm).
#   vm:   inside each VM or container, against its own servers.
#   host: on the host, one host_measure_<NAME>.py for all N servers at once,
#         started together after the warm-up. It runs on CLIENT_CPUS (config.sh);
#         VMs, daemons and containers run on WORKLOAD_CPUS. Rows go to
#         <NAME>-<environment>-from-host.csv, so they are never mixed with vm rows.
#         Servers: baseline <VM IP>:8000..; vgpu-proxy <VM i IP>:8000;
#         container 127.0.0.1:8000.. (host network).
#
# init writes host-spec.json and driver-ver.json to
# results/<platform>/<d-m-yyyy>/, or to --dir DIR. It does not replace files
# that already have content unless you add --force.
#
# <d-m-yyyy> below is today's date in RESULTS_TZ (config.sh, Asia/Bangkok), not
# the host's UTC clock.
#
# baseline --n "1 2 4": deletes the baseline VM, creates a new one, installs the
# driver and llama.cpp in it, then for each N: starts N llama.cpp servers in the
# VM (ports 8000 to 8000+N-1, all on the one passthrough GPU), runs the
# measurement against all of them at once, and adds their rows to
# results/<platform>/<d-m-yyyy>/<NAME>-baseline.csv. N > 1 needs the tool
# measure_<NAME>_ports.py. Asks for sudo once.
#
# vgpu-proxy --n "1 2 4": stops the baseline VM, gives the GPU to the host, then
# for each N: stops all vgpu-proxy VMs, starts N, serves llama.cpp in each, runs
# the measurement in all of them at once, and adds their rows to
# results/<platform>/<d-m-yyyy>/<NAME>-vgpu-proxy.csv. Without --n: N_LIST in config.sh.
#
# container --n "1 2 4": stops the baseline VM, gives the GPU to the host, builds
# the container image if it is missing, then for each N: stops all containers,
# starts N rootless podman containers (one llama.cpp each, ports 8000 and up),
# runs the measurement in all of them at once, and adds their rows to
# results/<platform>/<d-m-yyyy>/<NAME>-container.csv (n_vms and vm: containers).
#
# CSV columns: the tool's own (ttft: tries, ttft in ms, time_stamp in UTC; vllm-ttft
# also tpot, itl, e2el, input_tokens, output_tokens; ttft-detail: the blocks), then n_vms and vm (baseline:
# the number of servers, and which server). Later runs on the same day add rows to the same file. The
# summary (ttft: mean, p50, p95, p99) is printed only.
set -euo pipefail
cd "$(dirname "$0")"
ROOT="$PWD"
die() { echo "error: $*" >&2; exit 1; }
usage() { sed -n '2,/^set -e/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit "${1:-0}"; }

platform="" env="" n="" dry=0 dir="" force=0 measure=ttft measure_from=vm
while (( $# )); do
    case "$1" in
        --platform) platform="${2:-}"; shift 2 || die "--platform needs a name" ;;
        --n) n="${2:-}"; shift 2 || die "--n needs a list" ;;
        --m|--measure) measure="${2:-}"; shift 2 || die "--m needs a name, such as ttft" ;;
        --measure-from) measure_from="${2:-}"; shift 2 || die "--measure-from needs vm or host" ;;
        --dir) dir="${2:-}"; shift 2 || die "--dir needs a folder" ;;
        --force) force=1; shift ;;
        --dry-run) dry=1; shift ;;
        -h|--help) usage ;;
        init|baseline|container|vgpu-proxy) env="$1"; shift ;;
        *) die "unknown argument: $1" ;;
    esac
done
[[ -n $platform && -n $env ]] || usage 1

# A misspelled size would be ignored without a word, and the VM get the default.
for v in VM_RAM VM_MEM VM_CPU MEMORY CPUS BASELINE_RAM BASELINE_MEM BASELINE_CPU; do
    [[ -z ${!v+x} ]] || { echo "error: $v is not a setting; use VM_CPUS / VM_MEMORY (each vgpu-proxy VM and container) or BASELINE_CPUS / BASELINE_MEMORY (the baseline VM)" >&2; exit 1; }
done
source ./config.sh
[[ -f platforms/$platform.sh ]] || die "no platforms/$platform.sh"
[[ $measure =~ ^[a-z0-9][a-z0-9_-]*$ && $measure != *_ports ]] || die "--m: not a measurement name: '$measure'"
TOOL="00-shared-resouces/measurement/measure_${measure//-/_}.py"
# measure_<NAME>_ports.py is the same measurement on several ports (baseline, N > 1).
PORTS_TOOL="${TOOL%.py}_ports.py"
# The same measurement from the host, for all servers at once (--measure-from host).
HOST_TOOL="${TOOL%/*}/host_${TOOL##*/}"
available() { ls 00-shared-resouces/measurement/ | sed -n "s/^$1\(.*\)\.py\$/\1/p" | grep -v '_ports$' | tr _ - | xargs; }
# vLLM is always measured with vllm bench on the host, so --measure-from does not apply.
[[ $measure != vllm* ]] || measure_from=host
# ttft-detail: the client on the host, and a tracer inside each llama-server
# (load_llamacpp.sh with TTFT_TRACE=1; exported for spawn_containers.sh).
TTFT_TRACE=0
[[ $measure != ttft-detail ]] || { measure_from=host TTFT_TRACE=1; }
export TTFT_TRACE
TRACE_CMDS=()                     # ttft-detail: how to read each server's trace, in the order of the targets
case $measure_from in
    vm) SUFFIX=""
        [[ -f $TOOL ]] || die "no measurement '$measure' in the VMs (no $TOOL). Available: $(available measure_); from the host: $(available host_measure_)" ;;
    host) SUFFIX="-from-host"
          [[ -f $HOST_TOOL ]] || die "no measurement '$measure' from the host (no $HOST_TOOL). Available: $(available host_measure_)"
          command -v taskset >/dev/null || die "--measure-from host needs taskset (util-linux)" ;;
    *) die "--measure-from must be vm or host (got '$measure_from')" ;;
esac
# What every VM and container serves: vLLM for a vllm* measurement, else llama.cpp.
if [[ $measure == vllm* ]]; then
    SERVER=vllm SERVE_SCRIPT=vllm/load_vllm.sh SERVER_PROC=vllm START_SECS=900
    SUFFIX=""                     # vllm-ttft-<environment>.csv: there is no "from the VM" variant to tell apart
else
    SERVER=llama SERVE_SCRIPT=llama/load_llamacpp.sh SERVER_PROC=llama-server START_SECS=300
fi
[[ $measure != ttft-detail ]] || SUFFIX=""        # always from the host, as vllm-ttft
SERVE_NAME="${SERVE_SCRIPT##*/}"
TRACE_SRC="$ROOT/00-shared-resouces/measurement/ttft_trace.c"
source "platforms/$platform.sh"
[[ $VM_CPUS =~ ^[1-9][0-9]*$ ]] || die "VM_CPUS must be a number of vCPUs (got '$VM_CPUS')"
[[ $VM_MEMORY =~ ^[1-9][0-9]*[MG]$ ]] || die "VM_MEMORY needs a unit, such as 32G or 4096M (got '$VM_MEMORY'; a bare number is bytes)"
for v in GPU_NAME GPU_ARCH GPU_VRAM_GIB GPU_PCI; do
    [[ -n ${!v} ]] || die "$v is empty in platforms/$platform.sh"
done

# ---------------------------------------------------------------------------
# init: every collector prints "path<TAB>value" lines, and to_json turns them
# into nested JSON ("cpu/model" -> {"cpu": {"model": ...}}). A value that cannot
# be read is left out, so a missing tool never stops init.
# ---------------------------------------------------------------------------
# Dates for result folders and file names, in RESULTS_TZ (config.sh).
today() { TZ="$RESULTS_TZ" date +%-d-%-m-%Y; }

# Arguments for each measurement tool, from config.sh. A tool must also take
# "--csv -": CSV with a header on stdout, its summary on stderr.
# Record the llama.cpp build and model a VM serves, in the day's folder.
# load_llamacpp.sh version fails if they are not the pins, so baseline and
# vgpu-proxy always measure the same build and the same model file.
# $1 env, $2 N, $3 VM, $4 its version line
# vLLM: the same with load_vllm.sh version, in vllm-build.txt.
record_build() { echo "$(date -u +%FT%TZ) $1 n_vms=$2 vm=$3 measured_from=$measure_from $4" >> "$out_dir/$SERVER-build.txt"; }
measure_args() {
    case $measure in
        ttft|ttft-detail|vllm-ttft) echo --input-tokens "$INPUT_TOKENS" --output-tokens "$OUTPUT_TOKENS" --seed "$SEED" ;;
    esac
}

# Add one VM's rows to the day's CSV, with n_vms and vm columns.
append_csv() {  # $1: the tool's CSV, $2: result file, $3: N, $4: VM number
    local hdr
    hdr="$(head -n1 "$1"),n_vms,vm"
    if [[ -s $2 ]]; then
        [[ $(head -n1 "$2") == "$hdr" ]] || die "$2 has other columns ($(head -n1 "$2")); rename it and run again"
    else
        echo "$hdr" > "$2"
    fi
    tail -n +2 "$1" | sed "s/\$/,$3,$4/" >> "$2"
}
# Like append_csv, for a ports tool's CSV: its last column (server) becomes vm.
append_csv_server() {  # $1 tool CSV, $2 result file, $3 N
    local hdr; hdr="$(head -n1 "$1" | sed 's/,[^,]*$//'),n_vms,vm"
    if [[ -s $2 ]]; then
        [[ $(head -n1 "$2") == "$hdr" ]] || die "$2 has other columns ($(head -n1 "$2")); rename it and run again"
    else
        echo "$hdr" > "$2"
    fi
    tail -n +2 "$1" | awk -F, -v OFS=, -v n="$3" '{ s = $NF; NF--; print $0, n, s }' >> "$2"
}

kv() { [[ -n ${2:-} ]] && printf '%s\t%s\n' "$1" "$2" || true; }
first() { "$@" 2>/dev/null | head -n1 || true; }
num() { [[ ${2:-} =~ ^-?[0-9]+(\.[0-9]+)?$ ]] && printf '%s\t#%s\n' "$1" "$2" || kv "$1" "${2:-}"; }

to_json() {
    python3 -c '
import json, sys
out = {}
for line in sys.stdin:
    path, _, value = line.rstrip("\n").partition("\t")
    if not path:
        continue
    if value.startswith("#"):
        value = float(value[1:]) if "." in value else int(value[1:])
    elif value in ("true", "false"):
        value = value == "true"
    *parents, leaf = path.split("/")
    node = out
    for p in parents:
        node = node.setdefault(p, {})
    node[leaf] = value
json.dump(out, sys.stdout, indent=2)
print()'
}

lscpu_field() { lscpu 2>/dev/null | awk -F': *' -v k="$1" '$1 == k {print $2; exit}'; }
script_default() { sed -nE "s/^$2=\"\\\$\{$2:-([^}]*)\}\".*/\1/p" "$1" 2>/dev/null | head -n1; }

collect_host() {
    kv collected_at "$(date -Iseconds)"
    kv platform "$platform"
    kv hostname "$(hostname)"
    kv os "$(. /etc/os-release && echo "$PRETTY_NAME")"
    kv kernel "$(uname -r)"
    kv kernel_cmdline "$(cat /proc/cmdline)"
    kv board "$(first cat /sys/devices/virtual/dmi/id/board_vendor) $(first cat /sys/devices/virtual/dmi/id/board_name)"
    kv cpu/model "$(lscpu_field 'Model name')"
    num cpu/sockets "$(lscpu_field 'Socket(s)')"
    num cpu/cores_per_socket "$(lscpu_field 'Core(s) per socket')"
    num cpu/threads_per_core "$(lscpu_field 'Thread(s) per core')"
    num cpu/threads "$(nproc --all)"
    num cpu/numa_nodes "$(lscpu_field 'NUMA node(s)')"
    num cpu/max_mhz "$(lscpu_field 'CPU max MHz')"
    kv cpu/governor "$(first cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor)"
    num memory/total_gib "$(awk '/^MemTotal:/ {printf "%.1f", $2 / 1048576}' /proc/meminfo)"
    num memory/hugepages "$(awk '/^HugePages_Total:/ {print $2}' /proc/meminfo)"
    num iommu_groups "$(find /sys/kernel/iommu_groups -mindepth 1 -maxdepth 1 2>/dev/null | wc -l)"
    kv kvm "$([[ -e /dev/kvm ]] && echo true || echo false)"
    # Every AMD/NVIDIA display card, and which one the experiment uses.
    local d pci
    for d in /sys/bus/pci/devices/*; do
        [[ $(cat "$d/class") == 0x03* ]] || continue
        [[ $(cat "$d/vendor") =~ ^0x(1002|10de)$ ]] || continue
        pci="$(basename "$d")"
        local g="gpus/$pci"
        kv "$g/name" "$(lspci -s "$pci" 2>/dev/null | cut -d' ' -f2- | sed 's/^[^:]*: //')"
        kv "$g/pci_id" "$(cut -c3- "$d/vendor"):$(cut -c3- "$d/device")"
        kv "$g/subsystem" "$(cut -c3- "$d/subsystem_vendor"):$(cut -c3- "$d/subsystem_device")"
        kv "$g/driver" "$(basename "$(readlink "$d/driver" 2>/dev/null)" 2>/dev/null)"
        num "$g/numa_node" "$(first cat "$d/numa_node")"
        num "$g/iommu_group" "$(basename "$(readlink "$d/iommu_group" 2>/dev/null)" 2>/dev/null)"
        kv "$g/link" "$(first cat "$d/current_link_speed") x$(first cat "$d/current_link_width")"
        kv "$g/link_max" "$(first cat "$d/max_link_speed") x$(first cat "$d/max_link_width")"
        [[ -r $d/mem_info_vram_total ]] && num "$g/vram_gib" "$(awk '{printf "%.1f", $1 / 1073741824}' "$d/mem_info_vram_total")"
        kv "$g/used_by_experiment" "$([[ $pci == "$GPU_PCI" ]] && echo true || echo false)"
    done
}

# Runs inside a VM over ssh. Same "path<TAB>value" format, paths relative to the VM.
GUEST_SCRIPT='
kv() { [ -n "$2" ] && printf "%s\t%s\n" "$1" "$2"; }
kv os "$(. /etc/os-release && echo "$PRETTY_NAME")"
kv kernel "$(uname -r)"
kv vcpus "#$(nproc)"
kv memory_gib "#$(awk "/^MemTotal:/ {printf \"%.1f\", \$2 / 1048576}" /proc/meminfo)"
kv disk_gib "#$(df -BG --output=size / | tail -n1 | tr -dc 0-9)"
kv driver/amdgpu_loaded "$([ -d /sys/module/amdgpu ] && echo true || echo false)"
kv driver/linux_firmware_amd_graphics "$(dpkg-query -W -f="\${Version}" linux-firmware-amd-graphics 2>/dev/null)"
kv driver/rocm_smi "$(dpkg-query -W -f="\${Version}" rocm-smi 2>/dev/null)"
kv driver/hip_runtime "$(dpkg-query -W -f="\${Version}" "libamdhip64-[0-9]*" 2>/dev/null | head -n1)"
for f in /sys/class/drm/card*/device/vbios_version; do [ -r "$f" ] && kv driver/vbios "$(cat "$f")" && break; done
kv software/llama_cpp_commit "$(git -C "$HOME/llama.cpp" rev-parse HEAD 2>/dev/null)"
kv software/vllm "$("$HOME/vllm-venv/bin/python" -c "import vllm; print(vllm.__version__)" 2>/dev/null)"
kv software/torch "$("$HOME/vllm-venv/bin/python" -c "import torch; print(torch.__version__)" 2>/dev/null)"
true'

# Prints "<name> <command...>" for each VM that is running now. The baseline VM
# may belong to root (sudo ./power_vm.sh start), so it is found by its socket path.
running_vms() {
    local sock="$ROOT/01-baseline/vms/ch.sock" ip
    if pgrep -f -- "--api-socket path=$sock" >/dev/null; then
        ip="$(PLATFORM="$platform" bash -c 'source 01-baseline/vm.conf && echo "$GUEST_IP"')"
        echo "baseline ssh -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=$ROOT/01-baseline/vms/known_hosts ubuntu@$ip"
    fi
    local vm_sh="$ROOT/03-vgpu-proxy/vgpu-proxy/vm/vm.sh" i
    if [[ -x $vm_sh ]]; then
        for i in $("$vm_sh" status 2>/dev/null | awk '/running/ {print $2}'); do
            echo "vgpu-proxy-vm$i $vm_sh --vm $i ssh"
        done
    fi
    # Containers of 02-container-env: the same script, run with bash -c.
    local podman name
    podman="$(ctr_var PODMAN)"
    command -v "$podman" >/dev/null || return 0
    for name in $("$podman" ps --filter "label=$(ctr_var LABEL)" --format '{{.Names}}' 2>/dev/null); do
        echo "$name $podman exec $name bash -c"
    done
}
ctr_var() { PLATFORM="$platform" bash -c "source '$ROOT/02-container-env/container.conf' && echo \"\$$1\""; }

# Ask each running VM about itself. A VM that does not answer (no ssh key, still
# booting) is listed as unreachable instead.
collect_guests() {  # $1: prefix, $2: "vm" for vm-spec fields or "driver" for driver fields, $3: only names matching this regex
    local name cmd out
    while read -r name cmd; do
        [[ -z ${3:-} || $name =~ $3 ]] || continue
        if out="$(timeout 30 $cmd "$GUEST_SCRIPT" </dev/null 2>/dev/null)" && [[ -n $out ]]; then
            # A container sees the host's /sys: its amdgpu and VBIOS are the host's, maybe of the other card.
            [[ $cmd != *" exec "* ]] || out="$(grep -vE '^driver/(amdgpu_loaded|vbios)' <<<"$out")"
            if [[ $2 == driver ]]; then
                grep -E '^(kernel|driver/|software/)' <<<"$out" | sed "s|^|$1/$name/|"
            else
                grep -E '^(os|kernel|vcpus|memory_gib|disk_gib)\b' <<<"$out" | sed "s|^|$1/$name/|"
            fi
        else
            kv "$1/$name/reachable" false
        fi
    done < <(running_vms)
}

# vm-spec.json: one section per environment, written by that environment's run
# once its servers are up (the last N run wins): what the scripts start, then what
# each running VM or container reports about itself.
collect_vm() {  # $1: baseline, vgpu-proxy or container
    case $1 in
    baseline)
        kv baseline/collected_at "$(date -Iseconds)"
        PLATFORM="$platform" BASELINE_CPUS="$BASELINE_CPUS" BASELINE_MEMORY="$BASELINE_MEMORY" bash -c '
            source 01-baseline/vm.conf
            printf "baseline/vcpus\t#%s\nbaseline/memory\t%s\nbaseline/disk\t%s\n" "$VM_CPUS" "$VM_MEMORY" "$DISK_SIZE"
            printf "baseline/gpu\tpassthrough %s (vfio-pci)\n" "$GPU"
            printf "baseline/tap\t%s\nbaseline/image\t%s\nbaseline/firmware\t%s\n" "$TAP" "$IMAGE_URL" "$FIRMWARE_URL"
            [[ -n $APT_MIRROR ]] && printf "baseline/apt_mirror\t%s\n" "$APT_MIRROR"
            true'
        kv baseline/server "$SERVER"
        collect_guests baseline/running vm '^baseline$' ;;
    vgpu-proxy)
        local vm_sh="03-vgpu-proxy/vgpu-proxy/vm/vm.sh"
        kv vgpu_proxy/collected_at "$(date -Iseconds)"
        num vgpu_proxy/vcpus "$VM_CPUS"
        kv vgpu_proxy/memory "$TENANT_MEMORY"
        kv vgpu_proxy/disk "$(sed -nE 's/^DISK_SIZE="\$\{VGPU_DISK_SIZE:-([^}]*)\}".*/\1/p' "$vm_sh" 2>/dev/null)"
        kv vgpu_proxy/gpu "shared $GPU_PCI ($HOST_DRIVER on the host)"
        num vgpu_proxy/vram_quota_gib "$VRAM_QUOTA_GIB"
        num vgpu_proxy/vram_wait_secs "$VRAM_WAIT_SECS"
        num vgpu_proxy/ring_depth "$RING_DEPTH"
        num vgpu_proxy/resp_depth "$RESP_DEPTH"
        kv vgpu_proxy/apt_mirror "$(vm_var APT_MIRROR)"
        kv vgpu_proxy/server "$SERVER"
        collect_guests vgpu_proxy/running vm '^vgpu-proxy-vm' ;;
    container)
        kv container/collected_at "$(date -Iseconds)"
        num container/cpus "$VM_CPUS"
        kv container/memory "$TENANT_MEMORY"
        kv container/image "$(SERVER="$SERVER" ctr_var IMAGE)"
        kv container/gpu "shared $GPU_PCI ($HOST_DRIVER on the host): /dev/kfd + $(PLATFORM="$platform" bash -c "source '$ROOT/02-container-env/container.conf' && render_node" 2>/dev/null)"
        kv container/vram_quota "none"
        kv container/network "host, ports from $(ctr_var BASE_PORT)"
        kv container/server "$SERVER"
        collect_guests container/running vm "^$(ctr_var NAME_PREFIX)-" ;;
    esac
}

# Replaces this environment's section of <dir>/vm-spec.json, keeping the others.
record_vm_spec() {  # $1: environment, $2: results folder
    local f="$2/vm-spec.json" new
    new="$(collect_vm "$1" | to_json)"
    python3 -c '
import json, sys
f, new = sys.argv[1], json.loads(sys.argv[2])
try:
    old = json.load(open(f))
except (OSError, ValueError):
    old = {}
old.update(new)
with open(f, "w") as out:
    json.dump(old, out, indent=2)
    out.write("\n")' "$f" "$new"
    echo "$1 spec written to $f"
    ! grep -q '"reachable": false' <<<"$new" \
        || echo "note: some of them did not answer (no ssh key, or still booting); their own specs are missing"
}

collect_driver() {
    kv collected_at "$(date -Iseconds)"
    local d="/sys/bus/pci/devices/$GPU_PCI" pkg
    kv host/kernel "$(uname -r)"
    kv host/gpu_driver_now "$(basename "$(readlink "$d/driver" 2>/dev/null)" 2>/dev/null)"
    kv host/amdgpu_srcversion "$(first modinfo -F srcversion amdgpu)"
    kv host/vfio_pci_srcversion "$(first modinfo -F srcversion vfio-pci)"
    kv host/vbios "$(first cat "$d/vbios_version")"
    for pkg in linux-firmware-amd-graphics rocm-smi; do
        kv "host/${pkg//-/_}" "$(dpkg-query -W -f='${Version}' "$pkg" 2>/dev/null)"
    done
    kv host/hip_runtime "$(dpkg-query -W -f='${Version}\n' 'libamdhip64-[0-9]*' 2>/dev/null | grep . | head -n1)"
    kv host/nvidia_driver "$(first cat /sys/module/nvidia/version)"
    kv host/cloud_hypervisor "$(first cloud-hypervisor --version | awk '{print $2}')"
    local repo="03-vgpu-proxy/vgpu-proxy"
    kv vgpu_proxy/commit "$(git -C "$repo" rev-parse HEAD 2>/dev/null)"
    kv vgpu_proxy/expected_commit "$VGPU_PROXY_COMMIT"
    local podman image
    podman="$(ctr_var PODMAN)" image="$(ctr_var IMAGE)"
    if command -v "$podman" >/dev/null; then
        kv container/podman "$(first "$podman" --version | awk '{print $NF}')"
        kv container/oci_runtime "$(first "$podman" info --format '{{.Host.OCIRuntime.Name}} {{.Host.OCIRuntime.Version}}' | head -n1)"
        kv container/image "$image"
        kv container/image_id "$(first "$podman" image inspect -f '{{.Id}}' "$image")"
    fi
    # The versions the setup scripts install, as written in them now.
    kv pinned/llama_cpp_commit "$(script_default 00-shared-resouces/llama/load_llamacpp.sh LLAMA_COMMIT)"
    kv pinned/llama_model "$(script_default 00-shared-resouces/llama/load_llamacpp.sh MODEL_REPO)/$(script_default 00-shared-resouces/llama/load_llamacpp.sh MODEL_FILE)@$(script_default 00-shared-resouces/llama/load_llamacpp.sh MODEL_REV)"
    kv pinned/vllm "$(script_default 00-shared-resouces/vllm/load_vllm.sh VLLM_VERSION)"
    kv pinned/torch "$(script_default 00-shared-resouces/vllm/load_vllm.sh TORCH_VERSION)"
    kv pinned/vllm_rocm "$(script_default 00-shared-resouces/vllm/load_vllm.sh ROCM_TAG)"
    # The driver inside each running VM (the baseline VM has its own amdgpu).
    collect_guests guests driver
}

init() {
    command -v python3 >/dev/null || die "init needs python3"
    dir="${dir:-results/$platform/$(today)}"
    mkdir -p "$dir"
    local f
    if (( ! force )); then
        for f in host-spec.json driver-ver.json; do
            [[ -s $dir/$f ]] && die "$dir/$f already has content; add --force to replace it"
        done
    fi
    echo "writing to $dir/"
    collect_host | to_json > "$dir/host-spec.json" && echo "  host-spec.json"
    collect_driver | to_json > "$dir/driver-ver.json" && echo "  driver-ver.json"
    echo "vm-spec.json is written by each baseline, vgpu-proxy and container run"
}

if [[ $env == init ]]; then init; exit 0; fi

# ---------------------------------------------------------------------------
[[ " $ENVIRONMENTS " == *" $env "* ]] || die "$env is not available on $platform"
n="${n:-$N_LIST}"
for i in $n; do [[ $i =~ ^[1-9][0-9]*$ ]] || die "--n must be a list of numbers (got '$i')"; done

echo "platform:    $platform ($GPU_NAME, $GPU_VRAM_GIB GiB, $GPU_PCI)"
echo "environment: $env"
if [[ $measure_from == host ]]; then
    echo "measurement: $measure ($HOST_TOOL, on the host) -> ${dir:-results/$platform/$(today)}/$measure-$env$SUFFIX.csv"
    echo "host CPUs:   client on ${CLIENT_CPUS:-any}, VMs, daemons and containers on ${WORKLOAD_CPUS:-any}"
else
    echo "measurement: $measure ($TOOL, in each VM) -> ${dir:-results/$platform/$(today)}/$measure-$env.csv"
fi
if [[ $SERVER == vllm ]]; then
    echo "vLLM:        $(script_default 00-shared-resouces/vllm/load_vllm.sh VLLM_VERSION)+$(script_default 00-shared-resouces/vllm/load_vllm.sh ROCM_TAG), model $(script_default 00-shared-resouces/vllm/load_vllm.sh MODEL) (same in every VM; checked before measuring)"
    echo "client:      vllm bench serve from $VLLM_CLIENT_VENV (installed first if missing)"
else
    echo "llama.cpp:   $(script_default 00-shared-resouces/llama/load_llamacpp.sh LLAMA_COMMIT | cut -c1-12), model $(script_default 00-shared-resouces/llama/load_llamacpp.sh MODEL_FILE) (same in every VM; checked before measuring)"
fi
echo "repetitions: $REPS"
for i in $n; do
    if [[ $env == vgpu-proxy ]]; then
        ratio=$(awk -v n="$i" -v q="$VRAM_QUOTA_GIB" -v t="$GPU_VRAM_GIB" 'BEGIN { printf "%.2f", n * q / t }')
        echo "  N=$i: $i VMs, quota ratio $ratio"
    elif [[ $env == container ]]; then
        echo "  N=$i: $i containers on the host's $HOST_DRIVER, no VRAM limit"
    else
        echo "  N=$i: 1 VM, $i $SERVER servers"
    fi
    if [[ $measure_from == host ]]; then
        case $env in
            baseline) echo "        servers: $(PLATFORM="$platform" bash -c 'source 01-baseline/vm.conf && echo "$GUEST_IP"'):8000-$(( 8000 + i - 1 ))" ;;
            vgpu-proxy) echo "        servers: <IP of VM 1..$i>:8000" ;;
            container) echo "        servers: 127.0.0.1:8000-$(( 8000 + i - 1 ))" ;;
        esac
    fi
done
# Memory of each VM or container, and of the baseline VM that runs all N servers.
max_n="$(tr ' ' '\n' <<<"$n" | sort -n | tail -n1)"
TENANT_MEMORY="$VM_MEMORY"
[[ $BASELINE_CPUS =~ ^[1-9][0-9]*$ ]] || die "BASELINE_CPUS must be a number of vCPUs (got '$BASELINE_CPUS')"
[[ $BASELINE_MEMORY =~ ^[1-9][0-9]*[MG]$ ]] || die "BASELINE_MEMORY needs a unit, such as 32G (got '$BASELINE_MEMORY')"
case $env in
    baseline) echo "VM size:     $BASELINE_CPUS vCPUs, $BASELINE_MEMORY RAM for all servers" ;;
    *) echo "size:        $VM_CPUS CPUs, $TENANT_MEMORY RAM for each" ;;
esac
(( dry )) && exit 0

# ---------------------------------------------------------------------------
# baseline: a fresh passthrough VM, the driver, llama.cpp, then TTFT.
# ---------------------------------------------------------------------------
B="$ROOT/01-baseline"
U="$ROOT/00-shared-resouces"
vm_var() { PLATFORM="$platform" bash -c "source '$B/vm.conf' && echo \"\$$1\""; }
step() { echo; echo "== $*"; }

vm_ssh() {
    ssh -o BatchMode=yes -o ConnectTimeout=5 -o ServerAliveInterval=15 \
        -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$VM_DIR/known_hosts" \
        "ubuntu@$GUEST_IP" "$@"
}
copy_in() { vm_ssh "cat > '$2.tmp' && mv '$2.tmp' '$2'" < "$1"; }   # local file -> VM home
boot_id() { vm_ssh cat /proc/sys/kernel/random/boot_id 2>/dev/null; }
boots() {  # how many times the VM has booted, 0 if ssh fails
    local c
    c="$(vm_ssh "c=\$(sudo journalctl --list-boots --no-pager 2>/dev/null | grep -c '[0-9a-f]\{32\}'); echo \$c" 2>/dev/null)" || c=0
    [[ $c =~ ^[0-9]+$ ]] && echo "$c" || echo 0
}

wait_ssh() {  # $1: seconds
    local end=$(( SECONDS + $1 ))
    until vm_ssh true 2>/dev/null; do
        (( SECONDS < end )) || die "no ssh to $GUEST_IP after $1 s; see $VM_DIR/serial.log"
        sleep 5
    done
}

# Wait until the VM has booted again: ssh answers with another boot id.
wait_reboot() {  # $1: boot id before, $2: seconds
    local end=$(( SECONDS + $2 )) id
    while :; do
        id="$(boot_id)" || true
        [[ -n $id && $id != "$1" ]] && return 0
        (( SECONDS < end )) || die "the VM did not reboot within $2 s; see $VM_DIR/serial.log"
        sleep 5
    done
}

clean_baseline() {
    # The VM may belong to root (sudo ./power_vm.sh start). Then only root can stop it
    # and delete its files.
    local pid owner sudo=()
    pid="$(pgrep -f -- "--api-socket path=$VM_DIR/ch.sock" | head -n1)" || true
    owner="$([[ -n $pid ]] && ps -o uid= -p "$pid" | tr -d ' ')" || true
    if [[ -n $owner && $owner != "$UID" ]] || { [[ -e $VM_DIR ]] && find "$VM_DIR" ! -user "$UID" -print -quit | grep -q .; }; then
        echo "the old VM belongs to another user (root?); cleaning it with sudo"
        sudo=(sudo env PLATFORM="$platform")
    fi
    "${sudo[@]}" "$B/clean_vm.sh"
}

# Stop every server in the VM, then start $1 of them on ports 8000 and up, and wait
# until all answer. Each is load_llamacpp.sh (or load_vllm.sh) with its own PORT and log.
# The pattern of the servers' processes: llama-server, or vLLM's server and its engine.
server_pattern() { [[ $SERVER == vllm ]] && echo '[v]llm-venv/bin/vllm serve|[V]LLM::' || echo '^[l]lama-server|/[l]lama-server '; }
start_servers() {
    local N=$1 port end pat
    pat="$(server_pattern)"
    vm_ssh "pkill -f '$pat'; for _ in \$(seq 30); do pgrep -f '$pat' >/dev/null || exit 0; sleep 1; done; pkill -9 -f '$pat'; sleep 1" || true
    for (( port = 8000; port < 8000 + N; port++ )); do
        vm_ssh "PORT=$port TTFT_TRACE=$TTFT_TRACE setsid nohup bash $SERVE_NAME > $SERVER_PROC-$port.log 2>&1 < /dev/null & echo \$! > $SERVER_PROC-$port.pid"
    done
    end=$(( SECONDS + START_SECS ))
    for (( port = 8000; port < 8000 + N; port++ )); do
        until vm_ssh "curl -sf --noproxy '*' http://127.0.0.1:$port/health" >/dev/null 2>&1; do
            if (( SECONDS >= end )) || ! vm_ssh "kill -0 \$(cat $SERVER_PROC-$port.pid)" 2>/dev/null; then
                vm_ssh tail -n 20 "$SERVER_PROC-$port.log" >&2 || true
                die "$SERVER_PROC on port $port did not come up; log in the VM: ~/$SERVER_PROC-$port.log"
            fi
            sleep 3
        done
    done
    echo "$N $SERVER server(s) are up"
}

run_baseline() {
    for i in $n; do
        [[ $measure_from == host ]] || (( i == 1 )) || [[ -f $ROOT/$PORTS_TOOL ]] || die "baseline --n $i needs ${PORTS_TOOL##*/} (the $measure measurement on several ports)"
    done
    VM_DIR="$(vm_var VM_DIR)" GUEST_IP="$(vm_var GUEST_IP)"
    [[ -n $(vm_var HOST_IP) ]] || die "tap $(vm_var TAP) does not exist or has no address; see 01-baseline in README.md"
    local out_dir="${dir:-results/$platform/$(today)}"
    local out="$out_dir/$measure-baseline$SUFFIX.csv" tmp id build t targets
    mkdir -p "$out_dir"
    sudo -v || die "needs sudo (to clean the old VM and move the GPU to vfio-pci)"

    step "1/6 clean the baseline VM"
    clean_baseline

    step "2/6 start the baseline VM ($BASELINE_CPUS vCPUs, $BASELINE_MEMORY RAM)"
    BASELINE_CPUS="$BASELINE_CPUS" BASELINE_MEMORY="$BASELINE_MEMORY" "$B/power_vm.sh" start
    # First boot: cloud-init installs the GPU firmware, then reboots once. That
    # boot can be over before ssh first answers, so count boots in the journal.
    echo "waiting for the VM to boot, install the GPU firmware and reboot..."
    wait_ssh 900
    local end=$(( SECONDS + 900 ))
    until (( $(boots) >= 2 )); do
        (( SECONDS < end )) || die "the VM did not reboot after its first boot; see $VM_DIR/serial.log"
        sleep 5
    done
    wait_ssh 300
    vm_ssh cloud-init status --wait >/dev/null 2>&1 || true   # exits 2 on warnings: fine

    step "3/6 install the GPU driver"
    copy_in "$U/drivers/install_amd_driver.sh" install_amd_driver.sh
    vm_ssh bash install_amd_driver.sh
    if ! vm_ssh test -e /dev/kfd; then
        echo "the GPU is not up yet; rebooting the VM"
        id="$(boot_id)"
        vm_ssh sudo systemctl reboot || true
        wait_reboot "$id" 600
        vm_ssh test -e /dev/kfd || die "still no /dev/kfd in the VM; check: ./01-baseline/ssh_vm.sh 'sudo dmesg | grep amdgpu'"
    fi

    step "4/6 install $SERVER (the first install takes about 10 min)"
    copy_in "$U/$SERVE_SCRIPT" "$SERVE_NAME"
    vm_ssh bash "$SERVE_NAME" install
    (( ! TTFT_TRACE )) || copy_in "$TRACE_SRC" "${TRACE_SRC##*/}"
    build="$(vm_ssh bash "$SERVE_NAME" version)" || die "the VM does not have the pinned $SERVER and model (see above)"
    echo "$build"
    if [[ $measure_from == vm ]]; then
        copy_in "$ROOT/$TOOL" "${TOOL##*/}"
        [[ ! -f $ROOT/$PORTS_TOOL ]] || copy_in "$ROOT/$PORTS_TOOL" "${PORTS_TOOL##*/}"
    fi

    local N
    for N in $n; do
        step "N=$N 5/6 start $N $SERVER server(s) on ports 8000-$(( 8000 + N - 1 )), all on the one GPU"
        start_servers "$N"
        record_build baseline "$N" "1-$N" "$build"
        record_vm_spec baseline "$out_dir"

        if [[ $measure_from == host ]]; then
            step "N=$N 6/6 measure from the host: $measure, on all $N server(s) at the same time"
            targets=() TRACE_CMDS=()
            for (( t = 8000; t < 8000 + N; t++ )); do
                targets+=("$GUEST_IP:$t")
                TRACE_CMDS+=("ssh -o BatchMode=yes -o ConnectTimeout=10 -o UserKnownHostsFile=$(printf %q "$VM_DIR/known_hosts") ubuntu@$GUEST_IP cat ttft-trace-$t.tsv")
            done
            host_measure "$N" "$out" servers "${targets[@]}"
            continue
        fi
        step "N=$N 6/6 measure: $measure, on all $N server(s) at the same time"
        tmp="$(mktemp)"
        # CSV on stdout, the summary on stderr (shown here). A failed server's rows
        # are left out by the ports tool; the others are still recorded.
        local rc=0
        if (( N == 1 )); then
            vm_ssh python3 "${TOOL##*/}" $(measure_args) --csv - > "$tmp" || rc=$?
            [[ $(wc -l < "$tmp") -lt 2 ]] || append_csv "$tmp" "$out" 1 1
        else
            vm_ssh python3 "${PORTS_TOOL##*/}" --ports "8000-$(( 8000 + N - 1 ))" $(measure_args) --csv - > "$tmp" || rc=$?
            [[ $(wc -l < "$tmp") -lt 2 ]] || append_csv_server "$tmp" "$out" "$N"
        fi
        echo "added $(( $(wc -l < "$tmp") > 0 ? $(wc -l < "$tmp") - 1 : 0 )) rows to $out"
        rm -f "$tmp"
        (( rc == 0 )) || die "$measure failed on at least one server (see above); the others' rows are saved. Logs in the VM: ~/$SERVER_PROC-<port>.log"
    done
    echo "The VM and its $N $SERVER server(s) are still running. Stop with: ./01-baseline/power_vm.sh stop"
}

# ---------------------------------------------------------------------------
# vgpu-proxy: for each N, N VMs share the GPU, each with its own llama.cpp
# server, and all of them measure TTFT at the same time.
# ---------------------------------------------------------------------------
V="$ROOT/03-vgpu-proxy"
VM_SH="$V/vgpu-proxy/vm/vm.sh"

# The VMs are recreated often, so their host keys are not checked (local taps only).
v_ssh() {  # $1: guest IP, then the command
    ssh -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 \
        -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
        "ubuntu@$1" "${@:2}"
}
on_all() { "$U/remote/run_on_hosts.sh" -u ubuntu --any-host-key -H "$ips" "$@"; }
guest_ip() { "$VM_SH" --vm "$1" net | grep -oE 'at [0-9.]+' | cut -c4-; }

# The baseline VM holds the GPU through vfio-pci; it may belong to root.
stop_baseline() {
    local sock="$B/vms/ch.sock" pid owner
    pid="$(pgrep -f -- "--api-socket path=$sock" | head -n1)" || true
    [[ -n $pid ]] || return 0
    owner="$(ps -o uid= -p "$pid" | tr -d ' ')"
    echo "stopping the baseline VM"
    if [[ $owner == "$UID" ]]; then "$B/power_vm.sh" stop
    else sudo env PLATFORM="$platform" "$B/power_vm.sh" stop; fi
}

# Runs in each VM before the server's install: wait for cloud-init, and use APT_MIRROR
# (01-baseline/vm.conf) for Ubuntu's packages, replacing whatever mirror the VM had
# (archive.ubuntu.com, or an older mirror on a disk made before). Security updates
# stay on security.ubuntu.com.
PREP_SCRIPT='
set -e
cloud-init status --wait >/dev/null 2>&1 || true
f=/etc/apt/sources.list.d/ubuntu.sources
if [ -n "$APT_MIRROR" ] && [ -f "$f" ] && grep -v security.ubuntu.com "$f" | grep "^URIs:" | grep -qv "URIs: $APT_MIRROR\$"; then
    sudo sed -i "/security.ubuntu.com/! s|^URIs: .*|URIs: $APT_MIRROR|" "$f"
    echo "apt mirror: $APT_MIRROR"
fi
'

# vLLM takes about 20 GB in each VM, too much for 8 full disks. So it is installed
# once, in VM 1, whose disk then becomes the base of the others (vm.sh template):
# VMs 2 and up are copy-on-write overlays of it, as 03-vgpu-proxy/README.md describes.
BASE_RAW="$V/vgpu-proxy/vm/images/base.raw"
prepare_vgpu_vllm() {  # $1: the largest N
    local i
    if [[ ! -f $BASE_RAW ]]; then
        step "vLLM 1/2 install vLLM in VM 1 only (about 10 min), then make its disk the base of VMs 2 and up"
        "$V/terminate_all_vms.sh"
        VM_MEMORY="$TENANT_MEMORY" "$V/spawn_vms.sh" start 1
        ips="$(guest_ip 1)"
        on_all -e APT_MIRROR="$mirror" "$prep"
        on_all "$U/$SERVE_SCRIPT" install
        v_ssh "$ips" bash "$SERVE_NAME" version || die "VM 1 does not have the pinned vLLM and model (see above)"
        "$V/terminate_all_vms.sh"
        "$VM_SH" --vm 1 template
    fi
    # VMs set up before base.raw existed have a full disk of their own, without vLLM.
    # Recreate them as overlays: their old disk (llama.cpp and logs) is deleted.
    for (( i = 2; i <= $1; i++ )); do
        if "$VM_SH" status | awk -v i="$i" '$1 == "vm" && $2 == i && / raw /' | grep -q .; then
            echo "VM $i: recreating it as an overlay of base.raw (its own disk is deleted)"
            "$VM_SH" --vm "$i" setup >/dev/null
        fi
    done
}

run_vgpu() {
    [[ -x $VM_SH ]] || die "missing $VM_SH (clone vgpu-proxy, see 03-vgpu-proxy/README.md)"
    local out_dir="${dir:-results/$platform/$(today)}"
    local out="$out_dir/$measure-vgpu-proxy$SUFFIX.csv" mirror prep tmpd N i ip ips fail p pids rows build
    local tool="${TOOL##*/}"
    mkdir -p "$out_dir"
    mirror="$(vm_var APT_MIRROR)"
    prep="$(mktemp)"; printf '%s' "$PREP_SCRIPT" > "$prep"
    sudo -v || die "needs sudo (to move the GPU to amdgpu and create the VMs' networks)"
    # Keep sudo valid for the whole sweep: later N need new taps.
    ( while kill -0 $$ 2>/dev/null; do sudo -n -v 2>/dev/null; sleep 60; done ) &

    step "0 give the GPU to the host (amdgpu), and stop the containers that share it"
    stop_baseline
    ! command -v "$(ctr_var PODMAN)" >/dev/null || "$ROOT/02-container-env/terminate_all_containers.sh"
    "$V/return_gpu.sh"
    [[ $SERVER != vllm ]] || prepare_vgpu_vllm "$max_n"

    for N in $n; do
        step "N=$N 1/4 stop all vgpu-proxy VMs"
        "$V/terminate_all_vms.sh"

        step "N=$N 2/4 start $N VMs sharing GPU $GPU_PCI ($VM_CPUS vCPUs, $TENANT_MEMORY RAM, $VRAM_QUOTA_GIB GiB VRAM quota each)"
        VM_MEMORY="$TENANT_MEMORY" "$V/spawn_vms.sh" start "$N"
        ips=""
        for (( i = 1; i <= N; i++ )); do ips+="$(guest_ip "$i") "; done

        step "N=$N 3/4 install $SERVER where it is missing, then start the servers (a new VM takes about 10 min)"
        on_all -e APT_MIRROR="$mirror" "$prep"
        on_all "$U/$SERVE_SCRIPT" install
        TRACE_CMDS=()
        if (( TTFT_TRACE )); then
            for ip in $ips; do
                v_ssh "$ip" "cat > ${TRACE_SRC##*/}" < "$TRACE_SRC"
                TRACE_CMDS+=("ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR ubuntu@$ip cat ttft-trace-8000.tsv")
            done
        fi
        on_all -e TTFT_TRACE="$TTFT_TRACE" --detach --wait-port 8000 --wait-secs "$START_SECS" "$U/$SERVE_SCRIPT"
        i=0
        for ip in $ips; do                        # run_on_hosts.sh left the script in each home folder
            i=$(( i + 1 ))
            build="$(v_ssh "$ip" bash "$SERVE_NAME" version)" \
                || die "VM $i ($ip) does not serve the pinned $SERVER and model (see above)"
            echo "VM $i: $build"
            record_build vgpu-proxy "$N" "$i" "$build"
        done
        record_vm_spec vgpu-proxy "$out_dir"

        if [[ $measure_from == host ]]; then
            step "N=$N 4/4 measure from the host: $measure, on all $N VMs at the same time"
            host_measure "$N" "$out" VMs $(for ip in $ips; do echo "$ip:8000"; done)
            continue
        fi
        step "N=$N 4/4 measure: $measure, in all $N VMs at the same time"
        tmpd="$(mktemp -d)"            # each VM's CSV (stdout), summary (stderr) and exit code
        i=0 pids=()
        for ip in $ips; do
            v_ssh "$ip" "cat > $tool" < "$ROOT/$TOOL"
        done
        for ip in $ips; do
            i=$(( i + 1 ))
            # "|| rc=$?": with set -e a failure would end this subshell before it writes the rc file.
            { rc=0; v_ssh "$ip" python3 "$tool" $(measure_args) --csv - > "$tmpd/$i.csv" 2> "$tmpd/$i.txt" || rc=$?
              echo "$rc" > "$tmpd/$i.rc"; } &
            pids+=($!)
        done
        for p in "${pids[@]}"; do wait "$p" || true; done

        # Record: every VM's rows go into the day's file. The summaries are only printed.
        fail=0 rows=0 i=0
        for ip in $ips; do
            i=$(( i + 1 ))
            echo "## VM $i ($ip)"
            cat "$tmpd/$i.txt"
            if [[ $(cat "$tmpd/$i.rc" 2>/dev/null) == 0 && $(wc -l < "$tmpd/$i.csv") -ge 2 ]]; then
                append_csv "$tmpd/$i.csv" "$out" "$N" "$i"
                rows=$(( rows + $(wc -l < "$tmpd/$i.csv") - 1 ))
            else
                fail=1
            fi
        done
        [[ $measure != ttft ]] || summary "$tmpd" "$N"
        rm -rf "$tmpd"
        echo "added $rows rows to $out"
        (( ! fail )) || die "$tool failed in at least one VM (see above); the others' rows are saved"
    done
    rm -f "$prep"
    echo "The VMs and $SERVER servers are still running. Stop with: ./03-vgpu-proxy/terminate_all_vms.sh"
}

# ---------------------------------------------------------------------------
# container: for each N, N rootless podman containers share the GPU through the
# host's amdgpu, each with its own llama.cpp server on port 8000 + I - 1, and all
# of them measure at the same time from inside.
# ---------------------------------------------------------------------------
C="$ROOT/02-container-env"

run_container() {
    local podman out_dir out tmpd N i name port fail p pids rows build
    local tool="${TOOL##*/}"
    podman="$(ctr_var PODMAN)"
    command -v "$podman" >/dev/null || die "podman is not installed; see 02-container-env/README.md"
    out_dir="${dir:-results/$platform/$(today)}"
    out="$out_dir/$measure-container$SUFFIX.csv"
    mkdir -p "$out_dir"

    step "0 give the GPU to the host ($HOST_DRIVER), and stop the vgpu-proxy VMs that share it"
    stop_baseline                              # may ask for sudo, if root started it
    [[ ! -d $V/vgpu-proxy ]] || "$V/terminate_all_vms.sh"      # their disks are kept
    "$V/return_gpu.sh"                         # asks for sudo only if the GPU is on vfio-pci

    step "1 build the $SERVER container image if it is missing (about 10 min)"
    SERVER="$SERVER" "$C/build_image.sh"

    for N in $n; do
        step "N=$N 1/3 stop all containers"
        "$C/terminate_all_containers.sh"

        step "N=$N 2/3 start $N containers sharing GPU $GPU_PCI ($VM_CPUS CPUs, $TENANT_MEMORY RAM each)"
        SERVER="$SERVER" "$C/spawn_containers.sh" start "$N"
        TRACE_CMDS=()
        for (( i = 1; i <= N; i++ )); do
            name="$(PLATFORM="$platform" bash -c "source '$C/container.conf' && name_of $i")"
            port="$(PLATFORM="$platform" bash -c "source '$C/container.conf' && port_of $i")"
            TRACE_CMDS+=("$podman exec $name cat /home/ubuntu/ttft-trace-$port.tsv")
            build="$("$podman" exec "$name" bash "$SERVE_NAME" version)" \
                || die "container $i does not serve the pinned $SERVER and model (see above); rebuild: SERVER=$SERVER ./02-container-env/build_image.sh --force"
            echo "container $i: $build"
            record_build container "$N" "$i" "$build"
        done
        record_vm_spec container "$out_dir"

        if [[ $measure_from == host ]]; then
            step "N=$N 3/3 measure from the host: $measure, on all $N containers at the same time"
            host_measure "$N" "$out" containers $(for (( i = 1; i <= N; i++ )); do
                echo "127.0.0.1:$(PLATFORM="$platform" bash -c "source '$C/container.conf' && port_of $i")"; done)
            continue
        fi
        step "N=$N 3/3 measure: $measure, in all $N containers at the same time"
        tmpd="$(mktemp -d)"            # each container's CSV (stdout), summary (stderr) and exit code
        pids=()
        for (( i = 1; i <= N; i++ )); do
            name="$(PLATFORM="$platform" bash -c "source '$C/container.conf' && name_of $i")"
            port="$(PLATFORM="$platform" bash -c "source '$C/container.conf' && port_of $i")"
            # The tools are mounted read-only at /opt/measure (spawn_containers.sh).
            { rc=0; "$podman" exec "$name" python3 "/opt/measure/$tool" --port "$port" $(measure_args) --csv - \
                  > "$tmpd/$i.csv" 2> "$tmpd/$i.txt" || rc=$?
              echo "$rc" > "$tmpd/$i.rc"; } &
            pids+=($!)
        done
        for p in "${pids[@]}"; do wait "$p" || true; done

        fail=0 rows=0
        for (( i = 1; i <= N; i++ )); do
            echo "## container $i"
            cat "$tmpd/$i.txt"
            if [[ $(cat "$tmpd/$i.rc" 2>/dev/null) == 0 && $(wc -l < "$tmpd/$i.csv") -ge 2 ]]; then
                append_csv "$tmpd/$i.csv" "$out" "$N" "$i"
                rows=$(( rows + $(wc -l < "$tmpd/$i.csv") - 1 ))
            else
                fail=1
            fi
        done
        [[ $measure != ttft ]] || summary "$tmpd" "$N" containers
        rm -rf "$tmpd"
        echo "added $rows rows to $out"
        (( ! fail )) || die "$tool failed in at least one container (see above); the others' rows are saved"
    done
    echo "The containers and $SERVER servers are still running. Stop with: ./02-container-env/terminate_all_containers.sh"
}

# ---------------------------------------------------------------------------
# --measure-from host: one host_measure_<NAME>.py on CLIENT_CPUS, for all servers.
# ---------------------------------------------------------------------------
cpus_of() {  # "0-2,5" -> one CPU number per line
    local part
    for part in ${1//,/ }; do seq "${part%-*}" "${part#*-}"; done
}

# Warn about any of the experiment's processes that may run on the client's CPUs.
check_pinning() {
    [[ -n $CLIENT_CPUS && -n $WORKLOAD_CPUS ]] || { echo "note: CPU pinning is off (CLIENT_CPUS or WORKLOAD_CPUS is empty)"; return 0; }
    local pid allowed bad=0
    for pid in $(pgrep -f -- "--api-socket path=$ROOT/|--api-socket path=$V/|vgpu-host-daemon|^/home/ubuntu/llama.cpp/build/bin/llama-server|^/home/ubuntu/vllm-venv/bin/|^VLLM::"); do
        allowed="$(awk '/^Cpus_allowed_list:/ {print $2}' "/proc/$pid/status" 2>/dev/null)" || continue
        [[ -n $allowed ]] || continue
        if [[ -n $(comm -12 <(cpus_of "$allowed" | sort) <(cpus_of "$CLIENT_CPUS" | sort)) ]]; then
            echo "warning: $(ps -o comm= -p "$pid") (pid $pid) may run on the client's CPUs: it has $allowed" >&2
            bad=1
        fi
    done
    (( ! bad )) || echo "warning: started before pinning? Stop it and run again; results may be disturbed" >&2
}

# vllm bench runs from a vLLM install on the host. The first vLLM run installs it.
ensure_vllm_client() {
    [[ $SERVER == vllm ]] || return 0
    step "the vLLM client on the host: $VLLM_CLIENT_VENV (the first install takes about 10 min, 20 GB)"
    VENV="$VLLM_CLIENT_VENV" bash "$U/vllm/load_vllm.sh" install 2>&1 | tail -n 1
    VENV="$VLLM_CLIENT_VENV" bash "$U/vllm/load_vllm.sh" version || die "$VLLM_CLIENT_VENV is not the pinned vLLM (see above)"
}

host_measure() {  # $1 N, $2 result file, $3 what they are (VMs, servers, containers), then HOST:PORT...
    local N=$1 out=$2 what=$3 t tmpd rc=0 rows=0 extra=()
    shift 3
    # vllm bench's own JSON and log of each server, next to the CSV (raw/ is not committed).
    [[ $SERVER != vllm ]] || extra=(--vllm-venv "$VLLM_CLIENT_VENV"
        --raw-dir "$(dirname "$out")/raw/$measure-$env-N$N-$(TZ="$RESULTS_TZ" date +%H%M%S)")
    if (( TTFT_TRACE )); then
        for t in "${TRACE_CMDS[@]}"; do extra+=(--trace-cmd "$t"); done
    fi
    for t in "$@"; do        # the host must reach each server (guest firewall, wrong IP, proxy)
        curl -sf --noproxy '*' -m 5 "http://$t/health" >/dev/null \
            || die "no answer from http://$t/health on the host; is the server up and listening on 0.0.0.0?"
    done
    check_pinning
    tmpd="$(mktemp -d)"
    ${CLIENT_CPUS:+taskset -c "$CLIENT_CPUS"} python3 "$ROOT/$HOST_TOOL" --targets "$(IFS=,; echo "$*")" \
        $(measure_args) "${extra[@]}" --csv - > "$tmpd/out.csv" 2> "$tmpd/host.txt" || rc=$?
    cat "$tmpd/host.txt"
    if [[ $(wc -l < "$tmpd/out.csv") -ge 2 ]]; then
        append_csv_server "$tmpd/out.csv" "$out" "$N"
        rows=$(( $(wc -l < "$tmpd/out.csv") - 1 ))
    fi
    [[ $measure != *ttft && $measure != ttft-detail ]] || summary "$tmpd" "$N" "$what"
    rm -rf "$tmpd"
    echo "added $rows rows to $out"
    (( rc == 0 )) || die "$measure failed on at least one server (see above); the others' rows are saved"
}

# Over all VMs (or containers): the mean of the means, and the worst p95, p99 and max.
summary() {  # $1: output folder, $2: N, $3: what they are (default VMs)
    cat "$1"/*.txt | awk -v n="$2" -v what="${3:-VMs}" '
        /^TTFT ms:/ {
            for (i = 3; i < NF; i += 2) v[$i] = $(i + 1)
            k++; sum += v["mean"]
            if (v["p95"] > p95) p95 = v["p95"]
            if (v["p99"] > p99) p99 = v["p99"]
            if (v["max"] > mx) mx = v["max"]
        }
        END {
            if (k) printf "## all %d %s: mean of means %.1f  worst p95 %.1f  worst p99 %.1f  worst max %.1f\n", k, what, sum / k, p95, p99, mx
            if (k < n) printf "## %d of %d %s gave no result\n", n - k, n, what
        }'
}

[[ $measure_from != host ]] || ensure_vllm_client
case $env in
    baseline) run_baseline ;;
    container) run_container ;;
    vgpu-proxy) run_vgpu ;;
esac
