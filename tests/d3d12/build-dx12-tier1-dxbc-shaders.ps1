$ErrorActionPreference = 'Stop'
$root   = (Join-Path $env:USERPROFILE 'Desktop\code')
$srcDir = Join-Path $root 'output\build\dx12-tier1-samples'
$dstDir = Join-Path $root 'output\build\dx12-tier1-samples-dxbc'

$sdkBinRoot = 'C:\Program Files (x86)\Windows Kits\10\bin'
$fxc = Get-ChildItem -Path $sdkBinRoot -Recurse -Filter 'fxc.exe' -ErrorAction SilentlyContinue |
    Where-Object { $_.FullName -match '\\x64\\fxc\.exe$' } |
    Sort-Object FullName -Descending |
    Select-Object -First 1 -ExpandProperty FullName
if (-not $fxc) { throw 'x64 fxc.exe not found under Windows Kits\10\bin' }
Write-Output "Using FXC=$fxc"

if (Test-Path $dstDir) { Remove-Item -Recurse -Force $dstDir }
New-Item -ItemType Directory -Force -Path $dstDir | Out-Null

$samples = @('D3D12HelloTriangle','D3D12HelloTexture','D3D12DynamicIndexing','D3D12Multithreading','D3D12nBodyGravity')
foreach ($s in $samples) {
    $sd = Join-Path $srcDir $s
    $dd = Join-Path $dstDir $s
    New-Item -ItemType Directory -Force -Path $dd | Out-Null
    Get-ChildItem -Path $sd -Filter '*.hlsl' | Copy-Item -Destination $dd -Force
}

# HLSL 2021 select() -> FXC SM 5.1 ternary in the DXBC-only copy
$mtHlsl = Join-Path $dstDir 'D3D12Multithreading\shaders.hlsl'
$mtText = Get-Content -Raw $mtHlsl
$mtText = $mtText.Replace('select(vShadowDepths >= vLightSpaceDepth, 1.0f, 0.0f)', '((vShadowDepths >= vLightSpaceDepth) ? 1.0f : 0.0f)')
Set-Content -Path $mtHlsl -Value $mtText -NoNewline

$jobs = @(
    @{ Sample='D3D12HelloTriangle';   Hlsl='shaders.hlsl'; Out='shaders_VSMain.cso'; Target='vs_5_1'; Entry='VSMain' },
    @{ Sample='D3D12HelloTriangle';   Hlsl='shaders.hlsl'; Out='shaders_PSMain.cso'; Target='ps_5_1'; Entry='PSMain' },
    @{ Sample='D3D12HelloTexture';    Hlsl='shaders.hlsl'; Out='shaders_VSMain.cso'; Target='vs_5_1'; Entry='VSMain' },
    @{ Sample='D3D12HelloTexture';    Hlsl='shaders.hlsl'; Out='shaders_PSMain.cso'; Target='ps_5_1'; Entry='PSMain' },
    @{ Sample='D3D12DynamicIndexing'; Hlsl='shader_mesh_simple_vert.hlsl'; Out='shader_mesh_simple_vert.cso'; Target='vs_5_1'; Entry='VSMain' },
    @{ Sample='D3D12DynamicIndexing'; Hlsl='shader_mesh_dynamic_indexing_pixel.hlsl'; Out='shader_mesh_dynamic_indexing_pixel.cso'; Target='ps_5_1'; Entry='PSMain' },
    @{ Sample='D3D12Multithreading';  Hlsl='shaders.hlsl'; Out='shaders_VSMain.cso'; Target='vs_5_1'; Entry='VSMain' },
    @{ Sample='D3D12Multithreading';  Hlsl='shaders.hlsl'; Out='shaders_PSMain.cso'; Target='ps_5_1'; Entry='PSMain' },
    @{ Sample='D3D12nBodyGravity';    Hlsl='nBodyGravityCS.hlsl'; Out='nBodyGravityCS.cso'; Target='cs_5_1'; Entry='CSMain' },
    @{ Sample='D3D12nBodyGravity';    Hlsl='ParticleDraw.hlsl'; Out='ParticleDraw_VS.cso'; Target='vs_5_1'; Entry='VSParticleDraw' },
    @{ Sample='D3D12nBodyGravity';    Hlsl='ParticleDraw.hlsl'; Out='ParticleDraw_GS.cso'; Target='gs_5_1'; Entry='GSParticleDraw' },
    @{ Sample='D3D12nBodyGravity';    Hlsl='ParticleDraw.hlsl'; Out='ParticleDraw_PS.cso'; Target='ps_5_1'; Entry='PSParticleDraw' }
)

foreach ($j in $jobs) {
    $dir = Join-Path $dstDir $j.Sample
    $inPath = Join-Path $dir $j.Hlsl
    $outPath = Join-Path $dir $j.Out
    Write-Output "Compiling $($j.Sample)/$($j.Out) ($($j.Target) $($j.Entry))"
    & $fxc /nologo /enable_unbounded_descriptor_tables /T $j.Target /E $j.Entry /Fo $outPath $inPath
    if ($LASTEXITCODE -ne 0) { throw "fxc failed for $($j.Sample)/$($j.Out) ($LASTEXITCODE)" }
}

Write-Output 'DXBC_RECOMPILE_OK'
