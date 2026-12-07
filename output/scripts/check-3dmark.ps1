$ErrorActionPreference = 'SilentlyContinue'
$paths = @(
    'C:\Program Files\UL\3DMark',
    'C:\Program Files (x86)\Steam\steamapps\common\3DMark',
    'C:\Program Files\Steam\steamapps\common\3DMark'
)
foreach ($p in $paths) {
    if (Test-Path $p) {
        Write-Output "FOUND_3DMARK=$p"
        Get-ChildItem $p -Depth 2 -Filter '*.exe' | Select-Object -First 15 FullName | Format-Table -AutoSize
    }
}
$lnk = 'C:\Users\zgh\Desktop\3DMark Demo.lnk'
if (Test-Path $lnk) {
    $ws = New-Object -ComObject WScript.Shell
    $sc = $ws.CreateShortcut($lnk)
    Write-Output ("LNK_TARGET=" + $sc.TargetPath + " ARGS=" + $sc.Arguments)
}
$url = 'C:\Users\zgh\Desktop\3DMark Demo.url'
if (Test-Path $url) { Get-Content $url }
