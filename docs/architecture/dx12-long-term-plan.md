# vDx Direct3D 12 分阶段长线实施规划

状态：草案（仅规划，未修改源码）  
适用范围：Linux NVIDIA 宿主（`qemu/`、`virglrenderer/`、`dxvk/` 及待引入的 D3D12 后端） + Windows 11 x64 客体（`win_src/src/kvm-guest-drivers-windows/`、`win_src/src/virtio-win-mesa/`）  
前提基线：不破坏现有 Win11 DWM 桌面显示与 D3D11 链路（每次宿主或客体变更必须通过 `output/scripts/deploy-win11-test.sh` 全量门禁）。

---

## 1. 目标与验收定义

### 1.1 最终目标
在现有 vDx（QEMU + `virglrenderer` Neptune + `viogpu3d` WDDM 2.2 KMD + `neptune_umd.dll` Triton UMD）架构上，把半虚拟化 Direct3D 12 栈推进到**可稳定运行一批真实 DX12 应用**的水平，而不是停留在单次 `D3D12CreateDevice` 或离屏三角形验证。

### 1.2 分级负载验收矩阵（Workload Tiers）
长线推进以可重复运行、结果可判定的四级应用矩阵作为里程碑门禁，按由低到高逐级解锁：

| 级别 | 代表负载 | 覆盖的核心技术面 | 对应里程碑 |
| --- | --- | --- | --- |
| Tier 0（冒烟与自检） | 自研 `d3d12-smoke.exe`（设备创建、Caps 账本、UPLOAD/READBACK 堆读写、Compute/Clear、Fence 等待、Swapchain Present） | `OpenAdapter12`、`_0022` Caps、零拷贝 `dmabuf` 堆导入、`VIOGPU_CMD_GATE` 监控围栏、NVIDIA shared-blob 上屏 | Phase 2 |
| Tier 1（官方 DXBC 样本与基准） | DirectX-Graphics-Samples（`D3D12HelloTriangle`、`D3D12HelloTexture`、`D3D12DynamicIndexing`、`D3D12Multithreading`、`D3D12nBodyGravity`） | 多帧流水线、根签名 1.1、描述符堆透传、多线程录制、Compute Queue、异步 PSO 编译、Resize 与退出清理 | Phase 3 |
| Tier 2（SM 6.x DXIL 负载与互操作） | DXIL SM 6.0–6.6 样本（`DirectXShaderCompiler` 生成）、D3D11On12 / D3D9On12 典型程序 | `VIRGL_RENDERER_CAPSET_NEPTUNE_CAP_DXIL`、DDI R8 `_0082`、`tritonDxil.c` 元数据解析、跨 API 共享表面 | Phase 4 |
| Tier 3（真实 DX12 应用） | 选定 3–5 个真实 DX12 应用（如 3D 基准工具、DX12 渲染器/编辑器、主流轻量到中型 DX12 游戏或引擎 demo） | `hostmem` BAR CPU 窗口回收、高并发 PSO 预编译与防 TDR、`12.STUB` 与 `CAP12_TODO` 按需补全、长时间运行零崩溃 | Phase 5 |

每个验收结论只允许使用三种状态：`VERIFIED`（真实测试 VM 桌面会话实测通过且无宿主/客体错误）、`NOT VERIFIED`（明确失败并附日志证据）、`INCONCLUSIVE`（观测链路不完整，视作未通过）。

---

## 2. 当前基线与缺口盘点

所有现状按证据来源标注为**代码实证**、**实测**或**推断**。

### 2.1 已有基础
- **宿主构建与环境（实测）**：宿主机为 NVIDIA GeForce RTX 4060 Laptop GPU（驱动 `595.99.02`，8188 MiB），`/dev/kvm`、`/dev/udmabuf`、`/dev/dri/by-path/pci-0000:01:00.0-render` 均可用；`vgpu/build/host/sysroot/usr/bin/` 已含 `glslangValidator`、`spirv-opt`、`spirv-val`、`meson`、`ninja`，宿主系统含 `gcc`、`g++`。
- **宿主 Neptune D3D12 协议与分发（代码实证）**：`virglrenderer/src/neptune/` 已具备 D3D12 协议头、顶层分发（`npt_overrides_toplevel.c:113-373`）、`CREATE_HEAP_FROM_SHMEM` 的 `dmabuf` 堆导入（`npt_heap12.c:34-57`）、异步 PSO 编译队列（`npt_overrides_d3d12_pipeline.c:5-60`）、fence feedback 与 gate 桥接（`npt_overrides_d3d12_fence.c:5-65`）、以及经 `ID3D12Device::CreateSharedHandle` / `OpenSharedHandle` 的 shared-blob 通道（`npt_shared.c:5-13,184-357`）。
- **客体 KMD（代码实证）**：`win_src/src/kvm-guest-drivers-windows/viogpu/viogpu3d/driver.cpp:154,467,812-895` 已声明 `DXGKDDI_INTERFACE_VERSION_WDDM2_2`、启用 `GpuMmuSupported`，并实现监控围栏延迟写回和 `VIOGPU_CMD_GATE` 门控（`viogpu_adapter.cpp:1878-1954`）。`viogpu3d.inx:103-104` 已把 `neptune_umd.dll` 注册到 D3D12 UMD 槽位。
- **客体 Triton D3D12 UMD（代码实证）**：`win_src/src/virtio-win-mesa/src/virtio/neptune/` 已有 10,681 行 D3D12 实现（`triton*12.c` 与 `npt_overrides_d3d12_*.c`），包含 `OpenAdapter12`、`tritonHostCaps.c` 能力快照、DXBC 重建（`tritonDxbc.c`）、DXIL bitcode 解析（`tritonDxil.c`）、固定 `hostmem` BAR 上的 CPU 窗口回收（`npt_d3d12_heap.c:23-55`），以及自包含单元测试 `tritonDxbcTest.c` 和 `tritonDxilTest.cpp`。

### 2.2 关键缺口清单

| 编号 | 所在层 | 缺口描述 | 证据 |
| --- | --- | --- | --- |
| G1 | Linux 宿主后端 | 宿主尚未拉取/构建兼容 `directx-native` ABI (`DXN_ABI_VERSION == 1u`) 的 `libvkd3d-proton-d3d12.so`（先决调研已确认上游存在现成适配分支 `https://github.com/osy/vkd3d-proton.git` `neptune` 提交 `a8b7cd423d`，其 `directx-native.wrap` 与 `dxvk` 同锁在 `7258be1c`）；`output/scripts/build-linux-host.sh` 与 `run-win11-build-test-vm.sh` 未接入构建与 `NPT_D3D12_LIBRARY_PATH`。 | **实测**：`output/logs/runtime/win11-test-console.log` 每次启动 `virgl_render_server` 均报 `failed to open NPT_D3D12_LIBRARY_PATH (libvkd3d-proton-d3d12.so)`。**代码实证**：`virglrenderer/src/neptune/npt_library_names.h:35`、`npt_renderer.c:42-67`、`osy/vkd3d-proton@a8b7cd423d`。 |
| G2 | Linux 宿主 `virglrenderer` | `osy/vkd3d-proton@d6e76f91e8` 的 `CreateSharedHandle` 返回资源归属的 `dxn_shared_texture`（随 `vkd3d_resource` 释放，无需 `vkd3d_shared_handle_close`，符合 `dxn_embedder.h:87-88` 可选契约）；但 `npt_library.c:308-325` 在 Linux 分支未加载 `pfn_set_executable_path`（仅 `#ifdef __APPLE__` 加载），后续若需按客体 `.exe` 激活 `vkd3d-proton` 游戏 profile 需要补齐。 | **代码实证**：`virglrenderer/src/neptune/npt_library.c:179-183,308-325`、`dxn_embedder.h:87-88`、`osy/vkd3d-proton@d6e76f91e8`。 |
| G3 | Linux 宿主 `directx-native` ABI 对齐 | `dxvk/subprojects/directx-native.wrap` 锁定提交 `7258be1c`，`virglrenderer/subprojects/directx-native.wrap` 锁定提交 `942bd55d`；三方（`dxvk`、`virglrenderer`、`vkd3d-proton`）共享同一 `dxn_shared_texture`（152 字节）和 `DXN_ABI_VERSION`（`1u`），新增 `vkd3d-proton` 时必须锁在同一 ABI 契约并核验 `dxn_shared.h` 字段完全一致。 | **代码实证**：`dxvk/subprojects/directx-native.wrap:3`、`virglrenderer/subprojects/directx-native.wrap:3`、`virglrenderer/subprojects/directx-native/include/directx-native/dxn_version.h:26`、`dxn_shared.h:206-213`。 |
| G4 | Linux NVIDIA `dmabuf` 导入与导出 | 先决调研确认 `osy/vkd3d-proton@d6e76f91e8` + `a8b7cd423d` 的 `libs/vkd3d/resource.c` 当前硬编码 `VK_IMAGE_TILING_LINEAR` / `descriptor->drm_modifier = 0`（`DRM_FORMAT_MOD_LINEAR`）且拒绝 optimal-tiling 导出。NVIDIA 驱动不能向线性 `B8G8R8A8_UNORM` 渲染目标导出（与 DXVK 此前一致，见 `output/patches/0001-dxvk-dmabuf-linear-export-fallback-to-driver-modifiers.patch`），因此 Phase 1/2 必须为 `vkd3d-proton` 补充 `VK_EXT_image_drm_format_modifier` 回退补丁，并实测 NVIDIA + `udmabuf` 下 `vkd3d_open_existing_heap_from_dmabuf` 与 `VKD3D_CONFIG=require_host_import`。 | **代码实证 + 实测推演**：`output/docs/triton-win11-current-issues.md:11-34`、`osy/vkd3d-proton@d6e76f91e8,a8b7cd423d`、`virglrenderer/src/neptune/npt_heap12.c:39-57`。 |
| G5 | Linux DXIL Capset 门控 | `virglrenderer/src/neptune/npt_renderer.c:99-108` 在 Linux 上默认不上报 `VIRGL_RENDERER_CAPSET_NEPTUNE_CAP_DXIL`。因此 `tritonDDI12.c:172-174` 默认只协商 DDI R3 `_0022`（仅 SM 5.1 DXBC），不协商 R8 `_0082`（SM 6.x DXIL）。 | **代码实证**：`virglrenderer/src/neptune/npt_renderer.c:99-108`、`win_src/src/virtio-win-mesa/src/virtio/neptune/triton/tritonDDI12.c:158-194`。 |
| G6 | 客体 DDI 桩函数与 Caps 待办 | `triton12_stubs.h` 中仍有 37 个桩槽位（含 `PipelineLibrary`、`GeometryShaderWithStreamOutput`、`pfnBlt` 及 22 个 `dxgi.*` 槽位）；`tritonDDI12.c` 明确标记了 10 处 `CAP12_TODO` / `TRITON_CAP_TODO`（SM 6.7+ `_0110`、TBDR、ViewInstancing、RenderPass、Raytracing、VRS、BackgroundProcessing、SamplerFeedback、Mesh/Amp Derivatives、`EXECUTECOMMANDLISTS_PARALLELISM`）。 | **代码实证**：`triton12_stubs.h`、`tritonDDI12.c:336,422,544,585,592,599,613,625,734,841`。 |
| G7 | 协议安全边界与格式覆盖 | `npt_overrides_d3d12_device.c:28-38,92-98` 拒绝普通 `CreateSharedHandle`/`OpenSharedHandle` 以及含指针的 `PROTECTED_RESOURCE_SESSION_TYPES` / `QUERY_META_COMMAND`；`npt_shared.c:44-56` 仅映射 3 种 8-bit `DXGI_FORMAT` 到 `virgl_formats`（尚未覆盖 10-bit/FP16 表面）。 | **代码实证**：`virglrenderer/src/neptune/npt_overrides_d3d12_device.c:28-38,92-98`、`npt_shared.c:44-56`。 |
| G8 | 测试与可观测性基线 | OpenSSH 默认跑在无显示设备的 Session 0（`triton-win11-current-issues.md:38`），当前缺少面向 Session 1 交互桌面的自动化 DX12 跑测脚本与联合日志采集（`Triton: caps[d3d12]`、`12.STUB` 命中统计、Windows Crash Event、宿主 `vkd3d-proton` 日志）。 | **实测 + 代码实证**：`output/docs/triton-win11-current-issues.md:38`、`.agents/skills/vgpu-pipeline/SKILL.md:21-22`。 |

---

## 3. 阶段依赖关系总览

```text
Phase 0 (基线观测与 Session 1 验证脚手架)
   │
   ▼
Phase 1 (Linux 宿主 vkd3d-proton 后端构建 + directx-native ABI + npt_library 补齐)
   │
   ▼
Phase 2 (R3/_0022 DXBC 端到端打通: Device / dmabuf Heap / Gate Fence / NVIDIA Present)
   │
   ▼
Phase 3 (Tier 1 DXBC 样本 + hostmem BAR 回收 + 销毁/TDR 稳定性加固)
   │
   ▼
Phase 4 (DXIL SM 6.x 与 DDI R8/_0082 解锁 + D3D11On12/D3D9On12 互操作)
   │
   ▼
Phase 5 (Tier 3 真实 DX12 应用兼容循环: 按遥测驱动补全 12.STUB / CAP12_TODO / 性能调优)
```

---

## 4. 分阶段实施计划

### Phase 0：建立验证脚手架与基线采集（无功能改动）
**目标**：先搭好可复用的 Session 1 交互测试框架与日志归因脚本，把“跑通没跑通”变成可审计的数据，而不是人工点窗口。

- **涉及文件与产出**：
  - `output/scripts/`：新增 `d3d12-smoke.cpp`（Tier 0 最小自检程序：枚举 `1af4:1050`、`D3D12CreateDevice`、输出 `CheckFeatureSupport`、分配 `UPLOAD`/`DEFAULT`/`READBACK` 堆并做数据回读、Compute/Clear + Fence 等待、HWND Swapchain Present 10 帧并支持 `--headless` 与 `--present` 模式）。
  - `output/scripts/`：新增 `run-d3d12-session1-test.sh` 与对应 `.ps1`，在 `win11-vdx` 已登录的 Session 1 通过一次性计划任务运行指定 DX12 可执行文件，自动抓回：进程退出码、客体输出日志、Triton `caps[d3d12]` 与 `12.STUB` 日志、Windows `Application` Event ID `1000/1001`、以及宿主 `win11-test-console.log` 增量片段。
  - 编译 VM（`win11-vdx-compile`）：运行 Triton 自带单元测试 `triton_dxbc_test` 和 `triton_dxil_test`（`win_src/src/virtio-win-mesa/src/virtio/neptune/triton/meson.build:68-91`），记录当前基线。
- **外部契约影响**：无。
- **风险与前置确认**：确认测试 VM 在桌面会话（Session 1）已处于登录状态（若涉及登录界面操作，输出步骤由用户完成，不自动化鼠标键盘输入）。
- **退出门禁**：
  1. `triton_dxbc_test` 与 `triton_dxil_test` 在编译 VM 执行并记录基线结果。
  2. `d3d12-smoke.exe` 在测试 VM Session 1 跑通脚手架（当前预期因宿主缺 `libvkd3d-proton-d3d12.so` 而明确报告 D3D12 设备创建失败，用于验证负例观测链路无误）。
  3. 日志收集脚本能自动输出结构化摘要到 `output/logs/validation/`。

---

### Phase 1：Linux 宿主接入 `vkd3d-proton` 后端与 Embedder ABI 对齐
**目标**：在 Linux 宿主侧构建并加载匹配 `directx-native` ABI 1 的 `libvkd3d-proton-d3d12.so`，让 `virglrenderer` 在 capset 和 `virgl_render_server` 两个阶段都正确识别 D3D12 后端，同时补齐 Linux 侧缺失的 embedder 符号加载。

- **先行原型验证（进入编写代码前必须先做）**：
  1. 确认 `vkd3d-proton` 源码来源：核查是否存在已集成 `directx-native` 的 `osy/vkd3d-proton`（或上游 `HansKristian-Work/vkd3d-proton` 的原生 Linux Meson 构建方案），确定最小改动路径。
  2. 在独立原型中验证 `vkd3d-proton` 原生 Linux 构出的 `.so` 能在 NVIDIA Vulkan `595.99.02` 上完成 `D3D12CreateDevice`、`vkd3d_open_existing_heap_from_dmabuf`（配合 `udmabuf` fd）和 `ID3D12Device::CreateSharedHandle`（导出 `dxn_shared_texture`）。
- **涉及仓库与文件**：
  - 新增宿主源码仓 `vkd3d-proton/`（与 `dxvk/`、`virglrenderer/`、`qemu/` 平级），接入与 `virglrenderer` 同版本的 `directx-native` subproject（`DXN_ABI_VERSION == 1u`），实现并导出：
    - 标准 D3D12 入口：`D3D12CreateDevice`、`D3D12SerializeRootSignature`、`D3D12SerializeVersionedRootSignature`。
    - Embedder 入口：`vkd3d_native_abi_version`、`vkd3d_open_existing_heap_from_dmabuf`、`vkd3d_shared_handle_close`、`vkd3d_set_executable_path`。
    - 共享纹理导出：在 `ID3D12Device::CreateSharedHandle` 路径下构造 `dxn_shared_texture`（含 `dmabuf` fd 与 NVIDIA 可渲染/可采样的 DRM format modifier，参考 `output/patches/0001-dxvk-dmabuf-linear-export-fallback-to-driver-modifiers.patch` 的 modifier 回退策略）。
  - `virglrenderer/src/neptune/npt_library.c`：在 `#ifndef __APPLE__` 分支为 `d3d12_module` 补充加载 `vkd3d_shared_handle_close`（若 `pfn_shared_handle_close` 仍空，或按模块分槽管理，避免 DXVK/vkd3d 混关句柄）和 `vkd3d_set_executable_path`。
  - `output/scripts/build-linux-host.sh`：将 `vkd3d-proton` 构建与安装接入 `vgpu/build/host/vkd3d-proton` -> `vgpu/build/host/prefix/lib/x86_64-linux-gnu/libvkd3d-proton-d3d12.so`。
  - `output/scripts/run-win11-build-test-vm.sh`：在 `test` 模式导出 `NPT_D3D12_LIBRARY_PATH="${NPT_D3D12_LIBRARY_PATH:-$VDX_PREFIX/lib/x86_64-linux-gnu/libvkd3d-proton-d3d12.so}"` 与可选 `VKD3D_DEBUG` / `VKD3D_SHADER_DEBUG` 日志路径（统一落入 `output/logs/runtime/`，不得污染仓库根目录）。
- **外部契约影响**：
  - 严格遵守 `directx-native` ABI 1（`dxn_version.h`、`dxn_embedder.h`、`dxn_shared.h`），不修改 `DXN_ABI_VERSION` 和 152 字节 `dxn_shared_texture` 布局。
  - 若 `dxvk` 和 `vkd3d-proton` 各自拥有自己的 `shared_handle_close`，`npt_shared.c` 必须按导出对象归属调用对应后端的 close 函数，遵守 `dxn_embedder.h:14-17`“不得跨后端操作句柄”的契约。
- **退出门禁**：
  1. `output/scripts/build-linux-host.sh` 全量编过并安装 `libvkd3d-proton-d3d12.so`。
  2. 启动测试 VM 后，`output/logs/runtime/win11-test-console.log` 中出现：
     - `D3D12 library: directx-native ABI 1`
     - `loaded D3D12 library: .../libvkd3d-proton-d3d12.so`
     - `capset:` 包含 `VIRGL_RENDERER_CAPSET_NEPTUNE_CAP_D3D12` 位。
  3. `output/scripts/deploy-win11-test.sh` 全量门禁继续绿灯（DWM、D3D11、无根目录残留日志）。

---

### Phase 2：R3 (`_0022`) DXBC 端到端链路打通（Tier 0 验收）
**目标**：保持 Linux 默认不上报 `DXIL` cap（先走更收敛的 DDI R3 `_0022` / SM 5.1 DXBC 合同），在 Win11 测试 VM Session 1 跑通完整的 D3D12 最小闭环：设备创建、零拷贝上传与回读、监控围栏门控、Swapchain Present 上屏。

- **重点攻关项（按风险从高到低）**：
  1. **零拷贝堆导入实测（`npt_heap12_import` + `require_host_import`）**：验证 `udmabuf` 导出的 `dmabuf` 在 NVIDIA Vulkan 驱动上能否被 `vkd3d_open_existing_heap_from_dmabuf` 接受。若 NVIDIA 对 `VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT` 存在对齐/内存类型限制，需先用独立宿主探针（仿 `output/scripts/vk-dmabuf-modifier-probe.c`）测出真实原因，决定是修复 `vkd3d-proton` 内存类型选择还是记录明确的回退策略。
  2. **跨 API Shared-Blob 呈现（DX12 Backbuffer -> DWM D3D11 -> QEMU EGL）**：验证 `tritonPresent12.c` 经 `ID3D12Device::CreateSharedHandle` 导出的 `PRIMARY` 资源，其 DRM modifier 能同时被 DWM（DXVK `OpenSharedResource`）和 QEMU EGL scanout 导入；连续 Present + Resize 无 fd 泄漏、无 DWM 崩溃。
  3. **监控围栏门控闭环（`VIOGPU_CMD_GATE`）**：验证 `tritonQueue12.c:112-124` 的 per-queue drain fence、`npt_overrides_d3d12_fence.c:35-65` 的 `SetEventOnCompletion` 和 KMD 延迟写回（`driver.cpp:812-895`），确保 GPU 写回完成后客体 `WaitForSingleObject` 才唤醒，不出现“按 CPU 速度提前完成”或永久卡死。
  4. **`tritonHostCaps.c` 与 R3 `_0022` Caps 审计**：采集首份 `Triton: caps[d3d12]` 真实账本，检查是否有字段因零填充或与 `vkd3d-proton` 回答冲突导致 `D3D12CreateDevice` 或基础资源创建失败。
- **涉及仓库**：主要调试 `vkd3d-proton/`、`virglrenderer/src/neptune/`、必要时针对具体故障最小修复 `win_src/src/virtio-win-mesa/src/virtio/neptune/triton/` 或 `viogpu3d`。
- **外部契约影响**：不改变现有 WDDM 2.2 KMD/UMD 协议；若改动 `virglrenderer` 与 `virgl_render_server` 内部 IPC，必须同步重编宿主栈。
- **退出门禁**：
  1. `d3d12-smoke.exe` 在测试 VM Session 1 的 `--headless` 与 `--present` 两种模式连续运行 10 次全部返回 `0`（设备为 `PCI\VEN_1AF4&DEV_1050`，回读像素与期望字节逐像素一致，窗口连续 Present 至少 100 帧且人工/截图可见非黑屏画面）。
  2. 宿主日志确认 `create_heap_from_shmem` 成功命中（或有明确文档记录的回退根因）且重复创建/销毁交换链后 `virgl_render_server` 打开的 `dmabuf` fd 数量不单调增长。
  3. 客体 `Application` 日志 0 条新崩溃，`dwm.exe` PID 不变。

---

### Phase 3：Tier 1 DXBC 样本与半虚拟化稳定性加固
**目标**：从单帧/简单 demo 推进到多帧、多线程、大资源加载和反复开关窗口的官方 D3D12 样本，把内存回收、跨 ring 保序、异常退出和 TDR 边界打牢。

- **重点攻关项**：
  1. **Tier 1 官方样本逐个过关**：在 Session 1 跑通 `D3D12HelloTriangle`、`D3D12HelloTexture`、`D3D12DynamicIndexing`、`D3D12Multithreading`、`D3D12nBodyGravity`（确认 Graphics + Compute 队列、多线程命令列表录制、Root Signature 1.1、描述符堆透传和异步 PSO 编译全部工作）。
  2. **固定 `hostmem` BAR（8 GiB）压力与窗口回收验证**：构造超过 8 GiB 累计分配的 staging upload 压测（覆盖 `npt_d3d12_heap.c:23-55` 的 CPU-window trimming 和 `npt_heap12.c:9-13,260-291` 的 zombie resource pin），验证回收器不触发死锁、不把 Neptune ring 饿死。
  3. **跨 Ring 保序与多队列并发压测**：验证 Graphics/Compute/Copy 多队列交错 `Signal`/`Wait` 及 `npt_ring_order_after_ring`（`tritonQueue12.c:28-37`），排除竞态花屏。
  4. **销毁竞态与强杀恢复**：测试应用正常退出、Alt+F4、任务管理器强杀、全屏/窗口切换和连续 Resize，验证 `npt_heap12_context_fini`（`npt_heap12.c:280-291`）和 KMD 孤儿 gate 清理（`viogpu_adapter.cpp:521`）不导致宿主 `virgl_render_server` 崩溃或挂死。
  5. **TDR 边界验证**：验证冷缓存批量编译 PSO 时 `npt_overrides_d3d12_pipeline.c` 的异步编译不阻塞渲染线程，以及故意触发超时重置时 KMD 延迟围栏清理（`viogpu_adapter.cpp:114-118`）不蓝屏。
- **退出门禁**：
  1. 5 个 Tier 1 官方 DXBC 样本全部 `VERIFIED`（无渲染错误、无崩溃、可反复启动/退出 5 轮）。
  2. 8 GiB+ staging 压测与强杀/Resize 压测通过，宿主 `virgl_render_server` 无 ASan/段错误/fd 泄漏，客体无 BSOD 且 DWM 稳定。
  3. 产出 Phase 3 阶段验证报告存入 `output/reports/`。

---

### Phase 4：DXIL（SM 6.x）与 DDI R8 (`_0082`) 升级及跨 API 互操作
**目标**：解锁现代 DX12 应用的硬门槛——SM 6.0–6.6 DXIL 着色器与 DDI R8 (`_0082`)，并验证 D3D11On12 / D3D9On12 与共享表面互操作边界。

- **重点攻关项**：
  1. **先用覆盖开关灰度验证 DXIL**：不先改默认代码，在测试 VM 启动时通过 `NPT_CAPSET_CAPS_OVERRIDE` 开启 `VIRGL_RENDERER_CAPSET_NEPTUNE_CAP_DXIL`（`virglrenderer/src/neptune/npt_renderer.c:127-129`），使 `triton12GetSupportedVersions` 自动切到 `D3D12DDI_SUPPORTED_0082`（`tritonDDI12.c:172-174`）。
  2. **R8 (`_0082`) DDI 表与 Caps 审计**：核查 R8 下新增的 `GetCaps` 查询（`OPTIONS` `_0033` 到 `_0081`、`SHADER`、`TEXTURE_LAYOUT` 等）以及 `triton12FillDDITable` 填充的 `_0043` / `_0074` 表，收集新增 `12.STUB` 命中并修复阻塞项。
  3. **DXIL 着色器管线实测**：用 `dxc` 编译覆盖 VS/PS/GS/HS/DS/CS 的 SM 6.0–6.6 DXIL 样本（含复杂输入语义、Wave Intrinsics、64-bit 原子操作等），实测 `tritonDxil.c` 元数据解析、PSO 重建与 `vkd3d-proton` DXIL-to-SPIR-V 编译。
  4. **默认开启 Linux DXIL Cap**：在 Tier 1 + Tier 2 DXIL 全部通过后，修改 `virglrenderer/src/neptune/npt_renderer.c:99-108`，为已验证的 Linux `vkd3d-proton` 后端默认打开 `VIRGL_RENDERER_CAPSET_NEPTUNE_CAP_DXIL`。
  5. **跨 API 互操作与常见格式扩展**：实测 D3D9On12（`viogpu3d.inx:103` 已启用）和 D3D11On12 路径；按真实应用需求核查 `npt_shared.c:44-56` 的共享表面格式映射（如 `R10G10B10A2_UNORM` / `R16G16B16A16_FLOAT`）和 `npt_overrides_d3d12_device.c:92-98` 中含指针 `CheckFeatureSupport` 查询。
- **外部契约影响**：开启 `VIRGL_RENDERER_CAPSET_NEPTUNE_CAP_DXIL` 会把客体 DDI 合同从 R3 (`_0022`) 升级为 R8 (`_0082`)，属于面向 Windows D3D12 运行时的行为切换，必须保留 `NPT_CAPSET_CAPS_OVERRIDE` 回退手段，且在默认切换前跑全量回归。
- **退出门禁**：
  1. `dxdiag` / `d3d12-smoke` 报告 DDI R8 (`_0082`) 且最高 Shader Model >= 6.0（最高至 6.6）。
  2. Tier 1 全部样本在 R8 下零回归，Tier 2 DXIL（VS/PS/CS + Wave Ops）样本全部 `VERIFIED`。
  3. 至少 1 个 D3D11On12 或 D3D9On12 实测程序运行无崩溃。

---

### Phase 5：真实 DX12 应用兼容迭代闭环（Tier 3 长线推进）
**目标**：以选定的真实 DX12 应用池为驱动，用遥测数据决定先补哪个 DDI、先修哪个 Caps 或宿主行为，避免盲目实现冷门特性。

- **标准单应用攻关闭环（每个应用按同一流程推进）**：
  1. **选型与基线录制**：按复杂度从低到高选择目标应用（示例梯度：开源 DX12 引擎/渲染器如 bgfx/Diligent/Falcor/Godot DX12 -> 独立基准如 GravityMark/3DMark/Unigine 级或开源游戏 -> 主流中型 DX12 游戏）。
  2. **自动采集阻塞指纹**：用 Phase 0 脚手架运行目标应用，提取四类信号：
     - `12.STUB[...] hit` 列表（定位缺口的 DDI 槽位）；
     - `Triton: caps[d3d12] ... [TODO` 账本（定位被人工压低的能力）；
     - 宿主 `virgl_render_server` / `vkd3d-proton` 错误与 Vulkan Validation（必要时临时开 validation layer）日志；
     - 帧耗时与卡顿归因（`NPT_DEBUG=present_timing`、PSO 编译耗时、heap trim 频次）。
  3. **最小修复优先级原则**：
     - 优先收紧/修正撒谎的 Caps，阻止应用走进未实现路径；
     - 其次按真实命中频次补齐高频 DDI 槽位（常见候选：`PipelineLibrary` 缓存槽位、`RenderPass`、Stream Output、`ViewInstancing`、VRS、`dxgi` 资源优先级/Residency 槽位）与宿主 `vkd3d_set_executable_path` 配置；
     - 高成本前沿特性（如 `RaytracingTier`、`SamplerFeedbackTier`、SM 6.7+ `_0110` 升版）不提前开工，除非目标应用强依赖且无法通过 Caps 降级。
  4. **把踩过的坑沉淀为回归测试**：每修通一类真实应用故障（如某类 DXIL 元数据、某类描述符复制、某类资源屏障或共享句柄路径），把最小复现加入 `d3d12-smoke` 或 `triton/tests/`，防止后续回归。
- **长线验收标准**：
  - 至少 3 个不同引擎/类型的 Tier 3 真实 DX12 应用在 Win11 测试 VM 中可稳定启动、正常渲染、交互与退出，连续运行 >= 15 分钟无崩溃/TDR/DWM 重启，帧率与内存占用稳定，且全部 Tier 0–2 回归保持绿灯。

---

## 5. 关键风险与应对策略

| 风险 | 影响 | 提前验证与止损方案 |
| --- | --- | --- |
| **R1：`vkd3d-proton` 原生 Linux + `directx-native` 适配工作量超预期** | 阻塞整个 Phase 1 | Phase 1 先做最小原型：优先确认上游/社区是否已有 `directx-native` 兼容分支；若需自行从 `HansKristian-Work/vkd3d-proton` 适配，先只打通无 WSI 的 `D3D12CreateDevice` + `CreateSharedHandle` + `open_existing_heap_from_dmabuf`，把 `VK_KHR_surface` 等无关路径隔离掉。 |
| **R2：NVIDIA Linux 驱动拒绝导入 `udmabuf` 到 Vulkan `ID3D12Heap`** | 无法走零拷贝持久映射，UPLOAD/READBACK 性能大幅下降或触发 `require_host_import` 失败 | Phase 2 首要任务即写宿主侧独立 `udmabuf -> vkAllocateMemory(DMA_BUF)` 探针；若 NVIDIA 驱动只接受特定对齐/标志或不支持，明确区分“修复导入参数”还是“优化 guest sync-copy 路径”并更新 `npt_library.c:267-282` 策略。 |
| **R3：NVIDIA `dmabuf` modifier 导致 DX12 交换链黑屏或 DWM 崩溃** | Tier 0 无法上屏 | 在 Phase 1 `vkd3d-proton` 共享纹理导出设计阶段，直接复用已验证的 DXVK modifier 回退模式（见 `output/patches/0001-dxvk-dmabuf-linear-export-fallback-to-driver-modifiers.patch`），并用 `output/scripts/egl-dmabuf-modifier-probe.c` 交叉校验。 |
| **R4：冷启动 PSO 编译引发 Windows 2 秒 TDR** | 真实应用加载阶段设备丢失 | 依赖并压测 `npt_overrides_d3d12_pipeline.c` 的异步 PSO 编译，配合 `vkd3d-proton` 持久化 shader cache（放在宿主可控目录）和 Phase 3 的 TDR 恢复验证。 |
| **R5：D3D12 改动回归破坏 DWM 或 D3D11** | 测试 VM 黑屏无法使用 | 每次变更必须通过 `output/scripts/deploy-win11-test.sh` 全量门禁；DXIL 升版先走环境变量覆盖，验收通过后再改默认 capset。 |

---

## 6. 建议的立即执行顺序

确认本规划后，建议按以下顺序启动首批工作（不跳步）：
1. **先决调研（1 个短回合）**：确认 `vkd3d-proton` 源码基线选择（是否存在可直接拉取的 `osy` / `directx-native` 适配仓，或基于 `HansKristian-Work/vkd3d-proton` 自建 `directx-native` 适配层）以及你想放进 Tier 3 的 2–3 个目标真实 DX12 应用。
2. **启动 Phase 0**：编写 `d3d12-smoke.cpp` 与 Session 1 跑测/日志归因脚本，并跑出 `triton_dxbc_test` / `triton_dxil_test` 基线。
3. **进入 Phase 1**：接入 `vkd3d-proton` 构建、补齐 `npt_library.c` Linux embedder 符号加载，跑通宿主加载与 capset 门禁。
