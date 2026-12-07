# Windows 编译虚拟机

`win11-build.qcow2` 是原来的 Windows 测试环境，新的 `vdx-win11-compile` 是它的独立完整克隆。克隆机由系统 libvirt 管理，域 XML 显式使用宿主机 `/usr/bin/qemu-system-x86_64`，因此不会使用 `output/build/prefix/bin/qemu-system-x86_64` 的实验版本。

## 创建和管理

首次创建（源虚拟机必须关闭）：

```bash
output/scripts/clone-win11-compile-vm.sh up
```

这个命令会在 `output/build/win11-x64/compile-vm/` 生成独立的 qcow2、UEFI 变量、libvirt XML 和校验信息，然后定义并启动域。日常操作：

```bash
output/scripts/clone-win11-compile-vm.sh status
output/scripts/clone-win11-compile-vm.sh start
output/scripts/clone-win11-compile-vm.sh shutdown
```

需要强制停止时才使用 `destroy`。`undefine` 只删除 libvirt 定义，克隆磁盘仍会保留。

## 远程访问

克隆机继续使用 Windows 内部地址 `10.0.2.15`，宿主端口与原测试机分开：

| 服务 | 原测试机 | 编译克隆机 |
| --- | ---: | ---: |
| SSH | `127.0.0.1:2222` | `127.0.0.1:3222` |
| SMB | `127.0.0.1:1445` | `127.0.0.1:3445` |

`win_src` 只挂载编译机的 `code` 共享，使用 systemd automount 自动建立连接；测试机不提供该挂载。编译机的源代码副本在克隆时冻结；需要同步时可以通过新 SSH 端口在 Windows 内执行 Git 操作：

```bash
ssh -i ~/.ssh/vdx_win11_ed25519 -p 3222 zgh@127.0.0.1
```

### `win_src` 自动挂载恢复

如果宿主先开机、编译 VM 后启动，桌面索引进程可能在 Windows SMB 尚未就绪时反复访问 `win_src`。原配置会因挂载次数限制出现 `mount-start-limit-hit`，随后即使 VM 已经启动，自动挂载也不会自行恢复。

2026-11-13 更新的配置脚本可复用已保存的凭据，安装持久修复。已配置过 SMB 的宿主执行一次：

```bash
sudo output/scripts/configure-win11-smb-automount.sh --reuse-credentials
```

该命令只需宿主 sudo 密码；不会重新询问或输出 Windows SMB 密码。它为 `home-zgh-Desktop-code-vDx-win_src.mount` 安装 `50-vdx-retry.conf`，设置 `StartLimitIntervalSec=0`，清除 mount/automount 的失败状态并启动 automount。规则写入 `/etc/systemd/system/`，宿主重启后仍有效；只影响这个挂载。

编译 VM 的 SMB 服务就绪后，访问目录会触发挂载：

```bash
output/scripts/mount-win11-source-smb.sh mount
ls win_src/src
findmnt -M win_src -t cifs
```

首次配置、尚无 `/etc/samba/credentials-win11-vdx` 的宿主，运行相同配置脚本但不加 `--reuse-credentials`，按提示输入 Windows SMB 密码。不要在 `win_src` 未挂载时创建源码目录或复制文件。

2026-11-13 已安装并验证：mount 为 `active (mounted)`，automount 为 `active (running)`，mount 的 `StartLimitIntervalUSec=0`。`win_src/src` 已能列出 `build-mesa`、`kvm-guest-drivers-windows`、`neptune-protocol` 和 `virtio-win-mesa`；尚未进行宿主重启后的复测。

Windows 克隆了原机的 OpenSSH 主机密钥。如果两台 VM 同时长期使用，首次进入编译机后建议在管理员 PowerShell 中重新生成克隆机的主机密钥：

```powershell
Remove-Item C:\ProgramData\ssh\ssh_host_* -Force
& $env:WINDIR\System32\OpenSSH\ssh-keygen.exe -A
Restart-Service sshd
```

## 资源和连接

默认配置为 12 vCPU、24 GiB 内存、Q35、OVMF Secure Boot、软件 TPM 2.0、e1000e 网卡和 VNC。可以在运行脚本前通过 `WIN11_COMPILE_VCPUS`、`WIN11_COMPILE_MEMORY_KIB`、`WIN11_COMPILE_SSH_HOST_PORT` 或 `WIN11_COMPILE_SMB_HOST_PORT` 调整生成的 XML。

默认连接是 `qemu:///system`，编译 VM 使用宿主系统 QEMU 的内置 user networking，并通过 `-netdev user`/`-device e1000e` 转发 SSH/SMB 端口。这样不依赖 `passt` 或其 UNIX socket；固定的客体地址仍为 `10.0.2.15`。若需要改回用户会话，可设置 `LIBVIRT_URI=qemu:///session`；该会话同样使用宿主系统 QEMU。
