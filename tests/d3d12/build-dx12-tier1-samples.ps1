$ErrorActionPreference = 'Stop'
$root   = (Join-Path $env:USERPROFILE 'Desktop\code')
$repo   = Join-Path $root 'output\build\DirectX-Graphics-Samples'
$dist   = Join-Path $root 'output\build\dx12-tier1-samples'
$logDir = Join-Path $root 'output\logs'
New-Item -ItemType Directory -Force -Path $dist, $logDir | Out-Null

$env:no_proxy = '*'
$env:NO_PROXY = '*'

if (-not (Test-Path (Join-Path $repo '.git'))) {
    Write-Output '=== Shallow sparse-cloning Microsoft DirectX-Graphics-Samples ==='
    git clone --depth 1 --filter=blob:none --sparse https://github.com/microsoft/DirectX-Graphics-Samples.git $repo
    if ($LASTEXITCODE -ne 0) { throw "git clone failed: $LASTEXITCODE" }
    Push-Location $repo
    try {
        git sparse-checkout set `
            Samples/Desktop/D3D12HelloWorld `
            Samples/Desktop/D3D12DynamicIndexing `
            Samples/Desktop/D3D12Multithreading `
            Samples/Desktop/D3D12nBodyGravity
        if ($LASTEXITCODE -ne 0) { throw "git sparse-checkout failed: $LASTEXITCODE" }
    } finally {
        Pop-Location
    }
} else {
    Write-Output '=== Reusing existing DirectX-Graphics-Samples checkout ==='
}

$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
$vsroot = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Workload.NativeDesktop -property installationPath
if (-not $vsroot) { throw 'Visual Studio with NativeDesktop workload not found' }

# Detect latest installed Windows SDK version and MSVC PlatformToolset
$sdkVer = Get-ChildItem 'C:\Program Files (x86)\Windows Kits\10\Include' -Directory |
    Where-Object { $_.Name -match '^10\.' } |
    Sort-Object Name -Descending | Select-Object -First 1 -ExpandProperty Name
$toolset = 'v143'
if (-not (Test-Path (Join-Path $vsroot 'MSBuild\Microsoft\VC\v170\Platforms\x64\PlatformToolsets\v143'))) {
    $tsDir = Get-ChildItem (Join-Path $vsroot 'MSBuild\Microsoft\VC\*\Platforms\x64\PlatformToolsets') -Directory -ErrorAction SilentlyContinue |
        Sort-Object Name -Descending | Select-Object -First 1
    if ($tsDir) { $toolset = $tsDir.Name }
}
Write-Output "Using VS=$vsroot PlatformToolset=$toolset WindowsTargetPlatformVersion=$sdkVer"

$targets = @(
    @{ Name = 'D3D12HelloTriangle';   Pattern = 'Samples\Desktop\D3D12HelloWorld\src\HelloTriangle\D3D12HelloTriangle.vcxproj' },
    @{ Name = 'D3D12HelloTexture';    Pattern = 'Samples\Desktop\D3D12HelloWorld\src\HelloTexture\D3D12HelloTexture.vcxproj' },
    @{ Name = 'D3D12DynamicIndexing'; Pattern = 'Samples\Desktop\D3D12DynamicIndexing\src\D3D12DynamicIndexing.vcxproj' },
    @{ Name = 'D3D12Multithreading';  Pattern = 'Samples\Desktop\D3D12Multithreading\src\D3D12Multithreading.vcxproj' },
    @{ Name = 'D3D12nBodyGravity';    Pattern = 'Samples\Desktop\D3D12nBodyGravity\src\D3D12nBodyGravity.vcxproj' }
)

$toolsDir = Join-Path $root 'output\build\tools'
New-Item -ItemType Directory -Force -Path $toolsDir | Out-Null
$nuget = Join-Path $toolsDir 'nuget.exe'
if (-not (Test-Path $nuget)) {
    Write-Output '=== Downloading nuget.exe ==='
    curl.exe -sfL https://dist.nuget.org/win-x86-commandline/latest/nuget.exe -o $nuget
    if ($LASTEXITCODE -ne 0) { throw "Failed to download nuget.exe" }
}

$summary = @()
foreach ($t in $targets) {
    $name = $t.Name
    $proj = Join-Path $repo $t.Pattern
    if (-not (Test-Path $proj)) {
        $found = Get-ChildItem -Path $repo -Recurse -Filter "$name.vcxproj" -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $found) { throw "Project not found: $name.vcxproj" }
        $proj = $found.FullName
    }
    $projDir = Split-Path -Parent $proj
    $parentDir = Split-Path -Parent $projDir
    $pkgCfg = Join-Path $projDir 'packages.config'
    if (Test-Path $pkgCfg) {
        # Match the relative packages directory referenced by the vcxproj
        $projText = Get-Content -Raw $proj
        $pkgTarget = if ($projText -match '\.\.\\\.\.\\packages\\') {
            Join-Path (Split-Path -Parent $parentDir) 'packages'
        } elseif ($projText -match '\.\.\\packages\\') {
            Join-Path $parentDir 'packages'
        } else {
            Join-Path $projDir 'packages'
        }
        & $nuget restore $pkgCfg -PackagesDirectory $pkgTarget -NonInteractive
        if ($LASTEXITCODE -ne 0) { throw "nuget restore failed for $name ($LASTEXITCODE)" }
    }
    $outSampleDir = Join-Path $dist $name
    New-Item -ItemType Directory -Force -Path $outSampleDir | Out-Null
    $log = Join-Path $logDir "build-$name.log"

    Write-Output "=== Building $name ($proj) ==="
    $cmd = "call `"$vsroot\Common7\Tools\VsDevCmd.bat`" -arch=amd64 -host_arch=amd64 -no_logo && msbuild.exe `"$proj`" /m /p:Configuration=Release /p:Platform=x64 /p:PlatformToolset=$toolset /p:WindowsTargetPlatformVersion=$sdkVer /p:OutDir=`"$outSampleDir\\`" > `"$log`" 2>&1"
    cmd /c $cmd
    if ($LASTEXITCODE -ne 0) {
        Get-Content $log -Tail 30
        throw "MSBuild failed for $name (exit $LASTEXITCODE)"
    }

    # Copy runtime assets (.hlsl, .cso, .bin, .dds) next to the built exe if MSBuild did not copy them
    Get-ChildItem -Path $projDir -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Extension -in @('.hlsl', '.cso', '.bin', '.dds') } |
        ForEach-Object { Copy-Item -Force $_.FullName (Join-Path $outSampleDir $_.Name) }

    $exe = Get-ChildItem -Path $outSampleDir -Filter '*.exe' | Select-Object -First 1
    if (-not $exe) { throw "Missing built exe in $outSampleDir" }
    Write-Output ("BUILT $name -> " + $exe.FullName)
    $summary += [pscustomobject]@{ Name = $name; Exe = $exe.Name; Size = $exe.Length }
}

$summary | Format-Table -AutoSize | Out-String | Write-Output
