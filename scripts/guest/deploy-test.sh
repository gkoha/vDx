#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../env.sh"

SSH_HOST="${WIN11_TEST_SSH_HOST:-win11-vdx}"
DRIVER_DIST="$VDX_GUEST_DIST/driver-win11-x64"
CONSOLE_LOG="${WIN11_TEST_CONSOLE_LOG:-$VDX_LOG_ROOT/runtime/win11-test-console.log}"
REMOTE_ROOT_POSIX="${WIN11_REMOTE_ROOT%/}"
REMOTE_ROOT_WIN="${REMOTE_ROOT_POSIX//\//\\}"

for req in viogpu3d.inf viogpu3d.sys viogpu3d.cat neptune_umd.dll vulkan_virtio.dll virtio_icd.json; do
  if [[ ! -f "$DRIVER_DIST/$req" ]]; then
    printf 'Missing guest driver artifact: %s\nRun scripts/guest/build-guest.sh first.\n' "$DRIVER_DIST/$req" >&2
    exit 2
  fi
done

ssh -o BatchMode=yes "$SSH_HOST" \
  "New-Item -ItemType Directory -Force -Path '${REMOTE_ROOT_WIN}\\build\\driver-win11-x64', '${REMOTE_ROOT_WIN}\\scripts' | Out-Null"

scp -q -o BatchMode=yes "$DRIVER_DIST"/* \
  "$SSH_HOST:${REMOTE_ROOT_POSIX}/build/driver-win11-x64/"
scp -q -o BatchMode=yes "$SCRIPT_DIR/deploy-test.ps1" \
  "$SSH_HOST:${REMOTE_ROOT_POSIX}/scripts/deploy-test.ps1"

ssh -o BatchMode=yes "$SSH_HOST" \
  "powershell.exe -NoProfile -ExecutionPolicy Bypass -File '${REMOTE_ROOT_WIN}\\scripts\\deploy-test.ps1' -PackageDir '${REMOTE_ROOT_WIN}\\build\\driver-win11-x64'"

echo "=== Host Neptune/DXVK Verification ==="
if ls "$VDX_ROOT"/virgl_render_server_*.log >/dev/null 2>&1; then
  printf 'ERROR: stray virgl_render_server_*.log found in workspace root: %s\n' "$VDX_ROOT" >&2
  exit 1
fi
if [[ -f "$CONSOLE_LOG" ]]; then
  if ! grep -q "Neptune renderer initialized" "$CONSOLE_LOG"; then
    printf 'ERROR: host console log missing "Neptune renderer initialized": %s\n' "$CONSOLE_LOG" >&2
    exit 1
  fi
  if ! grep -q "shared: exported blob_id=" "$CONSOLE_LOG"; then
    printf 'ERROR: host console log missing "shared: exported blob_id=": %s\n' "$CONSOLE_LOG" >&2
    exit 1
  fi
  printf 'Host Neptune check passed (%s)\n' "$CONSOLE_LOG"
  grep -E "Neptune renderer initialized|shared: exported blob_id=" "$CONSOLE_LOG" | tail -n 5
else
  printf 'WARN: host console log not found at %s (set WIN11_TEST_CONSOLE_LOG if redirected elsewhere)\n' "$CONSOLE_LOG"
fi
