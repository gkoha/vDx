# Triton / Neptune Win11 x64 构建与部署记录

更新日期：2026-11-12

本文记录当前 vDx 工作区中 Linux 宿主组件、Windows 客体 UMD/KMD 的源码提交、构建命令、构建结果和二进制部署位置。源码 checkout 的 commit 与已安装二进制的来源分开记录；本文不代表 DX11 端到端测试已通过。

## 源码版本

以下为工作区当前 checkout。QEMU、virglrenderer 和 Neptune protocol 的远端跟踪分支已在 2026-11-11 查询；本地 checkout 没有快进到这些较新的远端提交。

| 系统 | 项目 | 分支 / 实际使用版本 | 当前源码 commit | 构建用途 |
|---|---|---|---|---|
| Linux | `qemu` | `utm-edition` | `2934963d1778e4d74ac2f667820cf81c914ff0f5` | Neptune VirtIO GPU 设备及 VM |
| Linux | `virglrenderer` | `macos-next` | `b6c4d36e12409fa92eeef4d40322c75292f10bb9` | Linux Neptune renderer |
| Linux | `dxvk` | `master` | `389d26b360b0080f4ffe816779960745434aef6a` | 宿主 D3D11 / DXGI 到 Vulkan |
| Linux | `directx-native` | DXVK Meson wrap 固定提交 | `7258be1c56cdbf1e55c56b1bc4a866169c8ca0da` | DXVK 使用的共享资源 ABI；由 DXVK 子项目自动构建 |
| Linux / Windows | `neptune-protocol` | `main` | `3b33e0190d10d4306c3a8beec4916b658e26603d` | guest/host 通讯协议和生成代码 |
| Windows | `virtio-win-mesa` | `neptune` | `fc5f1fc8a389e125e7d5f979f7b88a2708d161ee` | Triton UMD、`neptune_umd.dll` |
| Windows | `kvm-guest-drivers-windows` | `neptune` | `ed821008215ded87d2d03495240d5aad6d8e42ba` | VirtIO GPU KMD、INF、驱动包 |
| Windows | `build-mesa` | `main` | `6646d00857d81c9db6f0e23c65074e6255ad86be` | Windows Mesa/UMD 构建脚本 |
| Linux 独立 checkout | `directx-native` | `main` | `942bd55dc51c06ec6b905bbf64ebab8e913aed43` | 当前 Linux 构建脚本未直接编译此 checkout |

DXVK 在 `subprojects/directx-native.wrap` 中固定使用 `7258be1`。因此根目录 `directx-native/main` 的 `942bd55` 比这个 pin 更新，并不表示 DXVK 误用了错误分支；当前构建实际使用的是 wrap 固定的提交。DXVK 自身的 DirectX headers 子模块仍固定在 `9df86f2341616ef1888ae59919feaa6d4fad693d`。

需要注意，远端跟踪分支比当前构建源码新：QEMU `origin/utm-edition` 为 `8ab298bc52158e52bbaf91b7f91b75d46d7384c9`（本地落后 25 个提交），virglrenderer `origin/macos-next` 为 `dd0652b13e589c4c124ea79123a3adcd85173f4f`（落后 2 个提交），Neptune protocol `origin/main` 为 `b0152e59f068f04138520fe471a96263c8888860`（落后 2 个提交）。当前安装的 Linux 二进制仍来自表格中的本地源码 commit。

## 本地未提交补丁（2026-11-12）

当前安装在 `output/build/prefix` 的宿主二进制于 2026-11-12 08:40 重新构建，在上表提交的基础上带有三个未提交的本地补丁，用于让 NVIDIA 上的共享纹理和 scanout 使用非线性 DRM modifier：

- `output/patches/0001-dxvk-dmabuf-linear-export-fallback-to-driver-modifiers.patch`
- `output/patches/0002-virglrenderer-neptune-publish-export-modifier.patch`
- `output/patches/0003-qemu-virtio-gpu-import-blob-scanout-with-modifier.patch`

补丁以工作区修改的形式留在 `dxvk/`、`virglrenderer/`、`qemu/` 中。原因和验证结果见[当前问题记录](triton-win11-current-issues.md)。

## Linux 宿主构建

构建脚本：[`output/scripts/build-linux-host.sh`](../../scripts/host/build-host.sh)

从工作区根目录执行：

```bash
output/scripts/build-linux-host.sh
```

脚本在 Linux x86_64 上依次构建并安装：

1. DXVK：Meson Release，启用 headless WSI，禁用 SDL2/SDL3/GLFW；Meson 从 DXVK wrap 构建匹配的 `directx-native`。
2. virglrenderer：Meson Release，`-Dplatforms=egl -Dvenus=true -Dneptune=true -Drender-server-worker=process`。
3. QEMU：仅 `x86_64-softmmu`，启用 KVM、GTK、OpenGL、virglrenderer 和 slirp。

构建目录和安装前缀：

| 内容 | 路径 |
|---|---|
| Meson / Ninja 构建目录 | `output/build/{dxvk,virglrenderer,qemu}` |
| 安装前缀 | `output/build/prefix/` |
| DXVK D3D11 / DXGI | `output/build/prefix/lib/x86_64-linux-gnu/libdxvk_{d3d11,dxgi}.so*` |
| virglrenderer | `output/build/prefix/lib/x86_64-linux-gnu/libvirglrenderer.so*` |
| Neptune render server | `output/build/prefix/libexec/virgl_render_server` |
| 自建 QEMU | `output/build/prefix/bin/qemu-system-x86_64` |
| 构建日志 | `output/logs/build-linux-host.log` |

日志显示 2026-11-10 15:01 构建并安装完成。QEMU、DXVK 和 virglrenderer 当前安装文件均位于上述前缀；该安装对应当时的本地源码提交，不包含后来查询到的远端新提交。

## Windows UMD / KMD 构建

Windows 活跃源码工作副本位于 `win_src/src/`（Win11 中为 `%USERPROFILE%\Desktop\code\src`）。Mesa 的 UMD 必须先构建，再通过 `MESA_PREFIX` 提供给 KMD 项目打包。

源码说明：[`kvm-guest-drivers-windows/viogpu/viogpu3d/BUILDING.md`](https://github.com/gkoha/kvm-guest-drivers-windows/blob/vdx-dx12/viogpu/viogpu3d/BUILDING.md)

当前工作流：

1. 在 Windows 中运行来源 ISO 上的 `clone-sources.cmd`，建立 `code\src` 下的 Git 工作副本。
2. 运行 `prepare-build.cmd`，把 Mesa 构建脚本和 KMD 源码复制到 `code\output\build`。源代码仍以 `code\src` 中的工作副本为准。
3. 运行 `build-win11-driver.cmd`。它用 Visual Studio x64 开发环境调用 `build-mesa\build.cmd <Mesa源码副本> x64`，并设置 `NPT_UMD_VERSION=100.6.101.58000`。
4. `build-mesa\build.cmd` 使用 Meson/Ninja，在 Windows x64 上启用 Neptune UMD 与 VirtIO Vulkan ICD，最终 `ninja install`。
5. 设置 `MESA_PREFIX` 后运行 `build\build.bat viogpu.sln Win11 x64`，用 MSBuild/WDK 构建 KMD，并把 UMD、Vulkan DLL、ICD JSON、SYS、INF、CAT 放入 Win11 x64 驱动包。

脚本指定的 UMD prefix：

```text
%USERPROFILE%\Desktop\code\output\build\win11-mesa-tools\mesa-install-x64
```

UMD 文件包括 `bin\neptune_umd.dll`、`bin\vulkan_virtio.dll` 和 ICD JSON。Mesa 构建日志 `win_src/output/logs/win11-mesa-build.log` 于 2026-11-10 16:24 结束于 `Done!`，对应的 DLL 已生成。

KMD 构建成功记录为 `win_src/output/logs/win11-kmd-build-22621.log`，使用 Windows 11 WDK `10.0.22621.0`、Visual Studio 2022 MSBuild 17.9.5，目标为 `Win11 Release|x64`。日志于 2026-11-10 17:09 结束，MSBuild 报告 0 errors、0 warnings。构建包实际路径为：

```text
%USERPROFILE%\Desktop\code\output\build\win11-kmd\viogpu\Install\Win11\amd64\
```

该目录目前包含 `viogpu3d.sys`、`viogpu3d.inf`、`viogpu3d.cat`、`neptune_umd.dll`、`vulkan_virtio.dll` 和 `virtio_icd.json`。常规 `win11-kmd-build.log` 记录了一次失败构建，错误是未定义 DXGK 64-bit capability 标识符；之后使用 WDK 10.0.22621 完成了 x64 KMD 构建。

## 驱动部署与运行

部署分为宿主图形组件和 Windows 客体驱动两部分：

- 宿主组件安装在 `output/build/prefix`。Neptune 测试模式用该前缀中的 QEMU，加载同一前缀的 virglrenderer 和 DXVK；`NPT_D3D11_LIBRARY_PATH`、`NPT_DXGI_LIBRARY_PATH` 指向 `libdxvk_d3d11.so` 和 `libdxvk_dxgi.so`。
- Windows 驱动先以测试证书启用 test signing，再安装完整 KMD 驱动包。`enable-test-signing.cmd` 将证书加入 Root 和 TrustedPublisher，并运行 `bcdedit /set testsigning on`；重启 Windows 后通过管理员权限的 `pnputil /add-driver <viogpu3d.inf> /install` 安装驱动。
- `viogpu3d.inf` 将 `viogpu3d.sys` 和 UMD / ICD 文件作为同一驱动包安装到 DriverStore，系统通过该包提供的 `neptune_umd.dll` 创建 D3D11 设备，通过 `vulkan_virtio.dll` 提供 VirtIO Vulkan ICD。
- Neptune 测试 VM 使用隔离 overlay `output/build/win11-x64/win11-driver-test.qcow2`；基础系统盘为 `win11-build.qcow2`。QEMU 设备为 `virtio-ramfb-gl,hostmem=8G,blob=on,neptune=on`，使用 NVIDIA `/dev/dri/renderD129` 和 `/usr/share/vulkan/icd.d/nvidia_icd.json`，通过 VNC `127.0.0.1:5901` 显示；SSH/SMB 转发端口为 `2222` / `1445`。

**目录核对提示：** 成功的 KMD 构建日志将包输出到 `win11-kmd\viogpu\Install\Win11\amd64`；当前来源 ISO 的 `build-win11-driver.cmd` 和 `install-win11-driver.cmd` 查找的是 `win11-kmd\viogpu\viogpu3d\Install\Win11\amd64`。这两个路径不一致，可能导致包装脚本在构建完成后误报包缺失，或安装脚本找不到 INF。运行辅助脚本前应以实际生成目录为准；本文未修改这些脚本。

## 验收边界

2026-11-12 起，带上述补丁的宿主栈在 NVIDIA 上能让 DWM 稳定运行并显示锁屏画面。此前 smoke 日志中 VirtIO GPU 的 `D3D11CreateDevice` 返回 `0x80004005`，是因为程序通过 SSH 运行在没有显示设备的会话 0，不代表驱动失败；在交互式桌面会话中的 smoke 测试尚未执行，普通应用的 D3D11 路径仍未验收。详见[当前问题记录](triton-win11-current-issues.md)。
