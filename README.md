# vDx

vDx 是在 Linux KVM/QEMU 宿主上为 Windows 11 x64 客体提供硬件加速 Direct3D 11 与 Direct3D 12 的 VirtIO-GPU 虚拟化方案。客体侧运行基于 VirtIO-GPU Neptune 协议的 WDDM 驱动（`viogpu3d.sys` + `neptune_umd.dll`），宿主侧由 QEMU `virtio-ramfb-gl` 与 `virglrenderer` 将 Direct3D 命令转发至 `dxvk`（D3D11/DXGI）和 `vkd3d-proton`（D3D12），在宿主机 Vulkan GPU（已验证 NVIDIA RTX 4060 Laptop GPU）上执行渲染并将共享 DMA-BUF 画面呈现回客体桌面。

本仓库通过 Git submodule 将全部 6 个宿主/客体源码组件锁定到当前验证通过的精确提交（均托管在 `gkoha/*` 的 `vdx-dx12` 分支，并保留 `vdx-upstream-base` 基线标签），方便直接克隆复现或对照上游基线审计改动。

## 仓库目录结构

```text
vDx/
├── Makefile                         # 常用构建、启动、部署与检查入口
├── host/                            # Linux 宿主侧第三方 submodule
│   ├── qemu/                        # -> gkoha/qemu (vdx-dx12)
│   ├── virglrenderer/               # -> gkoha/virglrenderer (vdx-dx12)
│   ├── dxvk/                        # -> gkoha/dxvk (vdx-dx12)
│   └── vkd3d-proton/                # -> gkoha/vkd3d-proton (vdx-dx12)
├── guest/                           # Windows 客体侧第三方 submodule
│   ├── virtio-win-mesa/             # -> gkoha/virtio-win-mesa (vdx-dx12)
│   └── kvm-guest-drivers-windows/   # -> gkoha/kvm-guest-drivers-windows (vdx-dx12)
├── scripts/                         # 宿主与客体构建、VM 启动、部署脚本
│   ├── env.sh
│   ├── host/
│   └── guest/
├── tests/                           # D3D11/D3D12 测试套件源码与 EGL/Vulkan 探针
│   ├── d3d11/
│   ├── d3d12/
│   └── probes/
└── docs/                            # 架构路线图、上手指南、验证报告与实测截图
    ├── architecture/
    ├── guides/
    ├── reports/
    └── images/
```

## 架构概览

```mermaid
flowchart LR
  App["Windows 11 客体应用 (D3D11 / D3D12 / D3D11On12)"] --> Runtime["Windows D3D11 / D3D12 Runtime"]
  Runtime --> UMD["neptune_umd.dll (Triton UMD)"]
  UMD --> KMD["viogpu3d.sys (WDDM KMD)"]
  KMD -->|"VirtIO-GPU Neptune Ring + Blob"| QEMU["QEMU virtio-ramfb-gl"]
  QEMU --> Virgl["virglrenderer (Neptune + render_server)"]
  Virgl --> DXVK["libdxvk_d3d11.so / libdxvk_dxgi.so"]
  Virgl --> VKD3D["libvkd3d-proton-d3d12.so"]
  DXVK --> Vulkan["Host Vulkan GPU (NVIDIA / DRM Modifier DMA-BUF)"]
  VKD3D --> Vulkan
  Vulkan -->|"EGL/GL Scanout"| Display["VNC (127.0.0.1:5901) / GTK"]
```

## 组件与改动清单

所有第三方仓库均基于上游特定提交创建 Fork，并在 `vdx-dx12` 分支直接维护 vDx 改动：

| 路径 | Fork 仓库（默认分支 `vdx-dx12`） | 上游基线 (`vdx-upstream-base`) | vDx 改动说明 |
|---|---|---|---|
| `host/qemu/` | [gkoha/qemu](https://github.com/gkoha/qemu) | `utmapp/qemu` @ `2934963d1778` | [`bae6782`](https://github.com/gkoha/qemu/commit/bae6782)：virtio-gpu blob scanout 携带导出 DRM modifier |
| `host/virglrenderer/` | [gkoha/virglrenderer](https://github.com/gkoha/virglrenderer) | `utmapp/virglrenderer` @ `b6c4d36e1240` | [`edd1c93`](https://github.com/gkoha/virglrenderer/commit/edd1c93) + [`d67b31c`](https://github.com/gkoha/virglrenderer/commit/d67b31c)：透传导出 modifier、Linux 默认开启 `CAP_DXIL`、补充 HDR 共享格式 |
| `host/dxvk/` | [gkoha/dxvk](https://github.com/gkoha/dxvk) | `osy/dxvk` @ `389d26b360b0` | [`5d8223b`](https://github.com/gkoha/dxvk/commit/5d8223b)：linear DMA-BUF 导出失败时回退至驱动 modifier |
| `host/vkd3d-proton/` | [gkoha/vkd3d-proton](https://github.com/gkoha/vkd3d-proton) | `osy/vkd3d-proton` @ `a8b7cd423d85` | [`3d0820d1`](https://github.com/gkoha/vkd3d-proton/commit/3d0820d1)：NVIDIA DMA-BUF modifier 回退、fd 生命周期保护、`munmap` 顺序修复 |
| `guest/virtio-win-mesa/` | [gkoha/virtio-win-mesa](https://github.com/gkoha/virtio-win-mesa) | `osy/virtio-win-mesa` @ `fc5f1fc8a389` | [`5091442c7de`](https://github.com/gkoha/virtio-win-mesa/commit/5091442c7de)：限制急切 RT 显示伴随纹理为可呈现非 typeless 格式并剥离冗余 UAV 标志 |
| `guest/kvm-guest-drivers-windows/` | [gkoha/kvm-guest-drivers-windows](https://github.com/gkoha/kvm-guest-drivers-windows) | `osy/kvm-guest-drivers-windows` @ `ed821008215d` | [`195f31ea`](https://github.com/gkoha/kvm-guest-drivers-windows/commit/195f31ea)：WDK 22621 兼容 Win11 24H2 `DXGKQAITYPE_64BITONLYCAPS` |
| Meson wrap 依赖 | [gkoha/directx-native](https://github.com/gkoha/directx-native) | `osy/directx-native` @ `942bd55d` / `7258be1c` | 无源码修改；`virglrenderer`/`dxvk`/`vkd3d-proton` 的 `.wrap` 已指向该 Fork |

## 编译与测试环境

当前已验证的完整开发与测试拓扑采用「1 台 Linux 宿主机 + 2 台职责隔离的 Windows 11 虚拟机」：Linux 宿主负责宿主栈编译与 KVM/vGPU 运行，独立编译 VM（`win11-vdx-compile`）仅负责通过 SSH 同步源码并编译签名 Windows 驱动，独立测试 VM（`win11-vdx`）仅负责加载 Neptune vGPU、部署签名驱动与运行图形测试。

### 1. Linux 宿主机（宿主栈编译与运行环境）

| 项目 | 实测配置 |
|---|---|
| 操作系统与内核 | Ubuntu 24.04.4 LTS (`x86_64`)，Linux Kernel `7.0.0-43-generic` |
| CPU 与内存 | Intel Core i7-12800HX（24 线程），62 GiB RAM |
| GPU 与驱动 | NVIDIA GeForce RTX 4060 Laptop GPU（8188 MiB，驱动 `595.99.02`）+ Intel UHD Graphics 770 核显 |
| Render Node / Vulkan ICD | `/dev/dri/by-path/pci-0000:01:00.0-render`、`/usr/share/vulkan/icd.d/nvidia_icd.json` |
| 宿主构建工具链 | GCC `13.3.0`、Meson `1.3.2`、Ninja `1.11.1`、Python `3.12.3`（配合 `vgpu/build/host/sysroot` 隔离依赖） |
| 虚拟化栈 | 自编 QEMU `10.0.12`（测试 VM）、系统 QEMU `8.2.2` + libvirt `10.0.0`（编译 VM）、`swtpm 0.7.3`、OVMF |

### 2. Windows 11 编译虚拟机与测试虚拟机

| 项目 | 编译虚拟机（`win11-vdx-compile`） | 测试虚拟机（`win11-vdx`） |
|---|---|---|
| 职责 | 接收 `scripts/guest/sync-guest-src.sh` 同步的源码，执行 UMD/KMD 编译与测试签名 | 加载 Neptune vGPU，通过 `scripts/guest/deploy-test.sh` 部署驱动并运行图形验证 |
| 操作系统 | Windows 11 Enterprise LTSC 2024 x64（Build `26100`） | Windows 11 Enterprise LTSC 2024 x64（Build `26100`） |
| 虚拟硬件配置 | Q35 + KVM，OVMF（Secure Boot 开启），TPM 2.0，libvirt 管理；12 vCPU（客体可见 4 逻辑核心）/ 24 GiB RAM / 219 GiB 磁盘 | Q35 + KVM，OVMF（Secure Boot 关闭，`testsigning = Yes`），TPM 2.0；12 vCPU（12 cores）/ 16 GiB RAM / 219 GiB overlay 磁盘 |
| 显示设备 | 标准 VGA + VNC（`127.0.0.1:5900`） | `virtio-ramfb-gl,hostmem=8G,blob=on,neptune=on` + `egl-headless` + VNC（`127.0.0.1:5901`） |
| 管理连接 | SSH `127.0.0.1:3222 -> 10.0.2.15:22` | SSH `127.0.0.1:2222 -> 10.0.2.15:22` |
| 工具链 / 客体驱动 | Visual Studio Community 2022（`17.9.34616.47` / MSBuild `17.9.5`）、Windows Kits 10 WDK/SDK `10.0.22621.0`、Meson `1.12.1`、Ninja `1.11.0`、Python `3.13.17`、Git `2.56.0` | `Red Hat VirtIO GPU 3D controller`（`viogpu3d.sys` + `neptune_umd.dll`，驱动版本 `100.6.101.58000`，默认分辨率 `1920 × 1440`） |

## 已验证能力与实测结果

在 Linux x86_64（NVIDIA GeForce RTX 4060 Laptop GPU 8 GiB）+ Windows 11 Enterprise LTSC 2024 x64（26100）上实测通过：

- **D3D12 能力级别**：DDI R8 (`0x000c005000020000`)、Feature Level `12_1`、Shader Model `6.6`（DXBC + DXIL）、Wave Ops（lane 32）、64-bit GroupShared/Typed Atomics、Mesh Shader Tier `10`、`D3D11On12`。
- **压力与稳定性**：9 GiB staging 窗口上传回收、COPY/COMPUTE/DIRECT 跨队列保序、64 个冷启动 PSO 编译（103 ms）、20 次连续 Resize、3 次 `TerminateProcess` 强杀恢复，全程 `dwm.exe` 未重启且 0 崩溃。
- **Microsoft 官方 Tier 1 示例（原版 DXIL SM 6.0）**：`D3D12HelloTriangle`、`D3D12HelloTexture`、`D3D12DynamicIndexing`、`D3D12Multithreading`、`D3D12nBodyGravity` 均通过 5/5 轮启动-渲染-退出验证。
- **真实 D3D12 应用（Phase 5）**：
  - **Godot Engine 4.4.1 Forward+ PBR**（`--rendering-driver d3d12`）：3/3 周期通过，另完成 15 分钟（910 秒、3120+ 帧）连续烤机，宿主显存稳定在 `922 MiB`，退出后回收至 `792 MiB`，`CrashEvents=0`。
  - **DuckStation 0.1-12870**（`Renderer = D3D12`）：3/3 周期通过。
  - **PCSX2 v2.8.2**（`Renderer = 15`，内置 Agility SDK）：3/3 周期通过。
  - **3DMark Demo CLI**（`adapter_info.exe` / `dxinfo.exe`）：正确识别 `Red Hat VirtIO GPU 3D controller`、SM `6.6` 与 `localVideoMemoryBudget`。

### 实测截图

| Godot 4.4.1 Forward+ PBR (D3D12) | DuckStation (D3D12) |
|---|---|
| ![Godot 4.4 PBR D3D12](docs/images/phase5-godot44-pbr-d3d12.png) | ![DuckStation D3D12](docs/images/phase5-duckstation-d3d12.png) |

| PCSX2 v2.8.2 (D3D12) | D3D12Multithreading (SquidRoom) | D3D12nBodyGravity (10,000 粒子) |
|---|---|---|
| ![PCSX2 D3D12](docs/images/phase5-pcsx2-d3d12.png) | ![SquidRoom](docs/images/phase3-multithreading.png) | ![N-Body Gravity](docs/images/phase3-nbodygravity.png) |

完整数据与各阶段验证报告见 `docs/reports/`：
- [D3D11 验证报告](docs/reports/d3d11-validation-20261113-104931.md)
- [Phase 0 基线报告](docs/reports/dx12-phase0-baseline.md)
- [Phase 2 端到端烟雾与呈现报告](docs/reports/dx12-phase2-validation.md)
- [Phase 3 压测与 Tier 1 示例报告](docs/reports/dx12-phase3-validation.md)
- [Phase 4 DXIL SM 6.x 与 D3D11On12 报告](docs/reports/dx12-phase4-validation.md)
- [Phase 5 真实应用与 15 分钟烤机报告](docs/reports/dx12-phase5-validation.md)

## 快速上手

### 1. 宿主机前置要求

- Linux x86_64，开启 KVM（`/dev/kvm` 可读写）
- 支持 Vulkan 1.3 与 DMA-BUF 导出的 GPU（NVIDIA 驱动已验证；Hybrid GPU 需确认 render node 路径，默认 `/dev/dri/by-path/pci-0000:01:00.0-render`）
- 宿主机 `/dev/udmabuf` 可由当前用户访问（运行 [scripts/host/fix-udmabuf-permissions.sh](scripts/host/fix-udmabuf-permissions.sh) 配置权限与 udev 规则）
- 常用构建工具：`git`、`meson`、`ninja`、`cmake`、`pkg-config`、`gcc`/`g++`、`python3`、`swtpm`、`ovmf`、`mingw-w64`

### 2. 克隆仓库与全部子模块

```bash
git clone --recursive https://github.com/gkoha/vDx.git
cd vDx
```

如果已克隆但未拉取子模块：

```bash
make submodules
```

### 3. 编译 Linux 宿主栈（DXVK + vkd3d-proton + virglrenderer + QEMU）

所有编译产物统一输出在 `vgpu/build/host/`，运行日志默认写入 `output/logs/`（均已 gitignore）：

```bash
make build-host
# 等价于：scripts/host/build-host.sh
```

脚本会依次构建并安装至 `vgpu/build/host/prefix/`：
1. `host/dxvk`（`libdxvk_d3d11.so`、`libdxvk_dxgi.so`）
2. `host/vkd3d-proton`（`libvkd3d-proton-d3d12.so`）
3. `host/virglrenderer`（含 Neptune 后端与 `virgl_render_server`）
4. `host/qemu`（`qemu-system-x86_64`，支持 `virtio-ramfb-gl,neptune=on`）

> 若本机需要构建隔离 sysroot，请先查看 [scripts/host/bootstrap-deps.py](scripts/host/bootstrap-deps.py) 与 [scripts/env.sh](scripts/env.sh)。

### 4. 编译 Windows 11 客体驱动

客体驱动源码位于 `guest/virtio-win-mesa/`（UMD：`neptune_umd.dll`）与 `guest/kvm-guest-drivers-windows/`（KMD：`viogpu3d.sys`、`viogpudo.sys`），需在装有 Visual Studio 2022 + WDK + Meson/Python 的 Windows 11 环境（推荐使用独立编译 VM `win11-vdx-compile`）中编译并测试签名：

- 编译 VM 搭建与 SMB/SSH 配置见 [docs/guides/win11-compile-vm.md](docs/guides/win11-compile-vm.md)
- 远程触发编译、签名并同步驱动包到 `vgpu/build/guest/driver-win11-x64/`（可通过 `WIN11_GUEST_USER` / `WIN11_REMOTE_ROOT` 覆盖客体路径）：

```bash
make build-guest
# 等价于：scripts/guest/build-guest.sh
```

### 5. 安装、部署与启动测试 VM

1. 首次创建 Windows 11 测试盘（通过 `WIN11_ISO` 指定 Win11 x64 ISO）：

```bash
WIN11_ISO=/path/to/win11-x64.iso scripts/host/run-win11-vm.sh install
```

2. 创建独立测试 overlay 盘：

```bash
scripts/host/create-test-overlay.sh
```

3. 启动带 Neptune vGPU 的测试 VM（默认使用 `egl-headless` + VNC `127.0.0.1:5901`，SSH 转发 `127.0.0.1:2222`）：

```bash
make run-test-vm
# 可选覆盖参数：
WIN11_RENDER_NODE=/dev/dri/renderD128 \
WIN11_VK_ICD=/usr/share/vulkan/icd.d/nvidia_icd.json \
WIN11_VM_MEMORY=16G \
scripts/host/run-win11-vm.sh test
```

4. 部署测试签名驱动并核验设备与 DWM 状态（客体需关闭 Secure Boot 并开启 Test Signing）：

```bash
make deploy-guest
# 等价于：scripts/guest/deploy-test.sh
```

5. 使用 VNC 客户端连接 `127.0.0.1:5901`（例如 `remote-viewer vnc://127.0.0.1:5901` 或 `tigervnc 127.0.0.1:5901`）登录交互桌面后，可运行 `tests/` 中的验证脚本：

```bash
make test-d3d12-smoke
make test-d3d12-present
```

## 已知限制

1. **D3D9On12 回读为零**：`Direct3DCreate9On12Ex` 初始化与呈现无崩溃，但 `GetRenderTargetData` 回读像素为 `0x00000000`（`D3D11On12` 已通过验证）。
2. **可选 `PipelineLibrary` DDI Stub**：DuckStation 与 PCSX2 查询 `ID3D12PipelineLibrary` 时会触发 Triton 降级 stub 并自动回退至标准 PSO 创建，不影响运行。
3. **NVIDIA Host-Import Shmem 回退**：NVIDIA Vulkan 驱动不支持在 host-visible 内存类型上导入 `VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT`，`create_heap_from_shmem` 自动回退至 CPU 共享内存同步路径。
4. **Wicked Engine**：上游 `vkd3d-proton` 上报 `D3D12_PROGRAMMABLE_SAMPLE_POSITIONS_TIER_NOT_SUPPORTED`，要求在 `BeginRenderPass` MSAA resolve 中使用非空 `SrcRect` 的应用（如 Wicked Engine v0.72.156）会被 Windows `d3d12core.dll` 拒绝。
5. **混合显卡 GTK EGL 显示**：在 NVIDIA Prime 混合显卡上使用 `WIN11_TEST_DISPLAY=gtk` 可能触发 QEMU `eglMakeCurrent failed: EGL_BAD_ACCESS`，默认 `egl-headless` + VNC 模式不受影响。

## 文档索引

- [DX12 长期路线图与架构设计](docs/architecture/dx12-long-term-plan.md)
- [Win11 x64 实验记录](docs/guides/triton-win11-x64-experiment.md)
- [编译提交与部署说明](docs/guides/triton-win11-build-commits-and-deployment.md)
- [编译 VM 配置指南](docs/guides/win11-compile-vm.md)
- [历史问题与排查记录](docs/guides/triton-win11-current-issues.md)

## 上游致谢

vDx 的 VirtIO-GPU Neptune/Triton 协议栈与 D3D 后端建立在以下开源项目之上，向各上游社区与维护者致谢：

- [UTM (`utmapp/qemu`, `utmapp/virglrenderer`)](https://github.com/utmapp) 与 [@osy](https://github.com/osy)（Neptune / Triton / `directx-native` / `virtio-win-mesa` / `kvm-guest-drivers-windows` / `dxvk` / `vkd3d-proton` Neptune 分支）
- [QEMU](https://www.qemu.org/)、[virglrenderer](https://gitlab.freedesktop.org/virgl/virglrenderer)、[DXVK](https://github.com/doitsujin/dxvk)、[vkd3d-proton](https://github.com/HansKristian-Work/vkd3d-proton)、[Mesa](https://mesa3d.org/)、[virtio-win](https://github.com/virtio-win/kvm-guest-drivers-windows)
