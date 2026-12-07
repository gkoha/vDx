#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/env-local-build.sh"

SSH_HOST="${WIN11_TEST_SSH_HOST:-win11-vdx}"
CONSOLE_LOG="${WIN11_TEST_CONSOLE_LOG:-$VDX_ROOT/output/logs/runtime/win11-test-console.log}"
SMOKE_LOCAL="${D3D12_SMOKE_LOCAL:-$VDX_GUEST_DIST/d3d12-smoke/d3d12-smoke.exe}"
GUEST_EXE='C:\Users\zgh\Desktop\code\output\build\d3d12-smoke\d3d12-smoke.exe'
TEST_ARGS='--headless'
REPEAT_COUNT=1
RUN_DXDIAG=0
TIMEOUT_MS=45000
TAG=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --args) TEST_ARGS="$2"; shift 2 ;;
    --repeat) REPEAT_COUNT="$2"; shift 2 ;;
    --timeout-ms) TIMEOUT_MS="$2"; shift 2 ;;
    --dxdiag) RUN_DXDIAG=1; shift ;;
    --guest-exe) GUEST_EXE="$2"; shift 2 ;;
    --tag) TAG="$2"; shift 2 ;;
    *)
      printf 'Usage: %s [--args "..."] [--repeat N] [--timeout-ms MS] [--dxdiag] [--guest-exe PATH] [--tag NAME]\n' "$0" >&2
      exit 2
      ;;
  esac
done

TS="$(date +%Y%m%d-%H%M%S)"
RUN_ID="d3d12-${TAG:+${TAG}-}${TS}"
LOCAL_OUT="$VDX_ROOT/output/logs/validation/$RUN_ID"
GUEST_OUT="C:\\Users\\zgh\\Desktop\\code\\output\\logs\\validation\\$RUN_ID"
mkdir -p "$LOCAL_OUT"

# 1. Verify test VM SSH reachability
if ! ssh -o BatchMode=yes -o ConnectTimeout=5 "$SSH_HOST" 'Write-Output OK' >/dev/null 2>&1; then
  printf 'INCONCLUSIVE: Test VM (%s) is not reachable over SSH.\n' "$SSH_HOST" | tee "$LOCAL_OUT/verdict.txt"
  exit 3
fi

# 2. Upload runner scripts and smoke binary (when using default smoke exe)
ssh -o BatchMode=yes "$SSH_HOST" \
  'New-Item -ItemType Directory -Force -Path C:\Users\zgh\Desktop\code\output\build\d3d12-smoke, C:\Users\zgh\Desktop\code\output\scripts, C:\Users\zgh\Desktop\code\output\logs\validation | Out-Null'

if [[ "$GUEST_EXE" == 'C:\Users\zgh\Desktop\code\output\build\d3d12-smoke\d3d12-smoke.exe' ]]; then
  if [[ ! -f "$SMOKE_LOCAL" ]]; then
    printf 'Missing local d3d12-smoke.exe: %s\n' "$SMOKE_LOCAL" >&2
    exit 2
  fi
  scp -q -o BatchMode=yes "$SMOKE_LOCAL" \
    "$SSH_HOST:C:/Users/zgh/Desktop/code/output/build/d3d12-smoke/d3d12-smoke.exe"
fi

scp -q -o BatchMode=yes "$SCRIPT_DIR/run-d3d12-session1-test.ps1" \
  "$SSH_HOST:C:/Users/zgh/Desktop/code/output/scripts/run-d3d12-session1-test.ps1"

# 3. Record host console log offset before run
HOST_LOG_OFFSET=0
if [[ -f "$CONSOLE_LOG" ]]; then
  HOST_LOG_OFFSET="$(stat -c %s "$CONSOLE_LOG")"
fi

# 4. Write launcher script (avoids inline quoting pitfalls over OpenSSH)
LAUNCHER_LOCAL="$LOCAL_OUT/launch-task.ps1"
DXDIAG_FLAG=""
if [[ "$RUN_DXDIAG" -eq 1 ]]; then
  DXDIAG_FLAG=" -RunDxdiag"
fi

cat > "$LAUNCHER_LOCAL" <<EOF
\$ErrorActionPreference = 'Stop'
\$explorer = @(Get-Process explorer -ErrorAction SilentlyContinue | Where-Object { \$_.SessionId -gt 0 })
\$dwm = @(Get-Process dwm -ErrorAction SilentlyContinue | Where-Object { \$_.SessionId -gt 0 })
Write-Output ("EXPLORER_SESSIONS=" + ((\$explorer | ForEach-Object { \$_.SessionId }) -join ','))
Write-Output ("DWM_SESSIONS=" + ((\$dwm | ForEach-Object { \$_.SessionId }) -join ','))
if (\$explorer.Count -eq 0) {
    Write-Output 'NO_INTERACTIVE_SESSION=1'
    exit 10
}

\$taskName = 'VdxD3D12Session1Test'
Unregister-ScheduledTask -TaskName \$taskName -Confirm:\$false -ErrorAction SilentlyContinue
\$runner = 'C:\Users\zgh\Desktop\code\output\scripts\run-d3d12-session1-test.ps1'
\$argStr = "-NoProfile -ExecutionPolicy Bypass -File \`"\$runner\`" -OutputDirectory \`"$GUEST_OUT\`" -Executable \`"$GUEST_EXE\`" -Arguments \`"$TEST_ARGS\`" -RepeatCount $REPEAT_COUNT -TimeoutMs $TIMEOUT_MS$DXDIAG_FLAG"

\$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument \$argStr
\$principal = New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Limited
\$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 5)
Register-ScheduledTask -TaskName \$taskName -Action \$action -Principal \$principal -Settings \$settings -Force | Out-Null

try {
    Start-ScheduledTask -TaskName \$taskName
    \$deadline = (Get-Date).AddSeconds(180)
    do {
        Start-Sleep -Milliseconds 500
        \$t = Get-ScheduledTask -TaskName \$taskName
        \$state = \$t.State.ToString()
    } while ((\$state -eq 'Running' -or \$state -eq 'Queued') -and (Get-Date) -lt \$deadline)
    \$info = Get-ScheduledTaskInfo -TaskName \$taskName
    Write-Output ("TASK_STATE=" + \$state)
    Write-Output ("TASK_LAST_RESULT=" + \$info.LastTaskResult)
}
finally {
    Unregister-ScheduledTask -TaskName \$taskName -Confirm:\$false -ErrorAction SilentlyContinue
}
EOF

scp -q -o BatchMode=yes "$LAUNCHER_LOCAL" \
  "$SSH_HOST:C:/Users/zgh/Desktop/code/output/scripts/launch-d3d12-task.ps1"

set +e
ssh -o BatchMode=yes "$SSH_HOST" \
  'powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:\Users\zgh\Desktop\code\output\scripts\launch-d3d12-task.ps1; exit $LASTEXITCODE' \
  2>&1 | tee "$LOCAL_OUT/launcher.log"
LAUNCH_RC="${PIPESTATUS[0]}"
set -e

# 5. Capture host console log delta
if [[ -f "$CONSOLE_LOG" ]]; then
  tail -c "+$((HOST_LOG_OFFSET + 1))" "$CONSOLE_LOG" > "$LOCAL_OUT/host-console-delta.log"
fi

if [[ "$LAUNCH_RC" -eq 10 ]] || grep -q 'NO_INTERACTIVE_SESSION=1' "$LOCAL_OUT/launcher.log"; then
  printf 'INCONCLUSIVE: No logged-in interactive Session 1 desktop on %s (login via VNC 127.0.0.1:5901 first).\n' "$SSH_HOST" \
    | tee "$LOCAL_OUT/verdict.txt"
  exit 10
fi

# 6. Pull all guest validation artifacts back via scp
GUEST_OUT_SCP="${GUEST_OUT//\\//}"
scp -q -r -o BatchMode=yes "$SSH_HOST:${GUEST_OUT_SCP}/*" "$LOCAL_OUT/" 2>/dev/null || true

printf '\n=== Validation Output: %s ===\n' "$LOCAL_OUT"
for f in summary.json run-01.stdout.log runner-error.log; do
  if [[ -f "$LOCAL_OUT/$f" ]]; then
    printf '\n--- %s ---\n' "$f"
    cat "$LOCAL_OUT/$f"
  fi
done
if [[ -f "$LOCAL_OUT/host-console-delta.log" ]]; then
  printf '\n--- host-console-delta.log (tail 20) ---\n'
  tail -n 20 "$LOCAL_OUT/host-console-delta.log"
fi
