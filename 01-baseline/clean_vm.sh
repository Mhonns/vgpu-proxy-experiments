#!/usr/bin/env bash
# Stop the VM and delete everything it created: disk, images, logs, sockets.
#   ./clean_vm.sh
set -euo pipefail
source "$(dirname "$0")/vm.conf"
"$HERE/power_vm.sh" stop
! running || die "the VM is still running; nothing deleted"
rm -rf "$VM_DIR"
echo "deleted $VM_DIR"
