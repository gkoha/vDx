# Triton / Neptune Win11 x64 当前问题记录

更新日期：2026-11-13（更新 SMB 修复及 D3D11 交互会话测试结果）

## 当前状态

- **已解决：VNC 黑屏和 DWM 循环崩溃。** 在 NVIDIA RTX 4060 上，Win11 测试虚拟机现在能显示 1024x768 的锁屏画面，`dwm.exe` 自开机起稳定运行，15 分钟内 0 次应用崩溃。截图：[`win11-nvidia-modifier-fix-20261112.png`](../reports/screenshots/win11-nvidia-modifier-fix-20261112.png)。
- **已验证：普通应用的 D3D11 设备与纹理创建。** 2026-11-13 在测试 VM 的交互式会话 1 中连续运行 smoke 5 次，VirtIO `1af4:1050` 的 `D3D11CreateDevice` 与 `CreateTexture2D` 均返回 `S_OK`，Feature Level 为 11.1；完整绘制与 Present 尚未验证。详见 [测试报告](../reports/d3d11-validation-20261113-104931.md)。
- 修复只改了 Linux 宿主的三个仓库（DXVK、virglrenderer、QEMU），改动未提交，补丁在 `output/patches/`。Windows 侧 UMD/KMD 没有改动，也没有重新编译。

## 根因：NVIDIA 不能渲染到线性 dmabuf

客体 UMD 创建 DWM 的主表面（primary）和共享纹理时，会带上 `LINEAR_EXPORT` 标志，要求宿主 DXVK 用 `DRM_FORMAT_MOD_LINEAR` 导出 dmabuf，因为 QEMU 的 scanout 导入路径不传 modifier。

NVIDIA 驱动对 `B8G8R8A8_UNORM` 报告的线性 modifier 不带 `COLOR_ATTACHMENT` 能力（`tilingFeatures=0x1dc03`，分块 modifier 为 `0x1dd83`），所以带渲染目标用途的线性导出没有任何可用 modifier。Intel 核显的线性 modifier 支持渲染目标，没有这个问题。探测结果在 [`vk-dmabuf-modifier-probe-nvidia.log`](../logs/vk-dmabuf-modifier-probe-nvidia.log)。

失败链路：

1. DXVK 报 `no usable modifier for format VK_FORMAT_B8G8R8A8_UNORM`，主表面的 `CreateTexture2D` 失败。
2. UMD 的 `tritonSetCreateError` 把这个失败统一报成 `E_OUTOFMEMORY`。
3. DWM 把它当成内存耗尽，以 `0xc00001ad`（`STATUS_FATAL_MEMORY_EXHAUSTION`）退出，约每 2.5 秒重启一次。
4. 主表面从未建成，客体从未发出有效的 `SET_SCANOUT_BLOB`，VNC 一直显示 `Display output is not active.`。

## 修复内容

| 补丁 | 仓库 | 作用 |
|---|---|---|
| [`0001-dxvk-...`](../patches/0001-dxvk-dmabuf-linear-export-fallback-to-driver-modifiers.patch) | DXVK | 线性导出没有可用 modifier 时，退回驱动支持的分块 modifier，并打一条 warn |
| [`0002-virglrenderer-...`](../patches/0002-virglrenderer-neptune-publish-export-modifier.patch) | virglrenderer | 把导出 dmabuf 的 modifier 从 Neptune worker 经 render server 协议传到 proxy，并通过 `virgl_renderer_export_query` 报告 |
| [`0003-qemu-...`](../patches/0003-qemu-virtio-gpu-import-blob-scanout-with-modifier.patch) | QEMU | 创建 blob 资源时查询 modifier，scanout 用 EGL 导入 dmabuf 时带上它 |

`0002` 改了 render server 和 proxy 之间的回复结构，`libvirglrenderer.so` 和 `virgl_render_server` 必须来自同一次构建。重编命令不变：`output/scripts/build-linux-host.sh`。

修复后的宿主日志显示主表面以分块 modifier 导出：`shared: exported blob_id=… 1024x768 fmt=87 mod=0x0300000000606014`，QEMU 收到 `SET_SCANOUT_BLOB … w 1024, h 768`。NVIDIA EGL 可以导入这个 modifier，见 [`egl-dmabuf-modifier-probe.log`](../logs/egl-dmabuf-modifier-probe.log)。

## 已验证：D3D11 smoke 测试

此前记录的 `D3D11CreateDevice: 0x80004005` 是测试方法造成的，不能说明驱动有问题。SSH 命令运行在 Windows 的会话 0，这个会话没有显示设备：smoke 程序打印的 `display devices:` 列表是空的，UMD 随后报 `virtgpu: no PCI device matching PCI\VEN_1AF4&DEV_1050`，因为它靠 `EnumDisplayDevices` 找显卡。修复前后通过 SSH 运行的结果相同。

2026-11-13 通过 SSH 创建一次性交互式计划任务，在用户已登录的会话 1 中完成了 5 次 smoke 和 dxdiag。VirtIO 适配器的设备、纹理创建全部成功，dxdiag 报告 DDI 11.1、WDDM 2.2。测试约 18 秒内没有应用崩溃记录，DWM PID 未变化；宿主存在 `Cannot relocate image` 错误，见下文遗留问题。计划任务已清理。原始日志保存在 `output/logs/d3d11-validation-20261113-104931/`。

手动复测仍需在登录后的桌面会话里运行：

1. 用 VNC 连接 `127.0.0.1:5901`，登录 Windows。
2. 双击 `桌面\code\output\build\d3d11-smoke\run-d3d11-smoke.cmd`。
3. 结果写入测试 VM 的 `桌面\code\output\logs\d3d11-smoke-interactive.log`，宿主通过 `ssh win11-vdx` 采集；`win_src` 只对应编译 VM，不能用于读取测试 VM 的日志。

通过标准是 `adapter[0]: vendor=0x1af4 device=0x1050` 下的 `D3D11CreateDevice` 和 `CreateTexture2D` 都返回 `S_OK`。

## 遗留问题

- **交互测试期间出现 `DxvkContext: Cannot relocate image`。** 2026-11-13 的宿主采集窗口中记录了 286 条该主错误行，来自 renderer 进程 59977，usage 从 `0x17` 请求为 `0x80`。本次 VirtIO 设备与纹理创建测试通过，但还未验证完整绘制、像素回读和 Present，也未确认该错误的根因。详见 [测试报告](../reports/d3d11-validation-20261113-104931.md)。
- **`A8_UNORM` 共享纹理仍然失败。** LogonUI 请求过一张 `VK_FORMAT_A8_UNORM` 的共享纹理，NVIDIA 对这个格式不报告任何 DRM modifier，DXVK 仍报 `no usable modifier`。锁屏画面没有受影响；登录后的桌面是否受影响还没观察。
- **Intel 核显上 DWM 报另一个错误。** 用 Intel（`renderD128`）做对照时没有 modifier 错误，但 DWM 每 2.5 分钟左右以 `0x889800b0`（DWM 无法创建图形设备）退出一次，画面也没有激活。这次没有继续查，默认配置用的是 NVIDIA。
- **UMD 把所有创建失败都报成内存不足。** 这让本次问题在客体侧表现为内存耗尽，掩盖了真实原因。排查类似问题时应先看宿主的 DXVK 日志。
- **已修复：SMB 挂载连续失败导致自动挂载停用。** 2026-11-13 确认，Windows 尚未就绪时索引进程反复访问 `win_src`，触发 `mount-start-limit-hit`。已执行 `sudo output/scripts/configure-win11-smb-automount.sh --reuse-credentials`，为该 mount 单元安装持久配置 `StartLimitIntervalSec=0`，清除失败状态并恢复 automount。实测 mount 为 `active (mounted)`、automount 为 `active (running)`，`win_src/src` 可读取四个 Windows 源码仓库目录。配置仍使用编译 VM 的 `3445` 端口；尚未进行宿主重启后的复测。操作说明见 [`win11-compile-vm.md`](win11-compile-vm.md#win_src-自动挂载恢复)。
- **宿主源码落后于远端分支。** QEMU 落后 25 个提交、virglrenderer 和 Neptune protocol 各落后 2 个，情况与之前相同，这次没有合入。
- **KMD 打包路径不一致。** 实际产物在 `win11-kmd\viogpu\Install\Win11\amd64`，`build-win11-driver.cmd` 和 `install-win11-driver.cmd` 查找的路径多一层 `viogpu3d`。尚未修改。
- `kvm-guest-drivers-windows` 的 `viogpu_adapter.cpp` 和 `build-mesa` 的 `build.cmd` 有未提交的本地改动，属于之前的构建工作。

## 排查用的工具和日志

- `output/scripts/vk-dmabuf-modifier-probe.c`：列出每个 Vulkan 设备对各格式支持的 DRM modifier 及导出能力。
- `output/scripts/egl-dmabuf-modifier-probe.c`：列出某个 render node 的 EGL 可导入的 modifier。
- `output/scripts/dwm-eh-stacks.cdb`：在客体里用 cdb 附加 `dwm.exe`，抓 Triton 的调试输出和异常栈。
- 宿主 renderer 输出进入 `journalctl --user -u vdx-win11-test.service`；DXVK 另写 `virgl_render_server_d3d11.log`，位置是 QEMU 的工作目录。
- 2026-11-11 修复前的日志归档在 `output/logs/archive/`。
