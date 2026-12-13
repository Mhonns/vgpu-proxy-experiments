#!/usr/bin/env python3
# /// script
# requires-python = ">=3.10"
# dependencies = ["matplotlib"]
# ///
"""How much storage does each environment need, and for what?

    uv run dependency.py RESULT_DIR              draw the charts (measures first if there is no storage.csv)
    uv run dependency.py RESULT_DIR --measure    measure again

Writes to RESULT_DIR:
  storage.csv              the measured sizes
  dependency-stack.png     what is stored on the host and for each guest, by component
  dependency-tenants.png   total storage for N tenants: host + N x per guest (calculated)

Run it on the host, as the user who owns the VMs and the container image. It starts
no VM and needs no sudo or GPU: it reads the disks of two stopped VMs (the
passthrough VM, and vgpu-proxy VM 1) with debugfs, and lists the files of the
container image in a temporary container.

What is counted
  Size    the sum of the file sizes, each rounded up to 4 KiB, in GB of 10^9 bytes.
          A disk.raw file is larger on the host: it keeps blocks of deleted files.
  Host    only what the environment adds. The host's own Ubuntu is not counted,
          and neither is its amdgpu driver for passthrough, which does not use it.
  Guest   everything in it, so also its Ubuntu and the tools that built llama.cpp.
          A kernel installed later by automatic updates is left out, because VMs
          of different ages would not be comparable. So are apt's downloaded packages
          and lists, which some VMs had already deleted. Not read: the EFI partition (106 MB).
          The GPU runtime is what had to be added to run it: 0.1 GB more in the container,
          whose Ubuntu image has no LLVM library.
  Stored once or for each guest
          passthrough: N tenants are N processes in one VM, so its disk is stored once.
          container: all containers share the image; each adds only its writable layer.
          vgpu-proxy: each VM has its own full disk. All share the shim bundle.
"""
import argparse
import csv
import json
import os
import re
import subprocess
import sys
import tempfile
from collections import defaultdict
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
PROXY = ROOT / "03-vgpu-proxy/vgpu-proxy"
ROOT_PART, BOOT_PART = 1, 13                         # partitions of Ubuntu's cloud image

# The libraries that llama.cpp and the vgpu-proxy daemon open. These packages and
# everything they depend on, as far as Ubuntu's image does not have it, are "the GPU runtime".
RUNTIME_ROOTS = ["libhipblas3", "libamdhip64-7"]
RUNTIME_EXTRA = ["rocm-smi", "librocm-smi64-7"]      # from install_amd_driver.sh
FIRMWARE_PKG = "linux-firmware-amd-graphics"
CONTAINER_TOOLS = ["podman", "conmon", "crun", "netavark", "aardvark-dns", "passt", "uidmap", "slirp4netns",
                   "fuse-overlayfs", "golang-github-containers-common", "golang-github-containers-image", "containers-storage"]

COMPONENTS = {  # key: (label, color), in stacking order from the bottom
    "driver": ("Kernel driver (amdgpu)", "#257de0"),
    "firmware": ("GPU firmware", "#f47230"),
    "runtime": ("GPU runtime (ROCm)", "#00b894"),
    "shim": ("vgpu-proxy (shim, daemon)", "#f2a600"),
    "inference": ("Inference stack (llama.cpp)", "#ee7fac"),
    "weights": ("Model weights", "#008a17"),
    "build": ("Build tools (compilers, headers)", "#8c8c8c"),
    "os": ("Guest Ubuntu, VM or container tools", "#cfcfcf"),
}
ENVS = {  # name, what one tenant is, color, marker: as in latency.py and fairness.py
    "baseline": ("passthrough", "processes in one VM", "#f47230", "s"),
    "container": ("container", "containers", "#008a17", "^"),
    "vgpu-proxy": ("vgpu-proxy", "VMs", "#257de0", "o"),
}
INK, INK2, GRID = "#191919", "#666666", "#e6e6e6"


# ------------------------------------------------------------------ measuring
def run(*cmd, **kw):
    p = subprocess.run([str(c) for c in cmd], capture_output=True, text=True, errors="replace", **kw)
    if p.returncode:
        sys.exit(f"error: {' '.join(map(str, cmd))[:200]}\n{p.stderr.strip()}")
    return p.stdout


def block(size):
    return (size + 4095) // 4096 * 4096


def usr(path):
    """/lib/x and /usr/lib/x are the same file on Ubuntu."""
    return "/usr" + path if re.match(r"/(lib|lib64|bin|sbin)/", path) else path


class Guest:
    """The files of one guest, {path: bytes}, and its package database."""

    def __init__(self, files, status, lists, history):
        self.files = files
        self.owner = {usr(p): pkg for pkg, ps in lists.items() for p in ps}
        self.deps = {}
        for para in status.split("\n\n"):
            name = re.search(r"^Package: (.+)$", para, re.M)
            if not name or not re.search(r"^Status: .* installed$", para, re.M):
                continue
            found = re.findall(r"^(?:Pre-)?Depends: (.+)$", para, re.M)
            self.deps[name[1]] = [[re.split(r"[ :(]", alt.strip())[0] for alt in d.split("|")]
                                  for line in found for d in line.split(",")]
        # The packages that the apt-get line of load_llamacpp.sh brought in.
        self.added = set()
        for entry in history.split("\n\n"):
            if re.search(r"^Commandline: .*libhipblas-dev", entry, re.M):
                for line in re.findall(r"^Install: (.+)$", entry, re.M):
                    self.added |= set(re.findall(r"(?:^|, )([^:,\s]+):", line))

    def closure(self, roots):
        seen, todo = set(), list(roots)
        while todo:
            p = todo.pop()
            if p in seen or p not in self.deps:
                continue
            seen.add(p)
            todo += [a for alts in self.deps[p] for a in alts]
        return seen


def debugfs(disk, offset, commands):
    """The output of each command, in order. Opens the disk read-only."""
    with tempfile.NamedTemporaryFile("w", suffix=".debugfs") as f:
        f.write("\n".join(commands) + "\n")
        f.flush()
        out = run("debugfs", "-f", f.name, f"{disk}?offset={offset}")
    parts = re.split(r"^debugfs: .*\n", out, flags=re.M)[1:]
    if len(parts) != len(commands):
        sys.exit(f"error: debugfs could not read {disk}")
    return parts


def list_ext4(disk, offset, prefix=""):
    """{path: bytes} of every file and folder; a hard-linked file counts once."""
    files, seen, level = {}, set(), [(2, prefix)]
    while level:
        below = []
        for (_, parent), text in zip(level, debugfs(disk, offset, [f"ls -p <{ino}>" for ino, _ in level])):
            for ino, mode, name, size in re.findall(r"^/(\d+)/(\d+)/\d+/\d+/([^/]+)/(\d*)/$", text, re.M):
                if name in (".", "..") or ino in seen or ino == "0":
                    continue
                seen.add(ino)
                path = f"{parent}/{name}"
                if mode.startswith("04"):
                    files[path] = 4096
                    below.append((ino, path))
                elif mode.startswith("10"):
                    files[path] = block(int(size or 0))
        level = below
    return files


def drop_apt_cache(files):
    old = [f for f in files if f.startswith(("/var/cache/apt/", "/var/lib/apt/lists/"))]
    print(f"  left out: apt's downloads and package lists, {sum(files.pop(f) for f in old) / 1e6:.0f} MB")


def read_vm(disk):
    if not disk.exists():
        sys.exit(f"error: no disk at {disk}. Start this environment once with run.sh, then stop the VM")
    if subprocess.run(["pgrep", "-f", f"cloud-hypervisor.*{re.escape(str(disk))}"], capture_output=True).returncode == 0:
        sys.exit(f"error: the VM that uses {disk} is running; stop it first")
    parts = json.loads(run("sfdisk", "-J", disk))["partitiontable"]["partitions"]
    start = {int(re.search(r"(\d+)$", p["node"])[1]): p["start"] * 512 for p in parts}
    files = list_ext4(disk, start[ROOT_PART]) | list_ext4(disk, start[BOOT_PART], "/boot")
    with tempfile.TemporaryDirectory() as tmp:
        debugfs(disk, start[ROOT_PART], [f"rdump /var/lib/dpkg/info {tmp}", f"dump /var/lib/dpkg/status {tmp}/status",
                                         f"dump /var/log/apt/history.log {tmp}/history"])
        lists = {f.name[:-5].split(":")[0]: f.read_text(errors="replace").splitlines() for f in Path(tmp, "info").glob("*.list")}
        guest = Guest(files, Path(tmp, "status").read_text(errors="replace"), lists, Path(tmp, "history").read_text(errors="replace"))
    # Leave out kernels that came later than the one the VM was created with.
    kernels = sorted({m[1] for f in files if (m := re.match(r"/usr/lib/modules/([\d.]+-\d+)[^/]*$", f))},
                     key=lambda v: [int(x) for x in re.split(r"[.-]", v)])
    for v in kernels[1:]:
        old = [f for f in files if v in f]
        print(f"  left out: kernel {v} from automatic updates, {sum(files.pop(f) for f in old) / 1e6:.0f} MB")
    drop_apt_cache(files)
    print(f"  {sum(files.values()) / 1e9:.2f} GB in files; the disk takes {disk.stat().st_blocks * 512 / 1e9:.2f} GB on the host")
    return guest


IN_CONTAINER = r"""
import glob, json, os
files, seen = {}, set()
for top, dirs, names in os.walk("/"):
    if top == "/": dirs[:] = [d for d in dirs if d not in ("proc", "sys", "dev", "run")]
    for n in names + dirs:
        p = os.path.join(top, n); s = os.lstat(p)
        if os.path.islink(p) or s.st_ino in seen: continue
        seen.add(s.st_ino); files[p] = 4096 if n in dirs else (s.st_size + 4095) // 4096 * 4096
read = lambda f: open(f, errors="replace").read()
lists = {os.path.basename(f)[:-5].split(":")[0]: read(f).splitlines() for f in glob.glob("/var/lib/dpkg/info/*.list")}
print(json.dumps([files, read("/var/lib/dpkg/status"), lists, read("/var/log/apt/history.log")]))
"""


def read_image(image):
    guest = Guest(*json.loads(run("podman", "run", "--rm", "--network", "none", "--user", "0", image, "python3", "-I", "-c", IN_CONTAINER)))
    drop_apt_cache(guest.files)
    print(f"  {sum(guest.files.values()) / 1e9:.2f} GB in files; podman says {int(run('podman', 'image', 'inspect', '-f', '{{.Size}}', image)) / 1e9:.2f} GB")
    return guest


def writable_layer(image):
    """Bytes that one running container adds to the image (the largest, if several run)."""
    sizes = [c["Size"]["rwSize"] for c in json.loads(run("podman", "ps", "--size", "--format", "json", "--filter", f"ancestor={image}"))]
    if not sizes:
        print("  no container is running: its writable layer (about 0.1 MB) is counted as 0")
    return max(sizes, default=0)


def runtime_of(guest):
    return (guest.closure(RUNTIME_ROOTS) & guest.added) | set(RUNTIME_EXTRA)


def split(guest):
    """{component: bytes} of one guest."""
    runtime = runtime_of(guest)
    out = defaultdict(int)
    for path, size in guest.files.items():
        pkg = guest.owner.get(usr(path))
        if "/drivers/gpu/drm/amd/" in path:
            key = "driver"
        elif "/firmware/amdgpu/" in path or "/firmware/radeon/" in path or pkg == FIRMWARE_PKG:
            key = "firmware"
        elif "/llama.cpp/models/" in path and path.endswith(".gguf") and "vocab" not in path:
            key = "weights"
        elif "/home/ubuntu/llama.cpp" in path:
            key = "inference"
        elif pkg in runtime:
            key = "runtime"
        elif pkg in guest.added:
            key = "build"
        else:
            key = "os"
        out[key] += size
    return out


def on_host(paths):
    """Bytes of these host files; links and folders, which packages share, do not count."""
    return sum(block(os.lstat(p).st_size) for p in {os.path.realpath(p) for p in paths if os.path.isfile(p) and not os.path.islink(p)})


def packages(names):
    have = set(run("dpkg-query", "-W", "-f", "${db:Status-Abbrev} ${Package}\n").replace("ii  ", "").splitlines())
    return on_host(p for n in names if n in have for p in run("dpkg", "-L", n).splitlines())


def measure(out, baseline_disk, vgpu_disk, image):
    print("passthrough VM:")
    vm = read_vm(baseline_disk)
    runtime = runtime_of(vm)
    if "librocblas5" not in runtime:
        sys.exit("error: ROCm not found in the passthrough VM; run load_llamacpp.sh there first")
    print("container image:")
    ctr = read_image(image)
    print("vgpu-proxy VM 1:")
    vgpu = read_vm(vgpu_disk)

    driver = on_host(Path("/usr/lib/modules", os.uname().release, "kernel/drivers/gpu/drm/amd").rglob("*.ko*"))
    firmware = packages([FIRMWARE_PKG])
    vmm = [PROXY / "vm/ch-bin/cloud-hypervisor", PROXY / "vm/images/CLOUDHV.fd"]
    bundle = PROXY / "vm/images/shim-bundle.ext4"
    rows = []

    def add(env, where, sizes, unused=()):
        for key in COMPONENTS:
            if sizes.get(key):
                rows.append([env, where, key, "no" if key in unused else "yes", f"{sizes[key] / 1e6:.2f}"])

    tools = {"os": on_host(vmm)}
    add("baseline", "host", tools)
    add("baseline", "vm", split(vm))
    add("container", "host", {"driver": driver, "firmware": firmware, "os": packages(CONTAINER_TOOLS)})
    add("container", "image", split(ctr))
    add("container", "guest", {"os": writable_layer(image)})
    add("vgpu-proxy", "host", tools | {"driver": driver, "firmware": firmware, "runtime": packages(runtime - set(RUNTIME_EXTRA)),
                                       "shim": block((PROXY / "target/release/vgpu-host-daemon").stat().st_size) + bundle.stat().st_blocks * 512})
    # Unused: llama.cpp still runs on the GPU in a guest without them (checked 12-12-2026).
    add("vgpu-proxy", "guest", split(vgpu), unused=("driver", "runtime"))
    with open(out, "w", newline="") as f:
        w = csv.writer(f)
        w.writerow(["environment", "location", "component", "used", "mb"])
        w.writerows(rows)
    print(f"wrote {out}")


# ------------------------------------------------------------------- drawing
def load(path):
    """{env: {"once" or "each": {component: (MB, used)}}}"""
    data = {env: {"once": {}, "each": {}} for env in ENVS}
    with open(path, newline="") as f:
        for r in csv.DictReader(f):
            side = data[r["environment"]]["each" if r["location"] == "guest" else "once"]
            mb, used = side.get(r["component"], (0, True))
            side[r["component"]] = (mb + float(r["mb"]), used and r["used"] == "yes")
    return data


def total(side):
    return sum(mb for mb, _ in side.values()) / 1000


def size(mb):
    return f"{mb:,.0f}" if mb >= 10 else f"{mb:.1f}"


def style(ax):
    ax.grid(axis="y", color=GRID, lw=0.8)
    ax.set_axisbelow(True)
    for s in ("top", "right", "left"):
        ax.spines[s].set_visible(False)
    ax.spines["bottom"].set_color(GRID)
    ax.tick_params(colors=INK2, length=0, labelsize=9)


def plot_stack(plt, data, src, out):
    """Columns over a table: small parts (the driver is 7 MB) cannot be seen in a bar of 6 GB."""
    cols = [(side, env) for side in ("once", "each") for env in ENVS]
    xs = [0, 1, 2, 3.5, 4.5, 5.5]
    fig, (ax, tab) = plt.subplots(2, 1, figsize=(11, 8.6), dpi=150, sharex=True, gridspec_kw={"height_ratios": [1.5, 1], "hspace": 0.24})
    top = max(total(data[e][s]) for s, e in cols)
    for x, (side, env) in zip(xs, cols):
        base = 0
        for key, (_, color) in COMPONENTS.items():
            mb, used = data[env][side].get(key, (0, True))
            if not mb:
                continue
            ax.bar(x, mb / 1000, 0.56, bottom=base, color=color if used else "white", edgecolor="white" if used else color,
                   hatch=None if used else "////", lw=1 if used else 0, zorder=2)
            base += mb / 1000
        ax.text(x, base + top * 0.015, f"{base:.2f} GB" if base >= 0.01 else f"{base * 1000:.1f} MB" if base else "0", ha="center", va="bottom", color=INK, fontsize=10.5)
    for x, text in ((3.5, "processes share\nthe one VM"), (4.5, "containers share\nthe image")):
        ax.text(x, top * 0.1, text, ha="center", va="bottom", color=INK2, fontsize=8.5)
    for x, title in ((-0.5, "On the host: stored once"), (3.0, "Per guest: stored again for each tenant")):
        ax.text(x, top * 1.13, title, color=INK, fontsize=11.5)
    ax.set_ylim(0, top * 1.1)
    style(ax)
    # Grid and y labels by hand: the table's labels need the space to the left of the columns.
    ax.grid(False)
    ax.set_yticks([])
    ax.spines["bottom"].set_bounds(-0.5, 5.95)
    for v in range(int(top) + 2):
        if v <= top * 1.1:
            ax.hlines(v, -0.5, 5.95, color=GRID, lw=0.8, zorder=0)
            ax.text(-0.57, v, f"{v} GB" if v else "0", ha="right", va="center", color=INK2, fontsize=9)
    ax.set_xticks(xs, [ENVS[e][0] for _, e in cols])
    ax.tick_params(axis="x", labelbottom=True, labelsize=10, labelcolor=INK)

    # The table is the legend too. Same order as the stack, top to bottom.
    keys = list(COMPONENTS)[::-1]
    tab.set_ylim(len(keys) - 0.4, -0.9)
    tab.set_xlim(-2.75, 5.95)
    tab.axis("off")
    tab.text(-2.7, -0.62, "MB", color=INK2, fontsize=9, va="center")
    for y, key in enumerate(keys):
        label, color = COMPONENTS[key]
        tab.axhline(y - 0.5, color=GRID, lw=0.8)
        tab.scatter(-2.64, y, marker="s", s=70, color=color, clip_on=False)
        tab.text(-2.5, y, label, color=INK, fontsize=9, va="center")
        for x, (side, env) in zip(xs, cols):
            mb, used = data[env][side].get(key, (0, True))
            tab.text(x, y, (size(mb) + ("" if used else " unused")) if mb else "–", color=INK if mb and used else INK2, fontsize=9, ha="center", va="center")
    fig.text(0.02, 0.965, "Storage needed by each environment, by component", color=INK, fontsize=14)
    fig.text(0.02, 0.012, "Hatched: installed in the vgpu-proxy VM, but not needed: llama.cpp still ran on the GPU after ROCm and the driver were deleted.\n"
             f"The host's own Ubuntu is not counted. Passthrough and container: the VM or image is in the left group. Measured; data: {src}",
             color=INK2, fontsize=8)
    fig.subplots_adjust(left=0.02, right=0.98, top=0.89, bottom=0.07)
    fig.savefig(out)


def plot_tenants(plt, data, src, out, max_n):
    fig, ax = plt.subplots(figsize=(9, 5.4), dpi=150)
    ns = list(range(1, max_n + 1))
    for env, (name, unit, color, marker) in ENVS.items():
        host, each = total(data[env]["once"]), total(data[env]["each"])
        slope = f"{each:.1f}" if each >= 0.05 else f"{each:.4f}" if each else "0"
        ax.plot(ns, [host + n * each for n in ns], color=color, marker=marker, lw=2, ms=8, mec="white", mew=1.5, zorder=3,
                label=f"{name}: {host:.1f} + {slope}·N GB  ({unit})")
    style(ax)
    ax.set_ylim(0)
    ax.set_xticks(ns)
    ax.set_xlabel("N tenants on one GPU", color=INK2, fontsize=9)
    ax.set_ylabel("Total storage (GB)", color=INK2, fontsize=9)
    fig.text(0.015, 0.94, "Total storage for N tenants (calculated, not measured)", color=INK, fontsize=13)
    ax.legend(loc="upper left", frameon=False, labelcolor=INK, fontsize=9.5)
    fig.text(0.015, 0.015, "Total = stored once + N × stored for each tenant. Only the host and one guest of each kind were measured.\n"
             f"The host's own Ubuntu is not counted. Data: {src}", color=INK2, fontsize=7.5)
    fig.tight_layout(rect=(0, 0.07, 1, 0.93))
    fig.savefig(out)


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("dir", type=Path, help="date folder in results/")
    p.add_argument("--measure", action="store_true", help="measure again, even if storage.csv exists")
    p.add_argument("--max-n", type=int, default=8, help="largest N in the tenants chart (default 8)")
    p.add_argument("--baseline-disk", type=Path, default=ROOT / "01-baseline/vms/disk.raw")
    p.add_argument("--vgpu-disk", type=Path, default=PROXY / "vm/images/disk.raw")
    p.add_argument("--image", default="localhost/vgpu-exp-llamacpp:b12015", help="container image")
    a = p.parse_args()
    if not a.dir.is_dir():
        sys.exit(f"error: no folder {a.dir}")
    table = a.dir / "storage.csv"
    if a.measure or not table.exists():
        measure(table, a.baseline_disk.resolve(), a.vgpu_disk.resolve(), a.image)

    import matplotlib
    matplotlib.use("Agg")
    import matplotlib.pyplot as plt
    plt.rcParams["hatch.linewidth"] = 1.2
    plt.rcParams["hatch.color"] = COMPONENTS["runtime"][1]
    data = load(table)
    plot_stack(plt, data, table, a.dir / "dependency-stack.png")
    plot_tenants(plt, data, table, a.dir / "dependency-tenants.png", a.max_n)
    for env, d in data.items():
        print(f"{ENVS[env][0]:12} {total(d['once']):6.2f} GB once + {total(d['each']):7.4f} GB for each tenant")
    print(f"wrote {a.dir}/dependency-stack.png and {a.dir}/dependency-tenants.png")


if __name__ == "__main__":
    main()
