# DX12 先决调研与 Phase 0 基线报告

日期：2026-12-03  
对应规划：[vdx-dx12-long-term-plan.md](../docs/vdx-dx12-long-term-plan.md)

---

## 1. 先决调研：`vkd3d-proton` 上游适配现状

通过 `git ls-remote` 与 GitHub API 核查了 `osy/vkd3d-proton`、`utmapp/vkd3d-proton` 与 `HansKristian-Work/vkd3d-proton`（**实测**）：

- **结论**：`https://github.com/osy/vkd3d-proton.git` 公开存在且包含专用 **`neptune` 分支**（HEAD `a8b7cd423d85ff2759a395fd12aae9f0bf123dcc`，2026-10-15），就是当前 `osy/dxvk` + `utmapp/virglrenderer` Neptune 栈的配套 Linux 原生 D3D12 后端。
- **`neptune` 分支相对 `master` 的核心新增提交（代码实证）**：
  1. `d6e76f91e8`（2026-08-11）：`vkd3d: native dmabuf interop -- texture export + heap import`
     - 实现并从 `libvkd3d-proton-d3d12.so` 导出 `vkd3d_open_existing_heap_from_dmabuf()`（将 `udmabuf` 包装的 `memfd` 导入为 Vulkan `ID3D12Heap`，并通过 `mmap(dmabuf_fd)` 提供 CPU 映射地址以避免 `vkMapMemory` SIGBUS）。
     - 新增 `VKD3D_CONFIG=require_host_import`（与 `virglrenderer/src/neptune/npt_library.c:267-282` 完全匹配）。
     - 在原生 Linux 下实现 `ID3D12Device::CreateSharedHandle`，返回**资源归属**的共享纹理描述符（随资源释放并关闭 `dmabuf` fd，因此 Linux 侧不必须导出 `vkd3d_shared_handle_close`，符合 `dxn_embedder.h:87-88` 契约）。
  2. `322231313f`（2026-10-07）：`vkd3d-shader: do not reject a DXIL shader that has no entry point name`（修复 `dxilconv` 对 Hull Shader 的兼容问题）。
  3. `a8b7cd423d`（2026-10-15）：`vkd3d: take the native dmabuf contract from directx-native`
     - 通过 `subprojects/directx-native.wrap` 引入 `https://github.com/osy/directx-native.git`，锁定提交 **`7258be1c56cdbf1e55c56b1bc4a866169c8ca0da`**（与当前 `dxvk/subprojects/directx-native.wrap` 完全一致）。
     - 导出 `vkd3d_native_abi_version`（`DXN_DEFINE_NATIVE_ABI_VERSION(vkd3d_)`，`DXN_ABI_VERSION == 1u`）。
     - Linux Meson 构建生成 `libvkd3d-proton-d3d12.so` 及 `libvkd3d-proton-d3d12.pc`。
- **提前暴露的 Phase 1/2 必踩问题（代码实证 + 推演）**：
  - `osy/vkd3d-proton@d6e76f91e8,a8b7cd423d` 在 `libs/vkd3d/resource.c` 中把 `CreateSharedHandle` 导出限定为 `VK_IMAGE_TILING_LINEAR` 且硬编码 `descriptor->drm_modifier = 0`（`DRM_FORMAT_MOD_LINEAR`），对 optimal tiling 直接返回失败。
  - 在本机 NVIDIA RTX 4060 Laptop GPU（驱动 `595.99.02`）上，`VK_FORMAT_B8G8R8A8_UNORM` + `COLOR_ATTACHMENT` 不支持 `DRM_FORMAT_MOD_LINEAR`（已在 DXVK 经 `output/patches/0001-dxvk-dmabuf-linear-export-fallback-to-driver-modifiers.patch` 验证）。因此在 Phase 1/2 接入 `osy/vkd3d-proton` 后，大概率需要给 `vkd3d-proton/libs/vkd3d/resource.c` 增加与 DXVK 同构的 `VK_EXT_image_drm_format_modifier` 协商与导出补丁。

---

## 2. Phase 0 执行结果与基线数据

### 2.1 Triton 客体着色器单元测试基线（编译 VM `win11-vdx-compile`，实测）
脚本：[run-triton-unit-tests.ps1](../scripts/run-triton-unit-tests.ps1)  
原始日志：[triton-unit-tests-baseline.log](../logs/validation/triton-unit-tests-baseline.log)

| 测试项 | 依赖环境 | 结果 | 结论 |
| --- | --- | --- | --- |
| `triton_dxbc_test.exe` | 系统 `d3dcompiler_47.dll`，MSVC `/std:c11` | `1144 checks, 0 failures`（exit `0`） | `VERIFIED` |
| `triton_dxil_test.exe` | Windows SDK `10.0.22621.0` 的 `dxcapi.h` / `dxcompiler.dll` / `dxil.dll` + 系统 `dxilconv.dll` | `39520 checks, 12 failures`（exit `1`）；全部 12 条失败均为 `dxc: error: invalid profile vs_6_8`（SM 6.0–6.7、`dxilconv` 与截断输入共 39,508 项全部通过） | `VERIFIED`（SM 6.0–6.7）；SM 6.8 受限于编译 VM 当前 SDK `10.0.22621.0` 的 `dxcompiler.dll` 版本 |

### 2.2 Tier 0 冒烟程序 `d3d12-smoke.exe`（编译 VM 编译，实测）
- 源码：[d3d12-smoke.cpp](../scripts/d3d12-smoke.cpp)（覆盖：`EnumDisplayDevices`、`DXGI` 适配器枚举、VirtIO `1af4:1050` `D3D12CreateDevice`、`CheckFeatureSupport` 输出、`ID3D12Fence` + `SetEventOnCompletion`、`UPLOAD -> DEFAULT -> READBACK` 字节校验、`B8G8R8A8_UNORM` RTV Clear 回读、`cs_5_0` Compute UAV 回读，以及 `--present` 模式下的 `FLIP_DISCARD` 三角形绘制 + `ResizeBuffers`）。
- 编译脚本：[build-d3d12-smoke.ps1](../scripts/build-d3d12-smoke.ps1)
- 编译日志：[d3d12-smoke-build.log](../logs/build/d3d12-smoke-build.log)
- 同步产物：`vgpu/build/guest/d3d12-smoke/d3d12-smoke.exe`（158 KiB，SHA256 `3FD1B7C3E1784EF3B9BF02B466E7362C252253CE7F6FC83BFA59014EE4D38CD5`）。

### 2.3 Session 1 交互测试与联合观测脚手架（测试 VM `win11-vdx`，实测）
- 脚本：
  - Linux 调度与宿主日志增量采集：[run-d3d12-session1-test.sh](../scripts/run-d3d12-session1-test.sh)
  - Win11 Session 1 执行与内置 DBWIN `OutputDebugStringA` 监听（捕获 `Triton: caps[d3d12]` 与 `12.STUB[...] hit`）：[run-d3d12-session1-test.ps1](../scripts/run-d3d12-session1-test.ps1)
- 首次实跑记录（登录前）：
  - `win11-vdx` 处于锁屏界面时，`DWM_SESSIONS=1`、`EXPLORER_SESSIONS=` 为空，脚手架正确拒绝 Session 0 并退出码 `10` 返回 `INCONCLUSIVE`。
- Session 1 登录后复测记录（`output/logs/validation/d3d12-phase0-baseline-20261203-142059/`，**实测**）：
  - `SESSION_ID: 1`，`DISPLAY[0]: \\.\DISPLAY1 (Red Hat VirtIO GPU 3D controller)`，`ADAPTER[0]: vendor=0x1af4 device=0x1050 vram_mb=8192`。
  - `D3D12CreateDevice(FL_11_0): 0x887a0004 (DXGI_ERROR_UNSUPPORTED)`（预期负例：宿主尚无 `libvkd3d-proton-d3d12.so`）。
  - DBWIN 捕获 `triton-ods.log`（15 行，全链路可观测性验证通过）：
    - `Triton: OpenAdapter12: host caps=0x00000080`（仅 `D3D11_EXTERNAL_BUFFERS`，无 `D3D12` / `DXIL` 位）
    - `Triton: 12.GetSupportedVersions: offering 0x000c001400020000`（R3 `_0022`）
    - `Triton: 12.CreateDevice: inner device create failed 0x887a0004`
  - `DwmStable: true`，`CrashEvents: 0`，`StubHitCount: 0`。
  - **Phase 0 退出门禁结论：`VERIFIED`**。

---

## 3. 下一步动作

进入 **Phase 1**：将 `https://github.com/osy/vkd3d-proton.git` 的 `neptune` 分支（`a8b7cd423d`）拉取到 `vkd3d-proton`，接入 `output/scripts/build-linux-host.sh` 与 `output/scripts/run-win11-build-test-vm.sh` 完成构建并验证宿主加载与 capset 门禁。
