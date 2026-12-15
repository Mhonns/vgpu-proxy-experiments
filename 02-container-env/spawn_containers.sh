#!/usr/bin/env bash
# Start N rootless podman containers that share one GPU through the host's amdgpu
# driver, each serving llama.cpp on its own port (host network: 8000, 8001, ...).
# SERVER=vllm: vLLM instead, from the vLLM image (SERVER=vllm ./build_image.sh).
#   ./spawn_containers.sh start N    start containers 1 to N, wait until all answer
#   ./spawn_containers.sh stop       stop and remove all of them
#   ./spawn_containers.sh status     list them
#   ./spawn_containers.sh ports      ports of the running containers, one per line
#   ./spawn_containers.sh exec I [command]   a shell (or command) in container I
# Each one gets VM_CPUS and VM_MEMORY from ../config.sh, like one VM. Override one start with e.g.
#   VM_CPUS=8 ./spawn_containers.sh start 4
set -euo pipefail
source "$(dirname "$0")/container.conf"
usage() { sed -n '2,11p' "$0" | sed 's/^# //'; exit 1; }

[[ $EUID -ne 0 ]] || die "run without sudo: the containers are rootless"
command -v "$PODMAN" >/dev/null || die "podman is not installed; see README.md"

running() { [[ $("$PODMAN" container inspect -f '{{.State.Running}}' "$(name_of "$1")" 2>/dev/null) == true ]]; }
ours() { "$PODMAN" ps "$@" --filter "label=$LABEL" --format '{{.Names}}'; }
health() { curl -sf --noproxy '*' "http://127.0.0.1:$1/health" >/dev/null 2>&1; }

check_host() {
    [[ $(driver_of "$GPU_PCI") == amdgpu ]] \
        || die "GPU $GPU_PCI is not on amdgpu; stop the baseline VM, then run ../03-vgpu-proxy/return_gpu.sh"
    RENDER="$(render_node)" || die "GPU $GPU_PCI has no render node"
    [[ -r /dev/kfd && -r $RENDER ]] || die "no access to /dev/kfd or $RENDER; add yourself to the render group and log in again"
    # Rootless --cpus and --memory need these cgroup controllers delegated to the user.
    local c="/sys/fs/cgroup/user.slice/user-$UID.slice/user@$UID.service/cgroup.controllers"
    [[ " $(cat "$c" 2>/dev/null) " == *" cpu "* && " $(cat "$c" 2>/dev/null) " == *" memory "* ]] \
        || die "the cpu and memory cgroups are not delegated to your user, so --cpus/--memory would be ignored; see README.md"
    "$PODMAN" image exists "$IMAGE" || die "no image $IMAGE; run SERVER=$SERVER ./build_image.sh"
}

start() {
    local n="$1" i name port end devs
    check_host
    pin_to_workload_cpus          # the containers started below: WORKLOAD_CPUS (config.sh)
    for (( i = 1; i <= n; i++ )); do
        name="$(name_of "$i")" port="$(port_of "$i")"
        if running "$i"; then echo "container $i: already running, left as it is"; continue; fi
        "$PODMAN" rm -f "$name" >/dev/null 2>&1 || true          # an old, stopped one
        ! ss -Hltn "sport = :$port" | grep -q . || die "port $port is already in use on the host"
        # --group-add keep-groups: the container keeps your render and video groups,
        # so it can open /dev/kfd and the render node without being root.
        # Only this card's render node is passed in, so ROCm sees one GPU.
        # The repo's serve script replaces the image's copy, so a change to how it
        # serves needs no rebuild (the install in the image is still checked by version).
        "$PODMAN" run -d --name "$name" --label "$LABEL" --network host \
            --device /dev/kfd --device "$RENDER" --group-add keep-groups \
            --cpus "$VM_CPUS" --memory "$MEMORY" --memory-swap "$MEMORY" \
            -e PORT="$port" -v "$MEASURE_DIR:/opt/measure:ro" \
            -v "$ROOT/00-shared-resouces/$SERVE_SCRIPT:/home/ubuntu/${SERVE_SCRIPT##*/}:ro" \
            -e TTFT_TRACE="${TTFT_TRACE:-0}" -v "$MEASURE_DIR/ttft_trace.c:/home/ubuntu/ttft_trace.c:ro" \
            "$IMAGE" >/dev/null
        echo "container $i: $name on port $port"
    done

    echo "waiting for the servers to load the model..."
    end=$(( SECONDS + START_SECS ))
    for (( i = 1; i <= n; i++ )); do
        port="$(port_of "$i")"
        until health "$port"; do
            if (( SECONDS >= end )) || ! running "$i"; then
                "$PODMAN" logs --tail 20 "$(name_of "$i")" >&2 || true
                die "container $i (port $port) did not come up; see: $PODMAN logs $(name_of "$i")"
            fi
            sleep 3
        done
        # Exactly one GPU, or the results could come from the other R9700 or the CPU.
        if [[ $SERVER == vllm ]]; then
            devs="$("$PODMAN" exec "$(name_of "$i")" /home/ubuntu/vllm-venv/bin/python -c \
                'import torch; print(torch.cuda.device_count())' 2>/dev/null | tail -n1)" || true
        else
            devs="$("$PODMAN" exec "$(name_of "$i")" /home/ubuntu/llama.cpp/build/bin/llama-server --list-devices 2>/dev/null \
                | grep -cE '^ +ROCm[0-9]+:')" || true
        fi
        [[ $devs == 1 ]] || die "container $i sees ${devs:-0} GPUs, not 1"
    done
    status
    echo "$n container(s) up on GPU $GPU_PCI ($RENDER), host CPUs ${WORKLOAD_CPUS:-all}: $VM_CPUS CPUs and $MEMORY RAM each, no VRAM limit, serving $SERVER"
}

stop() {
    local names
    names="$(ours -a | xargs)"
    [[ -n $names ]] || { echo "no containers"; return 0; }
    "$PODMAN" stop -t 30 $names >/dev/null
    "$PODMAN" rm -f $names >/dev/null
    echo "stopped and removed: $names"
}

status() { "$PODMAN" ps -a --filter "label=$LABEL" --format 'table {{.Names}}\t{{.Status}}\t{{.Command}}'; }

ports() {
    local name
    for name in $(ours); do port_of "${name##*-}"; done | sort -n
}

case "${1:-}" in
    start) [[ ${2:-} =~ ^[1-9][0-9]*$ ]] || usage; start "$2" ;;
    stop) stop ;;
    status) status ;;
    ports) ports ;;
    exec) [[ ${2:-} =~ ^[1-9][0-9]*$ ]] || usage
          name="$(name_of "$2")"; shift 2
          if (( $# )); then exec "$PODMAN" exec "$name" "$@"; else exec "$PODMAN" exec -it "$name" bash; fi ;;
    *) usage ;;
esac
