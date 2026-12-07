#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/../env.sh"

VM_DIR="$VDX_VM_ROOT/test-vm"
STAGE_DIR="$VDX_GUEST_DIST/source-bundles"
WORK_DIR="$VDX_GUEST_DIST/source-bundle-work"
ISO_PATH="$VM_DIR/win11-driver-sources-v13.iso"
LOG_DIR="$VDX_ROOT/output/logs/build"
mkdir -p "$STAGE_DIR/git-bundles" "$LOG_DIR"
python3 - "$WORK_DIR" <<'PY'
from pathlib import Path
import shutil, sys
shutil.rmtree(Path(sys.argv[1]), ignore_errors=True)
PY
mkdir -p "$WORK_DIR"

repos=(
  virtio-win-mesa
  kvm-guest-drivers-windows
  build-mesa
)

repo_path() {
  local repo="$1"
  local windows_repo="$VDX_ROOT/win_src/src/$repo"
  [[ -d "$windows_repo/.git" ]] || return 1
  printf '%s\n' "$windows_repo"
}

for repo in "${repos[@]}"; do
  if ! repo_dir="$(repo_path "$repo")"; then
    printf 'No Git checkout found for %s under win_src/src; mount the Windows SMB share first\n' "$repo" >&2
    exit 2
  fi
  if [[ "$repo_dir" == "$VDX_ROOT/win_src/src/"* ]]; then
    if ! windows_status="$(ssh -o BatchMode=yes -o ConnectTimeout=5 "${WIN11_COMPILE_SSH_HOST:-win11-vdx-compile}" "git -C ${WIN11_REMOTE_CODE}/src/$repo status --porcelain")"; then
      printf 'Could not query Git status in Windows for %s\n' "$repo" >&2
      exit 2
    fi
    if [[ -n "$windows_status" ]]; then
      printf 'Refusing to bundle a dirty Windows worktree: %s\n' "$repo" >&2
      exit 2
    fi
  elif [[ -n "$(git -C "$repo_dir" status --porcelain)" ]]; then
    printf 'Refusing to bundle a dirty reference worktree: %s\n' "$repo_dir" >&2
    exit 2
  fi
done

manifest="$STAGE_DIR/README.txt"
clone_script="$STAGE_DIR/clone-sources.cmd"
prepare_build_script="$STAGE_DIR/prepare-build.cmd"
{
  printf 'vDx Windows DX11 experiment source bundles\r\n\r\n'
  printf 'This disc clones GitHub directly; offline Git snapshot bundles are a fallback.\r\n'
  printf 'Each bundle has one source snapshot commit; the original commit SHA is recorded below.\r\n'
  printf 'clone-sources.cmd pins GitHub clones to commits recorded from the Windows source workspace.\r\n'
  printf 'The Windows Git working copies under %%USERPROFILE%%\\Desktop\\code\\src are the editable source of truth.\r\n'
  printf 'Then run prepare-build.cmd and build-win11-driver.cmd.\r\n'
  printf 'After QEMU test mode starts, double-click enable-test-signing.cmd and install-win11-driver.cmd.\r\n'
  printf 'Install VS 2022 C++ tools and the Windows 11 WDK first.\r\n'
  printf 'Generated and disposable build trees are placed under output\\build.\r\n\r\n'
  printf 'Repositories and pinned source revisions:\r\n'
} > "$manifest"
{
  printf '@echo off\r\nsetlocal\r\n'
  printf 'set "VDX_ROOT=%%USERPROFILE%%\\Desktop\\code"\r\n'
  printf 'set "VDX_SRC=%%VDX_ROOT%%\\src"\r\n'
  printf 'if not exist "%%VDX_ROOT%%" mkdir "%%VDX_ROOT%%"\r\n'
  printf 'if not exist "%%VDX_SRC%%" mkdir "%%VDX_SRC%%"\r\n'
  printf 'set "BUNDLES=%%~d0\\git-bundles"\r\n'
  printf 'echo Cloning source repositories from GitHub.\r\n'
} > "$clone_script"

for repo in "${repos[@]}"; do
  repo_dir="$(repo_path "$repo")"
  branch="$(git -C "$repo_dir" branch --show-current)"
  commit="$(git -C "$repo_dir" rev-parse HEAD)"
  source_date="$(git -C "$repo_dir" show -s --format=%aI HEAD)"
  remote="$(git -C "$repo_dir" remote get-url origin 2>/dev/null || printf 'local checkout')"
  snapshot="$WORK_DIR/$repo"
  bundle="$STAGE_DIR/git-bundles/$repo.bundle"
  tmp_bundle="$bundle.tmp"
  rm -f "$tmp_bundle"
  mkdir -p "$snapshot"
  tar --exclude=.git -C "$repo_dir" -cf - . | tar -C "$snapshot" -xf -
  git -C "$snapshot" init --quiet
  git -C "$snapshot" config user.name "vDx experiment snapshot"
  git -C "$snapshot" config user.email "vDx-experiment@localhost"
  git -C "$snapshot" add --force --all
  GIT_AUTHOR_DATE="$source_date" GIT_COMMITTER_DATE="$source_date" \
    git -C "$snapshot" commit --quiet -m "Snapshot $repo at $commit" \
    -m "Original repository: $remote"
  git -C "$snapshot" branch --move "$branch"
  git -C "$snapshot" bundle create "$tmp_bundle" "refs/heads/$branch"
  git -C "$snapshot" bundle verify "$tmp_bundle" > "$LOG_DIR/source-bundle-$repo.log" 2>&1
  mv "$tmp_bundle" "$bundle"
  printf '  %s: branch %s; original commit %s; snapshot bundle commit %s; source %s\r\n' \
    "$repo" "$branch" "$commit" "$(git -C "$snapshot" rev-parse HEAD)" "$remote" >> "$manifest"
  printf 'call :clone_repo "%s" "%s" "%s" "%s"\r\n' \
    "$repo" "$branch" "$commit" "$remote" >> "$clone_script"
  printf 'if errorlevel 1 exit /b 1\r\n' >> "$clone_script"
done

python3 - "$WORK_DIR" <<'PY'
from pathlib import Path
import shutil, sys
shutil.rmtree(Path(sys.argv[1]), ignore_errors=True)
PY

cat >> "$clone_script" <<'EOF'
echo.
echo Source checkouts are under %VDX_SRC%.
echo Edit those Git working copies directly in Windows.
pause
exit /b 0

:clone_repo
set "NAME=%~1"
set "BRANCH=%~2"
set "COMMIT=%~3"
set "URL=%~4"
set "TARGET=%VDX_SRC%\%NAME%"
if exist "%TARGET%\.git" (
  git -C "%TARGET%" cat-file -e "%COMMIT%^{commit}" >nul 2>&1
  if not errorlevel 1 (
    echo Existing %NAME% checkout contains the pinned Linux reference commit; keeping it.
    exit /b 0
  )
  git -C "%TARGET%" log -1 --oneline | findstr /L /C:"Snapshot %NAME% at %COMMIT%" >nul
  if errorlevel 1 (
    echo Existing %NAME% checkout has a different history; keeping it untouched.
    echo Review it manually before building if it contains local changes.
    exit /b 0
  )
  set "DIRTY="
  for /f "delims=" %%D in ('git -C "%TARGET%" status --porcelain') do set "DIRTY=1"
  if defined DIRTY (
    echo Existing offline %NAME% checkout has local edits; keeping it untouched.
    exit /b 0
  )
  echo Migrating clean offline snapshot to the matching GitHub source: %NAME%
  git -C "%TARGET%" remote set-url origin "%URL%"
  git -C "%TARGET%" fetch --quiet origin "%BRANCH%"
  if errorlevel 1 (
    echo GitHub fetch failed; keeping the existing offline checkout.
    exit /b 0
  )
  git -C "%TARGET%" cat-file -e "%COMMIT%^{commit}" >nul 2>&1
  if errorlevel 1 (
    echo Pinned reference commit was not available; keeping the existing checkout.
    exit /b 0
  )
  git -C "%TARGET%" checkout -B "%BRANCH%" "%COMMIT%"
  if errorlevel 1 exit /b 1
  exit /b 0
)
if exist "%TARGET%" (
  echo Refusing to overwrite a non-Git directory: %TARGET%
  exit /b 2
)
echo Cloning %NAME% from %URL% ...
git clone --branch "%BRANCH%" --single-branch "%URL%" "%TARGET%"
if errorlevel 1 goto offline_clone
git -C "%TARGET%" cat-file -e "%COMMIT%^{commit}" >nul 2>&1
if errorlevel 1 (
  git -C "%TARGET%" fetch --quiet origin "%COMMIT%" >nul 2>&1
  git -C "%TARGET%" cat-file -e "%COMMIT%^{commit}" >nul 2>&1
)
if errorlevel 1 (
  echo Matching Linux reference commit unavailable for %NAME%; using offline snapshot.
  rmdir /s /q "%TARGET%"
  goto offline_clone
)
git -C "%TARGET%" checkout -B "%BRANCH%" "%COMMIT%"
if errorlevel 1 (
  rmdir /s /q "%TARGET%"
  goto offline_clone
)
exit /b 0

:offline_clone
if exist "%TARGET%" rmdir /s /q "%TARGET%"
echo GitHub clone failed for %NAME%; using offline snapshot bundle.
git clone --branch "%BRANCH%" "%BUNDLES%\%NAME%.bundle" "%TARGET%"
if errorlevel 1 exit /b 1
git -C "%TARGET%" remote set-url origin "%URL%"
exit /b 0
EOF

cat > "$STAGE_DIR/WINDOWS-SETUP-zh-CN.txt" <<'EOF'
vDx：Windows 11 x64 / Neptune DX11 实验

先完成 Win11 OOBE 并登录到桌面。使用你自己设置的本地账户密码登录。

一、准备 Windows 编译工具

1. 下载并安装 Git for Windows：
   https://git-scm.com/download/win
   安装选项保持默认，确保 Git 可从命令提示符运行。
2. 如果尚未安装，打开 Visual Studio 2022 下载页：
   https://visualstudio.microsoft.com/downloads/
   在“Tools for Visual Studio”下选 Build Tools 2022。安装器中勾选
   “Desktop development with C++”工作负载、最新 MSVC x64/x86 build tools、
   “C++ CMake tools for Windows”和 Windows 11 SDK。
3. 打开微软 WDK 下载说明页，安装与你的 Windows SDK 匹配的 Windows 11 WDK：
   https://learn.microsoft.com/windows-hardware/drivers/download-the-wdk
4. 安装 Python 3 x64（安装器勾选 Add Python to PATH）：
   https://www.python.org/downloads/windows/
   Mesa 脚本会用 pip 安装 Meson、Mako、Packaging 和 PyYAML；会自动下载
   Ninja、glslang 和 LLVM 源码并在 VM 里编译。

二、克隆 Windows Git 源码

1. 在文件资源管理器打开“此电脑”里的 DVD 驱动器 VDX_SOURCES。
2. 双击 clone-sources.cmd。它会从 GitHub 克隆对应仓库，并定位到与本机
   Linux 参考仓库一致的提交。若网络克隆失败，再使用光盘离线 bundle。
3. 你在 %USERPROFILE%\Desktop\code\src 中直接编辑和提交 Windows 侧源码。prepare-build.cmd 会
   把最新工作树同步到 %USERPROFILE%\Desktop\code\output\build 的编译副本。

三、编译 UMD 和 KMD

工具安装完后双击 build-win11-driver.cmd。编译可能持续较久。日志保存在
%USERPROFILE%\Desktop\code\output\logs；完整 Win11 x64 驱动包应包含 INF、SYS、CAT、
neptune_umd.dll 和 vulkan_virtio.dll，目录为：
%USERPROFILE%\Desktop\code\output\build\win11-kmd\viogpu\Install\Win11\amd64

四、测试阶段（宿主机切换到 Neptune test VM 后）

1. 双击 enable-test-signing.cmd，在 UAC 窗口点“是”；然后重启 Windows。
2. 登录后双击 install-win11-driver.cmd，在 UAC 窗口点“是”。
3. 打开设备管理器，确认 VirtIO GPU 3D 设备正常启动，再运行 dxdiag 和
   D3D11 程序验证。仅编译成功或进入桌面不代表 Neptune DX11 已经通过。

目录布局和限制见同目录的 README.txt。
EOF

cp "$SCRIPT_DIR/../guest/configure-remote-access.ps1" \
  "$STAGE_DIR/configure-win11-remote-access.ps1"

cat > "$STAGE_DIR/REMOTE-ACCESS-zh-CN.txt" <<'EOF'
远程访问配置（需要管理员 PowerShell）

1. 先在 Win11 中确认 Git、Visual Studio/WDK 等软件安装完成。
2. 以管理员身份打开 PowerShell，切换到此 DVD 驱动器盘符，然后运行：

   powershell.exe -ExecutionPolicy Bypass -File .\configure-win11-remote-access.ps1

脚本会把当前 QEMU 网卡配置为 10.0.2.15/24，启用 OpenSSH Server，创建
code SMB 共享，并放行 TCP 22 和 445。Linux 宿主随后使用 127.0.0.1:2222
和 127.0.0.1:1445 的 QEMU 转发访问它们。

不要把 Windows 密码写入脚本或仓库。Linux 首次挂载 SMB 时会在终端提示密码。
EOF

cat > "$prepare_build_script" <<'EOF'
@echo off
setlocal
set "ROOT=%USERPROFILE%\Desktop\code"
set "SRC=%ROOT%\src"
set "OUT=%ROOT%\output\build"
if not exist "%SRC%\virtio-win-mesa\.git" (
  echo Run clone-sources.cmd from the source CD first.
  pause
  exit /b 2
)
if not exist "%SRC%\build-mesa\.git" exit /b 2
if not exist "%SRC%\kvm-guest-drivers-windows\.git" exit /b 2
if not exist "%OUT%" mkdir "%OUT%"
if not exist "%OUT%\win11-mesa-tools" mkdir "%OUT%\win11-mesa-tools"
if not exist "%OUT%\win11-kmd" mkdir "%OUT%\win11-kmd"
robocopy "%SRC%\build-mesa" "%OUT%\win11-mesa-tools" /E /XD .git /NFL /NDL /NJH /NJS /NP
if errorlevel 8 exit /b 1
robocopy "%SRC%\kvm-guest-drivers-windows" "%OUT%\win11-kmd" /MIR /XD .git .vs Install Install_Debug objfre_win11_amd64 objfre_win10_amd64 objchk_win11_amd64 objchk_win10_amd64 objfre_win11_x86 objfre_win10_x86 objchk_win11_x86 objchk_win10_x86 objfre_win11_arm64 objfre_win10_arm64 objchk_win11_arm64 objchk_win10_arm64 Win11Release Win11Debug Win10Release Win10Debug /NFL /NDL /NJH /NJS /NP
if errorlevel 8 exit /b 1
echo.
echo The Git checkouts under %SRC% are your editable Windows source.
echo Build copies, intermediates, and logs are under %OUT%.
echo Install Visual Studio 2022 C++ workload and Windows 11 WDK first.
pause
exit /b 0
EOF

cat > "$STAGE_DIR/build-win11-driver.cmd" <<'EOF'
@echo off
setlocal
set "ROOT=%USERPROFILE%\Desktop\code"
set "OUT=%ROOT%\output\build"
set "LOG=%ROOT%\output\logs"
set "MESA_PREFIX=%OUT%\win11-mesa-tools\mesa-install-x64"
set "NPT_UMD_VERSION=100.6.101.58000"
set "SRC=%ROOT%\src"
if not exist "%LOG%" mkdir "%LOG%"
if not exist "%OUT%\win11-mesa-tools\build.cmd" (
  echo Run prepare-build.cmd first.
  pause
  exit /b 2
)
if not exist "%SRC%\virtio-win-mesa\.git" (
  echo Run prepare-build.cmd first.
  pause
  exit /b 2
)
set "WDK_READY="
set "VSWHERE=%ProgramFiles(x86)%\Microsoft Visual Studio\Installer\vswhere.exe"
set "VSROOT="
if exist "%VSWHERE%" for /f "usebackq delims=" %%V in (`"%VSWHERE%" -latest -products * -requires Microsoft.VisualStudio.Workload.NativeDesktop -property installationPath`) do set "VSROOT=%%V"
if not defined VSROOT if exist "%ProgramFiles%\Microsoft Visual Studio\2022\BuildTools\Common7\Tools\VsDevCmd.bat" set "VSROOT=%ProgramFiles%\Microsoft Visual Studio\2022\BuildTools"
if not defined VSROOT goto :wdk_error
call "%VSROOT%\Common7\Tools\VsDevCmd.bat" -arch=amd64 -host_arch=amd64 -no_logo
if errorlevel 1 goto :wdk_error
set "WDK_READY=1"
:wdk_error
if not defined WDK_READY (
  echo Windows 11 WDK build environment not found. Install Visual Studio C++ tools and WDK.
  pause
  exit /b 2
)
set "no_proxy=*"
set "NO_PROXY=*"
robocopy "%SRC%\build-mesa" "%OUT%\win11-mesa-tools" /E /XD .git /NFL /NDL /NJH /NJS /NP
if errorlevel 8 exit /b 1
robocopy "%SRC%\kvm-guest-drivers-windows" "%OUT%\win11-kmd" /MIR /XD .git .vs Install Install_Debug objfre_win11_amd64 objfre_win10_amd64 objchk_win11_amd64 objchk_win10_amd64 objfre_win11_x86 objfre_win10_x86 objchk_win11_x86 objchk_win10_x86 objfre_win11_arm64 objfre_win10_arm64 objchk_win11_arm64 objchk_win10_arm64 Win11Release Win11Debug Win10Release Win10Debug /NFL /NDL /NJH /NJS /NP
if errorlevel 8 exit /b 1
pushd "%OUT%\win11-mesa-tools"
call build.cmd "%SRC%\virtio-win-mesa" x64 > "%LOG%\win11-mesa-build.log" 2>&1
if errorlevel 1 (
  echo Mesa UMD build failed. See %LOG%\win11-mesa-build.log
  popd
  pause
  exit /b 1
)
popd
if not exist "%MESA_PREFIX%\bin\neptune_umd.dll" (
  echo Mesa build completed without neptune_umd.dll. See %LOG%\win11-mesa-build.log
  pause
  exit /b 1
)
if not exist "%MESA_PREFIX%\bin\vulkan_virtio.dll" (
  echo Mesa build completed without vulkan_virtio.dll. See %LOG%\win11-mesa-build.log
  pause
  exit /b 1
)
pushd "%OUT%\win11-kmd\viogpu"
msbuild.exe viogpu.sln /m /p:Configuration="Win11 Release" /p:Platform=x64 /p:SpectreMitigation=false > "%LOG%\win11-kmd-build.log" 2>&1
if errorlevel 1 (
  echo VirtIO GPU driver build failed. See %LOG%\win11-kmd-build.log
  popd
  pause
  exit /b 1
)
popd
set "PKG=%OUT%\win11-kmd\viogpu\Install\Win11\amd64"
if not exist "%PKG%\viogpu3d.inf" (
  echo Build finished but the installable Win11 x64 INF package is missing.
  type "%LOG%\win11-kmd-build.log" | more
  pause
  exit /b 1
)
if not exist "%PKG%\neptune_umd.dll" exit /b 1
if not exist "%PKG%\vulkan_virtio.dll" exit /b 1
set "PFX=%SRC%\kvm-guest-drivers-windows\build\VirtIOTestCert.pfx"
for %%F in (viogpu3d.sys viogpu3d.cat viogpudo.sys viogpudo.cat) do (
  if exist "%PKG%\%%F" signtool.exe sign /fd SHA256 /f "%PFX%" "%PKG%\%%F" >> "%LOG%\win11-kmd-build.log" 2>&1 || exit /b 1
)
echo.
echo Mesa UMD and Win11 x64 KMD package built successfully.
echo Logs: %LOG%\win11-mesa-build.log and %LOG%\win11-kmd-build.log
echo Driver package: %PKG%
echo In the test VM, double-click output\build\win11-kmd\viogpu\enable-test-signing.cmd,
echo approve UAC and restart, then double-click install-win11-driver.cmd from this disc.
pause
EOF

cat > "$STAGE_DIR/enable-test-signing.cmd" <<'EOF'
@echo off
setlocal
net session >nul 2>&1
if errorlevel 1 (
  powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
  exit /b
)
set "ROOT=%USERPROFILE%\Desktop\code"
set "CERT=%ROOT%\src\kvm-guest-drivers-windows\build\VirtIOTestCert.cer"
if not exist "%CERT%" (
  echo Run clone-sources.cmd from the source CD first.
  pause
  exit /b 2
)
echo This should be run in the test VM, which uses Secure-Boot-off OVMF.
certutil.exe -addstore -f Root "%CERT%" || exit /b 1
certutil.exe -addstore -f TrustedPublisher "%CERT%" || exit /b 1
bcdedit.exe /set testsigning on || exit /b 1
echo Restart Windows, then install viogpu3d.inf from the amd64 package folder.
pause
EOF

cat > "$STAGE_DIR/install-win11-driver.cmd" <<'EOF'
@echo off
setlocal
net session >nul 2>&1
if errorlevel 1 (
  powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
  exit /b
)
set "INF=%USERPROFILE%\Desktop\code\output\build\win11-kmd\viogpu\Install\Win11\amd64\viogpu3d.inf"
if not exist "%INF%" (
  echo Driver package not found: %INF%
  echo Run build-win11-driver.cmd after installing Visual Studio and WDK.
  pause
  exit /b 2
)
pnputil.exe /add-driver "%INF%" /install
if errorlevel 1 (
  echo Driver installation failed. Check Device Manager and SetupAPI.dev.log.
  pause
  exit /b 1
)
echo Driver package staged. Restart Windows if Device Manager requests it.
pause
EOF

python3 - "$STAGE_DIR" <<'PY'
from pathlib import Path
import sys

root = Path(sys.argv[1])
for path in root.glob("*.cmd"):
    data = path.read_bytes().replace(b"\r\n", b"\n").replace(b"\n", b"\r\n")
    path.write_bytes(data)
PY

xorriso -as mkisofs \
  -quiet -J -joliet-long -r -V VDX_SOURCES \
  -o "$ISO_PATH" "$STAGE_DIR" \
  > "$LOG_DIR/win11-source-iso.log" 2>&1

printf 'Created source media: %s\n' "$ISO_PATH"
du -h "$ISO_PATH"
