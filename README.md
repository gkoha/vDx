# vDx

vDx 是在 Linux KVM/QEMU 宿主上为 Windows 11 x64 客体提供硬件加速 Direct3D 11 与 Direct3D 12 的 VirtIO-GPU 虚拟化方案。客体侧运行基于 VirtIO-GPU Neptune 协议的 WDDM 驱动（`viogpu3d.sys` + `neptune_umd.dll`），宿主侧由 QEMU `virtio-ramfb-gl` 与 `virglrenderer` 将 Direct3D 命令转发至 `dxvk`（D3D11/DXGI）和 `vkd3d-proton`（D3D12），在宿主机 Vulkan GPU（已验证 NVIDIA RTX 4060 Laptop GPU）上执行渲染并将共享 DMA-BUF 画面呈现回客体桌面。

本仓库通过 Git submodule 将全部 6 个宿主/客体源码组件锁定到当前验证通过的精确提交（均托管在 `gkoha/*` 的 `vdx-dx12` 分支，并保留 `vdx-upstream-base` 基线标签），并在 `output/patches/` 保存独立补丁文件，方便直接克隆复现或单独审计。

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

## 组件与补丁清单

所有第三方仓库均基于上游特定提交创建 Fork，并在 `vdx-dx12` 分支合入 vDx 补丁：

| 路径 | Fork 仓库（默认分支 `vdx-dx12`） | 上游基线 (`vdx-upstream-base`) | vDx 补丁说明 |
|---|---|---|---|
| `qemu/` | [gkoha/qemu](https://github.com/gkoha/qemu) | `utmapp/qemu` @ `2934963d1778` | [0003](output/patches/0003-qemu-virtio-gpu-import-blob-scanout-with-modifier.patch)：virtio-gpu blob scanout 携带导出 DRM modifier |
| `virglrenderer/` | [gkoha/virglrenderer](https://github.com/gkoha/virglrenderer) | `utmapp/virglrenderer` @ `b6c4d36e1240` | [0002](output/patches/0002-virglrenderer-neptune-publish-export-modifier.patch) + [0005](output/patches/0005-virglrenderer-linux-default-dxil-and-hdr-shared-formats.patch)：透传导出 modifier、Linux 默认开启 `CAP_DXIL`、补充 HDR 共享格式 |
| `dxvk/` | [gkoha/dxvk](https://github.com/gkoha/dxvk) | `osy/dxvk` @ `389d26b360b0` | [0001](output/patches/0001-dxvk-dmabuf-linear-export-fallback-to-driver-modifiers.patch)：linear DMA-BUF 导出失败时回退至驱动 modifier |
| `vkd3d-proton/` | [gkoha/vkd3d-proton](https://github.com/gkoha/vkd3d-proton) | `osy/vkd3d-proton` @ `a8b7cd423d85` | [0004](output/patches/0004-vkd3d-proton-nvidia-dmabuf-modifier-fallback.patch)：NVIDIA DMA-BUF modifier 回退、fd 生命周期保护、`munmap` 顺序修复 |
| `guest/virtio-win-mesa/` | [gkoha/virtio-win-mesa](https://github.com/gkoha/virtio-win-mesa) | `osy/virtio-win-mesa` @ `fc5f1fc8a389` | [0006](output/patches/0006-triton-limit-eager-rt-companion-to-presentable-formats.patch)：限制急切 RT 显示伴随纹理为可呈现非 typeless 格式 |
| `guest/kvm-guest-drivers-windows/` | [gkoha/kvm-guest-drivers-windows](https://github.com/gkoha/kvm-guest-drivers-windows) | `osy/kvm-guest-drivers-windows` @ `ed821008215d` | [0007](output/patches/0007-viogpu3d-wdk22621-compat-64bitonlycaps.patch)：WDK 22621 兼容 Win11 24H2 `DXGKQAITYPE_64BITONLYCAPS` |
| Meson wrap 依赖 | [gkoha/directx-native](https://github.com/gkoha/directx-native) | `osy/directx-native` @ `942bd55d` / `7258be1c` | 无源码修改；`virglrenderer`/`dxvk`/`vkd3d-proton` 的 `.wrap` 已指向该 Fork |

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
| ![Godot 4.4 PBR D3D12](output/reports/screenshots/phase5-godot44-pbr-d3d12.png) | ![DuckStation D3D12](output/reports/screenshots/phase5-duckstation-d3d12.png) |

| PCSX2 v2.8.2 (D3D12) | D3D12Multithreading (SquidRoom) | D3D12nBodyGravity (10,000 粒子) |
|---|---|---|
| ![PCSX2 D3D12](output/reports/screenshots/phase5-pcsx2-d3d12.png) | ![SquidRoom](output/reports/screenshots/phase3-multithreading.png) | ![N-Body Gravity](output/reports/screenshots/phase3-nbodygravity.png) |

完整数据与各阶段验证报告见 `output/reports/`：
- [Phase 0 基线报告](output/reports/dx12-phase0-baseline.md)
- [Phase 2 端到端烟雾与呈现报告](output/reports/dx12-phase2-validation.md)
- [Phase 3 压测与 Tier 1 示例报告](output/reports/dx12-phase3-validation.md)
- [Phase 4 DXIL SM 6.x 与 D3D11On12 报告](output/reports/dx12-phase4-validation.md)
- [Phase 5 真实应用与 15 分钟烤机报告](output/reports/dx12-phase5-validation.md)

## 快速上手

### 1. 宿主机前置要求

- Linux x86_64，开启 KVM（`/dev/kvm` 可读写）
- 支持 Vulkan 1.3 与 DMA-BUF 导出的 GPU（NVIDIA 驱动已验证；Hybrid GPU 需确认 render node 路径，默认 `/dev/dri/by-path/pci-0000:01:00.0-render`）
- 宿主机 `/dev/udmabuf` 可由当前用户访问（可参考 [fix-host-udmabuf-permissions.sh](output/scripts/fix-host-udmabuf-permissions.sh)）
- 常用构建工具：`git`、`meson`、`ninja`、`cmake`、`pkg-config`、`gcc`/`g++`、`python3`、`swtpm`、`ovmf`、`mingw-w64`（构建 `vkd3d-proton` 或辅助工具需要）

### 2. 克隆仓库与全部子模块

```bash
git clone --recursive https://github.com/gkoha/vDx.git
cd vDx
```

如果已克隆但未拉取子模块：

```bash
git submodule update --init --recursive
```

### 3. 编译 Linux 宿主栈（DXVK + vkd3d-proton + virglrenderer + QEMU）

所有编译产物统一输出在 `vgpu/build/host/`，不污染源码树：

```bash
output/scripts/build-linux-host.sh
```

脚本会依次构建并安装至 `vgpu/build/host/prefix/`：
1. `dxvk`（`libdxvk_d3d11.so`、`libdxvk_dxgi.so`）
2. `vkd3d-proton`（`libvkd3d-proton-d3d12.so`）
3. `virglrenderer`（含 Neptune 后端与 `virgl_render_server`）
4. `qemu`（`qemu-system-x86_64`，支持 `virtio-ramfb-gl,neptune=on`）

> 若本机没有预置隔离 sysroot，请先阅读 [build-linux-host.sh](output/scripts/build-linux-host.sh) 与 [env-local-build.sh](output/scripts/env-local-build.sh)，确保系统已安装对应的开发包。

### 4. 编译 Windows 11 客体驱动

客体驱动源码位于 `guest/virtio-win-mesa/`（UMD：`neptune_umd.dll`）与 `guest/kvm-guest-drivers-windows/`（KMD：`viogpu3d.sys`、`viogpudo.sys`），需在装有 Visual Studio 2022 + WDK + Meson/Python 的 Windows 11 环境（推荐使用独立编译 VM `win11-vdx-compile`）中编译并测试签名：

- 编译 VM 搭建与 SMB/SSH 配置见 [win11-compile-vm.md](output/docs/win11-compile-vm.md)
- 远程触发编译、签名并同步驱动包到 `vgpu/build/guest/driver-win11-x64/`：

```bash
output/scripts/build-win11-guest.sh
```

### 5. 安装、部署与启动测试 VM

1. 首次创建 Windows 11 测试盘（需自备 Win11 x64 ISO，通过 `WIN11_ISO` 指定）：

```bash
WIN11_ISO=/path/to/win11-x64.iso output/scripts/run-win11-build-test-vm.sh install
```

2. 创建独立测试 overlay 盘：

```bash
output/scripts/create-win11-driver-test-overlay.sh
```

3. 启动带 Neptune vGPU 的测试 VM（默认使用 `egl-headless` + VNC `127.0.0.1:5901`，SSH 转发 `127.0.0.1:2222`）：

```bash
output/scripts/run-win11-build-test-vm.sh test
```

可通过环境变量覆盖渲染节点、Vulkan ICD、内存和显示方式：

```bash
WIN11_RENDER_NODE=/dev/dri/renderD128 \
WIN11_VK_ICD=/usr/share/vulkan/icd.d/nvidia_icd.json \
WIN11_VM_MEMORY=16G \
output/scripts/run-win11-build-test-vm.sh test
```

4. 部署测试签名驱动并核验设备与 DWM 状态（客体需关闭 Secure Boot 并开启 Test Signing）：

```bash
output/scripts/deploy-win11-test.sh
```

5. 使用 VNC 客户端连接 `127.0.0.1:5901`（例如 `remote-viewer vnc://127.0.0.1:5901` 或 `tigervnc 127.0.0.1:5901`）登录交互桌面后，可运行 `output/scripts/` 中的 D3D11/D3D12 测试套件（例如 `run-d3d12-session1-test.sh`、`run-dx12-tier1-sample.sh`）。

## 已知限制

1. **D3D9On12 回读为零**：`Direct3DCreate9On12Ex` 初始化与呈现无崩溃，但 `GetRenderTargetData` 回读像素为 `0x00000000`（`D3D11On12` 已通过验证）。
2. **可选 `PipelineLibrary` DDI Stub**：DuckStation 与 PCSX2 查询 `ID3D12PipelineLibrary` 时会触发 Triton 降级 stub 并自动回退至标准 PSO 创建，不影响运行。
3. **NVIDIA Host-Import Shmem 回退**：NVIDIA Vulkan 驱动不支持在 host-visible 内存类型上导入 `VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT`，`create_heap_from_shmem` 自动回退至 CPU 共享内存同步路径。
4. **Wicked Engine**：上游 `vkd3d-proton` 上报 `D3D12_PROGRAMMABLE_SAMPLE_POSITIONS_TIER_NOT_SUPPORTED`，要求在 `BeginRenderPass` MSAA resolve 中使用非空 `SrcRect` 的应用（如 Wicked Engine v0.72.156）会被 Windows `d3d12core.dll` 拒绝。
5. **混合显卡 GTK EGL 显示**：在 NVIDIA Prime 混合显卡上使用 `WIN11_TEST_DISPLAY=gtk` 可能触发 QEMU `eglMakeCurrent failed: EGL_BAD_ACCESS`，默认 `egl-headless` + VNC 模式不受影响。

## 文档索引

- [DX12 长期路线图与设计方案](output/docs/vdx-dx12-long-term-plan.md)
- [Win11 x64 实验记录](output/docs/triton-win11-x64-experiment.md)
- [编译提交与部署说明](output/docs/triton-win11-build-commits-and-deployment.md)
- [编译 VM 配置指南](output/docs/win11-compile-vm.md)
- [历史问题与排查记录](output/docs/triton-win11-current-issues.md)

## 上游致谢

vDx 的 VirtIO-GPU Neptune/Triton 协议栈与 D3D 后端建立在以下开源项目之上，向各上游社区与维护者致谢：

- [UTM (`utmapp/qemu`, `utmapp/virglrenderer`)](https://github.com/utmapp) 与 [@osy](https://github.com/osy)（Neptune / Triton / `directx-native` / `virtio-win-mesa` / `kvm-guest-drivers-windows` / `dxvk` / `vkd3d-proton` Neptune 分支）
- [QEMU](https://www.qemu.org/)、[virglrenderer](https://gitlab.freedesktop.org/virgl/virglrenderer)、[DXVK](https://github.com/doitsujin/dxvk)、[vkd3d-proton](https://github.com/HansKristian-Work/vkd3d-proton)、[Mesa](https://mesa3d.org/)、[virtio-win](https://github.com/virtio-win/kvm-guest-drivers-windows)
