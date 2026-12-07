#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../env.sh"
BUILD="$VDX_HOST_BUILD"
LOG="$VDX_LOG_ROOT/build/build-linux-host.log"
PKG_PREFIX_MIRROR="$VDX_SYSROOT$VDX_PREFIX"
mkdir -p "$BUILD" "$(dirname "$LOG")" "$VDX_PREFIX" "$(dirname "$PKG_PREFIX_MIRROR")"
if [[ -L "$PKG_PREFIX_MIRROR" ]]; then
  ln -sfn "$VDX_PREFIX" "$PKG_PREFIX_MIRROR"
elif [[ ! -e "$PKG_PREFIX_MIRROR" ]]; then
  ln -s "$VDX_PREFIX" "$PKG_PREFIX_MIRROR"
fi
: > "$LOG"

run_logged() {
  printf '$' >> "$LOG"
  printf ' %q' "$@" >> "$LOG"
  printf '\n' >> "$LOG"
  "$@" 2>&1 | tee -a "$LOG"
}

reset_if_stale_source_dir() {
  local build_dir="$1"
  local expected_src="$2"
  local info_json="$build_dir/meson-info/meson-info.json"
  if [[ -f "$info_json" ]]; then
    local recorded_src
    recorded_src="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("directories",{}).get("source",""))' "$info_json" 2>/dev/null || true)"
    if [[ -n "$recorded_src" && "$recorded_src" != "$expected_src" ]]; then
      printf 'Build dir %s points to stale source (%s != %s); recreating...\n' \
        "$build_dir" "$recorded_src" "$expected_src" | tee -a "$LOG"
      rm -rf "$build_dir"
    fi
  fi
}

setup_meson() {
  local build_dir="$1"
  local source_dir="$2"
  shift 2
  reset_if_stale_source_dir "$build_dir" "$source_dir"
  if [[ -f "$build_dir/meson-private/coredata.dat" ]]; then
    run_logged meson setup --reconfigure "$build_dir" "$source_dir" "$@"
  else
    run_logged meson setup "$build_dir" "$source_dir" "$@"
  fi
}

for tool in meson ninja pkg-config gcc g++; do
  command -v "$tool" >/dev/null || {
    printf 'Missing local build tool: %s\nRun scripts/host/bootstrap-deps.py first.\n' "$tool" >&2
    exit 2
  }
done

for source in dxvk vkd3d-proton virglrenderer qemu; do
  test -e "$VDX_HOST_SRC/$source/.git" || {
    printf 'Missing source checkout: %s\n' "$VDX_HOST_SRC/$source" >&2
    exit 2
  }
done

if git -C "$VDX_HOST_SRC/dxvk" submodule status --recursive | grep -Eq '^[-+]'; then
  printf 'DXVK submodules are incomplete. Run: git -C host/dxvk submodule update --init --recursive\n' >&2
  exit 2
fi

if git -C "$VDX_HOST_SRC/vkd3d-proton" submodule status --recursive | grep -Eq '^[-+]'; then
  printf 'vkd3d-proton submodules are incomplete. Run: git -C host/vkd3d-proton submodule update --init --recursive\n' >&2
  exit 2
fi

# DXVK's pinned directx-native Meson fallback supplies its matching ABI.
setup_meson "$BUILD/dxvk" "$VDX_HOST_SRC/dxvk" \
  --prefix="$VDX_PREFIX" --buildtype=release --wrap-mode=default \
  -Dnative_headless=true -Dnative_sdl2=disabled \
  -Dnative_sdl3=disabled -Dnative_glfw=disabled
run_logged meson compile -C "$BUILD/dxvk"
run_logged meson install -C "$BUILD/dxvk"

# vkd3d-proton native Linux D3D12 backend (directx-native ABI 1).
setup_meson "$BUILD/vkd3d-proton" "$VDX_HOST_SRC/vkd3d-proton" \
  --prefix="$VDX_PREFIX" --buildtype=release --wrap-mode=default \
  --native-file "$VDX_HOST_SRC/vkd3d-proton/build-widl.txt" \
  -Denable_tests=false -Denable_extras=false
run_logged meson compile -C "$BUILD/vkd3d-proton"
run_logged meson install -C "$BUILD/vkd3d-proton"

# virglrenderer/macOS-next uses DXVK's Headless WSI and directx-native ABI.
setup_meson "$BUILD/virglrenderer" "$VDX_HOST_SRC/virglrenderer" \
  --prefix="$VDX_PREFIX" --buildtype=release --wrap-mode=default \
  -Dplatforms=egl -Dvenus=true -Dneptune=true -Dtests=false \
  -Drender-server-worker=process \
  "-Dc_args=['-Wno-error=pedantic','-Wno-error=variadic-macros']"
run_logged meson compile -C "$BUILD/virglrenderer"
run_logged meson install -C "$BUILD/virglrenderer"

# Debian's unpacked sysroot has older KVM headers that shadow QEMU's vendored
# headers. Park the conflicting files only while QEMU configures and compiles.
QEMU_HEADER_BACKUP="$(mktemp -d "$BUILD/qemu-linux-headers.XXXXXX")"
QEMU_MASKED_HEADERS=(
  linux/kvm.h
  linux/kvm_para.h
  linux/psp-sev.h
  x86_64-linux-gnu/asm/kvm.h
  x86_64-linux-gnu/asm/kvm_para.h
)
restore_qemu_headers() {
  local header
  for header in "${QEMU_MASKED_HEADERS[@]}"; do
    if [[ -e "$QEMU_HEADER_BACKUP/$header" ]]; then
      mkdir -p "$VDX_SYSROOT/usr/include/$(dirname "$header")"
      mv "$QEMU_HEADER_BACKUP/$header" "$VDX_SYSROOT/usr/include/$header"
    fi
  done
  rm -rf "$QEMU_HEADER_BACKUP"
}
trap restore_qemu_headers EXIT
for header in "${QEMU_MASKED_HEADERS[@]}"; do
  if [[ -e "$VDX_SYSROOT/usr/include/$header" ]]; then
    mkdir -p "$QEMU_HEADER_BACKUP/$(dirname "$header")"
    mv "$VDX_SYSROOT/usr/include/$header" "$QEMU_HEADER_BACKUP/$header"
  fi
done

QEMU_PYTHONPATH="$BUILD/qemu/pyvenv/lib/python3.12/site-packages:$VDX_SYSROOT/usr/lib/python3/dist-packages"
reset_if_stale_source_dir "$BUILD/qemu" "$VDX_HOST_SRC/qemu"
if test ! -f "$BUILD/qemu/meson-private/coredata.dat"; then
  mkdir -p "$BUILD/qemu"
  # QEMU's configure script uses the current directory as the Meson build
  # directory. Keep its temporary files and configure-time virtualenv under
  # vgpu/build/host rather than the workspace root.
  pushd "$BUILD/qemu" >/dev/null
  # The workspace environment points Python at the unpacked sysroot. Put
  # QEMU's configure-time venv first once it exists, so its pinned Meson
  # version wins over Ubuntu's older system Meson during the final setup.
  PYTHONPATH="$QEMU_PYTHONPATH" run_logged "$VDX_HOST_SRC/qemu/configure" \
      --prefix="$VDX_PREFIX" \
      --target-list=x86_64-softmmu \
      --disable-docs --disable-werror --disable-sdl \
      --enable-kvm --enable-gtk --enable-opengl --enable-virglrenderer --enable-slirp \
      -Dwerror=false --extra-cflags="-I$VDX_HOST_SRC/qemu/linux-headers"
  popd >/dev/null
else
  PYTHONPATH="$QEMU_PYTHONPATH" run_logged "$BUILD/qemu/pyvenv/bin/meson" \
    setup --reconfigure --clearcache "$BUILD/qemu" "$VDX_HOST_SRC/qemu" \
    -Dwerror=false
fi
run_logged ninja -C "$BUILD/qemu"
PYTHONPATH="$QEMU_PYTHONPATH" run_logged "$BUILD/qemu/pyvenv/bin/meson" \
  install -C "$BUILD/qemu" --no-rebuild
restore_qemu_headers
trap - EXIT

printf '\nHost build finished. Log: %s\n' "$LOG"
