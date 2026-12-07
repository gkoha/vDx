#!/usr/bin/env bash
set -euo pipefail

TARGET_USER="${1:-${SUDO_USER:-$USER}}"
if [[ -z "$TARGET_USER" || "$TARGET_USER" == "root" ]]; then
  printf 'Usage: %s <linux-username>\n' "$0" >&2
  exit 2
fi

# Neptune's GL path needs access to /dev/udmabuf.  Keep both the current
# device ACL and the udev rule in sync so the permission survives reboots.
sudo setfacl -m "u:${TARGET_USER}:rw" /dev/udmabuf
sudo usermod -aG kvm "$TARGET_USER"
sudo tee /etc/udev/rules.d/70-vdx-udmabuf.rules >/dev/null <<'EOF'
# Allow the logged-in desktop user and kvm group to use Neptune's DMA-BUF device.
KERNEL=="udmabuf", GROUP="kvm", MODE="0660", TAG+="uaccess"
EOF
sudo udevadm control --reload-rules
sudo udevadm trigger --subsystem-match=misc --sysname-match=udmabuf

echo "Current /dev/udmabuf permissions:"
getfacl -p /dev/udmabuf
echo
echo "The kvm group will be active for ${TARGET_USER} after the next login."
