#!/usr/bin/env bash
# Source this file before running local builds; it uses only vgpu/build/host/sysroot.

VDX_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VDX_HOST_SRC="$VDX_ROOT/host"
VDX_GUEST_SRC="$VDX_ROOT/guest"
VDX_VGPU_ROOT="$VDX_ROOT/vgpu"
VDX_BUILD="$VDX_VGPU_ROOT/build"
VDX_HOST_BUILD="$VDX_BUILD/host"
VDX_GUEST_DIST="$VDX_BUILD/guest"
VDX_VM_ROOT="$VDX_VGPU_ROOT/vm"
VDX_SYSROOT="$VDX_HOST_BUILD/sysroot"
VDX_PREFIX="$VDX_HOST_BUILD/prefix"
VDX_LOG_ROOT="$VDX_ROOT/output/logs"

WIN11_GUEST_USER="${WIN11_GUEST_USER:-${USER:-user}}"
WIN11_REMOTE_CODE="${WIN11_REMOTE_CODE:-C:/Users/${WIN11_GUEST_USER}/Desktop/code}"
WIN11_REMOTE_ROOT="${WIN11_REMOTE_ROOT:-${WIN11_REMOTE_CODE}/output}"

export VDX_ROOT VDX_HOST_SRC VDX_GUEST_SRC VDX_VGPU_ROOT VDX_BUILD VDX_HOST_BUILD VDX_GUEST_DIST VDX_VM_ROOT VDX_SYSROOT VDX_PREFIX VDX_LOG_ROOT
export WIN11_GUEST_USER WIN11_REMOTE_CODE WIN11_REMOTE_ROOT
export PATH="$VDX_SYSROOT/usr/bin:$PATH"
export PYTHONPATH="$VDX_SYSROOT/usr/lib/python3/dist-packages${PYTHONPATH:+:$PYTHONPATH}"
export PKG_CONFIG_SYSROOT_DIR="$VDX_SYSROOT"
export PKG_CONFIG_LIBDIR="$VDX_PREFIX/lib/x86_64-linux-gnu/pkgconfig:$VDX_PREFIX/lib/pkgconfig:$VDX_SYSROOT/usr/lib/x86_64-linux-gnu/pkgconfig:$VDX_SYSROOT/usr/lib/pkgconfig:$VDX_SYSROOT/usr/share/pkgconfig"
export LIBRARY_PATH="$VDX_SYSROOT/usr/lib/x86_64-linux-gnu${LIBRARY_PATH:+:$LIBRARY_PATH}"
export LD_LIBRARY_PATH="$VDX_PREFIX/lib/x86_64-linux-gnu:$VDX_PREFIX/lib:$VDX_SYSROOT/usr/lib/x86_64-linux-gnu:$VDX_SYSROOT/lib/x86_64-linux-gnu${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
export LD_LIBRARY_PATH="$VDX_SYSROOT/usr/lib/x86_64-linux-gnu/swtpm:$LD_LIBRARY_PATH"
