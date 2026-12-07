$ErrorActionPreference = 'Stop'
$root   = (Join-Path $env:USERPROFILE 'Desktop\code')
$src    = Join-Path $root 'output\scripts\d3d12-smoke.cpp'
$outDir = Join-Path $root 'output\build\d3d12-smoke'
$logDir = Join-Path $root 'output\logs'
New-Item -ItemType Directory -Force -Path $outDir, $logDir | Out-Null

if (-not (Test-Path $src)) { throw "Missing source: $src" }

$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
$vsroot = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Workload.NativeDesktop -property installationPath
if (-not $vsroot) { throw 'Visual Studio with NativeDesktop workload not found' }

$exe = Join-Path $outDir 'd3d12-smoke.exe'
$log = Join-Path $logDir 'd3d12-smoke-build.log'
$cmd = "call `"$vsroot\Common7\Tools\VsDevCmd.bat`" -arch=amd64 -host_arch=amd64 -no_logo && cl.exe /nologo /O2 /MT /std:c++17 /EHsc /W3 `"$src`" d3d12.lib dxgi.lib d3dcompiler.lib user32.lib /Fe:`"$exe`" /Fo:`"$outDir\\`""
cmd /c $cmd 2>&1 | Tee-Object -FilePath $log
if ($LASTEXITCODE -ne 0) { throw "d3d12-smoke build failed: $LASTEXITCODE" }
if (-not (Test-Path $exe)) { throw "Missing built binary: $exe" }

Write-Output ("BUILT=" + $exe)
Write-Output ("SHA256=" + (Get-FileHash -Algorithm SHA256 $exe).Hash)
