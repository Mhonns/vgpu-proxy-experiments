# vgpu-proxy experiments

**Research question:** How can GPU oversubscription be enabled securely in a
KVM-based environment?

**Follow-up question:** How many VMs can share one GPU before AI inference
performance drops too much?

A good result is more VMs per GPU with only a small loss in latency and response
time compared with a VM that has the GPU to itself.

> **Status: draft.** The design below is proposed and there are no results yet.
> The scripts are placeholders: only `./run.sh --dry-run` works.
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

**Later:** containers ([02-container-env](02-container-env/)), and AvA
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

### Shared memory of one VM (1 GiB)

| Offset | Area | Size |
|---|---|---|
| `0x0000000` | Superblock: header, telemetry, session table (which process owns which channel) | 8 KiB |
| `0x0002000` | 8 command rings | 8 MiB |
| `0x0802400` | 8 response rings | 4 MiB |
| `0x0C03000` | 8 staging buffers, 16 MiB each | 128 MiB |
| `0x8C03000` | Pinned memory pool, which the GPU accesses directly | about 884 MiB |

The rings take about 1.2% of the region. Across all VMs:

| VMs | 1 | 4 | 8 | 12 |
|---|---|---|---|---|
| Rings | 12 MiB | 48 MiB | 96 MiB | 144 MiB |
| Shared regions (host RAM) | 1 GiB | 4 GiB | 8 GiB | 12 GiB |

Every VM in a run uses the same ring sizes. They are set in
[config.sh](config.sh) and must be powers of two from 64 to 65536. As an optional
extra test, 1024 slots for both rings reduces ring memory from 12 MiB to 1.5 MiB
per VM.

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

### Oversubscription ratio

```text
ratio = (number of VMs × VRAM quota per VM) / physical VRAM
```

With an 8 GiB quota on a 32 GiB card:

| VMs | 1 | 2 | 4 | 6 | 8 | 10 | 12 |
|---|---|---|---|---|---|---|---|
| Ratio | 0.25 | 0.5 | 1.0 | 1.5 | 2.0 | 2.5 | 3.0 |

This is oversubscription of **quotas**. The memory the VMs really use must still
fit on the card: an allocation with no room waits until another VM frees memory.
Runs therefore set a 60 s limit on that wait, and a VM that reaches it counts as
"does not fit". Both the quota ratio and the VRAM actually used are reported.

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
| VM size | 2 vCPUs, 8 GiB RAM (proposed) |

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
├── run.sh *                       runs one environment on one platform
├── platforms/
│   ├── amd-r9700.sh               GPU details: PCI address, driver, VRAM
│   └── nvidia-xxxx.sh *           to fill in when the card is known
├── 00-shared-resouces/
│   ├── model/ +                   download and checksum script (weights are not committed)
│   ├── requirements-rocm.lock *   AMD packages
│   ├── requirements-cuda.lock *   NVIDIA packages, same vLLM version
│   ├── load.sh *                  load generator
│   ├── monitor.sh *               GPU, VRAM, CPU and RAM during a run
│   └── analyze.py *               tables and plots
├── 01-baseline/
│   └── env.sh *                   passthrough VM
├── 02-container-env/              later
├── 03-vgpu-proxy/
│   ├── README.md                  how to get vgpu-proxy
│   ├── env.sh *                   VMs and daemons, through vgpu-proxy's vm.sh
│   ├── isolation/ +               E4 tests
│   └── vgpu-proxy/                your clone (ignored by git)
├── 04-ava/                        later, NVIDIA
├── 05-virtio/                     later, NVIDIA
└── results/
    ├── amd-r9700/                 <date>-<name>/<environment>/n<N>/rep<R>/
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

## Planned usage

```bash
./run.sh --platform amd-r9700 baseline --n "1"                  # reference result
./run.sh --platform amd-r9700 vgpu-proxy --n "1 2 4 6 8 10 12"  # density sweep
./run.sh --platform amd-r9700 baseline --n "1 2 4 8"            # sharing cost (E3)
python3 00-shared-resouces/analyze.py results/amd-r9700/<date>-<name>
```

Add `--dry-run` to check the settings and print the plan without running it.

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
- Bind the card to `vfio-pci` (root). It is alone in its IOMMU group, so no other
  device has to move with it.
- The user running the VM needs access to the card's `/dev/vfio/<group>`.
- VFIO locks all of the VM's RAM. The locked-memory limit (`ulimit -l`) is
  currently 8 MiB and must be raised above the VM's size.
- The guest needs the `amdgpu` kernel driver and firmware, and must **not** have
  the vgpu-proxy shim or its environment variables.

**vgpu-proxy**
- Clone it into `03-vgpu-proxy/vgpu-proxy` ([access needed](03-vgpu-proxy/README.md)).
- Bind the card to `amdgpu` (root).
- Build the daemon and the guest shim from the same commit.
- Each VM needs a network tap (root, once per boot).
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
