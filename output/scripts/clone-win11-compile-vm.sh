#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/env-local-build.sh"

VM_ROOT="$VDX_ROOT/vgpu/vm"
CLONE_DIR="${WIN11_COMPILE_VM_DIR:-$VM_ROOT/compile-vm}"
SOURCE_DISK="${WIN11_COMPILE_SOURCE_DISK:-$VM_ROOT/test-vm/win11-build.qcow2}"
SOURCE_VARS="${WIN11_COMPILE_SOURCE_VARS:-$VM_ROOT/test-vm/OVMF_VARS_4M.ms.fd}"
SOURCE_TPM_DIR="${WIN11_COMPILE_SOURCE_TPM_DIR:-$VM_ROOT/test-vm/tpm}"
TARGET_DISK="$CLONE_DIR/win11-compile.qcow2"
TARGET_VARS="$CLONE_DIR/OVMF_VARS_4M.ms.fd"
TARGET_TPM_DIR="$CLONE_DIR/tpm-source"
DOMAIN="${WIN11_COMPILE_DOMAIN:-vdx-win11-compile}"
LIBVIRT_URI="${LIBVIRT_URI:-qemu:///system}"
QEMU_BIN="${WIN11_COMPILE_QEMU:-/usr/bin/qemu-system-x86_64}"
XML_PATH="$CLONE_DIR/$DOMAIN.xml"
SSH_HOST_PORT="${WIN11_COMPILE_SSH_HOST_PORT:-3222}"
SMB_HOST_PORT="${WIN11_COMPILE_SMB_HOST_PORT:-3445}"
VCPUS="${WIN11_COMPILE_VCPUS:-12}"
MEMORY_KIB="${WIN11_COMPILE_MEMORY_KIB:-25165824}"
DOMAIN_UUID="${WIN11_COMPILE_UUID:-3c5a0e2d-0e4c-4a61-9e10-684d49f3c4e9}"
MAC_ADDRESS="${WIN11_COMPILE_MAC:-52:54:00:7d:58:01}"

usage() {
  cat <<'EOF'
Usage: clone-win11-compile-vm.sh COMMAND

Commands:
  clone       Make an independent qcow2 clone and copy the UEFI state.
  define      Generate and register the domain with libvirt.
  up          Clone (if needed), define (if needed), and start the VM.
  start       Start an already defined VM.
  shutdown    Ask Windows to shut down through libvirt.
  destroy     Force-stop the VM if it does not respond to shutdown.
  undefine    Remove the libvirt definition and leave cloned files intact.
  status      Show libvirt state, disk mapping, and connection parameters.
  xml         Print the generated domain XML.

The default connection is qemu:///session. Set LIBVIRT_URI=qemu:///system
when the host has a system libvirt setup and the image path is accessible to
libvirt-qemu.
EOF
}

die() {
  printf 'error: %s\n' "$*" >&2
  exit 2
}

domain_exists() {
  virsh -c "$LIBVIRT_URI" dominfo "$DOMAIN" >/dev/null 2>&1
}

domain_state() {
  virsh -c "$LIBVIRT_URI" domstate "$DOMAIN" 2>/dev/null || true
}

check_tools() {
  command -v virsh >/dev/null 2>&1 || die "virsh is unavailable"
  command -v qemu-img >/dev/null 2>&1 || die "qemu-img is unavailable"
  [[ -x "$QEMU_BIN" ]] || die "system QEMU is unavailable: $QEMU_BIN"
  virsh -c "$LIBVIRT_URI" uri >/dev/null || die "cannot connect to $LIBVIRT_URI"
}

check_source_idle() {
  local pid cmdline matches=""
  while read -r pid; do
    [[ -n "$pid" ]] || continue
    cmdline="$(tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null || true)"
    if [[ "$cmdline" == *"$SOURCE_DISK"* ]]; then
      matches+="$cmdline\n"
    fi
  done < <(ps -eo pid=,comm= | awk '$2 == "qemu-system-x86_64" { print $1 }')
  if [[ -n "$matches" ]]; then
    printf '%b' "$matches" >&2
    die "the source disk is in use; shut down the existing Windows VM first"
  fi
}

clone_disk() {
  [[ -f "$SOURCE_DISK" ]] || die "source disk not found: $SOURCE_DISK"
  [[ -f "$SOURCE_VARS" ]] || die "source UEFI variables not found: $SOURCE_VARS"
  [[ ! -e "$TARGET_DISK" ]] || die "clone already exists: $TARGET_DISK"
  [[ ! -e "$TARGET_VARS" ]] || die "clone UEFI variables already exist: $TARGET_VARS"
  check_source_idle
  qemu-img check "$SOURCE_DISK" >/dev/null || die "source disk check failed"

  mkdir -p "$CLONE_DIR" "$TARGET_TPM_DIR"
  printf 'Cloning %s to %s\n' "$SOURCE_DISK" "$TARGET_DISK"
  qemu-img convert -p -f qcow2 -O qcow2 "$SOURCE_DISK" "$TARGET_DISK"
  cp -p "$SOURCE_VARS" "$TARGET_VARS"

  # Keep a copy of the source TPM state for recovery and audit. The libvirt
  # session backend creates a fresh TPM identity for this independent clone.
  if [[ -f "$SOURCE_TPM_DIR/tpm2-00.permall" ]]; then
    cp -p "$SOURCE_TPM_DIR/tpm2-00.permall" "$TARGET_TPM_DIR/tpm2-00.permall"
  fi

  qemu-img info "$TARGET_DISK" >"$CLONE_DIR/qemu-img-info.txt"
  sha256sum "$SOURCE_DISK" "$TARGET_DISK" >"$CLONE_DIR/disk-sha256.txt"
  printf 'Clone completed in %s\n' "$CLONE_DIR"
}

generate_xml() {
  mkdir -p "$CLONE_DIR"
  cat >"$XML_PATH" <<EOF
<domain type='kvm' xmlns:qemu='http://libvirt.org/schemas/domain/qemu/1.0'>
  <name>$DOMAIN</name>
  <uuid>$DOMAIN_UUID</uuid>
  <memory unit='KiB'>$MEMORY_KIB</memory>
  <currentMemory unit='KiB'>$MEMORY_KIB</currentMemory>
  <vcpu placement='static'>$VCPUS</vcpu>
  <resource>
    <partition>/machine.slice</partition>
  </resource>
  <os firmware='efi'>
    <type arch='x86_64' machine='pc-q35-8.2'>hvm</type>
    <loader readonly='yes' secure='yes' type='pflash'>/usr/share/OVMF/OVMF_CODE_4M.ms.fd</loader>
    <nvram template='/usr/share/OVMF/OVMF_VARS_4M.ms.fd'>$TARGET_VARS</nvram>
    <bootmenu enable='yes'/>
  </os>
  <features>
    <acpi/>
    <apic/>
    <smm state='on'/>
    <vmport state='off'/>
  </features>
  <cpu mode='host-passthrough' check='none'/>
  <clock offset='localtime'>
    <timer name='rtc' tickpolicy='catchup'/>
    <timer name='pit' tickpolicy='delay'/>
    <timer name='hpet' present='yes'/>
  </clock>
  <on_poweroff>destroy</on_poweroff>
  <on_reboot>restart</on_reboot>
  <on_crash>restart</on_crash>
  <devices>
    <emulator>$QEMU_BIN</emulator>
    <controller type='sata' index='0'/>
    <controller type='usb' index='0' model='qemu-xhci' ports='15'/>
    <disk type='file' device='disk'>
      <driver name='qemu' type='qcow2' cache='writeback' discard='unmap'/>
      <source file='$TARGET_DISK'/>
      <target dev='sda' bus='sata'/>
      <boot order='2'/>
    </disk>
    <tpm model='tpm-tis'>
      <backend type='emulator' version='2.0' persistent_state='yes'/>
    </tpm>
    <input type='tablet' bus='usb'/>
    <graphics type='vnc' autoport='yes'>
      <listen type='address' address='127.0.0.1'/>
    </graphics>
    <video>
      <model type='vga' heads='1' primary='yes'/>
    </video>
    <console type='pty'>
      <target type='serial' port='0'/>
    </console>
    <serial type='pty'>
      <target type='isa-serial' port='0'/>
    </serial>
    <memballoon model='none'/>
  </devices>
  <qemu:commandline>
    <qemu:arg value='-netdev'/>
    <qemu:arg value='user,id=compile-net,hostfwd=tcp:127.0.0.1:$SSH_HOST_PORT-10.0.2.15:22,hostfwd=tcp:127.0.0.1:$SMB_HOST_PORT-10.0.2.15:445'/>
    <qemu:arg value='-device'/>
    <qemu:arg value='e1000e,netdev=compile-net,mac=$MAC_ADDRESS,bus=pcie.0,addr=0x3'/>
  </qemu:commandline>
</domain>
EOF
  chmod 0644 "$XML_PATH"
}

define_domain() {
  [[ -f "$TARGET_DISK" ]] || die "clone disk is missing; run '$0 clone' first"
  check_tools
  generate_xml
  if domain_exists; then
    [[ "$(domain_state)" == "shut off" ]] || die "domain is active; shut it down before redefining"
  fi
  virsh -c "$LIBVIRT_URI" define "$XML_PATH"
  printf 'Defined %s on %s\n' "$DOMAIN" "$LIBVIRT_URI"
}

start_domain() {
  check_tools
  domain_exists || die "domain is not defined; run '$0 define' first"
  virsh -c "$LIBVIRT_URI" start "$DOMAIN"
  printf 'Started %s; SSH 127.0.0.1:%s, SMB 127.0.0.1:%s\n' \
    "$DOMAIN" "$SSH_HOST_PORT" "$SMB_HOST_PORT"
}

show_status() {
  check_tools
  printf 'libvirt URI: %s\n' "$LIBVIRT_URI"
  printf 'domain:      %s\n' "$DOMAIN"
  printf 'QEMU:        %s\n' "$QEMU_BIN"
  printf 'SSH forward: 127.0.0.1:%s -> 10.0.2.15:22\n' "$SSH_HOST_PORT"
  printf 'SMB forward: 127.0.0.1:%s -> 10.0.2.15:445\n' "$SMB_HOST_PORT"
  if domain_exists; then
    virsh -c "$LIBVIRT_URI" dominfo "$DOMAIN"
    virsh -c "$LIBVIRT_URI" domblklist "$DOMAIN" --details
  else
    printf 'domain is not defined\n'
  fi
}

main() {
  local command="${1:-}"
  case "$command" in
    clone)
      check_tools
      clone_disk
      ;;
    define)
      define_domain
      ;;
    up)
      check_tools
      [[ -f "$TARGET_DISK" ]] || clone_disk
      domain_exists || define_domain
      [[ "$(domain_state)" == "running" ]] || start_domain
      ;;
    start)
      start_domain
      ;;
    shutdown)
      check_tools
      virsh -c "$LIBVIRT_URI" shutdown "$DOMAIN"
      ;;
    destroy)
      check_tools
      virsh -c "$LIBVIRT_URI" destroy "$DOMAIN"
      ;;
    undefine)
      check_tools
      [[ "$(domain_state)" == "shut off" || -z "$(domain_state)" ]] || die "domain is active"
      virsh -c "$LIBVIRT_URI" undefine "$DOMAIN"
      ;;
    status)
      show_status
      ;;
    xml)
      [[ -f "$XML_PATH" ]] || generate_xml
      cat "$XML_PATH"
      ;;
    -h|--help|help)
      usage
      ;;
    *)
      usage >&2
      exit 2
      ;;
  esac
}

main "$@"
