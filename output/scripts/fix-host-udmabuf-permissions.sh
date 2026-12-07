#!/usr/bin/env bash
set -euo pipefail

# Neptune's GL path needs access to /dev/udmabuf.  Keep both the current
# device ACL and the udev rule in sync so the permission survives reboots.
sudo setfacl -m u:zgh:rw /dev/udmabuf
sudo usermod -aG kvm zgh
sudo tee /etc/udev/rules.d/70-vdx-udmabuf.rules >/dev/null <<'EOF'
# Allow the logged-in desktop user and kvm group to use Neptune's DMA-BUF device.
KERNEL=="udmabuf", GROUP="kvm", MODE="0660", TAG+="uaccess"
EOF
sudo udevadm control --reload-rules
sudo udevadm trigger --subsystem-match=misc --sysname-match=udmabuf

echo "Current /dev/udmabuf permissions:"
getfacl -p /dev/udmabuf
echo
echo "The kvm group will be active for zgh after the next login."
