param(
    [Parameter(Mandatory = $true)][string]$OutputDirectory,
    [Parameter(Mandatory = $true)][string]$Executable,
    [string]$Arguments = '',
    [int]$RunSeconds = 5,
    [ValidateRange(1, 10)][int]$RepeatCount = 5,
    [switch]$CaptureScreenshot
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
New-Item -ItemType Directory -Force -Path $OutputDirectory | Out-Null

$started = Get-Date
$sessionId = (Get-Process -Id $PID).SessionId

Add-Type -TypeDefinition @"
using System;
using System.IO;
using System.IO.MemoryMappedFiles;
using System.Text;
using System.Threading;

public sealed class DbwinCaptureT1 : IDisposable
{
    private readonly StreamWriter _writer;
    private readonly ManualResetEventSlim _stop = new ManualResetEventSlim(false);
    private Thread _thread;
    private EventWaitHandle _ready;
    private EventWaitHandle _data;
    private MemoryMappedFile _mmf;
    private MemoryMappedViewAccessor _view;
    public int LineCount { get; private set; }

    public DbwinCaptureT1(string path)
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
        catch { return false; }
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

$odsPath = Join-Path $OutputDirectory 'triton-ods.log'
$dbwin = New-Object DbwinCaptureT1($odsPath)

try {
    if ($sessionId -eq 0) { throw 'Interactive desktop session required; refusing Session 0.' }
    if (-not (Test-Path $Executable)) { throw "Missing executable: $Executable" }

    $workDir = Split-Path -Parent $Executable
    $dbwin.Start() | Out-Null
    $dwmBefore = @(Get-Process dwm -ErrorAction SilentlyContinue | Select-Object Id, SessionId)

    $runs = @()
    for ($i = 1; $i -le $RepeatCount; $i++) {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $Executable
        $psi.Arguments = $Arguments
        $psi.WorkingDirectory = $workDir
        $psi.UseShellExecute = $false
        $proc = [System.Diagnostics.Process]::Start($psi)

        $windowAppeared = $false
        $earlyExit = $false
        $shotTaken = $false
        $shotAt = (Get-Date).AddSeconds([Math]::Max(2, [Math]::Min(3, $RunSeconds - 1)))
        $deadline = (Get-Date).AddSeconds($RunSeconds)
        while ((Get-Date) -lt $deadline) {
            if ($proc.HasExited) {
                $earlyExit = $true
                break
            }
            $proc.Refresh()
            if ($proc.MainWindowHandle -ne [IntPtr]::Zero) {
                $windowAppeared = $true
                if ($CaptureScreenshot -and ($i -eq 1) -and (-not $shotTaken) -and ((Get-Date) -ge $shotAt)) {
                    try {
                        Add-Type -TypeDefinition 'using System.Runtime.InteropServices; public static class VdxDpi { [DllImport("user32.dll")] public static extern bool SetProcessDPIAware(); }' -ErrorAction SilentlyContinue
                        [VdxDpi]::SetProcessDPIAware() | Out-Null
                        Add-Type -AssemblyName System.Windows.Forms
                        Add-Type -AssemblyName System.Drawing
                        $bounds = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
                        $bmp = New-Object System.Drawing.Bitmap($bounds.Width, $bounds.Height)
                        $gfx = [System.Drawing.Graphics]::FromImage($bmp)
                        $gfx.CopyFromScreen($bounds.Location, [System.Drawing.Point]::Empty, $bounds.Size)
                        $bmp.Save((Join-Path $OutputDirectory 'screenshot.png'), [System.Drawing.Imaging.ImageFormat]::Png)
                        $gfx.Dispose()
                        $bmp.Dispose()
                        $shotTaken = $true
                    } catch { }
                }
            }
            Start-Sleep -Milliseconds 200
        }

        $cleanClose = $false
        $exitCode = -999
        if (-not $proc.HasExited) {
            $proc.CloseMainWindow() | Out-Null
            if ($proc.WaitForExit(6000)) {
                $cleanClose = $true
                $exitCode = $proc.ExitCode
            } else {
                $proc.Kill()
                $proc.WaitForExit(3000) | Out-Null
                $exitCode = -1
            }
        } else {
            $exitCode = $proc.ExitCode
        }
        $proc.Dispose()

        $runs += [pscustomobject]@{
            Run            = $i
            WindowAppeared = $windowAppeared
            EarlyExit      = $earlyExit
            CleanClose     = $cleanClose
            ExitCode       = $exitCode
        }
        Start-Sleep -Milliseconds 400
    }

    Start-Sleep -Milliseconds 300
    $dbwin.Dispose()
    $dbwin = $null

    $dwmAfter = @(Get-Process dwm -ErrorAction SilentlyContinue | Select-Object Id, SessionId)
    $events = @(Get-WinEvent -FilterHashtable @{ LogName = 'Application'; StartTime = $started; Id = 1000, 1001 } -ErrorAction SilentlyContinue)
    $odsLines = if (Test-Path $odsPath) { Get-Content $odsPath -ErrorAction SilentlyContinue } else { @() }
    $stubHits = @($odsLines | Select-String -Pattern '12\.STUB\[' | ForEach-Object { $_.Line })

    $runs | ConvertTo-Json -Depth 4 | Set-Content -Encoding UTF8 (Join-Path $OutputDirectory 'runs.json')
    $events | Select-Object TimeCreated, Id, ProviderName, Message | ConvertTo-Json -Depth 4 | Set-Content -Encoding UTF8 (Join-Path $OutputDirectory 'application-events.json')

    $allPassed = (@($runs | Where-Object { (-not $_.WindowAppeared) -or $_.EarlyExit -or (-not $_.CleanClose) -or ($_.ExitCode -ne 0) }).Count -eq 0)
    [ordered]@{
        CompletedAt  = (Get-Date).ToString('o')
        Executable   = $Executable
        SessionId    = $sessionId
        RunCount     = $runs.Count
        AllPassed    = $allPassed
        DwmStable    = (($dwmBefore.Count -gt 0) -and ($dwmAfter.Count -gt 0) -and ($dwmBefore[0].Id -eq $dwmAfter[0].Id))
        CrashEvents  = $events.Count
        OdsLineCount = $odsLines.Count
        StubHitCount = $stubHits.Count
    } | ConvertTo-Json -Depth 4 | Set-Content -Encoding UTF8 (Join-Path $OutputDirectory 'summary.json')
}
catch {
    if ($dbwin) { $dbwin.Dispose() }
    $_ | Out-String | Set-Content -Encoding UTF8 (Join-Path $OutputDirectory 'runner-error.log')
    exit 2
}
