param(
    [Parameter(Mandatory = $true)][string]$OutputDirectory,
    [ValidateRange(1, 20)][int]$RepeatCount = 5
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$root = Join-Path $env:USERPROFILE 'Desktop\code'
$exe = Join-Path $root 'output\build\d3d11-smoke\d3d11-smoke.exe'
New-Item -ItemType Directory -Force -Path $OutputDirectory | Out-Null
$started = Get-Date
$results = @()
$sessionId = (Get-Process -Id $PID).SessionId

function Invoke-TestProcess {
    param([string]$Program, [string]$Arguments, [string]$Name, [int]$TimeoutMs)
    $info = New-Object System.Diagnostics.ProcessStartInfo
    $info.FileName = $Program
    $info.Arguments = $Arguments
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $process = New-Object System.Diagnostics.Process
    $process.StartInfo = $info
    $timer = [Diagnostics.Stopwatch]::StartNew()
    try {
        if (-not $process.Start()) { throw "Cannot start $Program" }
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        $timedOut = -not $process.WaitForExit($TimeoutMs)
        if ($timedOut) {
            $process.Kill()
            if (-not $process.WaitForExit(5000)) { throw "$Name did not terminate" }
        }
        $stdout.Result | Set-Content -Encoding UTF8 (Join-Path $OutputDirectory "$Name.stdout.log")
        $stderr.Result | Set-Content -Encoding UTF8 (Join-Path $OutputDirectory "$Name.stderr.log")
        [pscustomobject]@{Name = $Name; ExitCode = $process.ExitCode; TimedOut = $timedOut; ElapsedMs = $timer.ElapsedMilliseconds}
    }
    finally {
        $timer.Stop()
        $process.Dispose()
    }
}

try {
    if ($sessionId -eq 0) { throw 'Interactive desktop session required; refusing session 0.' }
    if (-not (Test-Path $exe)) { throw "Missing smoke binary: $exe" }
    [ordered]@{
        StartedAt = $started.ToString('o')
        User = [Security.Principal.WindowsIdentity]::GetCurrent().Name
        SessionId = $sessionId
        Executable = $exe
        ExecutableSha256 = (Get-FileHash -Algorithm SHA256 $exe).Hash
        DwmBefore = @(Get-Process dwm -ErrorAction SilentlyContinue | Select-Object Id,SessionId,StartTime)
    } | ConvertTo-Json -Depth 5 | Set-Content -Encoding UTF8 (Join-Path $OutputDirectory 'environment.json')

    for ($i = 1; $i -le $RepeatCount; $i++) {
        $result = Invoke-TestProcess -Program $exe -Arguments '' -Name ('smoke-{0:D2}' -f $i) -TimeoutMs 30000
        $results += $result
        if ($result.TimedOut) { break }
    }
    $dxdiag = Join-Path $OutputDirectory 'dxdiag.xml'
    $results += Invoke-TestProcess -Program "$env:WINDIR\System32\dxdiag.exe" -Arguments ('/whql:off /x "{0}"' -f $dxdiag) -Name 'dxdiag' -TimeoutMs 90000
    $results | ConvertTo-Json -Depth 5 | Set-Content -Encoding UTF8 (Join-Path $OutputDirectory 'process-results.json')
    Get-Process dwm -ErrorAction SilentlyContinue | Select-Object Id,SessionId,StartTime | ConvertTo-Json -Depth 4 | Set-Content -Encoding UTF8 (Join-Path $OutputDirectory 'dwm-after.json')
    $events = @(Get-WinEvent -FilterHashtable @{LogName = 'Application'; StartTime = $started; Id = 1000,1001} -ErrorAction SilentlyContinue)
    $events | Select-Object TimeCreated,Id,ProviderName,Message | ConvertTo-Json -Depth 4 | Set-Content -Encoding UTF8 (Join-Path $OutputDirectory 'application-events.json')
    [ordered]@{CompletedAt = (Get-Date).ToString('o'); SessionId = $sessionId; SmokeRuns = @($results | Where-Object { $_.Name -like 'smoke-*' }).Count; EventCount = $events.Count; DxdiagPresent = (Test-Path $dxdiag); Note = 'Process completion only; validate VirtIO adapter HRESULTs in stdout separately.'} | ConvertTo-Json | Set-Content -Encoding UTF8 (Join-Path $OutputDirectory 'complete.json')
}
catch {
    $_ | Out-String | Set-Content -Encoding UTF8 (Join-Path $OutputDirectory 'runner-error.log')
    exit 2
}
