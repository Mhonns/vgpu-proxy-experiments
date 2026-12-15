# 02-container-env: containers sharing the GPU

> **Status: working.** The image is built, one GPU is checked (see
> [Checked](#checked)), and the TTFT sweep has run for N = 1-8 on 11-12-2026.
> `env.sh` and `isolation/` are placeholders. The whole sweep runs with
> `./run.sh --platform amd-r9700 --m ttft container --n "1 2 4"`
> ([Running the container sweep](../README.md#running-the-container-sweep)).

N rootless podman containers on the host share one GPU through the host's
`amdgpu` driver. Each container runs one llama.cpp server. There is no
hypervisor and no proxy: this is GPU sharing with **no virtualization**.

| | Baseline | **Container** | vgpu-proxy |
|---|---|---|---|
| GPU driver on the host | `vfio-pci` | **`amdgpu`** | `amdgpu` |
| How it reaches the GPU | VFIO, whole card | **`/dev/kfd` + this card's `/dev/dri/renderD*`** | shim → daemon |
| GPU driver in the guest | Yes | **No** (ROCm userspace only) | No |
| Isolation | VM | **Namespaces and cgroups: shared host kernel** | VM + one daemon per VM |
| VRAM limit per guest | None (whole card) | **None: ROCm cannot enforce one** | Quota on the daemon |

**Why it is in the experiment.** Containers show how dense GPU sharing can get
with nothing in the way. If vgpu-proxy at N = 8 is close to containers at N = 8,
the VM isolation costs little. E4 shows what containers do *not* isolate: VRAM
quota, and VRAM another container has freed.

## Files

| File | What it does |
|---|---|
| `container.conf` | Settings: podman, image name, ports, the card's render node. Size comes from `../config.sh` |
| `Containerfile` | The image: Ubuntu 26.04, ROCm userspace, and llama.cpp and the model from `load_llamacpp.sh` |
| `Containerfile.vllm` | The vLLM image (about 22 GB): Ubuntu 26.04, and vLLM with its own ROCm and the model from `load_vllm.sh` |
| `build_image.sh` | Build the image once (about 10 min); `digest` prints its id for the results. `SERVER=vllm` for the vLLM image |
| `spawn_containers.sh` | `start N`, `stop`, `status`, `ports`, `exec I`. `SERVER=vllm` serves vLLM |
| `terminate_all_containers.sh` | Stop and remove all of them, killing whatever does not stop |
| `env.sh` * | `up N` / `endpoints` / `down`, like the other environments |
| `isolation/` * | E4 tests |

## Setting up the host (once)

```bash
sudo apt install podman            # rootless: no daemon, nothing else runs as root
podman info --format '{{.Host.OCIRuntime.Name}}'   # should be crun: --group-add keep-groups needs it
```

The scripts check the rest. On the test machine these were already in place on
11-12-2026:

- Your user is in `render` and `video`, so the containers can open the GPU.
- `/etc/subuid` and `/etc/subgid` have a range for your user.
- The `cpu` and `memory` cgroups are delegated to your user, so `--cpus` and
  `--memory` are enforced.

## Running it

```bash
../03-vgpu-proxy/return_gpu.sh     # the card must be on amdgpu (stop the baseline VM first)
./build_image.sh                   # once, and again with --force after a pin change
./spawn_containers.sh start 4      # containers 1-4 on ports 8000-8003
./spawn_containers.sh exec 1 python3 /opt/measure/measure_ttft.py --port 8000
./terminate_all_containers.sh
```

To measure N containers at the same time, run `measure_ttft.py` in each one with
its own `--port`, the same way `run.sh` does it for vgpu-proxy VMs.

- **Same build and model as the VMs.** The image runs the same
  `load_llamacpp.sh install`. `podman exec <name> bash load_llamacpp.sh version`
  checks the pins. Change the image tag in `container.conf` when the pins change.
- **One GPU only.** `/dev/kfd` shows ROCm every GPU, so the script passes only
  the render node of `GPU_PCI` (`/dev/dri/renderD128` now). The other R9700
  cannot be opened. `start` checks that llama.cpp in each container sees
  exactly one GPU.
- **Same size as a VM.** Each container gets `--cpus VM_CPUS` and
  `--memory VM_MEMORY` with no swap. They are CPU and RAM limits, not dedicated
  cores like vCPUs.
- **Host network.** Container I serves on port 8000 + I - 1 on the host, like
  the baseline's N servers. Nothing else may use those ports.
- **No VRAM limit.** Any container can fill the card. Keep the KV cache the same
  size in every environment (`CTX` and `PARALLEL` in `load_llamacpp.sh`).
- The measurement tools are mounted read-only at `/opt/measure`, so a changed
  tool needs no new image.
- Not used, to keep isolation as strict as possible: `--ipc=host`,
  `--cap-add=SYS_PTRACE` and `--security-opt seccomp=unconfined` from AMD's
  ROCm container instructions. llama.cpp does not need them. vLLM may need
  `--ipc=host`.

## Checked

On 11-12-2026, podman 5.7.0 with crun 1.21, image
`localhost/vgpu-exp-llamacpp:b12015` (id `1b1a518e77b9`):

| Check | Result |
|---|---|
| Pins in the image (`load_llamacpp.sh version`) | llama.cpp `a34de86` (b12015), `Qwen3.5-0.8B-Q8_0.gguf`, sha256 matches |
| GPUs a container sees, with `/dev/kfd` + `renderD128` | 1: `ROCm0: AMD Radeon AI PRO R9700 (32624 MiB)` |
| GPUs a container sees, with `/dev/kfd` only | 0, so the render node decides which card a container gets |
| Container 1 serving (10 requests, 512 in, 128 out) | TTFT mean 39.7 ms, p95 40.8 ms: GPU speed, not CPU |
| `rocm-smi --showpids` with 8 containers up | 8 `llama-server` processes on the GPU, about 1.3 GiB VRAM each |

To check again:

```bash
IMG=localhost/vgpu-exp-llamacpp:b12015
podman run --rm $IMG bash load_llamacpp.sh version
podman run --rm --device /dev/kfd --device /dev/dri/renderD128 --group-add keep-groups \
    $IMG /home/ubuntu/llama.cpp/build/bin/llama-server --list-devices
```

## Still to do

- [x] Install podman and build the image
- [x] Check that one container sees exactly one GPU and serves on it
- [x] `run.sh --platform amd-r9700 container --n ...`, writing to `ttft-container.csv`
- [x] The container run records the container size and image, and what each
      running container reports (`vm-spec.json`); `init` records the podman and
      OCI runtime versions and image id (`driver-ver.json`), and ROCm and
      llama.cpp inside each running container
- [ ] `env.sh` and the E4 tests in `isolation/`
