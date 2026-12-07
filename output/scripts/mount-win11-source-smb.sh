#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VDX_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

MOUNT_POINT="$VDX_ROOT/win_src"
HOST_PORT="${WIN11_SMB_HOST_PORT:-3445}"
SMB_USER="${WIN11_SMB_USER:-zgh}"
SMB_SHARE="//127.0.0.1/code"
AUTOMOUNT_UNIT="$(systemd-escape --path --suffix=automount "$MOUNT_POINT")"

case "${1:-mount}" in
  mount)
    if ! command -v mount.cifs >/dev/null 2>&1; then
      printf 'mount.cifs is unavailable. Install cifs-utils first.\n' >&2
      exit 2
    fi
    if ! systemctl is-active --quiet "$AUTOMOUNT_UNIT"; then
      printf 'SMB automount is not active. If already configured, repair it with: sudo %s/output/scripts/configure-win11-smb-automount.sh --reuse-credentials\n' "$VDX_ROOT" >&2
      printf 'For first-time setup, omit --reuse-credentials.\n' >&2
      exit 2
    fi
    if ! findmnt --mountpoint "$MOUNT_POINT" --types cifs >/dev/null 2>&1; then
      if ! ls -U -- "$MOUNT_POINT/." >/dev/null; then
        printf 'Cannot access the Windows code share. Check that the compile VM is running and SMB is ready at 127.0.0.1:%s.\n' "$HOST_PORT" >&2
        exit 1
      fi
    fi
    if ! findmnt --mountpoint "$MOUNT_POINT" --types cifs >/dev/null 2>&1; then
      printf 'The automount did not produce a CIFS mount. Check that Win11 is running and SMB is available at 127.0.0.1:%s.\n' "$HOST_PORT" >&2
      exit 1
    fi
    printf 'Mounted %s at %s\n' "$SMB_SHARE" "$MOUNT_POINT"
    ;;
  unmount|umount)
    if mountpoint -q "$MOUNT_POINT"; then
      sudo umount "$MOUNT_POINT"
    fi
    ;;
  *)
    printf 'Usage: %s [mount|unmount]\n' "$0" >&2
    exit 2
    ;;
esac
