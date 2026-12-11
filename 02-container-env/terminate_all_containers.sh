#!/usr/bin/env bash
# Stop and remove every container started from this folder, and check the GPU is free.
#   ./terminate_all_containers.sh            stop (up to 30 s each), then kill leftovers
#   ./terminate_all_containers.sh --force    kill at once
# Other podman containers, and the VMs, are not touched.
set -euo pipefail
source "$(dirname "$0")/container.conf"
[[ $EUID -ne 0 ]] || die "run without sudo: the containers are rootless"
command -v "$PODMAN" >/dev/null || die "podman is not installed"

ours() { "$PODMAN" ps -a --filter "label=$LABEL" --format '{{.Names}}' | xargs; }
case "${1:-}" in
    "") "$HERE/spawn_containers.sh" stop || echo "warning: clean stop failed; killing instead" ;;
    --force) ;;
    *) sed -n '2,5p' "$0" | sed 's/^# //'; exit 1 ;;
esac

left="$(ours)"
if [[ -n $left ]]; then
    echo "killing leftover containers: $left"
    "$PODMAN" rm -f -t 0 $left >/dev/null || true
fi
left="$(ours)"
[[ -z $left ]] || die "still there: $left"
echo "all containers are stopped"
command -v rocm-smi >/dev/null && rocm-smi --showpids 2>/dev/null | sed -n '/^PID/,/^=/p' | head -20 || true
