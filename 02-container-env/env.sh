#!/usr/bin/env bash
# container: N rootless podman containers on the host's amdgpu, one llama.cpp each.
#
#   env.sh up N        start N servers and wait until they answer
#   env.sh endpoints   print one URL per server
#   env.sh down        stop everything this script started
#
# PLACEHOLDER: not implemented yet. spawn_containers.sh already does most of it.
set -euo pipefail
case "${1:-}" in
    up|endpoints|down) echo "container: '$1' is not implemented yet" >&2; exit 1 ;;
    *) sed -n '2,6p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
