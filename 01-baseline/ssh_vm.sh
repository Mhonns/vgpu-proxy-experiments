#!/usr/bin/env bash
# Log in to the VM, or run a command in it (ubuntu / ubuntu).
#   ./ssh_vm.sh [command]
set -euo pipefail
source "$(dirname "$0")/vm.conf"
running || die "the VM is not running; ./power_vm.sh start"
exec ssh -o UserKnownHostsFile="$VM_DIR/known_hosts" -o StrictHostKeyChecking=accept-new "ubuntu@$GUEST_IP" "$@"
