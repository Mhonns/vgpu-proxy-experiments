#!/usr/bin/env bash
# Stop every vgpu-proxy VM, daemon and proxy started from this folder, and free the GPU.
# Shuts the VMs down cleanly first, then kills anything that is left.
#   ./terminate_all_vms.sh            clean shutdown (up to 30 s), then kill leftovers
#   ./terminate_all_vms.sh --force    kill at once, without a clean shutdown
# The baseline VM is not touched.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
RUN="$HERE/vgpu-proxy/vm/run"
die() { echo "error: $*" >&2; exit 1; }
[[ $EUID -ne 0 ]] || die "run without sudo"
[[ -d $HERE/vgpu-proxy ]] || die "no vgpu-proxy clone in $HERE"
case "${1:-}" in
    "") "$HERE/spawn_vms.sh" stop || echo "warning: clean shutdown failed; killing instead" ;;
    --force) ;;
    *) sed -n '2,6p' "$0" | sed 's/^# //'; exit 1 ;;
esac

# Leftovers: processes in a pid file under run/, and VMs and daemons that use
# sockets under run/. Matched by these paths only, because the baseline VM runs
# the same netproxy.py.
leftovers() {
    local f pid
    for f in "$RUN"/{,vm*/}{ch,daemon,proxy}.pid; do
        [[ -f $f ]] && pid="$(cat "$f")" && kill -0 "$pid" 2>/dev/null && echo "$pid"
    done
    pgrep -u "$UID" -f -- "--api-socket path=$RUN/" || true      # cloud-hypervisor
    pgrep -u "$UID" -f -- "--vsock-socket $RUN/" || true         # vgpu-host-daemon
}
pids="$(leftovers | sort -u | xargs)"
if [[ -n $pids ]]; then
    echo "killing leftover processes: $pids"
    kill $pids 2>/dev/null || true
    for _ in $(seq 10); do [[ -z $(leftovers) ]] && break; sleep 1; done
    pids="$(leftovers | sort -u | xargs)"
    [[ -z $pids ]] || { kill -9 $pids 2>/dev/null || true; sleep 1; }
fi
rm -f "$RUN"/{,vm*/}{ch,daemon,proxy}.pid

pids="$(leftovers | sort -u | xargs)"
[[ -z $pids ]] || die "still running: $pids"
echo "all vgpu-proxy VMs and daemons are stopped"
command -v rocm-smi >/dev/null && rocm-smi --showpids 2>/dev/null | sed -n '/^PID/,/^=/p' | head -20 || true
