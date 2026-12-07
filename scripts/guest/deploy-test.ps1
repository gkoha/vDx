param(
    [string]$PackageDir = (Join-Path $env:USERPROFILE 'Desktop\code\output\build\driver-win11-x64')
)

$ErrorActionPreference = 'Stop'
$pkg = $PackageDir
$started = Get-Date

$sig = Get-AuthenticodeSignature "$pkg\viogpu3d.cat"
Write-Output "Catalog signature status: $($sig.Status) ($($sig.SignerCertificate.Subject))"
if ($sig.Status -ne 'Valid') {
    throw "viogpu3d.cat signature is not valid on test VM: $($sig.Status)"
}

Write-Output '=== Installing viogpu3d.inf via pnputil ==='
$ErrorActionPreference = 'Continue'
& pnputil.exe /add-driver "$pkg\viogpu3d.inf" /install
$rc = $LASTEXITCODE
Write-Output "pnputil exit code: $rc"
# 0 = installed, 3010 = installed (reboot required), 259 = already up-to-date
if ($rc -ne 0 -and $rc -ne 3010 -and $rc -ne 259) {
    throw "pnputil failed with exit code $rc"
}
$ErrorActionPreference = 'Stop'

# Remove stale one-shot validation tasks from earlier runs.
Get-ScheduledTask | Where-Object { $_.TaskName -like 'vdx-d3d11-validation-*' } | ForEach-Object {
    Unregister-ScheduledTask -TaskName $_.TaskName -Confirm:$false -ErrorAction SilentlyContinue
    Write-Output "Cleaned stale scheduled task: $($_.TaskName)"
}

Start-Sleep -Seconds 3
Write-Output '=== VirtIO GPU 3D Device Verification ==='
$gpu = @(Get-CimInstance Win32_VideoController | Where-Object { $_.PNPDeviceID -like '*VEN_1AF4&DEV_1050*' })
if ($gpu.Count -eq 0) {
    throw 'VirtIO GPU 3D controller (PCI\VEN_1AF4&DEV_1050) not found'
}
$gpu | Select-Object Name, DriverVersion, Status, PNPDeviceID | Format-List
foreach ($dev in $gpu) {
    if ($dev.Status -ne 'OK') {
        throw "VirtIO GPU 3D controller status is not OK: $($dev.Status)"
    }
}

Write-Output '=== DWM Stability Verification ==='
$dwm1 = @(Get-Process dwm -ErrorAction SilentlyContinue | Where-Object { $_.SessionId -ne 0 })
if ($dwm1.Count -eq 0) {
    throw 'No dwm.exe process running in interactive session'
}
$pid1 = ($dwm1 | Sort-Object Id | Select-Object -ExpandProperty Id) -join ','
Start-Sleep -Seconds 5
$dwm2 = @(Get-Process dwm -ErrorAction SilentlyContinue | Where-Object { $_.SessionId -ne 0 })
if ($dwm2.Count -eq 0) {
    throw 'dwm.exe disappeared during 5s stability check'
}
$pid2 = ($dwm2 | Sort-Object Id | Select-Object -ExpandProperty Id) -join ','
$dwm2 | Select-Object Id, SessionId, StartTime | Format-Table -AutoSize
if ($pid1 -ne $pid2) {
    throw "dwm.exe PID changed during 5s stability check ($pid1 -> $pid2)"
}
Write-Output "DWM stable across 5s window (PID=$pid2)"

Write-Output '=== Application Crash Event Check ==='
$crashes = @(Get-WinEvent -FilterHashtable @{LogName = 'Application'; StartTime = $started; Id = 1000, 1001} -ErrorAction SilentlyContinue)
Write-Output "New Application 1000/1001 events since deploy start: $($crashes.Count)"
if ($crashes.Count -gt 0) {
    $crashes | Select-Object TimeCreated, Id, ProviderName, Message | Format-List
    throw "Detected $($crashes.Count) Application crash event(s) during vGPU deploy verification"
}

Write-Output 'Guest vGPU verification passed.'
