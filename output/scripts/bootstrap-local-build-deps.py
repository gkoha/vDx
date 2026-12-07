#!/usr/bin/env python3
"""Download Ubuntu build dependencies and unpack them into vgpu/build/host/sysroot.

This does not install or upgrade packages in the host operating system.
"""

from __future__ import annotations

import os
import subprocess
import sys
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
BUILD = ROOT / "vgpu" / "build" / "host"
DEBS = BUILD / "debs"
SYSROOT = BUILD / "sysroot"
LOGS = ROOT / "output" / "logs" / "build"

PACKAGES = [
    "meson",
    "ninja-build",
    "python3-pip",
    "python3-setuptools",
    "python3-yaml",
    "glslang-tools",
    "mingw-w64-tools",
    "libglib2.0-dev",
    "libpixman-1-dev",
    "libepoxy-dev",
    "libepoxy0",
    "libgtk-3-dev",
    "shared-mime-info",
    "libegl1-mesa-dev",
    "libgbm-dev",
    "libgbm1",
    "libdrm-dev",
    "libvulkan-dev",
    "libxkbcommon-dev",
    "libslirp-dev",
    "libfdt-dev",
    "libcap-ng-dev",
    "liburing-dev",
    "libaio-dev",
    "libzstd-dev",
    "libusb-1.0-0-dev",
    "libnuma-dev",
    "libseccomp-dev",
    "libgnutls28-dev",
    "libgcrypt20-dev",
    "libpng-dev",
    "libcurl4-gnutls-dev",
    "libdisplay-info-dev",
    "spirv-headers",
    "swtpm",
    "swtpm-tools",
]


def run(args: list[str], *, cwd: Path, log: Path) -> subprocess.CompletedProcess[str]:
    result = subprocess.run(args, cwd=cwd, text=True, capture_output=True)
    with log.open("a", encoding="utf-8") as stream:
        stream.write("$ " + " ".join(args) + "\n")
        stream.write(result.stdout)
        stream.write(result.stderr)
        stream.write("\n")
    if result.returncode:
        sys.stderr.write(result.stdout)
        sys.stderr.write(result.stderr)
        raise SystemExit(result.returncode)
    return result


def dependency_closure(package_names: list[str]) -> list[str]:
    """Return the requested packages plus their runtime/build dependencies."""
    result = subprocess.run(
        [
            "apt-cache",
            "depends",
            "--recurse",
            "--no-recommends",
            "--no-suggests",
            "--no-conflicts",
            "--no-breaks",
            "--no-replaces",
            "--no-enhances",
            *package_names,
        ],
        cwd=ROOT,
        text=True,
        capture_output=True,
        check=True,
    )
    names = set(package_names)
    for line in result.stdout.splitlines():
        stripped = line.strip()
        if not (stripped.startswith("Depends:") or stripped.startswith("PreDepends:")):
            continue
        dependency = stripped.split(":", 1)[1].strip().split()[0]
        if dependency and not dependency.startswith("<"):
            names.add(dependency)
    return sorted(names)


def main() -> None:
    if os.geteuid() == 0:
        raise SystemExit("Run as a regular user; this script must not install system packages.")

    DEBS.mkdir(parents=True, exist_ok=True)
    SYSROOT.mkdir(parents=True, exist_ok=True)
    LOGS.mkdir(parents=True, exist_ok=True)
    log = LOGS / "local-build-deps.log"

    simulation = run(
        ["apt-get", "--simulate", "install", *PACKAGES], cwd=ROOT, log=log
    )
    simulated_names = {
        line.split()[1]
        for line in (simulation.stdout + simulation.stderr).splitlines()
        if line.startswith("Inst ") and len(line.split()) > 1
    }
    # apt's simulation omits packages that are already installed on the host.
    # Resolve the complete dependency closure so the isolated sysroot also has
    # their runtime libraries and linker symlink targets.
    package_names = dependency_closure(sorted(set(PACKAGES) | simulated_names))
    if not package_names:
        raise SystemExit("Could not resolve package names from apt simulation output.")

    run(["apt-get", "download", *package_names], cwd=DEBS, log=log)
    archives = sorted(DEBS.glob("*.deb"))
    if not archives:
        raise SystemExit(f"No .deb archives were downloaded to {DEBS}")

    for archive in archives:
        run(["dpkg-deb", "-x", str(archive), str(SYSROOT)], cwd=ROOT, log=log)

    print(f"Unpacked {len(archives)} package archives into {SYSROOT}")
    print(f"Build dependency log: {log}")
    print("Run output/scripts/build-linux-host.sh from this workspace to build the host components.")


if __name__ == "__main__":
    main()
