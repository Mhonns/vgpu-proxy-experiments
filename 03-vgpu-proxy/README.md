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

Without access, you can still read the method and the published results in the
[main README](../README.md). The passthrough baseline does not need vgpu-proxy.
