$ErrorActionPreference = 'Stop'
$root   = 'C:\Users\zgh\Desktop\code'
$repo   = Join-Path $root 'output\build\DirectX-Graphics-Samples'
$outDir = Join-Path $root 'output\build\dx12-phase5\MiniEngine'
New-Item -ItemType Directory -Force -Path $outDir | Out-Null

Push-Location $repo
try {
    git sparse-checkout add MiniEngine
    if ($LASTEXITCODE -ne 0) { throw "git sparse-checkout add MiniEngine failed ($LASTEXITCODE)" }
} finally {
    Pop-Location
}

$miniDir = Join-Path $repo 'MiniEngine'
$sln = Join-Path $miniDir 'ModelViewer\ModelViewer.sln'
$proj = Join-Path $miniDir 'ModelViewer\ModelViewer.vcxproj'
Write-Output ("MiniEngine sln exists=" + (Test-Path $sln) + " proj exists=" + (Test-Path $proj))
Get-ChildItem $miniDir -Depth 2 -Filter '*.sln' | Select-Object FullName
Get-ChildItem $miniDir -Depth 2 -Filter '*.vcxproj' | Select-Object FullName
