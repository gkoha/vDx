# Triton / Neptune：Win11 x64 DX11 本机实验

更新日期：2026-11-11

## 目标和边界

在 Ubuntu x86_64 主机的 QEMU/KVM 中运行 Windows 11 x64。Windows 虚拟机同时承担 UMD/KMD 编译和驱动测试；目标是在 Windows 中由 Triton WDDM 驱动接收 D3D11 请求，再经 VirtIO GPU / Neptune 交给 Linux 宿主 DXVK 和 NVIDIA RTX 4060 独显。

本实验暂不包含 ARM64。参考文章展示的是 macOS 宿主上的 Windows-on-ARM 方案；文章把 Windows 客体运行在 Linux 宿主列为未计划组合。因此这里验证的是一个研究性 x64/Linux 移植组合，虚拟机启动、驱动安装或编译成功都不单独代表 DX11 硬件路径已经打通。

## 当前主机和文件

| 项目 | 状态 |
|---|---|
| 主机 | Ubuntu 24.04，x86_64，Intel i7-12800HX |
| 虚拟化 | VT-x、/dev/kvm 可用 |
| GPU | NVIDIA GeForce RTX 4060 Laptop GPU，renderD129；Intel 核显不参与渲染 |
| 磁盘 | 工作区所在分区剩余约 364 GB |
| Windows ISO | <path-to-win11-ltsc-x64.iso>，已确认文件存在，约 5.29 GB |
| VM 输出 | output/build/win11-x64/ |
| QEMU、DXVK、virglrenderer 构建输出 | output/build/，日志在 output/logs/ |

## 源码组成

| 工作区目录 | 用途 |
|---|---|
| qemu/ | UTM QEMU，提供 Neptune VirtIO GPU 设备 |
| virglrenderer/ | Neptune Linux 宿主 renderer |
| dxvk/ | Linux 宿主 D3D11 / Vulkan 后端 |
| win_src/src/virtio-win-mesa/ | Windows Triton UMD |
| win_src/src/kvm-guest-drivers-windows/ | Windows VirtIO GPU KMD、INF 和构建脚本 |
| win_src/src/build-mesa/ | Windows Mesa 构建辅助工程 |
| win_src/src/neptune-protocol/ | Neptune guest/host 协议定义（Windows 工作副本）；Linux 侧协议仍在 neptune-protocol/ |

Windows Git 工作副本位于 Win11 桌面的 `code\src`，Linux 通过 `win_src/src/` SMB 挂载访问。宿主根目录不再保留 `virtio-win-mesa`、`kvm-guest-drivers-windows` 和 `build-mesa` 的重复 checkout；历史参考副本位于 `output/src/reference-windows/`，源码打包脚本优先读取 SMB 上的当前 Windows 工作副本。

实验选用 Neptune，因此不需要 yttrium-virtio-gpu；它属于另一条 Venus/gfxstream 技术路线。

## 执行步骤

1. **安装 Windows。** 使用系统 QEMU、OVMF UEFI、软件 TPM 2.0、标准 VGA 和 e1000e 网卡。基础磁盘为稀疏 220 GB qcow2，位于 output/build/win11-x64/win11-build.qcow2。启动命令为：

   ~~~bash
   output/scripts/run-win11-build-test-vm.sh install
   ~~~

   安装完成或要进入编译环境时，关闭虚拟机并运行：

   ~~~bash
   output/scripts/run-win11-build-test-vm.sh build
   ~~~

2. **准备 Windows 编译工具。** 在编译 VM 中安装 Visual Studio 2022 的 Desktop development with C++ 工作负载、匹配的 Windows SDK/WDK，以及 Python、CMake、Git、Ninja、Meson 和 glslang。编译 VM 只负责源码修改和编译；测试 VM 只负责驱动部署、运行和测试。

   Win11 安装完成后，QEMU 光驱挂载当前生成的 `output/build/win11-x64/win11-driver-sources-v13.iso`。在 Windows 中打开卷标 `VDX_SOURCES`，运行 `clone-sources.cmd`。它会从 GitHub 克隆四个仓库，并固定到 Windows SMB 工作副本记录的提交；网络克隆失败时回退到光盘 bundle。`%USERPROFILE%\Desktop\code\src` 下的 Windows Git 工作副本是实际修改、提交和编译的位置。宿主通过 `ssh win11-vdx` 执行 Windows 命令，通过 `win_src/src/` 读取和编辑源码。每次编译会把 Windows 源码同步到 `%USERPROFILE%\Desktop\code\output\build`，日志在 `%USERPROFILE%\Desktop\code\output\logs`。宿主 QEMU、virglrenderer、DXVK 与 Neptune 协议实现继续在 Linux 工作区中维护。

   SSH 与 SMB 已配置并验证：两台 Win11 客体地址均为 `10.0.2.15/24`，测试 VM SSH 别名为 `win11-vdx`，编译 VM SSH 别名为 `win11-vdx-compile`。Linux 仅通过 systemd automount 挂载编译 VM 的 SMB 共享到 `win_src`；测试 VM 不挂载源码。管理员配置脚本在当前 v13 光盘 `configure-win11-remote-access.ps1` 中。

3. **编译 Mesa UMD。** 按 win_src/src/kvm-guest-drivers-windows/viogpu/viogpu3d/BUILDING.md 中的 x64 命令，用 Windows 工作副本中的 virtio-win-mesa / build-mesa 源码构建 neptune_umd.dll、vulkan_virtio.dll 和 ICD 文件。

4. **编译 KMD。** 设置 MESA_PREFIX 指向 UMD 安装前缀，在 Visual Studio x64 开发者命令行中构建 viogpu.sln 的 Win11 x64 配置，确保生成的驱动包包含 UMD、KMD 和 INF。


5. **准备隔离测试盘。** 安装驱动前创建基础系统盘的 qcow2 overlay：

   ~~~bash
   output/scripts/create-win11-driver-test-overlay.sh
   ~~~

   启动、编译、部署或测试流程均不会因“当天首次执行”而自动备份虚拟机，也不会自动删除旧备份。只有用户明确要求时才执行备份或清理。此处创建的是供驱动试验写入的 qcow2 隔离层，不是虚拟机备份。

   通过自建 QEMU 的 Neptune 设备启动：

   ~~~bash
   output/scripts/run-win11-build-test-vm.sh test
   ~~~

   测试模式默认通过 VNC 显示，连接地址为 `127.0.0.1:5901`；本地 GTK 显示可用 `WIN11_TEST_DISPLAY=gtk` 覆盖。QEMU EGL 和 DXVK Vulkan 都固定使用 `/dev/dri/renderD129` 与 NVIDIA ICD。编译 VM 默认给 Windows 分配 16 GiB 内存（可用 `WIN11_VM_MEMORY=20G` 等环境变量调整）。Neptune 试验盘启动时默认使用关闭 Secure Boot 的 OVMF 固件。双击光盘上的 `enable-test-signing.cmd`，在 UAC 窗口点“是”，然后重启 Windows；重启后双击 `install-win11-driver.cmd` 并同意 UAC。也可运行 `msinfo32` 确认“安全启动状态”为“关闭”。

6. **验证端到端 D3D11。** 检查设备管理器、dxdiag 和一个 D3D11 测试程序；同步查看 output/logs/win11-test-qemu.log 与 renderer 日志，确认客体使用 VirtIO GPU，而不是 Microsoft Basic Render Driver 或 WARP。

## 通过标准

- Windows 设备管理器中的 VirtIO GPU 3D 设备正常工作。
- D3D11 程序使用 VirtIO GPU 对应的 UMD，并创建硬件 D3D11 设备。
- 宿主 renderer 成功初始化 Neptune，并通过 NVIDIA Vulkan 驱动完成持续出图。
- 只进入 Windows 桌面、只编译出驱动、或 D3D11 回退到软件渲染，都不算实验通过。

## 需要实测的风险

- Windows-on-Linux 不属于参考文章中承诺的已支持配置。
- virglrenderer、DXVK 和 UTM QEMU 的 Neptune 接口必须在本地构建和运行时共同验证。
- Windows 编译工具和 SDK 版本必须满足本地驱动构建脚本要求；VM 网络采用 QEMU user-mode networking。
