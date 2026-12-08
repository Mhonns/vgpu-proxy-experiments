#!/usr/bin/env bash
# baseline: one VM with the GPU passed through (VFIO), N vLLM processes in it.
#
#   env.sh up N        start N vLLM servers and wait until they answer
#   env.sh endpoints   print one URL per server
#   env.sh down        stop everything this script started
#
# PLACEHOLDER: not implemented yet.
set -euo pipefail
case "${1:-}" in
    up|endpoints|down) echo "baseline: '$1' is not implemented yet" >&2; exit 1 ;;
    *) sed -n '2,6p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
