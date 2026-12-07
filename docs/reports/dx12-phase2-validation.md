# DX12 Phase 2 端到端验证报告（R3 / `_0022` DXBC）

日期：2026-12-03  
对应规划：[vdx-dx12-long-term-plan.md](../architecture/dx12-long-term-plan.md)  
补丁存档：[0004-vkd3d-proton-nvidia-dmabuf-modifier-fallback.patch](../../patches/0004-vkd3d-proton-nvidia-dmabuf-modifier-fallback.patch)

---

## 1. 结论

**Phase 2 退出门禁：`VERIFIED`**。  
在 Linux NVIDIA RTX 4060 Laptop GPU（驱动 `595.99.02`）+ Win11 x64 测试 VM（Session 1 交互桌面）上，`d3d12-smoke.exe` 在 R3（`_0022`）合同下全量跑通设备创建、监控围栏门控（`VIOGPU_CMD_GATE`）、`UPLOAD -> DEFAULT -> READBACK` 数据校验、离屏 RTV Clear 回读、`cs_5_0` Compute UAV 回读、以及 `FLIP_DISCARD` 窗口 Present + `ResizeBuffers` 上屏，DWM 稳定零崩溃。

---

## 2. Phase 2 暴露的两个 NVIDIA 宿主问题与处理结果

### 2.1 已根治：`vkd3d-proton` 线性 `dmabuf` 导出导致 DWM 导入失败并崩溃
- **复现现象（实测）**：首次运行 `--present --frames 30` 时，`vkd3d-proton` 导出 `640x480 fmt=87 mod=0x0000000000000000`（`DRM_FORMAT_MOD_LINEAR`）；随后 DWM 的 DXVK worker 报 `Failed to create dmabuf-shared resource: no usable modifier for format VK_FORMAT_B8G8R8A8_UNORM` 与 `shared: open: res_id 170 import failed (hr=0x80070057)`，导致 `dwm.exe` 崩溃重启（PID `1324 -> 3904`）。
- **根因（代码实证）**：`osy/vkd3d-proton@a8b7cd42` 的 `libs/vkd3d/resource.c` 对 `VKD3D_HEAP_FLAG_EXPORT_LINEAR_DMABUF` 强制 `VK_IMAGE_TILING_LINEAR` 且硬编码 `descriptor->drm_modifier = 0`，未启用 `VK_EXT_image_drm_format_modifier`。
- **修复**：在 `vkd3d-proton`（`device.c`、`vulkan_procs.h`、`vkd3d_private.h`、`resource.c`）启用 `VK_EXT_image_drm_format_modifier`，实现与 DXVK 同构的两轮 modifier 协商：优先检查 `DRM_FORMAT_MOD_LINEAR` 是否满足全部 usage 与 `EXPORTABLE`，不支持时回退到驱动支持的分块 modifier（NVIDIA 上协商出 `0x0300000000606014` / `0x0300000000606013`），并在 `d3d12_resource_export_dmabuf` 中通过 `vkGetImageDrmFormatModifierPropertiesEXT` 与 `VK_IMAGE_ASPECT_MEMORY_PLANE_0_BIT_EXT` 填充真实 modifier 和 plane layout。

### 2.2 已定位根因并实测记录：NVIDIA `udmabuf` 堆导入的外部内存限制（当前走 `require_host_import` -> guest sync-copy 回退）
- **独立探针实测矩阵**（[vk-udmabuf-import-probe.c](../../tests/probes/vk-udmabuf-import-probe.c)，NVIDIA 驱动 `595.99.02`）：
  - `DMA_BUF_BIT_EXT` 导入 `udmabuf`：`vkGetMemoryFdPropertiesKHR` 返回 `typeBits=0x9`（`type=0 flags=0x0` 与 `type=3 HOST_CACHED`）。`type=3` 返回 `VK_ERROR_OUT_OF_DEVICE_MEMORY (-2)` 且 NVIDIA 驱动在失败时提前关闭传入的 `fd`（已在 `memory.c` 加 `fcntl(fd, F_GETFD)` 防止 double-close）；`type=0` 虽返回 `VK_SUCCESS`，但属于非一致内存，实测 10 轮 `--headless` 中有 8 轮在 `upload_readback` 出现 64 字节（16 个 `uint32`）缓存行粒度的部分零读回。
  - `VK_EXT_external_memory_host` 导入 `mmap(udmabuf)`：`vkAllocateMemory(type=2)` 返回 `VK_ERROR_OUT_OF_DEVICE_MEMORY (-2)`（NVIDIA userptr 不接受 `udmabuf` VMA）。
  - `VK_EXT_external_memory_host` 导入 **`mmap(memfd)`**：`vkAllocateMemory(type=2, HOST_VISIBLE|HOST_COHERENT)` 返回 **`VK_SUCCESS (0)`**（完全一致、零拷贝可行）。
- **当前策略与后续路线**：
  - Phase 2 保持 `VKD3D_CONFIG=require_host_import`：NVIDIA 上 `create_heap_from_shmem` 明确失败并由客体 `npt_d3d12_heap.c` 自动降级到 sync-copy 路径（100% 缓存一致，实测 10/10 `--headless` + 5/5 `--present` 全部通过，`fence_ms=0.08–0.13 ms`）。
  - 后续若在 Phase 3/5 实测大场景上传带宽受限于 sync-copy，可将 `virglrenderer/src/neptune/npt_heap12.c` 已有的 `mmap(memfd)` 地址（`res->map + offset`）通过 `VK_EXT_external_memory_host` 导入到 NVIDIA `type=2`（需在 `vkd3d-proton` 新增对应 host-ptr 无 `ALLOW_CROSS_ADAPTER` 入口）。
- **附加环境清理**：在 [run-win11-build-test-vm.sh](../../scripts/host/run-win11-vm.sh) 中设置 `VKD3D_SHADER_CACHE_PATH=$VDX_HOST_BUILD/vkd3d-cache`，避免 `vkd3d-proton.cache` 写入工作区根目录。

---

## 3. Phase 2 最终门禁实测结果

| 验证项 | 日志目录 | 实测结果 | 结论 |
| --- | --- | --- | --- |
| `d3d12-smoke --headless` x 10 轮 | `output/logs/validation/d3d12-phase2-final-headless-20261203-144430/` | `RunCount=10`，`AllZeroExit=true`（10/10 `RESULT: PASS`），`DwmStable=true`，`CrashEvents=0`，`StubHitCount=0`，`create_heap_from_shmem` 按预期走 sync-copy 一致回退 | `VERIFIED` |
| `d3d12-smoke --present --frames 30`（每轮 30 帧 640x480 + `ResizeBuffers` 10 帧 800x600）x 5 轮 | `output/logs/validation/d3d12-phase2-final-present-20261203-144444/` | `RunCount=5`（累计 200 帧 Present + 5 次 Resize），`AllZeroExit=true`，`DwmStable=true`，`CrashEvents=0`，`StubHitCount=0`，宿主导出 25 个 `mod=0x0300000000606014/13` 共享纹理、DWM 导入 0 失败 | `VERIFIED` |
| 关键能力与同步实测 | `triton-ods.log` / `run-01.stdout.log` | `ADAPTER[0]=0x1af4:0x1050`、`FEATURE_LEVEL=0xc100` (12_1)、`SHADER_MODEL=0x51` (R3 `_0022`)、`RESOURCE_BINDING_TIER=3`、`RESOURCE_HEAP_TIER=2`、`TILED_RESOURCES_TIER=2`、`CONSERVATIVE_RAST_TIER=3`、`12.QueueGate: GATED` 实测触发、`bgra=(191,127,64,255)` 精确匹配 | `VERIFIED` |

---

## 4. 下一阶段入口

**Phase 2 已闭环，可直接进入 Phase 3（Tier 1 官方 DXBC 样本 + 8 GiB `hostmem` BAR CPU 窗口回收压测 + 强杀/Resize/TDR 稳定性加固）**。
