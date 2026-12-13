# The experiment: the same on every GPU. Hardware details go in platforms/.
# Override from the environment, e.g. REPS=1 ./run.sh ...
# PLACEHOLDER: values marked "proposed" are not agreed yet.

# Workload
MODEL="${MODEL:-Qwen/Qwen3.5-0.8B}"          # source of the FP8 copy
MODEL_REV="${MODEL_REV:-2fc06364715b967f1860aea9cf38778875588b17}"
KV_CACHE_BYTES="${KV_CACHE_BYTES:-1073741824}"   # proposed: 1 GiB
REQUEST_RATE="${REQUEST_RATE:-}"             # TODO: requests/s per vLLM server
INPUT_TOKENS="${INPUT_TOKENS:-512}"          # proposed
OUTPUT_TOKENS="${OUTPUT_TOKENS:-128}"        # proposed
SEED="${SEED:-0}"

# Result folders and file names use this time zone's date and time (the host
# clock is UTC). The time_stamp column in the CSV files stays UTC.
RESULTS_TZ="${RESULTS_TZ:-Asia/Bangkok}"

# Sweep
N_LIST="${N_LIST:-1 2 3 4 5 6 7 8}"          # VMs (baseline: vLLM processes in one VM)
REPS="${REPS:-3}"

# Each VM
VM_CPUS="${VM_CPUS:-2}"                      # proposed
VM_MEMORY="${VM_MEMORY:-4G}"                 # proposed
VRAM_QUOTA_GIB="${VRAM_QUOTA_GIB:-4}"        # vgpu-proxy only
VRAM_WAIT_SECS="${VRAM_WAIT_SECS:-60}"       # vgpu-proxy only; then "does not fit"

# vLLM (run.sh --m vllm-ttft). One vLLM server needs about 3.5 GB of RAM and 3.5 GiB
# of VRAM (KV_CACHE_BYTES of KV cache, 4 requests at a time), so it fits one VM's size
# above. The baseline VM, which runs all N servers, gets VM_CPUS and VM_MEMORY times
# the largest N, unless VM_CPUS / VM_MEMORY are given on run.sh's command line (then
# it gets them as they are).
# The vLLM install on the host that runs "vllm bench serve" (run.sh installs it if missing).
VLLM_CLIENT_VENV="${VLLM_CLIENT_VENV:-$HOME/vllm-venv}"

# Host CPUs. The measuring client (run.sh --measure-from host) gets its own
# physical core; every VM, vgpu-proxy daemon and container runs on the others.
# CPU 15 and 31 are the two threads of one core on the EPYC 9124
# (/sys/devices/system/cpu/cpu15/topology/thread_siblings_list).
# WORKLOAD_CPUS= turns the pinning off.
CLIENT_CPUS="${CLIENT_CPUS-15,31}"
WORKLOAD_CPUS="${WORKLOAD_CPUS-0-14,16-30}"
# Limit this shell, and so everything it starts, to WORKLOAD_CPUS. Done with
# taskset, not podman --cpuset-cpus: rootless podman has no cpuset cgroup here.
pin_to_workload_cpus() { [[ -z $WORKLOAD_CPUS ]] || taskset -cp "$WORKLOAD_CPUS" $$ >/dev/null; }

# vgpu-proxy SPSC rings (README.md, "SPSC ring architecture")
VGPU_PROXY_COMMIT="${VGPU_PROXY_COMMIT:-2251ec7}"
RING_DEPTH="${RING_DEPTH:-8192}"             # command slots per channel, 128 B each
RESP_DEPTH="${RESP_DEPTH:-8192}"             # response slots per channel, 64 B each
