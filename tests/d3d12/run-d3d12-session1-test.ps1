param(
    [Parameter(Mandatory = $true)][string]$OutputDirectory,
    [string]$Executable = (Join-Path $env:USERPROFILE 'Desktop\code\output\build\d3d12-smoke\d3d12-smoke.exe'),
    [string]$Arguments = '--headless',
    [ValidateRange(1, 20)][int]$RepeatCount = 1,
    [int]$TimeoutMs = 45000,
    [switch]$RunDxdiag
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
New-Item -ItemType Directory -Force -Path $OutputDirectory | Out-Null

$started = Get-Date
$sessionId = (Get-Process -Id $PID).SessionId

# Lightweight DBWIN OutputDebugStringA listener to capture Triton ODS logs
# (e.g. "Triton: OpenAdapter12", "Triton: caps[d3d12]", "12.STUB[...] hit").
Add-Type -TypeDefinition @"
using System;
using System.IO;
using System.IO.MemoryMappedFiles;
using System.Text;
using System.Threading;

public sealed class DbwinCapture : IDisposable
{
    private readonly StreamWriter _writer;
    private readonly ManualResetEventSlim _stop = new ManualResetEventSlim(false);
    private Thread _thread;
    private EventWaitHandle _ready;
    private EventWaitHandle _data;
    private MemoryMappedFile _mmf;
    private MemoryMappedViewAccessor _view;
    public int LineCount { get; private set; }
    public string InitError { get; private set; }

    public DbwinCapture(string path)
    {
        _writer = new StreamWriter(path, false, new UTF8Encoding(false)) { AutoFlush = true };
    }

    public bool Start()
    {
        try
        {
            _ready = new EventWaitHandle(false, EventResetMode.AutoReset, "DBWIN_BUFFER_READY");
            _data  = new EventWaitHandle(false, EventResetMode.AutoReset, "DBWIN_DATA_READY");
            _mmf   = MemoryMappedFile.CreateOrOpen("DBWIN_BUFFER", 4096);
            _view  = _mmf.CreateViewAccessor(0, 4096, MemoryMappedFileAccess.Read);
            _thread = new Thread(Loop) { IsBackground = true };
            _thread.Start();
            return true;
        }
        catch (Exception ex)
        {
            InitError = ex.ToString();
            return false;
        }
    }

    private void Loop()
    {
        byte[] buf = new byte[4092];
        WaitHandle[] handles = new WaitHandle[] { _data, _stop.WaitHandle };
        _ready.Set();
        while (!_stop.IsSet)
        {
            int idx = WaitHandle.WaitAny(handles, 250);
            if (idx == 1) break;
            if (idx == 0)
            {
                uint pid = _view.ReadUInt32(0);
                _view.ReadArray(4, buf, 0, buf.Length);
                int len = Array.IndexOf(buf, (byte)0);
                if (len < 0) len = buf.Length;
                string msg = Encoding.UTF8.GetString(buf, 0, len).TrimEnd('\r', '\n');
                if (msg.Length > 0)
                {
                    _writer.WriteLine(string.Format("[pid={0}] {1}", pid, msg));
                    LineCount++;
                }
                _ready.Set();
            }
        }
    }

    public void Dispose()
    {
        _stop.Set();
        if (_thread != null && _thread.IsAlive) _thread.Join(1000);
        if (_view != null) _view.Dispose();
        if (_mmf != null) _mmf.Dispose();
        if (_data != null) _data.Dispose();
        if (_ready != null) _ready.Dispose();
        _writer.Dispose();
    }
}
"@

function Invoke-TestProcess {
    param([string]$Program, [string]$ProcArgs, [string]$Name, [int]$WaitMs)
    $info = New-Object System.Diagnostics.ProcessStartInfo
    $info.FileName = $Program
    $info.Arguments = $ProcArgs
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
        $timedOut = -not $process.WaitForExit($WaitMs)
        if ($timedOut) {
            $process.Kill()
            $process.WaitForExit(5000) | Out-Null
        }
        $stdout.Result | Set-Content -Encoding UTF8 (Join-Path $OutputDirectory "$Name.stdout.log")
        $stderr.Result | Set-Content -Encoding UTF8 (Join-Path $OutputDirectory "$Name.stderr.log")
        [pscustomobject]@{
            Name      = $Name
            ExitCode  = $process.ExitCode
            TimedOut  = $timedOut
            ElapsedMs = $timer.ElapsedMilliseconds
        }
    }
    finally {
        $timer.Stop()
        $process.Dispose()
    }
}

$odsPath = Join-Path $OutputDirectory 'triton-ods.log'
$dbwin = New-Object DbwinCapture($odsPath)
$dbwinStarted = $false

try {
    if ($sessionId -eq 0) {
        throw 'Interactive desktop session required; refusing Session 0.'
    }
    if (-not (Test-Path $Executable)) {
        throw "Missing executable: $Executable"
    }

    $dbwinStarted = $dbwin.Start()
    $dwmBefore = @(Get-Process dwm -ErrorAction SilentlyContinue | Select-Object Id, SessionId, StartTime)

    [ordered]@{
        StartedAt        = $started.ToString('o')
        User             = [Security.Principal.WindowsIdentity]::GetCurrent().Name
        SessionId        = $sessionId
        Executable       = $Executable
        Arguments        = $Arguments
        ExecutableSha256 = (Get-FileHash -Algorithm SHA256 $Executable).Hash
        DbwinStarted     = $dbwinStarted
        DbwinInitError   = $dbwin.InitError
        DwmBefore        = $dwmBefore
    } | ConvertTo-Json -Depth 5 | Set-Content -Encoding UTF8 (Join-Path $OutputDirectory 'environment.json')

    $results = @()
    for ($i = 1; $i -le $RepeatCount; $i++) {
        $runName = ('run-{0:D2}' -f $i)
        $res = Invoke-TestProcess -Program $Executable -ProcArgs $Arguments -Name $runName -WaitMs $TimeoutMs
        $results += $res
        if ($res.TimedOut) { break }
    }

    if ($RunDxdiag) {
        $dxdiagXml = Join-Path $OutputDirectory 'dxdiag.xml'
        $results += Invoke-TestProcess -Program "$env:WINDIR\System32\dxdiag.exe" -ProcArgs ('/whql:off /x "{0}"' -f $dxdiagXml) -Name 'dxdiag' -WaitMs 90000
    }

    Start-Sleep -Milliseconds 300
    $dbwin.Dispose()
    $dbwin = $null

    $results | ConvertTo-Json -Depth 5 | Set-Content -Encoding UTF8 (Join-Path $OutputDirectory 'process-results.json')
    $dwmAfter = @(Get-Process dwm -ErrorAction SilentlyContinue | Select-Object Id, SessionId, StartTime)
    $dwmAfter | ConvertTo-Json -Depth 4 | Set-Content -Encoding UTF8 (Join-Path $OutputDirectory 'dwm-after.json')

    $events = @(Get-WinEvent -FilterHashtable @{ LogName = 'Application'; StartTime = $started; Id = 1000, 1001 } -ErrorAction SilentlyContinue)
    $events | Select-Object TimeCreated, Id, ProviderName, Message | ConvertTo-Json -Depth 4 | Set-Content -Encoding UTF8 (Join-Path $OutputDirectory 'application-events.json')

    $odsLines = if (Test-Path $odsPath) { Get-Content $odsPath -ErrorAction SilentlyContinue } else { @() }
    $stubHits = @($odsLines | Select-String -Pattern '12\.STUB\[' | ForEach-Object { $_.Line })
    $capsLines = @($odsLines | Select-String -Pattern 'caps\[d3d12\]' | ForEach-Object { $_.Line })
    $capsTodoLines = @($capsLines | Select-String -Pattern '\[TODO' | ForEach-Object { $_.Line })

    [ordered]@{
        CompletedAt   = (Get-Date).ToString('o')
        SessionId     = $sessionId
        RunCount      = @($results | Where-Object { $_.Name -like 'run-*' }).Count
        AllZeroExit   = (@($results | Where-Object { $_.Name -like 'run-*' -and ($_.ExitCode -ne 0 -or $_.TimedOut) }).Count -eq 0)
        DwmStable     = (($dwmBefore.Count -gt 0) -and ($dwmAfter.Count -gt 0) -and ($dwmBefore[0].Id -eq $dwmAfter[0].Id))
        CrashEvents   = $events.Count
        OdsLineCount  = $odsLines.Count
        StubHitCount  = $stubHits.Count
        Caps12Count   = $capsLines.Count
        Caps12Todos   = $capsTodoLines.Count
    } | ConvertTo-Json -Depth 4 | Set-Content -Encoding UTF8 (Join-Path $OutputDirectory 'summary.json')
}
catch {
    if ($dbwin) { $dbwin.Dispose() }
    $_ | Out-String | Set-Content -Encoding UTF8 (Join-Path $OutputDirectory 'runner-error.log')
    exit 2
}
