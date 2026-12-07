#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../env.sh"

SSH_HOST="${WIN11_COMPILE_SSH_HOST:-win11-vdx-compile}"
NPT_UMD_VERSION="${NPT_UMD_VERSION:-100.6.101.58000}"
LOG_DIR="$VDX_LOG_ROOT/build"
DRIVER_DIST="$VDX_GUEST_DIST/driver-win11-x64"
REMOTE_ROOT_POSIX="${WIN11_REMOTE_ROOT%/}"
REMOTE_ROOT_WIN="${REMOTE_ROOT_POSIX//\//\\}"

mkdir -p "$LOG_DIR" "$DRIVER_DIST"

# Sync guest/* submodules (commits + uncommitted working-tree changes) to the compile VM.
if [[ "${WIN11_SKIP_SYNC:-0}" != "1" ]]; then
  "$SCRIPT_DIR/sync-guest-src.sh"
fi

# Sync latest Windows build script to the compile VM.
ssh -o BatchMode=yes "$SSH_HOST" \
  "New-Item -ItemType Directory -Force -Path '${REMOTE_ROOT_WIN}\\scripts' | Out-Null"
scp -q -o BatchMode=yes \
  "$SCRIPT_DIR/build-guest.ps1" \
  "$SSH_HOST:${REMOTE_ROOT_POSIX}/scripts/build-guest.ps1"

ssh -o BatchMode=yes "$SSH_HOST" \
  "powershell.exe -NoProfile -ExecutionPolicy Bypass -File '${REMOTE_ROOT_WIN}\\scripts\\build-guest.ps1' -UmdVersion $NPT_UMD_VERSION"

# Pull signed driver package and build logs via SSH (avoids stale CIFS cache).
DRIVER_TMP="$(mktemp -d "$VDX_GUEST_DIST/.driver-win11-x64.XXXXXX")"
cleanup() {
  rm -rf "$DRIVER_TMP"
}
trap cleanup EXIT

scp -q -o BatchMode=yes \
  "$SSH_HOST:${REMOTE_ROOT_POSIX}/build/win11-kmd/viogpu/Install/Win11/amd64/*" \
  "$DRIVER_TMP/"
scp -q -o BatchMode=yes \
  "$SSH_HOST:${REMOTE_ROOT_POSIX}/logs/win11-mesa-build.log" \
  "$SSH_HOST:${REMOTE_ROOT_POSIX}/logs/win11-kmd-build.log" \
  "$LOG_DIR/"

chmod 0755 "$DRIVER_TMP"
chmod 0644 "$DRIVER_TMP"/* "$LOG_DIR"/win11-{mesa,kmd}-build.log

rm -rf "$DRIVER_DIST"
mv "$DRIVER_TMP" "$DRIVER_DIST"
trap - EXIT

printf '\nWindows guest driver build synced to:\n  Driver: %s\n  Logs:   %s/win11-{mesa,kmd}-build.log\n' \
  "$DRIVER_DIST" "$LOG_DIR"
ls -lh "$DRIVER_DIST/viogpu3d.inf" "$DRIVER_DIST/viogpu3d.sys" "$DRIVER_DIST/viogpu3d.cat" \
  "$DRIVER_DIST/neptune_umd.dll" "$DRIVER_DIST/vulkan_virtio.dll" "$DRIVER_DIST/virtio_icd.json"
