# vDx Direct3D 12 Phase 5 验证报告

- **日期**：2026-12-05
- **结论**：`VERIFIED`
- **路线图参考**：[vdx-dx12-long-term-plan.md](../architecture/dx12-long-term-plan.md)
- **宿主配置**：Linux x86_64，NVIDIA GPU（8188 MiB 显存），`virglrenderer`（Linux 默认开启 `CAP_DXIL`，`caps=0x000000c1`，无需环境变量覆盖），`vkd3d-proton`（包含 NVIDIA DRM modifier 回退与 fd 保护补丁），`dxvk`，`qemu`
- **客体配置**：Windows 11 x64 LTSC 26100（`win11-vdx`，Session 1 交互桌面，`dwm.exe` PID `1316`，`explorer.exe` PID `7520`），测试签名版 `neptune_umd.dll`（`DDI R8 0x000c005000020000`，`FL 12_1`，`SM 6.6`，`dxil=1`），已合入 Triton 可呈现格式伴随纹理过滤补丁（`0006`）

---

## 1. 总结

Phase 5 完成了 Tier 3 真实 Direct3D 12 应用验证、定位并修复了 Godot 4.4.1 Forward+ 暴露的客体 UMD 资源分配缺陷、执行了连续 15 分钟（910 秒）3D PBR 耐久烤机且零显存/句柄泄漏、对三款不同真实 D3D12 应用分别完成了 3/3 可重复启动-渲染-正常关闭验证，并在清理临时诊断日志后完成了全量 Tier 0–2 回归测试。

Phase 5 所有准出条件均已满足：

| 门禁项 | 目标要求 | 实测结果 | 状态 |
|---|---|---|---|
| 不同真实 D3D12 应用数量 | >= 3 款不同应用正常渲染并干净退出 | 已验证 3 款：Godot 4.4.1 Forward+ PBR、DuckStation 0.1-12870、PCSX2 v2.8.2（均通过 3/3 重复周期与人工目视截图确认） | `PASS` |
| 连续耐久稳定性测试 | >= 15 分钟连续 3D 负载，显存/FD 稳定，DWM 正常 | Godot 4.4.1 PBR 连续运行 15 分钟（910 秒）：渲染 3120+ 帧，第 1–14 分钟宿主显存稳定在 `922 MiB`，退出后回收至 `792 MiB`，`max_dmabuf_fds=69`，`dwm_pid=1316`，`CrashEvents=0` | `PASS` |
| 客体/宿主崩溃与 DWM 稳定性 | 0 崩溃，DWM PID 保持不变 | 整个 Phase 5 验证周期内 `dwm.exe` PID `1316` 始终不变；所有应用运行及回归测试 `CrashEvents=0` | `PASS` |
| Tier 0–2 回归测试 | 合入 Phase 5 UMD 补丁后零回归 | `d3d12-smoke`（5x headless、3x present）、`d3d12-phase4-suite`（DXIL SM 6.0/6.6 + D3D11On12）、未修改 DXIL 版 `D3D12Multithreading`（2x）与 `D3D12nBodyGravity`（2x）全部 PASS | `PASS` |

---

## 2. Phase 5 根因修复（客体 UMD）

### Godot Engine 4.4.1 Forward+ 下暴露的问题

Godot 4.4.1（`--rendering-driver d3d12`）最初在 Forward+ 渲染器初始化阶段失败，并在丢弃资源句柄时触发宿主 `virgl_render_server` worker SIGSEGV。

- **根因**：在 `win_src/src/virtio-win-mesa/src/virtio/neptune/triton/tritonResource12.c` 中，`t12CreateHeapAndResourceCore()` 会为所有单 mip、非 MSAA 且带有 `D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET` 标志的 2D 纹理急切创建带有 `SHARED | ALLOW_DISPLAY | EXPORT_LINEAR_DMABUF` 属性的显示伴随纹理。Godot 会以 typeless `RT | UAV` 纹理形式分配内部 G-buffer 与后处理缓冲（`DXGI_FORMAT_R8G8B8A8_TYPELESS` `fmt=27`、`DXGI_FORMAT_R16G16B16A16_TYPELESS` `fmt=9`，`flags=0x5`）。在 NVIDIA Vulkan 下，`vkAllocateMemory` 拒绝了这类 typeless `RT | UAV` 外部内存伴随纹理的分配请求（`vr=-2`），导致 Triton 销毁了原本成功的原生 `r->pResource` 并返回资源创建失败。
- **修复方案**：补丁已归档至 [0006-triton-limit-eager-rt-companion-to-presentable-formats.patch](../../patches/0006-triton-limit-eager-rt-companion-to-presentable-formats.patch)：
  1. 新增 `t12IsPresentableFormat()`，将急切显示伴随纹理创建限制在可呈现的非 typeless DXGI 格式（`R8G8B8A8_UNORM[_SRGB]`、`B8G8R8A8_UNORM[_SRGB]`、`R10G10B10A2_UNORM`、`R16G16B16A16_FLOAT`）。
  2. 为仅用于拷贝呈现的伴随纹理描述符移除 `D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS` 标志。
- **构建与部署**：通过 [build-win11-guest.sh](../../scripts/guest/build-guest.sh) 在编译 VM（`win11-vdx-compile`）重新编译并测试签名，再通过 [deploy-win11-test.sh](../../scripts/guest/deploy-test.sh) 部署至测试 VM（`win11-vdx`）。

---

## 3. Tier 3 真实 Direct3D 12 应用验证

### 3.1 已验证应用（3/3 可重复启动 / 渲染 / 干净退出）

| 序号 | 应用 | 负载与运行模式 | 周期 | ExitCode | CleanClose | DwmStable | CrashEvents | Stub 命中 | 截图 | 验证日志 |
|---|---|---|---|---|---|---|---|---|---|---|
| 1 | **Godot Engine 4.4.1** | Forward+ 3D PBR（`--rendering-driver d3d12`：金属环面、16 个 PBR/自发光物体、方向光与动态点光源阴影、程序天空、SSAO、ACES 色调映射、辉光、MSAA 3D） | 3/3（外加 15 分钟烤机） | `0` | `true` | `true` | `0` | `0` | [phase5-godot44-pbr-d3d12.png](../images/phase5-godot44-pbr-d3d12.png) | `output/logs/validation/tier1-phase5-godot44-3x-20261205-233844/summary.json` |
| 2 | **DuckStation 0.1-12870** | 原生 D3D12 PlayStation 1 模拟器（`-bigpicture`，`Renderer = D3D12`，Qt6 + ImGui + DXC，`1600x1218` `fmt=28` 交换链） | 3/3 | `0` | `true` | `true` | `0` | 5 次/轮（可选 `PipelineLibrary`） | [phase5-duckstation-d3d12.png](../images/phase5-duckstation-d3d12.png) | `output/logs/validation/tier1-phase5-duckstation-3x-20261205-233911/summary.json` |
| 3 | **PCSX2 v2.8.2** | 原生 D3D12 PlayStation 2 模拟器（`-bigpicture`，`Renderer = 15`，内置 Agility SDK `D3D12/`，GS D3D12 + Qt6 + ImGui） | 3/3 | `0` | `true` | `true` | `0` | 3–6 次/轮（可选 `PipelineLibrary`） | [phase5-pcsx2-d3d12.png](../images/phase5-pcsx2-d3d12.png) | `output/logs/validation/tier1-phase5-pcsx2-3x-20261205-233937/summary.json` |

通过 QEMU monitor 截取的 1920x1440 原生分辨率画面目视核验，三款应用均清晰、无花屏地完成了 Direct3D 12 渲染呈现。

### 3.2 辅助商业工具与兼容性诊断

- **3DMark Demo CLI 探测工具（`VERIFIED`）**：
  - `adapter_info.exe`（`output/logs/validation/d3d12-phase5-3dmark-adapter-info-20261205-230200/summary.json`）与 `dxinfo.exe`（`output/logs/validation/d3d12-phase5-3dmark-dxinfo-20261205-230723/summary.json`）均正常完成，准确识别出 `Red Hat VirtIO GPU 3D controller`、Shader Model `6.6`、`meshShaderTier: 10` 及 `localVideoMemoryBudget: 7887299892`。（`3DMark.exe` 图形界面需要交互登录 Steam 客户端，因此不纳入无人值守自动化测试。）
- **Wicked Engine v0.72.156（`上游特性不兼容，已定位根因`）**：
  - 成功在 `Red Hat VirtIO GPU 3D controller` 上创建 `GraphicsDevice_DX12`、加载 800 个内置着色器并呈现 8 帧后，触发 `ID3D12GraphicsCommandList::Close() failed (0x80004005)` -> `DXGI_ERROR_INVALID_CALL`（`output/logs/validation/tier1-phase5-wicked-d3d12-20261205-233117/summary.json`、[phase5-wicked-d3d12.png](../images/phase5-wicked-d3d12.png)）。
  - 使用 D3D12 调试层（`dx12 debugdevice`，`output/logs/validation/tier1-phase5-wicked-debuglayer-20261205-233423/triton-ods.log`）精确定位原因：
    - `EXECUTION ERROR #1214: RENDER_PASS_UNSUPPORTED_RESOLVE`：Wicked Engine 在 `BeginRenderPass` 的 `ENDING_ACCESS_RESOLVE` 中传入非空 `SrcRect`，而 `vkd3d-proton`（`vkd3d-proton/libs/vkd3d/device.c:10295`）上报 `ProgrammableSamplePositionsTier == NOT_SUPPORTED`，被 Windows `d3d12core.dll` 直接拒绝。
    - `EXECUTION ERROR #728: SET_RENDER_TARGETS_INVALID`：在 `OPTIONS19::MismatchingOutputDimensionsSupported == FALSE` 环境下，Wicked Engine 同时绑定了 6 切片 cubemap RTV（`as:6`）与 1 切片 DSV（`as:1`）。
    - 即使在应用触发 device removal 后，`DwmStable` 仍为 `true` 且 `CrashEvents=0`。

---

## 4. 15 分钟连续耐久烤机（Godot 4.4.1 Forward+ PBR）

- **遥测日志**：`output/logs/validation/phase5-godot-15min-telemetry-20261205-231537.log`
- **执行汇总**：`output/logs/validation/tier1-phase5-godot44-15min-soak-20261205-231537/summary.json`

| 分钟 | 宿主 GPU 显存 (MiB) | `virgl_render_server` Worker 数 | 最大 dmabuf FD 数 | 客体 `dwm.exe` PID | 备注 |
|---:|---:|---:|---:|---:|---|
| 1 | 922 | 21 | 69 | 1316 | 3D PBR 稳定渲染（`fps=3..4`） |
| 5 | 922 | 21 | 69 | 1316 | 显存与 FD 零增长 |
| 10 | 922 | 21 | 69 | 1316 | 显存与 FD 零增长 |
| 14 | 922 | 21 | 69 | 1316 | 累计渲染 3120+ 帧，无性能衰减 |
| 15（退出后） | 792 | 19 | 69 | 1316 | 正常关闭（`ExitCode=0`，`CleanClose=true`，显存回收 `-130 MiB`，Worker `-2`） |

- **结果**：`AllPassed=true`、`DwmStable=true`、`CrashEvents=0`、`StubHitCount=0`。

---

## 5. 最终 Tier 0–2 回归测试与清理后复验

在默认开启 Linux DXIL R8 的宿主（`caps=0x000000c1`，无环境变量覆盖）及部署 `0006-triton-limit-eager-rt-companion-to-presentable-formats.patch` 的客体驱动上执行全量回归：

| 层级 | 测试项 | 轮次 | 结论 | 关键证据 | 日志目录 |
|---|---|---:|---|---|---|
| Tier 0 | `d3d12-smoke.exe --headless` | 5 | `PASS` | `AllZeroExit=true`，`FL 0xc100`，`SM 0x66`，`StubHitCount=0`，`CrashEvents=0` | `output/logs/validation/d3d12-phase5-reg-smoke-headless-20261205-234033/summary.json` |
| Tier 0 | `d3d12-smoke.exe --present --frames 30` | 3 | `PASS` | `AllZeroExit=true`，`STAGE[present]: PASS frames=30+10`，`StubHitCount=0`，`CrashEvents=0` | `output/logs/validation/d3d12-phase5-reg-smoke-present-20261205-234046/summary.json` |
| Tier 2 | `d3d12-phase4-suite.exe --require-dxil` | 1 | `PASS`（DXIL + D3D11On12） | `dxil_gfx_sm60` PASS，`dxil_wave_cs60` PASS（`laneCount=32 waveSum=528 maxLane=31`），`dxil_atomic64_cs66` PASS（`0x0000008000000820`），`d3d11on12` PASS（`64,127,191,255`），`StubHitCount=0`，`CrashEvents=0`（`d3d9on12` 回读 `0x00000000` 为既有已知项） | `output/logs/validation/d3d12-phase5-reg-dxil-on12-20261205-234058/summary.json` |
| Tier 1 (DXIL) | `D3D12Multithreading.exe`（未修改） | 2 | `PASS` | `AllPassed=true`，`CleanClose=true`，`ExitCode=0`，`StubHitCount=0`，`CrashEvents=0` | `output/logs/validation/tier1-phase5-reg-multithreading-dxil-20261205-234105/summary.json` |
| Tier 1 (DXIL) | `D3D12nBodyGravity.exe`（未修改） | 2 | `PASS` | `AllPassed=true`，`CleanClose=true`，`ExitCode=0`，`StubHitCount=0`，`CrashEvents=0` | `output/logs/validation/tier1-phase5-reg-nbody-dxil-20261205-234122/summary.json` |
| 清理后复验 | `d3d12-smoke.exe --present --frames 15` | 1 | `PASS` | 移除 `vkd3d-proton`（`memory.c`、`resource.c`）临时 `ERR()` 调试日志并重新编译安装 `libvkd3d-proton-d3d12.so` 后复验通过 | `output/logs/validation/d3d12-phase5-post-cleanup-smoke-20261205-234235/summary.json` |

---

## 6. 代码变更与补丁汇总

Phase 1–5 的全部 DX12 启用与修复补丁均已归档在 `output/patches/`：

1. [0004-vkd3d-proton-nvidia-dmabuf-modifier-fallback.patch](../../patches/0004-vkd3d-proton-nvidia-dmabuf-modifier-fallback.patch) — `vkd3d-proton`：共享 NVIDIA dmabuf 导出支持 `VK_EXT_image_drm_format_modifier` 回退、针对 NVIDIA 失败时关闭 fd 行为增加 `fcntl(F_GETFD)` 保护，并将 `munmap` 顺序调整至 `vkFreeMemory` 之后。移除临时 `ERR()` 调试日志后与工作区 diff 逐字节一致。
2. [0005-virglrenderer-linux-default-dxil-and-hdr-shared-formats.patch](../../patches/0005-virglrenderer-linux-default-dxil-and-hdr-shared-formats.patch) — `virglrenderer`：在 Linux 宿主 `d3d12_state == 2` 时默认启用 `NPT_CAP_DXIL`（`caps=0x000000c1`，保留 `NPT_CAPSET_CAPS` 覆盖能力），并补充 `R10G10B10A2_UNORM` 与 `R16G16B16A16_FLOAT` 共享格式映射。
3. [0006-triton-limit-eager-rt-companion-to-presentable-formats.patch](../../patches/0006-triton-limit-eager-rt-companion-to-presentable-formats.patch) — `virtio-win-mesa`（Triton UMD）：将急切显示伴随纹理限制为可呈现非 typeless DXGI 格式，并移除仅用于拷贝的伴随纹理上的 `ALLOW_UNORDERED_ACCESS` 标志。

---

## 7. 已知非阻塞限制

1. **`D3D9On12` 回读为零（`0x00000000`）**：`Direct3DCreate9On12` 初始化与呈现无崩溃、无 stub 报错，但 `GetRenderTargetData` 回读像素全零（自 Phase 4 起记录；`D3D11On12` 已通过验证）。
2. **可选 `PipelineLibrary` DDI Stub**：DuckStation 与 PCSX2 会查询 `ID3D12PipelineLibrary`（`pfnCreatePipelineLibrary` 等），触发 Triton 的优雅降级 stub（返回 `E_NOTIMPL`/空），应用自动回退至标准 PSO 创建，不影响功能或画面。
3. **NVIDIA Host-Import Shmem 回退**：NVIDIA Vulkan 驱动不支持在 host-visible 内存类型上导入 `VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT`，因此 `create_heap_from_shmem` 会平稳回退至 Triton 的 CPU 共享内存同步拷贝路径。
4. **Wicked Engine 与 `ProgrammableSamplePositionsTier`**：上游 `vkd3d-proton` 上报 `D3D12_PROGRAMMABLE_SAMPLE_POSITIONS_TIER_NOT_SUPPORTED`；要求在 `BeginRenderPass` MSAA resolve 中使用非空 `SrcRect` 的应用（如 Wicked Engine v0.72.156）会被 Windows `d3d12core.dll` 拒绝。
