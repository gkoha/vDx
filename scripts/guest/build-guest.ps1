param(
    [string]$UmdVersion = '100.6.101.58000',
    [string]$Root = (Join-Path $env:USERPROFILE 'Desktop\code')
)

$ErrorActionPreference = 'Stop'
$root = $Root
$src  = Join-Path $root 'src'
$out  = Join-Path $root 'output\build'
$log  = Join-Path $root 'output\logs'
New-Item -ItemType Directory -Force -Path $out, $log | Out-Null

# Sync active Windows build scripts and KMD source into local NTFS build directories.
& robocopy "$src\build-mesa" "$out\win11-mesa-tools" /E /XD .git /NFL /NDL /NJH /NJS /NP | Out-Null
if ($LASTEXITCODE -ge 8) { throw "robocopy build-mesa failed: $LASTEXITCODE" }

& robocopy "$src\kvm-guest-drivers-windows" "$out\win11-kmd" /MIR /XD .git .vs Install Install_Debug objfre_win11_amd64 objfre_win10_amd64 objchk_win11_amd64 objchk_win10_amd64 objfre_win11_x86 objfre_win10_x86 objchk_win11_x86 objchk_win10_x86 objfre_win11_arm64 objfre_win10_arm64 objchk_win11_arm64 objchk_win10_arm64 Win11Release Win11Debug Win10Release Win10Debug /NFL /NDL /NJH /NJS /NP | Out-Null
if ($LASTEXITCODE -ge 8) { throw "robocopy kmd failed: $LASTEXITCODE" }

$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
$vsroot = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Workload.NativeDesktop -property installationPath
if (-not $vsroot) { throw 'Visual Studio installation with NativeDesktop workload not found' }

# Prevent stale WinINET proxy entries from breaking Meson wrap downloads.
$env:no_proxy = '*'
$env:NO_PROXY = '*'
$env:NPT_UMD_VERSION = $UmdVersion
$env:MESA_PREFIX = "$out\win11-mesa-tools\mesa-install-x64"

Write-Output '=== [1/3] Build Mesa UMD (x64) ==='
$mesaCmd = "call `"$vsroot\Common7\Tools\VsDevCmd.bat`" -arch=amd64 -host_arch=amd64 -no_logo && cd /d `"$out\win11-mesa-tools`" && call build.cmd `"$src\virtio-win-mesa`" x64 > `"$log\win11-mesa-build.log`" 2>&1"
cmd /c $mesaCmd
if ($LASTEXITCODE -ne 0) {
    Get-Content "$log\win11-mesa-build.log" -Tail 40
    throw "Mesa UMD build failed with exit code $LASTEXITCODE"
}
foreach ($dll in @('neptune_umd.dll', 'vulkan_virtio.dll')) {
    if (-not (Test-Path "$env:MESA_PREFIX\bin\$dll")) {
        throw "Missing Mesa UMD output: $env:MESA_PREFIX\bin\$dll"
    }
}

Write-Output '=== [2/3] Build KMD viogpu3d (Win11 Release|x64) ==='
$kmdCmd = "call `"$vsroot\Common7\Tools\VsDevCmd.bat`" -arch=amd64 -host_arch=amd64 -no_logo && cd /d `"$out\win11-kmd\viogpu`" && msbuild.exe viogpu.sln /m /p:Configuration=`"Win11 Release`" /p:Platform=x64 /p:SpectreMitigation=false > `"$log\win11-kmd-build.log`" 2>&1"
cmd /c $kmdCmd
if ($LASTEXITCODE -ne 0) {
    Get-Content "$log\win11-kmd-build.log" -Tail 40
    throw "KMD build failed with exit code $LASTEXITCODE"
}

Write-Output '=== [3/3] Test-sign KMD driver package (LocalMachine store) ==='
$pkg = "$out\win11-kmd\viogpu\Install\Win11\amd64"
$pfx = "$src\kvm-guest-drivers-windows\build\VirtIOTestCert.pfx"
$thumbprint = '0FE9D0A10924022CA38A9E469C88ACF8D882785A'
if (-not (Test-Path "Cert:\LocalMachine\My\$thumbprint")) {
    Import-PfxCertificate -FilePath $pfx -CertStoreLocation Cert:\LocalMachine\My | Out-Null
}
$signtool = Get-ChildItem 'C:\Program Files (x86)\Windows Kits\10\bin\*\x64\signtool.exe' |
    Sort-Object FullName -Descending |
    Select-Object -First 1 -ExpandProperty FullName
if (-not $signtool) { throw 'signtool.exe not found under Windows Kits' }

foreach ($f in @('viogpu3d.sys', 'viogpu3d.cat', 'viogpudo.sys', 'viogpudo.cat')) {
    $target = Join-Path $pkg $f
    if (Test-Path $target) {
        & $signtool sign /sm /s My /sha1 $thumbprint /fd SHA256 $target >> "$log\win11-kmd-build.log" 2>&1
        if ($LASTEXITCODE -ne 0) { throw "signtool failed for $target" }
    }
}

Write-Output 'Windows compile VM driver build succeeded.'
