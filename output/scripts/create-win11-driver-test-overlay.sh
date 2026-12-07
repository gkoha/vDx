#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/env-local-build.sh"
VM_DIR="$VDX_ROOT/vgpu/vm/test-vm"
BASE="$VM_DIR/win11-build.qcow2"
TEST="$VM_DIR/win11-driver-test.qcow2"

# This is a disposable test write layer, not a VM backup. It is created only
# when explicitly running this helper; it does not create or remove backups.
if [[ ! -f "$BASE" ]]; then
  printf 'Install Windows, VS, WDK, and build the driver in %s first.\n' "$BASE" >&2
  exit 2
fi
if [[ -e "$TEST" ]]; then
  printf 'Test overlay already exists: %s\n' "$TEST" >&2
  exit 2
fi
(cd "$VM_DIR" && qemu-img create -f qcow2 -F qcow2 -b win11-build.qcow2 win11-driver-test.qcow2)
printf 'Created disposable test overlay: %s\n' "$TEST"
printf 'Point the VM launch script at this disk when testing drivers; keep the base disk shut down and unchanged.\n'
