#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/env-local-build.sh"

VM_DIR="$VDX_VM_ROOT/test-vm"
LOG_DIR="$VDX_ROOT/output/logs/runtime"
ISO_PATH="${WIN11_ISO:-$VM_DIR/win11-lab.iso}"

MODE=install
if [[ $# -gt 0 ]]; then
  MODE="$1"
  shift
fi

BASE_DISK="$VM_DIR/win11-build.qcow2"
TEST_DISK="$VM_DIR/win11-driver-test.qcow2"
SOURCE_ISO="$VM_DIR/win11-driver-sources-v13.iso"
WIN11_GUEST_IP="${WIN11_GUEST_IP:-10.0.2.15}"
WIN11_SSH_HOST_PORT="${WIN11_SSH_HOST_PORT:-2222}"
WIN11_SMB_HOST_PORT="${WIN11_SMB_HOST_PORT:-1445}"
DISK="$BASE_DISK"
mkdir -p "$VM_DIR" "$LOG_DIR"

# The UTM Neptune design uses virtio-ramfb-gl: its RAM framebuffer provides a
# POST display until the Windows driver takes over, then the same VirtIO GPU
# device switches to the Neptune scanout.  A separate -vga std device leaves
# Windows with two display adapters and can make DWM loop-crash while it picks
# the Microsoft Basic Display Adapter for composition.  Keep std and plain
# virtio-gpu-gl-pci as explicit diagnostic fallbacks.
TEST_VGA_MODE="${WIN11_TEST_VGA:-ramfb}"
TEST_GL_MODE="${WIN11_TEST_GL:-on}"
TEST_DISPLAY_MODE="${WIN11_TEST_DISPLAY:-egl-headless}"
# Render-node numbers can change after a host reboot. Select NVIDIA by its
# stable PCI path so Neptune, DXVK and QEMU's EGL context use the same GPU.
# VM startup never creates or rotates backups based on the day or first run.
TEST_RENDER_NODE="${WIN11_RENDER_NODE:-/dev/dri/by-path/pci-0000:01:00.0-render}"
TEST_VK_ICD="${WIN11_VK_ICD:-/usr/share/vulkan/icd.d/nvidia_icd.json}"
TEST_DRI_PRIME="${WIN11_DRI_PRIME:-pci-0000_01_00_0}"

case "$MODE" in
  install)
    QEMU=/usr/bin/qemu-system-x86_64
    if [[ ! -f "$ISO_PATH" ]]; then
      printf 'Windows 11 ISO not found: %s\n' "$ISO_PATH" >&2
      exit 2
    fi
    if [[ ! -f "$BASE_DISK" ]]; then
      qemu-img create -f qcow2 "$BASE_DISK" 220G
    fi
    ;;
  build)
    QEMU=/usr/bin/qemu-system-x86_64
    if [[ ! -f "$BASE_DISK" ]]; then
      printf 'Install Windows first: %s\n' "$BASE_DISK" >&2
      exit 2
    fi
    ;;
  test)
    QEMU="$VDX_PREFIX/bin/qemu-system-x86_64"
    if [[ ! -x "$QEMU" ]]; then
      printf 'Build the local QEMU host stack first: %s\n' "$QEMU" >&2
      exit 2
    fi
    if [[ ! -f "$BASE_DISK" ]]; then
      printf 'Install Windows first: %s\n' "$BASE_DISK" >&2
      exit 2
    elif [[ ! -f "$TEST_DISK" ]]; then
      printf 'Create an isolated test overlay first: %s\n' \
        "$SCRIPT_DIR/create-win11-driver-test-overlay.sh" >&2
      exit 2
    fi
    DISK="$TEST_DISK"
    ;;
  *)
    printf 'Usage: %s [install|build|test] [extra QEMU arguments...]\n' "$0" >&2
    exit 2
    ;;
esac

# The Neptune test VM installs a test-signed WDDM driver. Use non-Secure-Boot
# OVMF for test mode unless the caller explicitly overrides it.
SECURE_BOOT_MODE="${WIN11_SECURE_BOOT:-on}"
if [[ -z "${WIN11_SECURE_BOOT+x}" && "$MODE" == test ]]; then
  SECURE_BOOT_MODE=off
fi

if [[ ! -r /dev/kvm || ! -w /dev/kvm ]]; then
  printf 'KVM is unavailable to this user: /dev/kvm\n' >&2
  exit 2
fi

case "$SECURE_BOOT_MODE" in
  on|1|true)
    OVMF_CODE=/usr/share/OVMF/OVMF_CODE_4M.ms.fd
    OVMF_VARS_TEMPLATE=/usr/share/OVMF/OVMF_VARS_4M.ms.fd
    OVMF_VARS="$VM_DIR/OVMF_VARS_4M.ms.fd"
    ;;
  off|0|false)
    OVMF_CODE=/usr/share/OVMF/OVMF_CODE_4M.fd
    OVMF_VARS_TEMPLATE=/usr/share/OVMF/OVMF_VARS_4M.fd
    OVMF_VARS="$VM_DIR/OVMF_VARS_4M.fd"
    ;;
  *)
    printf 'WIN11_SECURE_BOOT must be on or off\n' >&2
    exit 2
    ;;
esac

if [[ ! -r "$OVMF_CODE" || ! -r "$OVMF_VARS_TEMPLATE" ]]; then
  printf 'OVMF firmware files for Secure Boot mode are unavailable\n' >&2
  exit 2
fi
if [[ ! -f "$OVMF_VARS" ]]; then
  cp "$OVMF_VARS_TEMPLATE" "$OVMF_VARS"
fi

TPM_DIR="$VM_DIR/tpm"
TPM_SOCKET="$VM_DIR/swtpm.sock"
TPM_PID_FILE="$VM_DIR/swtpm.pid"
TPM_CONFIG="$VM_DIR/swtpm-config/swtpm_setup.conf"
MONITOR_SOCKET="$VM_DIR/qemu-monitor.sock"
mkdir -p "$TPM_DIR"

if ! find "$TPM_DIR" -type f -print -quit | grep -q .; then
  swtpm_setup \
    --tpmstate "$TPM_DIR" \
    --tpm2 \
    --createek \
    --lock-nvram \
    --config "$TPM_CONFIG" \
    --logfile "$LOG_DIR/win11-swtpm-setup.log"
fi

if [[ -s "$TPM_PID_FILE" ]]; then
  OLD_TPM_PID="$(cat "$TPM_PID_FILE")"
  if kill -0 "$OLD_TPM_PID" 2>/dev/null && ps -p "$OLD_TPM_PID" -o comm= | grep -qx 'swtpm'; then
    printf 'The VM TPM is already running (PID %s). Close the existing VM first.\n' "$OLD_TPM_PID" >&2
    exit 2
  fi
fi
rm -f "$TPM_SOCKET" "$TPM_PID_FILE" "$MONITOR_SOCKET"

swtpm socket \
  --tpm2 \
  --tpmstate "dir=$TPM_DIR" \
  --ctrl "type=unixio,path=$TPM_SOCKET,mode=0600" \
  --flags not-need-init,startup-clear \
  --pid "file=$TPM_PID_FILE" \
  --log "file=$LOG_DIR/win11-swtpm.log,truncate" \
  --daemon

cleanup() {
  if [[ -s "$TPM_PID_FILE" ]]; then
    TPM_PID="$(cat "$TPM_PID_FILE")"
    kill "$TPM_PID" 2>/dev/null || true
    rm -f "$TPM_PID_FILE"
  fi
  rm -f "$TPM_SOCKET" "$MONITOR_SOCKET"
}
trap cleanup EXIT

for _attempt in {1..50}; do
  [[ -S "$TPM_SOCKET" ]] && break
  sleep 0.1
done
if [[ ! -S "$TPM_SOCKET" ]]; then
  printf 'The software TPM did not create its socket. See %s/win11-swtpm.log\n' "$LOG_DIR" >&2
  exit 2
fi

TEST_CPU_MODEL="${WIN11_TEST_CPU:-host,hv_relaxed,hv_vapic,hv_spinlocks=0x1fff,hv_time,hv_synic,hv_stimer,hv_stimer_direct,hv_vpindex,hv_tlbflush,hv_ipi,hv_frequencies,hv_reenlightenment,hv_runtime}"
VM_CPUS="${WIN11_VM_CPUS:-12}"
QEMU_DEBUG_LOG="${WIN11_QEMU_DEBUG:-0}"

QEMU_ARGS=(
  -name win11-build-test
  -machine q35,accel=kvm,smm=on
  -cpu "$TEST_CPU_MODEL"
  -smp "$VM_CPUS,sockets=1,cores=$VM_CPUS,threads=1"
  -m "${WIN11_VM_MEMORY:-16G}"
  -rtc base=localtime,driftfix=slew
  -global kvm-pit.lost_tick_policy=delay
  -drive if=pflash,format=raw,readonly=on,file="$OVMF_CODE"
  -drive if=pflash,format=raw,file="$OVMF_VARS"
  -chardev socket,id=chrtpm,path="$TPM_SOCKET"
  -tpmdev emulator,id=tpm0,chardev=chrtpm
  -device tpm-tis,tpmdev=tpm0
  -device ich9-ahci,id=sata
  -drive if=none,id=osdisk,format=qcow2,file="$DISK",cache=writeback,discard=unmap
  -device ide-hd,drive=osdisk,bus=sata.0,bootindex=2
  -netdev "user,id=net0,hostfwd=tcp:127.0.0.1:${WIN11_SSH_HOST_PORT}-${WIN11_GUEST_IP}:22,hostfwd=tcp:127.0.0.1:${WIN11_SMB_HOST_PORT}-${WIN11_GUEST_IP}:445"
  -device e1000e,netdev=net0
  -device qemu-xhci
  -device usb-tablet
  -boot menu=on
  -monitor "unix:$MONITOR_SOCKET,server=on,wait=off"
  -D "$LOG_DIR/win11-$MODE-qemu.log"
)
if [[ "$QEMU_DEBUG_LOG" == "1" || "$MODE" != test ]]; then
  QEMU_ARGS+=(-d guest_errors)
fi

if [[ "$MODE" == test ]]; then
  case "$TEST_VGA_MODE" in
    ramfb|none) QEMU_ARGS+=(-vga none) ;;
    std) QEMU_ARGS+=(-vga std) ;;
    *) printf 'WIN11_TEST_VGA must be ramfb, none, or std\n' >&2; exit 2 ;;
  esac
else
  QEMU_ARGS+=(-vga std)
fi

if [[ "$MODE" == install ]]; then
  QEMU_ARGS+=(
    -drive if=none,id=winiso,media=cdrom,readonly=on,file="$ISO_PATH"
    -device ide-cd,drive=winiso,bus=sata.1,bootindex=1
    -boot order=dc,menu=on
  )
fi

if [[ "$MODE" == test ]]; then
  # Neptune dlopens the host D3D backend inside the QEMU process.  The DXVK
  # build uses versioned libdxvk_* names, so pass those paths explicitly
  # instead of relying on the unavailable generic libd3d11.so/libdxgi.so
  # defaults.  Keep caller-provided paths intact for backend experiments.
  export NPT_D3D11_LIBRARY_PATH="${NPT_D3D11_LIBRARY_PATH:-$VDX_PREFIX/lib/x86_64-linux-gnu/libdxvk_d3d11.so}"
  export NPT_DXGI_LIBRARY_PATH="${NPT_DXGI_LIBRARY_PATH:-$VDX_PREFIX/lib/x86_64-linux-gnu/libdxvk_dxgi.so}"
  export NPT_D3D12_LIBRARY_PATH="${NPT_D3D12_LIBRARY_PATH:-$VDX_PREFIX/lib/x86_64-linux-gnu/libvkd3d-proton-d3d12.so}"
  export DXVK_LOG_LEVEL="${DXVK_LOG_LEVEL:-none}"
  export DXVK_LOG_PATH="${DXVK_LOG_PATH:-$LOG_DIR}"
  export VKD3D_DEBUG="${VKD3D_DEBUG:-none}"
  export VKD3D_SHADER_CACHE_PATH="${VKD3D_SHADER_CACHE_PATH:-$VDX_HOST_BUILD/vkd3d-cache}"
  mkdir -p "$VKD3D_SHADER_CACHE_PATH"
  if [[ "$TEST_VGA_MODE" == ramfb ]]; then
    QEMU_ARGS+=(
      -device virtio-ramfb-gl,hostmem=8G,blob=on,neptune=on
    )
  else
    QEMU_ARGS+=(
      -device virtio-gpu-gl-pci,hostmem=8G,blob=on,neptune=on
    )
  fi
  if [[ ! -e "$TEST_RENDER_NODE" ]]; then
    printf 'WIN11_RENDER_NODE does not exist: %s\n' "$TEST_RENDER_NODE" >&2
    exit 2
  fi
  if [[ ! -r "$TEST_VK_ICD" ]]; then
    printf 'WIN11_VK_ICD is not readable: %s\n' "$TEST_VK_ICD" >&2
    exit 2
  fi
  export VK_ICD_FILENAMES="$TEST_VK_ICD"
  export DRI_PRIME="$TEST_DRI_PRIME"
  export __NV_PRIME_RENDER_OFFLOAD=1
  export __GLX_VENDOR_LIBRARY_NAME=nvidia
  if [[ -r "${WIN11_EGL_VENDOR:-/usr/share/glvnd/egl_vendor.d/10_nvidia.json}" ]]; then
    export __EGL_VENDOR_LIBRARY_FILENAMES="${WIN11_EGL_VENDOR:-/usr/share/glvnd/egl_vendor.d/10_nvidia.json}"
  fi
  case "$TEST_DISPLAY_MODE" in
    gtk)
      case "$TEST_GL_MODE" in
        on) QEMU_ARGS+=(-display gtk,gl=on,zoom-to-fit=on) ;;
        off) QEMU_ARGS+=(-display gtk,gl=off) ;;
        *) printf 'WIN11_TEST_GL must be on or off\n' >&2; exit 2 ;;
      esac
      ;;
    egl-headless)
      [[ "$TEST_GL_MODE" == on ]] || {
        printf 'WIN11_TEST_GL must be on with WIN11_TEST_DISPLAY=egl-headless\n' >&2
        exit 2
      }
      QEMU_ARGS+=(
        -display "egl-headless,rendernode=$TEST_RENDER_NODE"
        -vnc "127.0.0.1:${WIN11_TEST_VNC_DISPLAY:-1}"
      )
      ;;
    *) printf 'WIN11_TEST_DISPLAY must be gtk or egl-headless\n' >&2; exit 2 ;;
  esac
else
  QEMU_ARGS+=(-display gtk,gl=off)
fi

if [[ "$MODE" != install && -f "$SOURCE_ISO" ]]; then
  QEMU_ARGS+=(
    -drive if=none,id=srciso,media=cdrom,readonly=on,file="$SOURCE_ISO"
    -device ide-cd,drive=srciso,bus=sata.1
  )
fi

printf 'Starting Windows 11 (%s) with %s\n' "$MODE" "$QEMU"
printf 'VM disk: %s\n' "$DISK"
printf 'QEMU log: %s/win11-%s-qemu.log\n' "$LOG_DIR" "$MODE"
# env-local-build.sh intentionally prefers the hermetic sysroot for builds,
# but its Mesa EGL/GBM libraries must not override the host X11 stack used by
# QEMU's GTK window on hybrid-GPU systems.  Keep vDx's own libraries first so
# the Neptune-enabled virglrenderer is loaded, then let the host provide
# libEGL/libGBM/GTK; the sysroot remains a fallback for build-only libraries.
QEMU_LD_LIBRARY_PATH="$VDX_PREFIX/lib/x86_64-linux-gnu:$VDX_PREFIX/lib:/lib/x86_64-linux-gnu:/usr/lib/x86_64-linux-gnu:$VDX_SYSROOT/usr/lib/x86_64-linux-gnu:$VDX_SYSROOT/lib/x86_64-linux-gnu${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
export QEMU_LD_LIBRARY_PATH
env LD_LIBRARY_PATH="$QEMU_LD_LIBRARY_PATH" "$QEMU" "${QEMU_ARGS[@]}" "$@"
