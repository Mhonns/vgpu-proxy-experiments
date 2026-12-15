# vgpu-proxy experiments

**Research question:** How can GPU oversubscription be enabled securely in a
KVM-based environment?

**Follow-up question:** How many VMs can share one GPU before AI inference
performance drops too much?

A good result is more VMs per GPU with only a small loss in latency and response
time compared with a VM that has the GPU to itself.

> **Status: draft.** The design below is proposed and there are no results yet.
> `run.sh` can record the machine's specs (`init`), run the baseline with one
> server (`baseline --n 1`), run the vgpu-proxy sweep (`vgpu-proxy --n ...`),
> run N containers on the same GPU (`container --n ...`), and
> print the plan (`--dry-run`). All runs measure TTFT with llama.cpp, from inside
> the VMs or containers, or from the host with `--measure-from host`
> ([Measuring from the host](#measuring-from-the-host)); the vLLM load generator
> is not written yet.
>
> **vgpu-proxy is not public yet.** See [03-vgpu-proxy](03-vgpu-proxy/README.md).

## What is compared

Both environments are KVM virtual machines under Cloud Hypervisor, running the
same model and the same load.

| | Baseline: GPU passthrough | vgpu-proxy |
|---|---|---|
| Folder | [01-baseline](01-baseline/) | [03-vgpu-proxy](03-vgpu-proxy/) |
| How the VM reaches the GPU | VFIO: the VM owns the whole card | Guest shim forwards GPU calls to a host daemon |
| VMs per GPU | 1 | 1 to N |
| GPU driver in the guest | Yes (`amdgpu`) | No |
| GPU driver on the host | `vfio-pci` | `amdgpu` |
| VRAM limit per VM | None (whole card) | Quota set on the VM's daemon |

```text
Baseline                          vgpu-proxy

 VM                                VM 1        VM 2   ...   VM N
 vLLM                              vLLM        vLLM         vLLM
 ROCm + amdgpu                     shim        shim         shim
   │ VFIO                            │ shared    │            │
   │                                 │ memory    │            │
   │                               daemon 1    daemon 2     daemon N
   ▼                                 └───────────┴─────┬──────┘
  GPU                                                  ▼
                                                      GPU
```

Passthrough gives the whole card to one VM, so the baseline has no 2-VM or 8-VM
result. It is the reference that every vgpu-proxy result is compared with.

**Next:** containers ([02-container-env](02-container-env/README.md)) share the
GPU with no virtualization, as a reference for what VM isolation costs.
**Later:** AvA
([04-ava](04-ava/)) and virtio-nvgpu ([05-virtio](05-virtio/)) on an NVIDIA GPU.

## SPSC ring architecture

The tests use the SPSC (single-producer, single-consumer) version of vgpu-proxy,
wire protocol 6. Each guest process that uses the GPU gets its own **channel**:
one command ring, one response ring and one staging buffer. No two processes
ever write to the same ring, so the rings need no locks.

```text
 VM (one of N)                                        Host

 process A ── shim ──► command ring 0  ─────────────► ┌──────────────────┐
              shim ◄── response ring 0 ◄───────────── │ vgpu-host-daemon │
                                                      │ (one per VM)     │
 process B ── shim ──► command ring 1  ─────────────► │                  │──► GPU
              shim ◄── response ring 1 ◄───────────── │ one serve thread │
                                                      │ for all of the   │
   ...        up to 8 channels                        │ VM's channels    │
                                                      └──────────────────┘
              └─ shared memory (virtio-pmem, DAX) ─┘
              └─ virtio-vsock: wake-ups only ──────┘
```

1. The shim writes a command to its ring and moves `head` forward. Larger data,
   such as kernel arguments and copies, goes in the channel's staging buffer.
2. The daemon reads the command, moves `tail` forward, checks it against the
   VM's quota and memory, and runs it on the GPU.
3. If the command needs an answer, the daemon writes it to that channel's
   response ring.
4. While both sides are busy they only touch shared memory. A vsock wake-up is
   sent only when the other side has marked itself as sleeping.

If a command ring is full, only the process that owns it has to wait for space.
The daemon still serves all of a VM's channels from one thread, so a long
synchronize in one process can delay the others in the same VM. Other VMs have
their own daemons.

### Ring sizes

| | Command ring | Response ring |
|---|---|---|
| Direction | Guest to host | Host to guest |
| Producer / consumer | Guest process / daemon | Daemon / guest process |
| Slots (`RING_DEPTH`, `RESP_DEPTH`) | 8192 | 8192 |
| Slot size | 128 B | 64 B |
| Slot contents | 24 B header + 13 × 8 B arguments | 16 B header + 6 × 8 B return values |
| Ring header | 128 B (`head` and `tail` on separate cache lines) | 128 B |
| Size of one ring | 1 MiB + 128 B | 512 KiB + 128 B |
| Rings per VM | 8 | 8 |
| **Total per VM** | **8 MiB** | **4 MiB** |

## Experiments

| | Question | Baseline | vgpu-proxy |
|---|---|---|---|
| **E1: overhead** | What does the proxy cost with no sharing? | 1 VM | 1 VM |
| **E2: density** | How many VMs fit before performance drops too much? | 1 VM, as the reference | 1, 2, 4, 6, 8, 10, 12 VMs |
| **E3: sharing cost** | Is the slowdown from the proxy or from a busy GPU? | 1 VM running 1, 2, 4, 8 vLLM processes | 1, 2, 4, 8 VMs |
| **E4: isolation** | Can one VM affect or read another? | – | 2 VMs or more |

E3 matters because any GPU slows down when eight models share it. Running the
same number of models inside the passthrough VM shows how much of the slowdown
is not caused by vgpu-proxy. That VM gets the total vCPUs and RAM that the
vgpu-proxy VMs would have.

## Workload

| Setting | Value |
|---|---|
| Model | Qwen3.5-0.8B, FP8 (BF16 if FP8 does not work in both environments) |
| Server | vLLM, one per VM, OpenAI-compatible API |
| vLLM mode | `--enforce-eager` in both (vgpu-proxy requires it for now) |
| KV cache | Same fixed size in both (`--kv-cache-memory-bytes`) |
| Load generator | `vllm bench serve`, on the host, one client per vLLM server |
| Prompts | Same prompts, seed and output length in every run |
| Load patterns | Fixed request rate per server; and saturated |
| Repetitions | 3 per point, after a warm-up that is not measured |

KV cache size is fixed because vLLM otherwise takes a share of the VRAM it sees,
and the passthrough VM sees the whole card.

## Metrics

| Metric | Definition |
|---|---|
| **Latency** | Time to first token (TTFT) and time per output token (TPOT): p50, p95, p99 |
| **Response time** | From sending a request to its last token: p50, p95, p99 |
| **Dependency management** | Setup steps, guest disk size, time from a clean VM to the first token, GPU driver needed in the guest, guest/host ROCm versions that work together |
| Throughput | Output tokens/s, per VM and in total |
| Fairness | Slowest VM compared with the fastest VM in the same run |
| Host cost | CPU and RAM of the VMs and daemons, GPU use, VRAM used |

### When is it too many VMs?

The answer to the follow-up question is the largest N where all of these hold:

1. All N VMs start and load the model.
2. No request fails or times out.
3. In every VM, p95 TTFT, TPOT and response time are at most **2×** the
   passthrough baseline. *(Proposed limit, to be agreed before the first
   measured run.)*

### Isolation tests (E4)

| Test | Pass if |
|---|---|
| Allocate more than the quota | The allocation fails and other VMs are unaffected |
| Use a GPU address that belongs to another VM | The daemon rejects it |
| Read newly allocated VRAM | No data from another VM is visible |
| Kill a VM or its vLLM during a run | Other VMs keep serving and its VRAM is freed |
| One VM floods the GPU | Other VMs' p95 is measured and reported |

## Test machine

| | |
|---|---|
| CPU | AMD EPYC 9124, 16 cores / 32 threads |
| RAM | 247 GiB |
| GPU | AMD Radeon AI PRO R9700, 32 GiB (`gfx1201`) |
| Hypervisor | Cloud Hypervisor v54.0 on KVM |
| Guest | Ubuntu 26.04 |
| VM size | 4 vCPUs, 8 GiB RAM (proposed; [can be changed](#changing-the-vm-size)) |

The machine has two R9700s from different manufacturers. **Both environments use
the same physical card**, `0000:04:00.0`, so a difference between the cards
cannot affect the results. The card is moved between drivers when switching
environments, so the two never run at the same time.

## Folder layout

Files marked `*` are placeholders, and `+` do not exist yet.

```text
vgpu-proxy-experiments/
├── README.md
├── config.sh                      the experiment: same on every GPU
├── run.sh                         records the specs (init); runs the baseline, container and vgpu-proxy sweeps
├── platforms/
│   ├── amd-r9700.sh               GPU details: PCI address, driver, VRAM
│   └── nvidia-xxxx.sh *           to fill in when the card is known
├── 00-shared-resouces/            scripts to copy to a machine and run there, and the plots
│   ├── requirements-rocm.lock *   AMD packages
│   ├── requirements-cuda.lock *   NVIDIA packages, same vLLM version
│   ├── drivers/install_amd_driver.sh       AMD driver: firmware, rocm-smi, GPU access
│   ├── vllm/load_vllm.sh                   install vLLM and serve the model
│   ├── llama/load_llamacpp.sh              build llama.cpp and serve the model (GGUF)
│   ├── models/ +                           download and checksum script (weights are not committed)
│   ├── remote/run_on_hosts.sh              run a script on many machines at once over ssh
│   ├── measurement/measure_ttft.py         time to first token, run in the VM
│   ├── measurement/measure_ttft_ports.py   the same on N ports at once (baseline, N > 1)
│   ├── measurement/host_measure_ttft.py    time to first token of N servers at once, from the host
│   ├── measurement/host_measure_ttft_detail.py  how long each block of the TTFT takes, from the host
│   ├── measurement/ttft_trace.c            the tracer it needs inside each llama-server
│   ├── visualization/ttft_detail.py        the blocks of the TTFT by environment and N
│   ├── visualization/latency.py            mean TTFT by N: vgpu-proxy, baseline processes, containers
│   ├── visualization/fairness.py           how evenly N servers share the GPU, and the worst pairs
│   └── visualization/dependency.py         storage on the host and per guest, and the total by N
├── 01-baseline/
│   ├── vm.conf                    VM settings: GPU, tap, disk size
│   ├── power_vm.sh                start (creates it the first time) or stop the VM
│   ├── steal_gpu.sh               move the GPU from amdgpu to vfio-pci, for the VM
│   ├── ssh_vm.sh                  log in to the VM
│   ├── clean_vm.sh                delete the VM and all its files
│   ├── env.sh *                   vLLM servers in the passthrough VM
│   └── vms/                       the VM's files (ignored by git)
├── 02-container-env/              rootless podman containers sharing the GPU on amdgpu
│   ├── README.md                  what it is and how to run it
│   ├── container.conf             settings: podman, image, ports, the card's render node
│   ├── Containerfile              Ubuntu 26.04 + ROCm userspace + llama.cpp and the model (load_llamacpp.sh)
│   ├── build_image.sh             build the image once
│   ├── spawn_containers.sh        start N containers on one GPU, one llama.cpp each
│   ├── terminate_all_containers.sh stop and remove all of them
│   ├── env.sh *                   vLLM servers in those containers
│   └── isolation/ *               E4 tests
├── 03-vgpu-proxy/
│   ├── README.md                  how to get vgpu-proxy
│   ├── return_gpu.sh              move the GPU from vfio-pci back to amdgpu, for vgpu-proxy
│   ├── spawn_vms.sh               start N VMs sharing the GPU, one daemon each
│   ├── terminate_all_vms.sh       stop all of them, killing whatever does not stop
│   ├── env.sh *                   vLLM servers in those VMs
│   ├── isolation/ +               E4 tests
│   └── vgpu-proxy/                your clone (ignored by git)
├── 04-ava/                        later, NVIDIA
├── 05-virtio/                     later, NVIDIA
└── results/
    ├── amd-r9700/                 <d-m-yyyy>/: host-spec.json, driver-ver.json (init), vm-spec.json (each run),
    │                                           <measurement>-<environment>.csv,
    │                                           <measurement>-<environment>-from-host.csv
    │                              <date>-<name>/<environment>/n<N>/rep<R>/ (planned)
    └── nvidia-xxxx/
```

Each `env.sh` has the same three commands, so `run.sh` and the load generator do
not need to know which environment they are testing:

| Command | What it does |
|---|---|
| `env.sh up N` | Start N vLLM servers and wait until they answer |
| `env.sh endpoints` | Print one URL per server |
| `env.sh down` | Stop everything the script started |

For the baseline, N is the number of vLLM processes in the one VM.

## Recording the machine's specs

Run this once on the test day, before measuring, so each result folder records
the machine it came from:

```bash
./run.sh --platform amd-r9700 init
```

It writes three files to `results/amd-r9700/<d-m-yyyy>/` (today's date, such as
`10-12-2026`). Use `--dir DIR` for another folder.

The date is local time in `RESULTS_TZ` from `config.sh` (`Asia/Bangkok`). The host's clock is UTC, so
without this a run between 00:00 and 07:00 Bangkok time would go into the
previous day's folder. For another time zone: `RESULTS_TZ=Europe/Berlin ./run.sh ...`.
The `time_stamp` column inside the CSV files stays UTC.

| File | What it records |
|---|---|
| `host-spec.json` | Host OS, kernel and boot options, board, CPU, RAM, and each GPU: PCI address, driver now, PCIe link, NUMA node, IOMMU group, and which one the experiment uses |
| `vm-spec.json` | Not written by `init`. Each baseline, vgpu-proxy or container run writes its own section once its servers are up (the last N wins), keeping the other sections: the size it started (vCPUs, RAM, disk, image, VRAM quota, ring depths, server) and what each of its running VMs or containers reports about itself |
| `driver-ver.json` | Host kernel, `amdgpu` and `vfio-pci` builds, GPU firmware, ROCm and HIP packages, VBIOS, Cloud Hypervisor, the vgpu-proxy commit, the llama.cpp and vLLM versions the setup scripts install, and the driver and software inside each running VM |

Notes:

- `init` does not replace a file that already has content. Add `--force` to
  replace it.
- To record the guest side, start the VMs first. `init` reaches each running VM
  over ssh with your own key. A VM started with `sudo ./power_vm.sh start` trusts
  root's key, not yours, so it is listed as `"reachable": false`. Start it without
  `sudo` to include it.
- The VBIOS version is only readable while the card is on `amdgpu`, so on the
  host it is missing during baseline runs. The baseline VM reports it instead.
- Values that cannot be read are left out instead of stopping `init`.

## Choosing the measurement

`--m NAME` picks what to measure. It runs the tool
`00-shared-resouces/measurement/measure_<NAME>.py` inside the VMs, and
saves its rows to `results/amd-r9700/<d-m-yyyy>/<NAME>-baseline.csv` or
`<NAME>-vgpu-proxy.csv`. Without `--m`, it is `ttft`.

| Name | Tool | Measures |
|---|---|---|
| `ttft` | [measure_ttft.py](00-shared-resouces/measurement/measure_ttft.py) | Time to first token, one request at a time |
| `vllm-ttft` | [host_measure_vllm_ttft.py](00-shared-resouces/measurement/host_measure_vllm_ttft.py) | The same with vLLM servers and `vllm bench serve`, always from the host ([Measuring with vLLM](#measuring-with-vllm)) |
| `ttft-detail` | [host_measure_ttft_detail.py](00-shared-resouces/measurement/host_measure_ttft_detail.py) | How long each block of the TTFT takes, llama.cpp only, always from the host ([Measuring where the TTFT goes](#measuring-where-the-ttft-goes)) |

The baseline with N > 1 also needs `measure_<NAME>_ports.py`, which runs the same
measurement on N servers (ports) at once. For `ttft` that is
[measure_ttft_ports.py](00-shared-resouces/measurement/measure_ttft_ports.py).
It runs `measure_ttft.py` once per port and adds a `server` column. It is not a
measurement of its own, so `--m ttft_ports` is refused.

To add a measurement, put `measure_<NAME>.py` in that folder. It runs in the VM
with `python3`, and must accept `--csv -`: CSV with a header line on stdout, and
a summary for people on stderr. Its settings from `config.sh` go in
`measure_args()` in `run.sh`.

## Measuring from the host

`--measure-from host` runs the measurement on the host instead of inside each VM
or container. Without it, or with `--measure-from vm`, nothing changes.

```bash
./run.sh --platform amd-r9700 --measure-from host baseline --n "1 2 4 8"
./run.sh --platform amd-r9700 --measure-from host vgpu-proxy --n "1 2 4 8"
./run.sh --platform amd-r9700 --measure-from host container --n "1 2 4 8"
./run.sh --platform amd-r9700 --measure-from host container --n "1 2" --dry-run   # shows the servers
```

Every environment is set up as before (VMs, containers, llama.cpp). Only the
measuring step changes: one
[host_measure_ttft.py](00-shared-resouces/measurement/host_measure_ttft.py)
on the host measures all N servers at the same time.

| Environment | Servers it measures from the host |
|---|---|
| baseline | `<baseline VM IP>:8000` to `8000+N-1` (the VM on `vgpu-tap1`) |
| vgpu-proxy | `<VM i IP>:8000` for VMs 1 to N (one tap each) |
| container | `127.0.0.1:8000` to `8000+N-1` (the containers use the host network) |

What it does at each N:

1. Checks `/health` of every server from the host, and stops if one does not
   answer (server down, wrong IP, guest firewall).
2. Warns if a VM, vgpu-proxy daemon or container may run on the client's CPUs
   (see below), for example one started before the pinning existed.
3. Runs `host_measure_ttft.py` on `CLIENT_CPUS` with `--targets` set to all N
   servers. Each server gets its own process, which sends one request at a time,
   the same requests as `measure_ttft.py` (`INPUT_TOKENS`, `OUTPUT_TOKENS`,
   `SEED`). All servers first get their warm-up requests, then wait for each
   other, then start the measured requests together.
4. Adds the rows to `results/amd-r9700/<d-m-yyyy>/ttft-<environment>-from-host.csv`,
   with the same columns as the in-VM files (`vm` = the server, in the order of
   the table above). It also prints a summary per server, the line over all
   servers, and how long all servers were measured at the same time, for example:

```text
overlap:  all 4 servers measured at the same time for 31.2 s of 31.4 s (99%)
```

If one server fails, its rows are left out, the others are saved, and the run
stops. `llama-build.txt` lines say `measured_from=host` or `measured_from=vm`.

### Host CPUs

The client gets a physical core of its own, so the VMs, daemons and containers
do not slow down the measurement, and the client does not take their CPU time.
Both are set in `config.sh`:

| Setting | Default | Used by |
|---|---|---|
| `CLIENT_CPUS` | `15,31` (the two threads of one core) | `host_measure_ttft.py`, through `taskset` |
| `WORKLOAD_CPUS` | `0-14,16-30` | `power_vm.sh start`, `spawn_vms.sh start` and `spawn_containers.sh start`: the VM, its proxy, the vgpu-proxy daemons and the containers |

The start scripts limit themselves with `taskset` before starting anything, and
everything they start inherits it. Containers are limited the same way: rootless
podman has no `cpuset` cgroup here, so `--cpuset-cpus` would not work. Within
`WORKLOAD_CPUS` Linux still places the threads; nothing is pinned to one CPU.
`WORKLOAD_CPUS=` turns the pinning off. Check a process with
`taskset -cp <pid>`, or a container with
`podman exec <name> grep Cpus_allowed_list /proc/self/status`.

The pinning applies when a VM or container starts. One that was already running
keeps all CPUs; `run.sh` restarts them at each N anyway. Other users' VMs (such
as glidex's) are not limited and can still use the client's CPUs.

### Host or VM results

- Keep them apart. They go to different files, and should be different series
  in a plot: from the host, TTFT also includes the network path to the server.
- That path differs by environment: VMs answer through virtio-net and a tap,
  containers over loopback. It is part of each environment's real cost; say so
  when reporting results. To see its size, compare N = 1 measured from the host
  with N = 1 measured inside the same environment. (`host_measure_ttft.py` and
  `measure_ttft.py` agree: 39.4 and 39.1 ms on the same container, both from the host.)
- The baseline's servers still share the one VM's `BASELINE_CPUS`, but the client no
  longer does: from the host, no environment's client uses the VMs' CPUs.

## Measuring where the TTFT goes

```bash
./run.sh --platform amd-r9700 --m ttft-detail container --n "1 2 4 8"     # or baseline, vgpu-proxy
uv run 00-shared-resouces/visualization/ttft_detail.py results/amd-r9700/<d-m-yyyy>
```

This sends the same requests as `ttft` from the host, and splits each TTFT into
blocks. It works with llama.cpp only; `--measure-from` is ignored. Rows go to
`ttft-detail-<environment>.csv`, and the chart to `ttft-detail.png` and `.md`.

llama.cpp is not changed or rebuilt. `load_llamacpp.sh` with `TTFT_TRACE=1` compiles
[ttft_trace.c](00-shared-resouces/measurement/ttft_trace.c) next to the server and
loads it with `LD_PRELOAD`. It notes the time at the calls between the blocks.

| Column (ms) | From -> to |
|---|---|
| `network` | `ttft` minus the server's time: connect, HTTP both ways, the client |
| `receive` | The request arrives -> the first batch is submitted |
| `prefill_cpu` | The CPU builds the graph and calls HIP, until sampling starts, without the next two |
| `checkpoint` | llama.cpp saves its context between the two batches of the prompt |
| `gpu_wait` | The CPU waits for the GPU |
| `sample` | Pick the first token |
| `send` | First token -> its chunk is sent |

These follow each other and add up to `ttft`. Every block but `network` is timed on
one machine's clock, so the host and VM clocks need not agree. Four more columns
overlap them: `gpu_total` (GPU time from GPU events), `hip_launch` (time inside the
launch calls), `launches` and `batches`.

Read them with care:

- The GPU starts while the CPU is still submitting, so `gpu_wait` is only the wait
  that is left, not the GPU's work. `prefill_cpu` and `gpu_wait` can trade time
  between requests while the TTFT stays the same: compare their sum, or `gpu_total`.
- With N > 1, `gpu_total` includes the other tenants' turns on the GPU. N = 1 is the
  GPU's work alone.
- The logits are copied back before the wait ends, so that copy is in `gpu_wait`.
- For vgpu-proxy, the shim, ring and daemon are not separate: they are spread over
  `prefill_cpu`, `hip_launch` and `gpu_wait`. Compare with the container at N = 1.
- Tracing has a small cost: about 0.4% of the mean TTFT in a container. Use `ttft` for
  the TTFT itself, and this for its parts.

### Proof: why the checkpoint is faster on vgpu-proxy

`./proof-run.sh` runs llama.cpp in the baseline VM (it must be up, with llama.cpp built)
and changes only how the context checkpoint is copied to the CPU: `pageable` (llama.cpp as
it is), `same-stream`, `pinned-each` (like the vgpu-proxy daemon) and `pinned-once`. It
writes `proof.csv` (means) and `raw.csv` (every request) to
`results/<platform>/<dd-mm-yyyy>-<x>-proof/`. Settings are at the top of the script.

## Measuring with vLLM

```bash
./run.sh --platform amd-r9700 --m vllm-ttft baseline   --n "1 2 3 4 5 6 7 8"
./run.sh --platform amd-r9700 --m vllm-ttft vgpu-proxy --n "1 2 3 4 5 6 7 8"
./run.sh --platform amd-r9700 --m vllm-ttft container  --n "1 2 3 4 5 6 7 8"
```

A `--m` name that starts with `vllm` makes every VM and container serve vLLM
([load_vllm.sh](00-shared-resouces/vllm/load_vllm.sh)) instead of llama.cpp. The
steps, ports and result folder are the same as with `ttft`. The client is
`vllm bench serve` on the host, always: `--measure-from` is ignored.

| | What happens |
|---|---|
| Servers | `load_vllm.sh`: vLLM 0.34.0 for ROCm, `Qwen/Qwen3.5-0.8B` at a pinned revision, `--enforce-eager`, 1 GiB of KV cache, 4 requests at a time, no prefix cache, text only (`--language-model-only`). `version` must match the pins in every VM and container, and is written to `vllm-build.txt` |
| Client | [host_measure_vllm_ttft.py](00-shared-resouces/measurement/host_measure_vllm_ttft.py) on `CLIENT_CPUS`: one `vllm bench serve` per server (random prompts of `INPUT_TOKENS`, `OUTPUT_TOKENS` out, one request at a time, `--seed`), all started together after a warm-up. It runs from `VLLM_CLIENT_VENV` (default `~/vllm-venv`), which the first run installs (20 GB), with no GPU visible |
| baseline | One VM runs all N servers, with `BASELINE_CPUS` and `BASELINE_MEMORY` (16 vCPUs, 32 GB), as for llama.cpp |
| vgpu-proxy | Each VM gets `VM_CPUS` and `VM_MEMORY`, like for llama.cpp. vLLM is installed only in VM 1, whose disk then becomes `images/base.raw` (`vm.sh template`); VMs 2 and up are recreated as copy-on-write overlays of it. **A VM made before that has its disk deleted** (it held only llama.cpp) |
| container | A second image, `localhost/vgpu-exp-vllm:0.34.0` ([Containerfile.vllm](02-container-env/Containerfile.vllm), about 20 GB), each container with `VM_CPUS` and `VM_MEMORY`. `SERVER=vllm ./02-container-env/build_image.sh` builds it by hand |

One vLLM server takes about 3.5 GB of RAM and 3.5 GiB of VRAM, so it fits the
default 4 GB VM, 8 fit on the 32 GiB R9700, and each fits the 4 GiB vgpu-proxy
quota. It fits in 4 GB only because the model's vision encoder is off
(`--language-model-only`); with it, vLLM runs out of memory while starting.

Results go to `vllm-ttft-<environment>.csv`, one row per request:

| Column | Meaning |
|---|---|
| `tries` | 1, 2, ... for each server |
| `ttft` | Time to first token, ms |
| `tpot` | Time per output token after the first, ms |
| `itl` | Mean time between tokens, ms |
| `e2el` | The whole request, ms |
| `input_tokens`, `output_tokens` | As sent and received |
| `time_stamp` | When the request was sent, UTC |
| `n_vms`, `vm` | N, and which server |

`vllm bench serve`'s own JSON (every token time) and log of each server are kept
in `raw/vllm-ttft-<environment>-N<N>-<time>/`, which is not committed.

## Running the baseline

```bash
./run.sh --platform amd-r9700 --m ttft baseline --n 1
./run.sh --platform amd-r9700 --m ttft baseline --n "1 2 4 8"   # N servers in the one VM
```

It asks for your sudo password once, then does everything else on its own. The
first run takes about 20 minutes, mostly building llama.cpp.

With N > 1, the one passthrough VM runs N llama.cpp servers (ports 8000 to
8000+N-1) that share its GPU, and all are measured at once. This is the
baseline's version of N vgpu-proxy VMs: it shows how much TTFT grows just from
sharing the GPU, so the difference to vgpu-proxy at the same N is what
vgpu-proxy itself adds. All N servers and their clients share the one VM's
`BASELINE_CPUS` (16) and `BASELINE_MEMORY` (32G), while each vgpu-proxy VM has
its own `VM_CPUS` and `VM_MEMORY` (2, 4G): at N=8 that is the same total.

| Step | What it does |
|---|---|
| 1. Clean | Stops the baseline VM and deletes it (`clean_vm.sh`). If the old VM was started with `sudo`, it is cleaned with `sudo` |
| 2. Start | Creates a new VM (`power_vm.sh start`), then waits for its first boot and the reboot that loads the GPU firmware |
| 3. Driver | Copies `install_amd_driver.sh` into the VM and runs it. Reboots the VM once more if the GPU is not up |
| 4. llama.cpp | Copies `load_llamacpp.sh` into the VM, builds llama.cpp, and checks it is the pinned build and model |
| 5. Servers (each N) | Stops any servers, then starts N of them in the background on ports 8000 and up (logs: `~/llama-server-<port>.log` in the VM) |
| 6. Measure and record (each N) | Runs the tool on every server at once (`measure_ttft.py` for N = 1, `measure_ttft_ports.py` for N > 1) with `INPUT_TOKENS`, `OUTPUT_TOKENS` and `SEED` from `config.sh`, and adds the rows to `results/amd-r9700/<d-m-yyyy>/ttft-baseline.csv`, with `n_vms` = N and `vm` = the server (see [Result files](#result-files)). If a server fails, the others' rows are kept and the run stops |

Notes:

- **Step 1 deletes the baseline VM and everything installed in it.**
- Each run adds rows to the day's file, so earlier runs are kept. The summary
  (mean, p50, p95, p99) is printed but not saved.
- Use `--dir DIR` to write the result to another folder. Change the VM size
  with `VM_CPUS` and `VM_MEMORY` (see [Changing the VM size](#changing-the-vm-size)).
- The VM is started without `sudo`, so it trusts your own ssh key
  (`~/.ssh/id_ed25519`). You need that key, and `./run.sh ... init` can then
  read the VM's specs too.
- The VM and the server keep running afterwards. Stop them with
  `./01-baseline/power_vm.sh stop`.
- Only `--n 1` works so far. `REPS` in `config.sh` is not used yet: each run
  measures once.

## Running the vgpu-proxy sweep

```bash
./run.sh --platform amd-r9700 --m ttft vgpu-proxy --n "1 2 4"
```

Without `--n`, it uses `N_LIST` from `config.sh` (1 2 4 6 8 10 12). It asks for
your sudo password once, and keeps it valid for the whole sweep.

| Step | What it does |
|---|---|
| 0. GPU to the host | Stops the baseline VM if it is running (with `sudo` if root started it) and the containers of `02-container-env` (if podman is installed), then runs `03-vgpu-proxy/return_gpu.sh` (vfio-pci → amdgpu) |
| Then for each N: | |
| 1. Stop | Stops all vgpu-proxy VMs and daemons (`terminate_all_vms.sh`). Their disks are kept |
| 2. Start | Starts VMs 1 to N on the one GPU (`spawn_vms.sh start N`), creating the ones that do not exist yet |
| 3. llama.cpp | In every VM at once (`run_on_hosts.sh`): waits for first-boot setup, switches apt to the host's Ubuntu mirror, installs llama.cpp where it is missing, and starts the server |
| 4. Measure | Runs the measurement tool in all N VMs at the same time, and adds every VM's rows to `results/amd-r9700/<d-m-yyyy>/ttft-vgpu-proxy.csv` |

All N and all VMs go into the one file; the `n_vms` and `vm` columns tell them
apart (see [Result files](#result-files)). It also prints each VM's summary and a
line over all VMs, which are not saved:

```text
## all 4 VMs: mean of means 52.3  worst p95 61.0  worst p99 70.2  worst max 75.4
```

If a VM fails to measure, the run stops; the other VMs' rows are still saved.

### Result files

One file per measurement and environment each day:
`results/amd-r9700/<d-m-yyyy>/ttft-baseline.csv` and `ttft-vgpu-proxy.csv`. Every
request is one row, without the warm-up requests. Later runs on the same day
add rows to the same file; a new run starts again at `tries` 1.

```csv
tries,ttft,time_stamp,n_vms,vm
1,43.102,2026-12-10T02:41:15.123Z,1,1
2,42.871,2026-12-10T02:41:15.321Z,1,1
```

| Column | Meaning |
|---|---|
| `tries` | Request number in this run: 1, 2, 3, ... |
| `ttft` | Time to first token, in milliseconds |
| `time_stamp` | When the request was sent, UTC (ISO 8601), from the VM's clock |
| `n_vms` | How many VMs shared the GPU in this run (baseline: how many llama.cpp servers shared it in the one VM) |
| `vm` | Which VM the row comes from, 1 to `n_vms` (baseline: which server, port 8000 + vm - 1) |

The first three columns come from the tool; `run.sh` adds `n_vms` and `vm`. If
the day's file already has other columns (another version of the tool), `run.sh`
stops instead of mixing them: rename the old file first.

**Same build and model in both.** The baseline and vgpu-proxy runs both use
`load_llamacpp.sh`, which pins the llama.cpp commit, the GGUF model (repo,
revision and sha256) and the server flags. Before measuring, `run.sh` runs
`load_llamacpp.sh version` in every VM. It stops if a VM serves anything
other than the pinned build and model. It also adds a line per VM to
`llama-build.txt` in the date folder (the commit and model sha256), so you can
see that both CSVs come from the same build and model. A VM installed from
other pins (for example a vgpu-proxy VM from before a pin change) is rebuilt
the next time `install` runs.

The VM size and VRAM quota are not in the CSV; each run writes them to
`vm-spec.json` in the same date folder. Record the host and versions with
`./run.sh --platform amd-r9700 init` (`host-spec.json`, `driver-ver.json`).

Notes:

- The VMs keep their disks between runs, so llama.cpp is built only once in
  each VM. A new VM builds it the first time it is used (about 10 minutes; new
  VMs build at the same time). To skip that, install llama.cpp in VM 1 and make
  it the template (see [03-vgpu-proxy](03-vgpu-proxy/README.md#start-n-vms-on-one-gpu)).
- VM size, VRAM quota and ring sizes come from `config.sh` (`VM_CPUS`,
  `VM_MEMORY`, `VRAM_QUOTA_GIB`, `RING_DEPTH`, `RESP_DEPTH`).
- The VMs and servers keep running afterwards. Stop them with
  `./03-vgpu-proxy/terminate_all_vms.sh`.
- Each N is measured once; `REPS` is not used yet.

## Running the container sweep

```bash
./run.sh --platform amd-r9700 --m ttft container --n "1 2 4"
```

N rootless podman containers share the GPU through the host's `amdgpu`, with
no VM and no proxy (see [02-container-env](02-container-env/README.md)). It needs
podman (`sudo apt install podman`). It asks for sudo only to stop a baseline VM
that root started, or to move the GPU off `vfio-pci`.

| Step | What it does |
|---|---|
| 0. GPU to the host | Stops the baseline VM and all vgpu-proxy VMs (their disks are kept), then runs `return_gpu.sh` |
| 1. Image | Builds the container image if it does not exist (`build_image.sh`, about 10 min, once) |
| Then for each N: | |
| 1. Stop | Stops and removes all containers (`terminate_all_containers.sh`) |
| 2. Start | Starts containers 1 to N (`spawn_containers.sh start N`) on ports 8000 to 8000+N-1, each with `VM_CPUS` CPUs and `VM_MEMORY` RAM, and checks each sees exactly one GPU. Then checks each serves the pinned llama.cpp and model, and adds a line per container to `llama-build.txt` |
| 3. Measure | Runs the tool inside all N containers at the same time, and adds their rows to `results/amd-r9700/<d-m-yyyy>/ttft-container.csv` |

The CSV has the same columns as the others; `n_vms` and `vm` count containers.
After a pin change in `load_llamacpp.sh`, the build check fails: rebuild with
`./02-container-env/build_image.sh --force`. The containers keep running
afterwards; stop them with `./02-container-env/terminate_all_containers.sh`. The
vgpu-proxy sweep stops them too, because both use the GPU through `amdgpu`.

## Measuring fairness

```bash
uv run 00-shared-resouces/visualization/fairness.py results/amd-r9700/<d-m-yyyy>
uv run 00-shared-resouces/visualization/fairness.py results/amd-r9700/<d-m-yyyy> --from-host
```

[fairness.py](00-shared-resouces/visualization/fairness.py) shows how evenly the N
VMs, containers or processes share the GPU, from the CSV files of a day. It writes
`fairness.png` and `fairness.md` to that folder (`fairness-from-host.*` with
`--from-host`, which reads the `ttft-<environment>-from-host.csv` files).

It uses Jain's index, `(x1 + ... + xN)^2 / (N * (x1^2 + ... + xN^2))`: 1 when every
server gets the same, 1/N when one server gets everything.

Here x is the work done by each server: its requests per second while all N servers
were busy, which is its share of the GPU. The worst pair is most work / least work.

One badly treated server can hide in Jain's index, so the report also names the
worst pair at each N (such as `VM 3 / VM 2 = 3.49x`) and lists the least fair N of
each environment.

## Measuring storage

```bash
uv run 00-shared-resouces/visualization/dependency.py results/amd-r9700/<d-m-yyyy>
uv run 00-shared-resouces/visualization/dependency.py results/amd-r9700/<d-m-yyyy> --measure   # measure again
```

[dependency.py](00-shared-resouces/visualization/dependency.py) shows how much storage
each environment needs, and for what. Run it on the host, after each environment has
run once, with the passthrough VM and vgpu-proxy VM 1 stopped. It starts no VM and
needs no `sudo`: it reads the VM disks read-only and lists the files of the container
image in a temporary container. It writes to that folder:

| File | What it shows |
|---|---|
| `storage.csv` | The measured sizes, by environment and component |
| `dependency-stack.png` | Storage on the host and per guest: driver, firmware, ROCm, vgpu-proxy, llama.cpp, model, build tools, Ubuntu |
| `dependency-tenants.png` | Total for N tenants, **calculated** as host + N × per guest |

- Passthrough tenants are processes in one VM, so its disk is stored once.
- All containers share one image. Each adds only its writable layer.
- Each vgpu-proxy VM has a full disk of its own. `load_llamacpp.sh` also installs
  ROCm there to build llama.cpp, but it is not needed to run it: with ROCm and the
  `amdgpu` module deleted, llama.cpp still ran on the GPU. The chart shows both
  hatched, as unused.
- Left out: the host's own Ubuntu, `apt`'s downloads and package lists, and kernels
  installed later by automatic updates.

## Planned usage

```bash
./run.sh --platform amd-r9700 baseline --n "1"                  # reference result
./run.sh --platform amd-r9700 vgpu-proxy --n "1 2 4 6 8 10 12"  # density sweep
./run.sh --platform amd-r9700 baseline --n "1 2 4 8"            # sharing cost (E3)
uv run 00-shared-resouces/visualization/latency.py results/amd-r9700/<d-m-yyyy>   # mean TTFT by N
uv run 00-shared-resouces/visualization/fairness.py results/amd-r9700/<d-m-yyyy>  # fairness by N
uv run 00-shared-resouces/visualization/dependency.py results/amd-r9700/<d-m-yyyy>  # storage by component and by N
```

Add `--dry-run` to check the settings and print the plan without running it.

## Setting up a machine

Two scripts prepare a machine that owns an AMD GPU, such as the baseline VM
(Ubuntu 26.04). Each is a single file that needs nothing else from this
repository: copy it to the machine and run it there as a normal user with `sudo`.

| Script | What it does |
|---|---|
| [install_amd_driver.sh](00-shared-resouces/drivers/install_amd_driver.sh) | Installs the GPU firmware and `rocm-smi`, loads `amdgpu`, and gives your user access to the GPU |
| [load_vllm.sh](00-shared-resouces/vllm/load_vllm.sh) | Installs vLLM with its own ROCm (first run only), then serves the model on port 8000 |
| [load_llamacpp.sh](00-shared-resouces/llama/load_llamacpp.sh) | Or instead of vLLM: builds llama.cpp and downloads the model as a GGUF file (first run only), then serves it on port 8000 |

```bash
bash install_amd_driver.sh     # then log out and back in, or reboot if it says so
rocm-smi                       # the GPU should be listed
bash load_vllm.sh              # or "bash load_vllm.sh install" to only install
```

When the server is ready, test it from another shell on the same machine:

```bash
curl -s localhost:8000/v1/completions -H 'Content-Type: application/json' \
    -d '{"model": "Qwen/Qwen3.5-0.8B", "prompt": "The capital of France is", "max_tokens": 24, "temperature": 0}'
```

- vLLM needs about 25 GB of free disk. llama.cpp needs about 5 GB and takes
  about 10 minutes to build on 4 vCPUs.
- Use **one** of the two, and the same one in every environment: their results
  cannot be compared with each other. llama.cpp serves `Qwen3.5-0.8B-Q8_0.gguf`,
  8-bit like the planned FP8 model but not the same file, and is pinned to
  version `b12015`, the version tested with vgpu-proxy. Newer GGUF files of
  this model need a newer llama.cpp.
- `load_llamacpp.sh` works in vgpu-proxy VMs too. It stops if llama.cpp sees no
  GPU, because it would otherwise run on the CPU without saying so.
- It checks the downloaded model against `MODEL_SHA256`, and rebuilds when the
  install was made from other pins. `bash load_llamacpp.sh version` prints the
  build and model in use, and exits 1 if they are not the pins.
- Change settings from the environment, for example
  `PORT=8001 bash load_vllm.sh`. The defaults repeat `config.sh` and
  `requirements-rocm.lock`; change them together.
- It serves the original model, not the FP8 copy, which does not exist yet.
- Do not run the driver script in a vgpu-proxy guest: those have no GPU driver.

### Measuring time to first token

Copy [measure_ttft.py](00-shared-resouces/measurement/measure_ttft.py) to
the VM and run it there while `load_vllm.sh` or `load_llamacpp.sh` is serving in
another shell:

```bash
python3 measure_ttft.py                              # 50 requests, after 5 warm-up requests
python3 measure_ttft.py --requests 200 --csv ttft.csv
python3 measure_ttft.py --csv - > ttft.csv            # CSV on stdout, summary on stderr
```

It sends one request at a time (512 tokens in, 128 out, as in `config.sh`) and
prints the mean, p50, p95, p99, minimum and maximum. With `--csv` it also writes
every request (`tries,ttft,time_stamp`, see [Result files](#result-files)). It sends the same prompts
every run, so `load_llamacpp.sh` turns llama.cpp's prompt cache off: with it on,
a second run on the same server measures cache hits instead of real prompt
processing. To measure VMs that share a
GPU, run it in all of them at the same time. This is a quick check from inside
the VM; the final results use `vllm bench serve` from the host.

### Starting VMs that share the GPU

[spawn_vms.sh](03-vgpu-proxy/spawn_vms.sh) starts N vgpu-proxy VMs on one GPU.
See [03-vgpu-proxy](03-vgpu-proxy/README.md#start-n-vms-on-one-gpu).

### Running a script on every VM

[run_on_hosts.sh](00-shared-resouces/remote/run_on_hosts.sh) copies a
script to many machines over ssh and runs it on all of them at the same time. It
works with any machines you can log in to with an ssh key, not only these VMs.
For example, llama.cpp on every running vgpu-proxy VM:

```bash
cd 03-vgpu-proxy
R=../00-shared-resouces/remote/run_on_hosts.sh
LLAMA=../00-shared-resouces/llama/load_llamacpp.sh
$R -u ubuntu --any-host-key -H "$(./spawn_vms.sh ips)" --detach --wait-port 8000 $LLAMA
$R -u ubuntu --any-host-key -H "$(./spawn_vms.sh ips)" --stop $LLAMA       # stop the servers
```

| Option | What it does |
|---|---|
| (none) | Run the script on every host, wait, and fail if it failed anywhere |
| `--detach` | Start it in the background, for servers; its log is `~/<script>.log` on each host |
| `--wait-port P` | With `--detach`: wait until every host answers on port P (up to 30 min) |
| `--stop` | Stop what `--detach` started |
| `-H "hosts"` or `-f file` | The hosts; `user@host` works |
| `-e NAME=VALUE` | Pass a setting to the script, e.g. `-e PARALLEL=8` |
| `--any-host-key` | Skip the ssh host key check: for VMs that get recreated, never for real machines |

Output is prefixed with the host's name. `--help` lists every option.

### Changing the VM size

| Setting | Default | Where | Takes effect |
|---|---|---|---|
| `BASELINE_CPUS` | `16` | `config.sh` | Next start (every `run.sh` baseline run) |
| `BASELINE_MEMORY` | `32G` | `config.sh` | Next start (every `run.sh` baseline run) |
| `DISK_SIZE` | `60G` | `01-baseline/vm.conf` | Only when the VM is created |

Edit the file to change the default, or set the value for one start of the
baseline VM:

```bash
cd 01-baseline
./power_vm.sh stop
BASELINE_CPUS=8 BASELINE_MEMORY=16G ./power_vm.sh start
./ssh_vm.sh "nproc; free -h"       # check the new size
```

`config.sh` is shared with vgpu-proxy. Use the same size in both environments
when comparing them (E3 is the exception: see [Experiments](#experiments)).

## Running on another GPU

The experiment stays the same and only the platform file changes:

1. Add `platforms/<gpu>.sh` and `results/<gpu>/`. For NVIDIA, rename the
   `nvidia-xxxx` placeholders.
2. Use the same `config.sh`, model files and vLLM version.
3. Run the passthrough baseline on that GPU first.

Compare each environment with the baseline **on the same GPU**. Comparing AMD
and NVIDIA times directly mostly measures the cards. vgpu-proxy cannot run this
workload on NVIDIA yet, because its guests cannot launch CUDA kernels.

## Keeping results

- Each run gets a new folder. Never edit or overwrite an old one; if a run is
  bad, mark it as invalid and say why.
- Each run has a `meta.json` with the commits of this repository and vgpu-proxy,
  the GPU, driver, ROCm or CUDA and vLLM versions, the model checksum and the
  settings used.
- Commit `meta.json`, summary CSVs and plots. Raw output goes in `raw/`, which
  git ignores; attach it to a GitHub Release.
- Tag each finished set, for example `results-amd-v1`.
- If the method changes, rerun every platform before comparing them.

## Setup notes

**Both**
- Stop other VMs and programs that use the card before measuring.
- Record the vgpu-proxy commit, kernel, ROCm, vLLM and model versions, CPU
  governor and other running VMs with every result.

**Baseline**
- Bind the card to `vfio-pci`: `01-baseline/steal_gpu.sh` (uses `sudo`;
  `power_vm.sh start` also does it). It is alone in its IOMMU group, so no other
  device has to move with it.
- The user running the VM needs access to the card's `/dev/vfio/<group>`.
- VFIO locks all of the VM's RAM. The locked-memory limit (`ulimit -l`) is
  currently 8 MiB and must be raised above the VM's size.
- The VMs and the container images download Ubuntu packages from
  `http://mirror1.ku.ac.th/ubuntu/` (`APT_MIRROR` in `01-baseline/vm.conf` and
  `02-container-env/container.conf`), because `archive.ubuntu.com` can be very
  slow from here. Set `APT_MIRROR=` for Ubuntu's default, or `APT_MIRROR=<url>`
  for another mirror. `run.sh` also switches existing vgpu-proxy VMs to it.
- The guest needs the `amdgpu` kernel driver and firmware, and must **not** have
  the vgpu-proxy shim or its environment variables.

**vgpu-proxy**
- Clone it into `03-vgpu-proxy/vgpu-proxy` ([access needed](03-vgpu-proxy/README.md)).
- Bind the card to `amdgpu`: stop the baseline VM, then run
  `03-vgpu-proxy/return_gpu.sh` (uses `sudo`; `run.sh ... vgpu-proxy` does
  both).
- Build the daemon and the guest shim from the same commit.
- Each VM needs a network tap (root, once per boot); `spawn_vms.sh` creates it.
- Build one template VM with vLLM and the model installed, then create the
  measured VMs as copies of it.

## Plan

- [ ] Run the FP8 model in one passthrough VM
- [ ] Run the same model in one vgpu-proxy VM and compare the output
- [ ] Agree the performance limit, VM size and request rate
- [ ] Write the shared scripts and both `env.sh` files
- [ ] E1: overhead with one VM
- [ ] E2: density sweep
- [ ] E3: sharing cost
- [ ] E4: isolation tests
- [ ] Add containers, then AvA and virtio-nvgpu on NVIDIA
