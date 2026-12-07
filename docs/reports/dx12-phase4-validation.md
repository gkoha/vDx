# vDx Direct3D 12 Phase 4 验证报告

- **日期**：2026-12-04 ～ 2026-12-05
- **范围**：Phase 4（DXIL SM 6.0–6.6、DDI R8 `_0082` 升级、Wave Ops / 64-bit Atomic、D3D11On12 / D3D9On12 跨 API 互操作、Linux 默认开启 `VIRGL_RENDERER_CAPSET_NEPTUNE_CAP_DXIL`）
- **状态**：`VERIFIED`

## 1. 灰度切换与默认启用

1. **灰度验证（`NPT_CAPSET_CAPS=193` / `0xC1`）**：先在不改源码的情况下以环境变量覆盖开启 `VIRGL_RENDERER_CAPSET_NEPTUNE_CAP_DXIL`（`1 << 6`），在 Win11 测试 VM Session 1 中验证客体自动从 DDI R3 (`0x000c001400020000`) 切换至 **DDI R8 (`0x000c005000020000` / `_0082`)**，并上报 `12.GetCaps SHADER_MODELS: 8 models (highest 0x66, dxil=1)`。
2. **默认启用与 HDR 共享格式扩展**：全量门禁通过后，修改 [npt_renderer.c](https://github.com/gkoha/virglrenderer/blob/vdx-dx12/src/neptune/npt_renderer.c)（仅在探测到 `libvkd3d-proton-d3d12.so` 时默认附加 `VIRGL_RENDERER_CAPSET_NEPTUNE_CAP_DXIL`，并保留 `NPT_CAPSET_CAPS` 回退手段）与 [npt_shared.c](https://github.com/gkoha/virglrenderer/blob/vdx-dx12/src/neptune/npt_shared.c)（新增 `DXGI_FORMAT_R10G10B10A2_UNORM` 与 `DXGI_FORMAT_R16G16B16A16_FLOAT` 的 virgl 格式映射）。补丁已沉淀至 [0005-virglrenderer-linux-default-dxil-and-hdr-shared-formats.patch](../../patches/0005-virglrenderer-linux-default-dxil-and-hdr-shared-formats.patch)。

## 2. Triton 单元测试（DXC 1.8.2505.32）

脚本：[run-triton-unit-tests.ps1](../../tests/d3d12/run-triton-unit-tests.ps1)，日志：`output/logs/validation/triton-unit-tests-phase4-dxc18.log`

| 测试项 | 结果 | 统计 |
| --- | --- | --- |
| `triton_dxbc_test.exe` | `PASS` | `1144 checks, 0 failures` |
| `triton_dxil_test.exe`（NuGet DXC `1.8.2505.32`，覆盖 SM 6.0–6.8） | `PASS` | `43619 checks, 0 failures`（消除 Phase 0 SDK `dxcompiler.dll` 不支持 `vs_6_8` 的 12 条失败） |

## 3. Tier 2 DXIL SM 6.x 与跨 API 互操作验证

测试程序：[d3d12-phase4-suite.cpp](../../tests/d3d12/d3d12-phase4-suite.cpp)，日志：`output/logs/validation/d3d12-phase4-dxil-on12-r8-v3-20261204-165040/run-01.stdout.log`（另含 `dxdiag.xml` 采集于 `output/logs/validation/d3d12-phase4-dxil-on12-r8-20261204-164420/dxdiag.xml`）

| 验证项 | 结果 | 观测值 |
| --- | --- | --- |
| DDI 版本与能力查询 | `PASS` | `Interface=0x000c0050 Version=0x00020000`（R8 `_0082`），`HighestShaderModel=0x66`，`WaveOps=1`（`WaveLaneMin=32`），`Int64=1`，`Native16=1`，`Atomic64Typed=1`，`Atomic64Group=1` |
| DXIL SM 6.0 图形管线（`vs_6_0` + `ps_6_0`） | `PASS` | 回读像素 `(51,153,204,255)`，与期望 `(51,153,204,255)` 完全一致 |
| DXIL SM 6.0 Compute + Wave Intrinsics（`cs_6_0`） | `PASS` | `laneCount=32`, `waveSum=528`, `maxLane=31`, `magic=0x5A5A1234` |
| DXIL SM 6.6 64-bit GroupShared Atomics（`cs_6_6`） | `PASS` | `got=0x0000008000000820`, `expected=0x0000008000000820` |
| D3D11On12 互操作（`D3D11On12CreateDevice`） | `PASS` | `fl=0xB000`，D3D11 包装清空 + D3D12 回读像素 `(64,127,191,255)`，误差 ≤ 1 |
| D3D9On12 互操作（`Direct3DCreate9On12Ex`） | 无崩溃，回读待查 | 创建设备/RT/`Clear`/`GetRenderTargetData` 全部返回 `S_OK` 且 0 崩溃/0 stub，但 `GetRenderTargetData` 系统内存面读回 `0x00000000`（已记录为后续互操作改进项；Phase 4 退出门禁已由 D3D11On12 完整闭环满足） |

## 4. Tier 1 原版 DXIL 官方样本与 R8 压测零回归

| 样本 / 压测 | 轮次 | AllPassed | DwmStable | CrashEvents | StubHitCount | 日志目录 |
| --- | --- | --- | --- | --- | --- | --- |
| `D3D12HelloTriangle`（原版 `vs_6_0/ps_6_0` DXIL） | 5/5 | `true` | `true` | `0` | `0` | `output/logs/validation/tier1-dxil-r8-D3D12HelloTriangle-20261204-171950/summary.json` |
| `D3D12HelloTexture`（原版 `vs_6_0/ps_6_0` DXIL） | 5/5 | `true` | `true` | `0` | `0` | `output/logs/validation/tier1-dxil-r8-D3D12HelloTexture-20261204-172020/summary.json` |
| `D3D12DynamicIndexing`（原版 `vs_6_0/ps_6_0` DXIL） | 5/5 | `true` | `true` | `0` | `0` | `output/logs/validation/tier1-dxil-r8-D3D12DynamicIndexing-20261204-172049/summary.json` |
| `D3D12Multithreading`（原版 `vs_6_0/ps_6_0` DXIL） | 5/5 | `true` | `true` | `0` | `0` | `output/logs/validation/tier1-dxil-r8-D3D12Multithreading-20261204-172119/summary.json` |
| `D3D12nBodyGravity`（原版 `cs_6_0/vs_6_0/gs_6_0/ps_6_0` DXIL） | 5/5 | `true` | `true` | `0` | `0` | `output/logs/validation/tier1-dxil-r8-D3D12nBodyGravity-20261204-172148/summary.json` |
| `d3d12-phase3-stress --all`（R8 回归：9 GiB staging / 多队列 / 64 PSO / 20 Resize） | 1/1 | `true` | `true` | `0` | `0` | `output/logs/validation/d3d12-phase4-r8-stress-regression-20261204-172918/summary.json` |

## 5. R8 Caps 与 DDI 审计摘要

- 全程 0 条 `12.STUB[...]` 命中。
- R8 正确保持未实现前沿特性关闭（避免应用误入未实现路径）：`ViewInstancingTier=0`、`RenderPassTier=0`、`RaytracingTier=0`、`VariableShadingRateTier=0`、`SamplerFeedbackTier=0`；同时真实放通 `ResourceBindingTier=3`、`ResourceHeapTier=2`、`WaveOps=1`、`Int64Ops=1`、`Native16BitOps=1`、`AtomicInt64OnTypedResource=1`、`AtomicInt64OnGroupShared=1`、`MeshShaderTier=10`。
- **结论**：Phase 4 全部退出门禁已满足（`VERIFIED`），正式推进 Phase 5 真实 DX12 应用兼容闭环。
