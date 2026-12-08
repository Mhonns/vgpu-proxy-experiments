#!/usr/bin/env bash
# vgpu-proxy: N Cloud Hypervisor VMs, one vgpu-host-daemon each, one vLLM per VM.
#
#   env.sh up N        start N vLLM servers and wait until they answer
#   env.sh endpoints   print one URL per server
#   env.sh down        stop everything this script started
#
# PLACEHOLDER: not implemented yet.
set -euo pipefail
case "${1:-}" in
    up|endpoints|down) echo "vgpu-proxy: '$1' is not implemented yet" >&2; exit 1 ;;
    *) sed -n '2,6p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
