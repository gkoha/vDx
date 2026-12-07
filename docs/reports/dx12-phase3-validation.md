# vDx Direct3D 12 Phase 3 验证报告

- **日期**：2026-12-04
- **范围**：Phase 3（Tier 1 DXBC 官方样本、8 GiB+ staging 窗口压测、多队列跨 ring 保序、64 冷启动 PSO、连续 Resize、强杀恢复）
- **状态**：`VERIFIED`

## 1. 测试环境

- **Linux 宿主**：NVIDIA GeForce RTX 4060 Laptop GPU（驱动 `595.99.02`，8188 MiB），QEMU + `virglrenderer` + `dxvk` + `vkd3d-proton`（`neptune` @ `a8b7cd42` + [0004-vkd3d-proton-nvidia-dmabuf-modifier-fallback.patch](../../patches/0004-vkd3d-proton-nvidia-dmabuf-modifier-fallback.patch)），`VKD3D_CONFIG=require_host_import`，`VKD3D_SHADER_CACHE_PATH=vgpu/build/host/vkd3d-cache`
- **Windows 客体**：Win11 Enterprise LTSC 2024 x64（`win11-vdx`，Session 1 交互桌面），`viogpu3d` + Triton D3D12（默认 capset `0x00000081`，DDI R3 `0x000c001400020000` / `_0022`，SM 5.1 DXBC）

## 2. 压力与稳定性验证结果

测试程序：[d3d12-phase3-stress.cpp](../../tests/d3d12/d3d12-phase3-stress.cpp)（构建脚本：[build-d3d12-phase3-stress.ps1](../../tests/d3d12/build-d3d12-phase3-stress.ps1)）

| 压测项 | 结果 | 关键观测值 | 日志目录 |
| --- | --- | --- | --- |
| 8 GiB+ staging 上传与回收 | `PASS` | `total_mib=9216`, `live_window_mib=1536`（超 8 GiB BAR 累计分配 + 活跃窗口回收无死锁） | `output/logs/validation/d3d12-phase3-stress-all-20261204-144535/summary.json` |
| 多队列跨 Ring 保序 | `PASS` | `iters=20`（COPY -> COMPUTE -> DIRECT 跨队列 Fence 与读回校验） | 同上 |
| 冷启动批量 PSO 编译 | `PASS` | `count=64`, `elapsed_ms=103.0`（远低于 Windows 2s TDR 阈值） | 同上 |
| 交换链连续 Resize | `PASS` | `resizes=20`（含奇数分辨率 `513x377`，无 DWM 崩溃或黑屏） | 同上 |
| 强杀恢复（`--abrupt-kill` x3） | `PASS` | 3/3 次 `TerminateProcess` 强杀后 `virgl_render_server` 与 KMD 孤儿 gate 清理正常，DWM PID 不变，`CrashEvents=0` | `output/logs/validation/d3d12-phase3-abrupt-kill-20261204-144626/summary.json` |

## 3. Tier 1 官方 Microsoft D3D12 样本验证（5 轮启动/渲染/退出）

### 3.1 排查发现的两个重要根因

1. **上游官方样本默认编译为 SM 6.0 DXIL `.cso`**：当前 Microsoft `DirectX-Graphics-Samples` 通过 NuGet `Microsoft.Direct3D.DXC.1.8.2505.32` 以 `vs_6_0/ps_6_0/gs_6_0/cs_6_0` 编译所有 12 个 `.cso`。在 Linux 默认 `caps=0x00000081`（`dxil=0`，DDI R3 `_0022`）下，Agility SDK 1.618.3 在 `CreateGraphicsPipelineState` 阶段直接拒绝 DXIL 字节码导致 `ThrowIfFailed` 退出（`0xC0000409`）。使用 [build-dx12-tier1-dxbc-shaders.ps1](../../tests/d3d12/build-dx12-tier1-dxbc-shaders.ps1) 以 Windows SDK `fxc.exe` 重编为 SM 5.1 DXBC 后，样本立即在 R3 下完整跑通，100% 证实了该阻塞仅来自 Phase 4 待解锁的 `CAP_DXIL` 门控。
2. **Microsoft `D3D12nBodyGravity.cpp:987` 上游笔误**：`D3D12nBodyGravity` 第 114 行根据 `OPTIONS12.EnhancedBarriersSupported` 正确设置 `m_bIsEnhancedBarriersEnabled = false`，第 924 行也按该标志回退到 `ResourceBarrier()`，但第 987 行硬编码为 `if (true)`，在不支持 Enhanced Barriers 的驱动上无条件调用 `ID3D12GraphicsCommandList7::Barrier()`，导致 `m_commandList->Close()` 返回 `E_INVALIDARG`。将其修正为 `if (m_bIsEnhancedBarriersEnabled)`（[rebuild-nbody-fix.ps1](../../tests/d3d12/rebuild-nbody-fix.ps1)）后，异步 Compute + 跨队列 Fence + Geometry Shader 粒子模拟 5/5 通过。

### 3.2 5 个 Tier 1 样本实测汇总（DXBC SM 5.1，R3 `_0022`）

| 样本 | 运行轮次 | AllPassed | DwmStable | CrashEvents | StubHitCount | 日志目录 |
| --- | --- | --- | --- | --- | --- | --- |
| `D3D12HelloTriangle` | 5/5 | `true` | `true` | `0` | `0` | `output/logs/validation/tier1-tier1-dxbc-D3D12HelloTriangle-20261204-155518/summary.json` |
| `D3D12HelloTexture` | 5/5 | `true` | `true` | `0` | `0` | `output/logs/validation/tier1-dxbc-D3D12HelloTexture-20261204-155611/summary.json` |
| `D3D12DynamicIndexing` | 5/5 | `true` | `true` | `0` | `0` | `output/logs/validation/tier1-dxbc-D3D12DynamicIndexing-20261204-155641/summary.json` |
| `D3D12Multithreading` | 5/5 | `true` | `true` | `0` | `0` | `output/logs/validation/tier1-dxbc-D3D12Multithreading-20261204-155712/summary.json` |
| `D3D12nBodyGravity` | 5/5 | `true` | `true` | `0` | `0` | `output/logs/validation/tier1-dxbc-D3D12nBodyGravity-fixed-20261204-160707/summary.json` |

### 3.3 视觉渲染截图验证

- 3D 多线程阴影与光照场景（SquidRoom）：[phase3-multithreading.png](../images/phase3-multithreading.png) — 纹理、阴影、几何与窗口合成清晰无花屏。
- 异步计算 + 几何着色器粒子系统（N-Body Gravity）：[phase3-nbodygravity.png](../images/phase3-nbodygravity.png) — 10,000 粒子引力星系渲染清晰、跨队列同步正常。

## 4. 退出门禁结论

- 5 个 Tier 1 官方 DXBC 样本全部 `VERIFIED`（5/5 轮，0 崩溃，0 stub 命中，视觉画面确认）。
- 8 GiB+ staging、多队列保序、64 冷 PSO、20 次 Resize 与 3 次强杀恢复全部 `VERIFIED`。
- `dwm.exe` 全程未重启，宿主机 `virgl_render_server` 无崩溃或异常 fd 持续增长，已清理残留根目录 `vkd3d-proton.cache`。
- **结论**：Phase 3 `VERIFIED`，进入 Phase 4（DXIL SM 6.x + DDI R8 `_0082` + D3D11On12/D3D9On12）。
