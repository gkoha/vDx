$ErrorActionPreference = 'Stop'
$root = (Join-Path $env:USERPROFILE 'Desktop\code')
$cpp  = Join-Path $root 'output\build\DirectX-Graphics-Samples\Samples\Desktop\D3D12nBodyGravity\src\D3D12nBodyGravity.cpp'
$proj = Join-Path $root 'output\build\DirectX-Graphics-Samples\Samples\Desktop\D3D12nBodyGravity\src\D3D12nBodyGravity.vcxproj'
$outDir = Join-Path $root 'output\build\dx12-tier1-samples\D3D12nBodyGravity'

$text = Get-Content -Raw $cpp
if ($text -match 'if \(true\)') {
    $text = $text.Replace('if (true)', 'if (m_bIsEnhancedBarriersEnabled)')
    Set-Content -Path $cpp -Value $text -NoNewline
    Write-Output 'Patched upstream if (true) -> if (m_bIsEnhancedBarriersEnabled) in D3D12nBodyGravity.cpp'
} else {
    Write-Output 'Already patched'
}

$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
$vsroot = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Workload.NativeDesktop -property installationPath
$sdkVer = Get-ChildItem 'C:\Program Files (x86)\Windows Kits\10\Include' -Directory |
    Where-Object { $_.Name -match '^10\.' } |
    Sort-Object Name -Descending | Select-Object -First 1 -ExpandProperty Name

$cmd = "call `"$vsroot\Common7\Tools\VsDevCmd.bat`" -arch=amd64 -host_arch=amd64 -no_logo && msbuild.exe `"$proj`" /m /p:Configuration=Release /p:Platform=x64 /p:PlatformToolset=v143 /p:WindowsTargetPlatformVersion=$sdkVer /p:OutDir=`"$outDir\\`""
cmd /c $cmd
if ($LASTEXITCODE -ne 0) { throw "MSBuild failed ($LASTEXITCODE)" }
Write-Output 'NBODY_REBUILD_OK'
