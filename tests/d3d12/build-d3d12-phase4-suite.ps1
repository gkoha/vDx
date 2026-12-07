$ErrorActionPreference = 'Stop'
$root   = (Join-Path $env:USERPROFILE 'Desktop\code')
$src    = Join-Path $root 'output\scripts\d3d12-phase4-suite.cpp'
$outDir = Join-Path $root 'output\build\dx12-phase4'
$exe    = Join-Path $outDir 'd3d12-phase4-suite.exe'
New-Item -ItemType Directory -Force -Path $outDir | Out-Null

$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
$vsroot = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Workload.NativeDesktop -property installationPath
if (-not $vsroot) { throw 'Visual Studio with NativeDesktop workload not found' }

$cmd = "call `"$vsroot\Common7\Tools\VsDevCmd.bat`" -arch=amd64 -host_arch=amd64 -no_logo && cl.exe /nologo /O2 /MT /std:c++17 /EHsc `"$src`" /Fe:`"$exe`" /Fo:`"$outDir\\`" d3d12.lib dxgi.lib d3d11.lib user32.lib ole32.lib"
cmd /c $cmd
if ($LASTEXITCODE -ne 0) { throw "cl.exe failed ($LASTEXITCODE)" }

$nugetDxcDir = Get-ChildItem (Join-Path $root 'output\build\DirectX-Graphics-Samples') -Recurse -Filter 'dxcompiler.dll' -ErrorAction SilentlyContinue |
    Where-Object { $_.FullName -match '\\x64\\dxcompiler\.dll$' } |
    Sort-Object FullName -Descending | Select-Object -First 1 -ExpandProperty DirectoryName
if ($nugetDxcDir) {
    Copy-Item -Force (Join-Path $nugetDxcDir 'dxcompiler.dll') (Join-Path $outDir 'dxcompiler.dll')
    if (Test-Path (Join-Path $nugetDxcDir 'dxil.dll')) {
        Copy-Item -Force (Join-Path $nugetDxcDir 'dxil.dll') (Join-Path $outDir 'dxil.dll')
    }
    Write-Output "Bundled DXC from $nugetDxcDir"
}

Write-Output "BUILT=$exe"
