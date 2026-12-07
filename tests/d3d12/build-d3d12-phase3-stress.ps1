$ErrorActionPreference = 'Stop'
$root   = (Join-Path $env:USERPROFILE 'Desktop\code')
$src    = Join-Path $root 'output\scripts\d3d12-phase3-stress.cpp'
$outDir = Join-Path $root 'output\build\d3d12-phase3-stress'
$logDir = Join-Path $root 'output\logs'
New-Item -ItemType Directory -Force -Path $outDir, $logDir | Out-Null

$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
$vsroot = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Workload.NativeDesktop -property installationPath
if (-not $vsroot) { throw 'Visual Studio with NativeDesktop workload not found' }

$exe = Join-Path $outDir 'd3d12-phase3-stress.exe'
$log = Join-Path $logDir 'd3d12-phase3-stress-build.log'
$cmd = "call `"$vsroot\Common7\Tools\VsDevCmd.bat`" -arch=amd64 -host_arch=amd64 -no_logo && cl.exe /nologo /O2 /MT /std:c++17 /EHsc /W3 `"$src`" d3d12.lib dxgi.lib d3dcompiler.lib user32.lib /Fe:`"$exe`" /Fo:`"$outDir\\`""
cmd /c $cmd 2>&1 | Tee-Object -FilePath $log
if ($LASTEXITCODE -ne 0) { throw "d3d12-phase3-stress build failed: $LASTEXITCODE" }
Write-Output ("BUILT=" + $exe)
