$ErrorActionPreference = 'Stop'

$desktop = Join-Path $env:USERPROFILE 'Desktop'
$rootDir = Join-Path $desktop 'DX12测试软件'
$appsDir = Join-Path $rootDir '01-真实DX12应用'
$samplesDir = Join-Path $rootDir '02-微软官方DX12示例'
$toolsDir = Join-Path $rootDir '03-自研测试与压测工具'

New-Item -ItemType Directory -Force -Path $appsDir, $samplesDir, $toolsDir | Out-Null

$wsh = New-Object -ComObject WScript.Shell

function New-Shortcut {
    param(
        [Parameter(Mandatory=$true)][string]$LinkPath,
        [Parameter(Mandatory=$true)][string]$TargetPath,
        [string]$Arguments = '',
        [string]$WorkingDirectory = '',
        [string]$Description = ''
    )
    if (-not (Test-Path -LiteralPath $TargetPath)) {
        throw "Target not found: $TargetPath"
    }
    if ([string]::IsNullOrEmpty($WorkingDirectory)) {
        $WorkingDirectory = Split-Path -Parent $TargetPath
    }
    $sc = $wsh.CreateShortcut($LinkPath)
    $sc.TargetPath = $TargetPath
    if (-not [string]::IsNullOrEmpty($Arguments)) {
        $sc.Arguments = $Arguments
    }
    $sc.WorkingDirectory = $WorkingDirectory
    $sc.IconLocation = "$TargetPath,0"
    if (-not [string]::IsNullOrEmpty($Description)) {
        $sc.Description = $Description
    }
    $sc.Save()
    Write-Output "CREATED_LNK: $LinkPath -> $TargetPath $Arguments"
}

$buildBase = Join-Path $env:USERPROFILE 'Desktop\code\output\build'
$godotExe = "$buildBase\dx12-phase5\godot\Godot_v4.4.1-stable_win64.exe"
$godotArgs = "--rendering-driver d3d12 --path $buildBase\dx12-phase5\godot-pbr-demo"
$duckExe = "$buildBase\dx12-phase5\duckstation\duckstation-qt-x64-ReleaseLTCG.exe"
$pcsx2Exe = "$buildBase\dx12-phase5\pcsx2\pcsx2-qt.exe"

# 1. Direct desktop shortcuts for the 3 verified real-world DX12 apps
New-Shortcut -LinkPath (Join-Path $desktop 'Godot 4.4 PBR Demo (DX12).lnk') `
    -TargetPath $godotExe -Arguments $godotArgs `
    -Description 'Godot 4.4.1 Forward+ 3D PBR Demo (Direct3D 12)'

New-Shortcut -LinkPath (Join-Path $desktop 'DuckStation (DX12).lnk') `
    -TargetPath $duckExe -Arguments '-bigpicture' `
    -Description 'DuckStation PS1 Emulator (Direct3D 12 BigPicture)'

New-Shortcut -LinkPath (Join-Path $desktop 'PCSX2 (DX12).lnk') `
    -TargetPath $pcsx2Exe -Arguments '-bigpicture' `
    -Description 'PCSX2 PS2 Emulator (Direct3D 12 BigPicture)'

# 2. 01-真实DX12应用
New-Shortcut -LinkPath (Join-Path $appsDir 'Godot 4.4 PBR Demo (DX12).lnk') `
    -TargetPath $godotExe -Arguments $godotArgs `
    -Description 'Godot 4.4.1 Forward+ 3D PBR Demo (Direct3D 12)'

New-Shortcut -LinkPath (Join-Path $appsDir 'DuckStation (DX12 BigPicture).lnk') `
    -TargetPath $duckExe -Arguments '-bigpicture' `
    -Description 'DuckStation (Direct3D 12 BigPicture)'

New-Shortcut -LinkPath (Join-Path $appsDir 'DuckStation (普通界面).lnk') `
    -TargetPath $duckExe `
    -Description 'DuckStation (Qt GUI, D3D12 Renderer configured)'

New-Shortcut -LinkPath (Join-Path $appsDir 'PCSX2 (DX12 BigPicture).lnk') `
    -TargetPath $pcsx2Exe -Arguments '-bigpicture' `
    -Description 'PCSX2 (Direct3D 12 BigPicture)'

New-Shortcut -LinkPath (Join-Path $appsDir 'PCSX2 (普通界面).lnk') `
    -TargetPath $pcsx2Exe `
    -Description 'PCSX2 (Qt GUI, D3D12 Renderer configured)'

# 3. 02-微软官方DX12示例 (Tier 1 DXIL SM 6.0)
$tier1Names = @(
    'D3D12HelloTriangle',
    'D3D12HelloTexture',
    'D3D12DynamicIndexing',
    'D3D12Multithreading',
    'D3D12nBodyGravity'
)
foreach ($name in $tier1Names) {
    $exe = "$buildBase\dx12-phase3\tier1\$name\$name.exe"
    New-Shortcut -LinkPath (Join-Path $samplesDir "$name.lnk") `
        -TargetPath $exe `
        -Description "Microsoft DirectX-Graphics-Samples: $name (DXIL SM 6.0)"
}

# 4. 03-自研测试与压测工具 (.cmd launchers with UTF-8 no-BOM + chcp 65001 + pause)
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Write-CmdLauncher {
    param(
        [Parameter(Mandatory=$true)][string]$CmdPath,
        [Parameter(Mandatory=$true)][string]$Content
    )
    $crlf = $Content -replace "`r?`n", "`r`n"
    [System.IO.File]::WriteAllText($CmdPath, $crlf, $utf8NoBom)
    Write-Output "CREATED_CMD: $CmdPath"
}

Write-CmdLauncher -CmdPath (Join-Path $toolsDir 'd3d12-smoke-窗口呈现.cmd') -Content @"
@echo off
chcp 65001 >nul
cd /d "$buildBase\d3d12-smoke"
echo === 运行 d3d12-smoke (--present --frames 120) ===
d3d12-smoke.exe --present --frames 120
echo.
echo 退出码: %ERRORLEVEL%
pause
"@

Write-CmdLauncher -CmdPath (Join-Path $toolsDir 'd3d12-phase3-压力测试.cmd') -Content @"
@echo off
chcp 65001 >nul
cd /d "$buildBase\dx12-phase3"
echo === 运行 d3d12-phase3-stress (--all: 9GiB Staging / 多队列 / 64 PSO / 20 Resize) ===
d3d12-phase3-stress.exe --all
echo.
echo 退出码: %ERRORLEVEL%
pause
"@

Write-CmdLauncher -CmdPath (Join-Path $toolsDir 'd3d12-phase4-DXIL与On12套件.cmd') -Content @"
@echo off
chcp 65001 >nul
cd /d "$buildBase\dx12-phase4"
echo === 运行 d3d12-phase4-suite (--require-dxil: SM 6.0/6.6 + Wave + Atomic64 + D3D11On12) ===
d3d12-phase4-suite.exe --require-dxil
echo.
echo 退出码: %ERRORLEVEL%
pause
"@

Write-CmdLauncher -CmdPath (Join-Path $toolsDir '3DMark-CLI-适配器信息.cmd') -Content @"
@echo off
chcp 65001 >nul
cd /d "C:\Program Files (x86)\Steam\steamapps\common\3DMark Demo\bin\x64"
echo === 3DMark adapter_info.exe ===
adapter_info.exe
echo.
echo === 3DMark dxinfo.exe ===
dxinfo.exe
echo.
pause
"@

# 5. README-使用说明.txt (UTF-8 with BOM for Notepad)
$utf8Bom = New-Object System.Text.UTF8Encoding($true)
$readme = @"
vDx Direct3D 12 测试软件合集说明
================================

本目录汇集了 vDx DX12 验证（Phase 0-5）中使用的全部测试软件快捷方式与启动脚本，
原始程序文件保留在 %USERPROFILE%\Desktop\code\output\build\ 下以保持自动化脚本兼容。

一、01-真实DX12应用（同时已在桌面放置常用快捷方式）
  1. Godot 4.4 PBR Demo (DX12)
     - 使用 Forward+ 3D PBR 场景与 --rendering-driver d3d12 启动
  2. DuckStation (DX12 BigPicture / 普通界面)
     - PlayStation 1 模拟器，已配置 Renderer = D3D12
     - BigPicture 模式无需游戏 ROM 即可直接进入 D3D12 界面
  3. PCSX2 (DX12 BigPicture / 普通界面)
     - PlayStation 2 模拟器，已配置 Renderer = 15 (Direct3D 12)
     - BigPicture 模式无需游戏 ISO 即可直接进入 D3D12 界面
  * 注：3DMark Demo 快捷方式已位于桌面（需登录 Steam 启动 GUI）。

二、02-微软官方DX12示例（Tier 1 原版 DXIL SM 6.0）
  - D3D12HelloTriangle   : 基础三角形渲染
  - D3D12HelloTexture    : 纹理上传与采样
  - D3D12DynamicIndexing : 动态描述符索引
  - D3D12Multithreading  : 多线程命令录制与阴影光照场景 (SquidRoom)
  - D3D12nBodyGravity    : 异步计算 + 几何着色器 10,000 粒子引力模拟

三、03-自研测试与压测工具（双击运行，结束后自动暂停查看结果）
  - d3d12-smoke-窗口呈现.cmd        : 基础烟雾测试与窗口呈现 (120 帧)
  - d3d12-phase3-压力测试.cmd       : 9 GiB Staging、多队列、64 PSO、20 次 Resize 压测
  - d3d12-phase4-DXIL与On12套件.cmd : SM 6.0/6.6 DXIL、Wave、64位原子操作与 D3D11On12 验证
  - 3DMark-CLI-适配器信息.cmd       : 3DMark CLI (adapter_info + dxinfo) 能力探测

注：Wicked Engine (%USERPROFILE%\Desktop\code\output\build\dx12-phase5\wicked\Editor_Windows.exe)
因上游 vkd3d-proton 暂不支持 ProgrammableSamplePositionsTier 导致已知不兼容，未列入默认通过项。
"@ -replace "`r?`n", "`r`n"

[System.IO.File]::WriteAllText((Join-Path $rootDir 'README-使用说明.txt'), $readme, $utf8Bom)
Write-Output "CREATED_README: $(Join-Path $rootDir 'README-使用说明.txt')"
