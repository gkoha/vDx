#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VDX_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
LOCAL_USER="${WIN11_SMB_LOCAL_USER:-${SUDO_USER:-$USER}}"
SMB_USER="${WIN11_SMB_USER:-$LOCAL_USER}"
HOST_PORT="${WIN11_SMB_HOST_PORT:-3445}"
SMB_SHARE="//127.0.0.1/code"
MOUNT_POINT="$VDX_ROOT/win_src"
FSTAB_FILE=/etc/fstab
CREDENTIALS_FILE=/etc/samba/credentials-win11-vdx
REUSE_CREDENTIALS=false
AUTOMOUNT_UNIT="$(systemd-escape --path --suffix=automount "$MOUNT_POINT")"
MOUNT_UNIT="$(systemd-escape --path --suffix=mount "$MOUNT_POINT")"

case "${1:-}" in
  '') ;;
  --reuse-credentials) REUSE_CREDENTIALS=true ;;
  -h|--help)
    printf 'Usage: sudo %s [--reuse-credentials]\n' "$0"
    printf 'Use --reuse-credentials to repair automount without entering the SMB password again.\n'
    exit 0
    ;;
  *) printf 'Unknown argument: %s\n' "$1" >&2; exit 2 ;;
esac
if (( $# > 1 )); then
  printf 'Expected at most one argument.\n' >&2
  exit 2
fi

if [[ "$EUID" -ne 0 ]]; then
  printf 'Run this one-time setup with sudo: sudo %s\n' "$0" >&2
  exit 2
fi
if ! id "$LOCAL_USER" >/dev/null 2>&1; then
  printf 'Local user does not exist: %s\n' "$LOCAL_USER" >&2
  exit 2
fi
if [[ ! -f "$FSTAB_FILE" ]]; then
  printf 'Missing %s\n' "$FSTAB_FILE" >&2
  exit 2
fi
if ! command -v mount.cifs >/dev/null 2>&1; then
  printf 'mount.cifs is unavailable. Install cifs-utils first.\n' >&2
  exit 2
fi
if $REUSE_CREDENTIALS && [[ ! -s "$CREDENTIALS_FILE" ]]; then
  printf 'No saved SMB credentials found. Run setup without --reuse-credentials.\n' >&2
  exit 2
fi
if ! $REUSE_CREDENTIALS && [[ ! -e /dev/tty ]]; then
  printf 'Run this script from an interactive terminal so the SMB password can be entered securely.\n' >&2
  exit 2
fi

LOCAL_UID="$(id -u "$LOCAL_USER")"
LOCAL_GID="$(id -g "$LOCAL_USER")"
mkdir -p /etc/samba "$MOUNT_POINT"
if ! mountpoint -q "$MOUNT_POINT"; then
  chown "$LOCAL_UID:$LOCAL_GID" "$MOUNT_POINT"
fi

credential_tmp=''
fstab_tmp="$(mktemp /etc/.fstab.vdx.XXXXXX)"
cleanup() {
  if [[ -n "$credential_tmp" ]]; then
    rm -f "$credential_tmp"
  fi
  rm -f "$fstab_tmp"
  unset SMB_PASSWORD
}
trap cleanup EXIT

if $REUSE_CREDENTIALS; then
  chown root:root "$CREDENTIALS_FILE"
  chmod 600 "$CREDENTIALS_FILE"
else
  read -r -s -p "Windows SMB password for $SMB_USER: " SMB_PASSWORD </dev/tty
  printf '\n' >/dev/tty
  if [[ -z "$SMB_PASSWORD" ]]; then
    printf 'The SMB password cannot be empty.\n' >&2
    exit 2
  fi
  credential_tmp="$(mktemp /etc/samba/.credentials-win11-vdx.XXXXXX)"
  printf 'username=%s\npassword=%s\n' "$SMB_USER" "$SMB_PASSWORD" >"$credential_tmp"
  unset SMB_PASSWORD
  chown root:root "$credential_tmp"
  chmod 600 "$credential_tmp"
  install -o root -g root -m 600 "$credential_tmp" "$CREDENTIALS_FILE"
fi

if [[ ! -e "$FSTAB_FILE.vdx.bak" ]]; then
  cp -a "$FSTAB_FILE" "$FSTAB_FILE.vdx.bak"
fi
awk -v mount_point="$MOUNT_POINT" '
  /^[[:space:]]*#/ { print; next }
  NF >= 2 && $2 == mount_point { next }
  { print }
' "$FSTAB_FILE" >"$fstab_tmp"
printf '%s %s cifs credentials=%s,port=%s,vers=3.1.1,uid=%s,gid=%s,file_mode=0664,dir_mode=0775,iocharset=utf8,serverino,_netdev,nofail,x-systemd.automount,x-systemd.idle-timeout=0 0 0\n' \
  "$SMB_SHARE" "$MOUNT_POINT" "$CREDENTIALS_FILE" "$HOST_PORT" "$LOCAL_UID" "$LOCAL_GID" >>"$fstab_tmp"
install -o root -g root -m 644 "$fstab_tmp" "$FSTAB_FILE"

# Desktop indexers can access this directory before Windows is ready. Keep
# those failed mount attempts from permanently stopping the automount unit.
DROPIN_DIR="/etc/systemd/system/$MOUNT_UNIT.d"
install -d -o root -g root -m 755 "$DROPIN_DIR"
cat >"$DROPIN_DIR/50-vdx-retry.conf" <<'EOF'
[Unit]
StartLimitIntervalSec=0
EOF
chown root:root "$DROPIN_DIR/50-vdx-retry.conf"
chmod 644 "$DROPIN_DIR/50-vdx-retry.conf"

systemctl daemon-reload
systemctl reset-failed "$MOUNT_UNIT" "$AUTOMOUNT_UNIT"
systemctl start "$AUTOMOUNT_UNIT"

printf 'Configured systemd automount for %s.\n' "$MOUNT_POINT"
printf 'The share mounts on first access; Win11 must be running and SMB enabled.\n'
printf 'Early failed mount attempts no longer disable automount through the mount start limit.\n'
printf 'Verify with: %s/scripts/host/mount-source-smb.sh mount\n' "$VDX_ROOT"
