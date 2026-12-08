#!/usr/bin/env bash
# Run one environment on one platform.
#
#   ./run.sh --platform amd-r9700 baseline --n "1"
#   ./run.sh --platform amd-r9700 vgpu-proxy --n "1 2 4 8" --dry-run
#
# PLACEHOLDER: checks the settings and prints the plan. Running is not written yet.
set -euo pipefail
cd "$(dirname "$0")"
die() { echo "error: $*" >&2; exit 1; }
usage() { sed -n '2,7p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

platform="" env="" n="" dry=0
while (( $# )); do
    case "$1" in
        --platform) platform="${2:-}"; shift 2 || die "--platform needs a name" ;;
        --n) n="${2:-}"; shift 2 || die "--n needs a list" ;;
        --dry-run) dry=1; shift ;;
        -h|--help) usage ;;
        baseline|vgpu-proxy) env="$1"; shift ;;
        *) die "unknown argument: $1" ;;
    esac
done
[[ -n $platform && -n $env ]] || usage 1

source ./config.sh
[[ -f platforms/$platform.sh ]] || die "no platforms/$platform.sh"
source "platforms/$platform.sh"
for v in GPU_NAME GPU_ARCH GPU_VRAM_GIB GPU_PCI; do
    [[ -n ${!v} ]] || die "$v is empty in platforms/$platform.sh"
done
[[ " $ENVIRONMENTS " == *" $env "* ]] || die "$env is not available on $platform"
n="${n:-$N_LIST}"
for i in $n; do [[ $i =~ ^[1-9][0-9]*$ ]] || die "--n must be a list of numbers (got '$i')"; done

echo "platform:    $platform ($GPU_NAME, $GPU_VRAM_GIB GiB, $GPU_PCI)"
echo "environment: $env"
echo "model:       $MODEL @ ${MODEL_REV:0:12}"
echo "repetitions: $REPS"
for i in $n; do
    if [[ $env == vgpu-proxy ]]; then
        ratio=$(awk -v n="$i" -v q="$VRAM_QUOTA_GIB" -v t="$GPU_VRAM_GIB" 'BEGIN { printf "%.2f", n * q / t }')
        echo "  N=$i: $i VMs, quota ratio $ratio"
    else
        echo "  N=$i: 1 VM, $i vLLM processes"
    fi
done
(( dry )) && exit 0

# TODO, for each N and repetition: env.sh up, monitor.sh + load.sh, env.sh down,
# and write results/$platform/<date>-<name>/$env/n<N>/rep<R>/ with meta.json.
die "running is not implemented yet; use --dry-run"
