# vgpu-proxy environment

> **vgpu-proxy is not public yet.** Its source code is not part of this
> repository, and you need access from the maintainers to run this environment.

If you have access, clone it into this folder and check out the commit set as
`VGPU_PROXY_COMMIT` in [config.sh](../config.sh):

```bash
cd 03-vgpu-proxy
git clone <vgpu-proxy repository URL> vgpu-proxy
git -C vgpu-proxy checkout <VGPU_PROXY_COMMIT>
```

`03-vgpu-proxy/vgpu-proxy/` is in `.gitignore`, so the clone is never committed
here.

## Start N VMs on one GPU

The GPU must be on the host's `amdgpu` driver, so stop the baseline VM
(`../01-baseline/power_vm.sh stop`) and run `./return_gpu.sh` first. Then,
without `sudo`:

```bash
./spawn_vms.sh start 4      # VMs 1 to 4, each with its own daemon
./spawn_vms.sh status
./spawn_vms.sh ssh 2        # log in to VM 2
./spawn_vms.sh stop         # all VMs and daemons
./spawn_vms.sh ips          # addresses of the running VMs
./terminate_all_vms.sh      # stop everything, and kill whatever does not stop
```

Use `terminate_all_vms.sh` when `stop` leaves something behind, or when you want
to be sure the GPU is free. `--force` kills at once. It only touches VMs started
from this folder, never the baseline VM.

To serve llama.cpp on every running VM at once, see "Running a script on every
VM" in the [main README](../README.md#running-a-script-on-every-vm).

The first start builds vgpu-proxy, downloads Ubuntu and creates the VMs. It asks
for your password if a VM's network does not exist yet (once per host boot).

VM size, VRAM quota and ring sizes come from [config.sh](../config.sh). Change them
there, or for one start: `VM_MEMORY=16G VRAM_QUOTA_GIB=4 ./spawn_vms.sh start 4`.

**Install vLLM only once.** Do this before creating VMs 2 to N, so they start as
copies of VM 1:

```bash
./spawn_vms.sh start 1
# copy load_vllm.sh to VM 1 and run "bash load_vllm.sh install" there
./spawn_vms.sh stop
vgpu-proxy/vm/vm.sh template
./spawn_vms.sh start 4
```

VMs created before the template keep their own disk, without vLLM. The same
works for llama.cpp: run `bash load_llamacpp.sh install` in VM 1 instead.

To run the whole measurement (GPU to the host, N VMs, llama.cpp, TTFT, report),
use `./run.sh --platform amd-r9700 vgpu-proxy --n "1 2 4"` from the top folder.
See "Running the vgpu-proxy sweep" in the [main README](../README.md#running-the-vgpu-proxy-sweep).

## Without access

Without access, you can still read the method and the published results in the
[main README](../README.md). The passthrough baseline does not need vgpu-proxy.
