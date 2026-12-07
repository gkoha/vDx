$ErrorActionPreference = 'Stop'
$root   = (Join-Path $env:USERPROFILE 'Desktop\code')
$triton = Join-Path $root 'src\virtio-win-mesa\src\virtio\neptune\triton'
$npt    = Join-Path $root 'src\virtio-win-mesa\src\virtio\neptune'
$outDir = Join-Path $root 'output\build\triton-tests'
$logDir = Join-Path $root 'output\logs'
New-Item -ItemType Directory -Force -Path $outDir, $logDir | Out-Null

$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
$vsroot = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Workload.NativeDesktop -property installationPath
if (-not $vsroot) { throw 'Visual Studio with NativeDesktop workload not found' }

# Locate dxcapi.h / dxcompiler.dll / dxil.dll (prefer newer NuGet DXC if available, else Windows Kits)
$dxcHeader = Get-ChildItem 'C:\Program Files (x86)\Windows Kits\10\Include\*\um\dxcapi.h' -ErrorAction SilentlyContinue |
    Sort-Object FullName -Descending | Select-Object -First 1
$nugetDxcBin = Get-ChildItem (Join-Path $root 'output\build\DirectX-Graphics-Samples') -Recurse -Filter 'dxcompiler.dll' -ErrorAction SilentlyContinue |
    Where-Object { $_.FullName -match '\\x64\\dxcompiler\.dll$' } |
    Sort-Object FullName -Descending | Select-Object -First 1
$dxcBin = if ($nugetDxcBin) {
    $nugetDxcBin
} else {
    Get-ChildItem 'C:\Program Files (x86)\Windows Kits\10\bin\*\x64\dxcompiler.dll' -ErrorAction SilentlyContinue |
        Sort-Object FullName -Descending | Select-Object -First 1
}
$dxilConv = Test-Path "$env:WINDIR\System32\dxilconv.dll"
Write-Output ("dxcapi.h=" + ($(if ($dxcHeader) { $dxcHeader.FullName } else { 'NOT_FOUND' })))
Write-Output ("dxcompiler.dll=" + ($(if ($dxcBin) { $dxcBin.FullName } else { 'NOT_FOUND' })))
Write-Output ("dxilconv.dll=" + $dxilConv)

# 1. Build & run triton_dxbc_test.exe
$dxbcExe = Join-Path $outDir 'triton_dxbc_test.exe'
$dxbcLog = Join-Path $logDir 'triton-dxbc-test.log'
$dxbcCmd = "call `"$vsroot\Common7\Tools\VsDevCmd.bat`" -arch=amd64 -host_arch=amd64 -no_logo && cl.exe /nologo /O2 /MT /std:c11 /I`"$triton`" /I`"$npt`" `"$triton\tests\tritonDxbcTest.c`" /Fe:`"$dxbcExe`" /Fo:`"$outDir\\`" && `"$dxbcExe`""
Write-Output '=== Building and running triton_dxbc_test ==='
cmd /c $dxbcCmd 2>&1 | Tee-Object -FilePath $dxbcLog
$dxbcRc = $LASTEXITCODE
Write-Output "triton_dxbc_test exit=$dxbcRc"

# 2. Build & run triton_dxil_test.exe (requires dxcapi.h + dxcompiler.dll)
$dxilExe = Join-Path $outDir 'triton_dxil_test.exe'
$dxilLog = Join-Path $logDir 'triton-dxil-test.log'
$dxilRc = -1
if ($dxcHeader -and $dxcBin) {
    $dxcDir = Split-Path -Parent $dxcBin.FullName
    foreach ($dll in @('dxcompiler.dll', 'dxil.dll')) {
        $srcDll = Join-Path $dxcDir $dll
        if (Test-Path $srcDll) { Copy-Item -Force $srcDll (Join-Path $outDir $dll) }
    }
    $dxilCmd = "call `"$vsroot\Common7\Tools\VsDevCmd.bat`" -arch=amd64 -host_arch=amd64 -no_logo && cl.exe /nologo /O2 /MT /std:c11 /c /I`"$triton`" /I`"$npt`" `"$triton\tritonDxil.c`" `"$triton\tritonDxbc.c`" /Fo:`"$outDir\\`" && cl.exe /nologo /O2 /MT /std:c++17 /EHsc /I`"$triton`" /I`"$npt`" `"$triton\tests\tritonDxilTest.cpp`" `"$outDir\tritonDxil.obj`" `"$outDir\tritonDxbc.obj`" ole32.lib /Fe:`"$dxilExe`" /Fo:`"$outDir\\`" && `"$dxilExe`""
    Write-Output '=== Building and running triton_dxil_test ==='
    cmd /c $dxilCmd 2>&1 | Tee-Object -FilePath $dxilLog
    $dxilRc = $LASTEXITCODE
    Write-Output "triton_dxil_test exit=$dxilRc"
} else {
    Write-Output '=== Skipping triton_dxil_test (dxcapi.h or dxcompiler.dll not found in Windows Kits) ==='
    "SKIPPED: dxcapi.h or dxcompiler.dll not found" | Set-Content -Encoding UTF8 $dxilLog
}

if ($dxbcRc -ne 0) { exit $dxbcRc }
if ($dxilRc -gt 0) { exit $dxilRc }
exit 0
