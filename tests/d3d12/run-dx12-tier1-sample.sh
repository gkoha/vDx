#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../../scripts/env.sh"

SSH_HOST="${WIN11_TEST_SSH_HOST:-win11-vdx}"
CONSOLE_LOG="${WIN11_TEST_CONSOLE_LOG:-$VDX_LOG_ROOT/runtime/win11-test-console.log}"
REMOTE_ROOT_POSIX="${WIN11_REMOTE_ROOT%/}"
REMOTE_ROOT_WIN="${REMOTE_ROOT_POSIX//\//\\}"

SAMPLE_NAME=""
GUEST_EXE=""
GUEST_ARGS=""
RUN_SECONDS=5
REPEAT_COUNT=5
CAPTURE_SHOT=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --name) SAMPLE_NAME="$2"; shift 2 ;;
    --guest-exe) GUEST_EXE="$2"; shift 2 ;;
    --args) GUEST_ARGS="$2"; shift 2 ;;
    --seconds) RUN_SECONDS="$2"; shift 2 ;;
    --repeat) REPEAT_COUNT="$2"; shift 2 ;;
    --screenshot) CAPTURE_SHOT=1; shift ;;
    *) printf 'Usage: %s --name NAME --guest-exe PATH [--args STR] [--seconds N] [--repeat N] [--screenshot]\n' "$0" >&2; exit 2 ;;
  esac
done

[[ -n "$SAMPLE_NAME" && -n "$GUEST_EXE" ]] || {
  printf 'Both --name and --guest-exe are required\n' >&2
  exit 2
}

TS="$(date +%Y%m%d-%H%M%S)"
RUN_ID="tier1-${SAMPLE_NAME}-${TS}"
LOCAL_OUT="$VDX_LOG_ROOT/validation/$RUN_ID"
GUEST_OUT="${REMOTE_ROOT_WIN}\\logs\\validation\\$RUN_ID"
mkdir -p "$LOCAL_OUT"

scp -q -o BatchMode=yes "$SCRIPT_DIR/run-dx12-tier1-sample.ps1" \
  "$SSH_HOST:${REMOTE_ROOT_POSIX}/scripts/run-dx12-tier1-sample.ps1"

HOST_LOG_OFFSET=0
if [[ -f "$CONSOLE_LOG" ]]; then
  HOST_LOG_OFFSET="$(stat -c %s "$CONSOLE_LOG")"
fi

LAUNCHER_LOCAL="$LOCAL_OUT/launch-tier1.ps1"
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

\$taskName = 'VdxD3D12Tier1Sample'
Unregister-ScheduledTask -TaskName \$taskName -Confirm:\$false -ErrorAction SilentlyContinue
\$runner = '${REMOTE_ROOT_WIN}\\scripts\\run-dx12-tier1-sample.ps1'
\$argStr = "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File \`"\$runner\`" -OutputDirectory \`"$GUEST_OUT\`" -Executable \`"$GUEST_EXE\`" -RunSeconds $RUN_SECONDS -RepeatCount $REPEAT_COUNT"
$(if [[ -n "$GUEST_ARGS" ]]; then printf '$argStr += " -Arguments `"%s`""\n' "$GUEST_ARGS"; fi)
$(if [[ "$CAPTURE_SHOT" -eq 1 ]]; then printf '$argStr += " -CaptureScreenshot"\n'; fi)

\$waitSec = ($RUN_SECONDS * $REPEAT_COUNT) + 180
\$limitMin = [Math]::Max(5, [int][Math]::Ceiling(\$waitSec / 60.0) + 2)
\$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument \$argStr
\$principal = New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Limited
\$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes \$limitMin)
Register-ScheduledTask -TaskName \$taskName -Action \$action -Principal \$principal -Settings \$settings -Force | Out-Null

try {
    Start-ScheduledTask -TaskName \$taskName
    \$deadline = (Get-Date).AddSeconds(\$waitSec)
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
  "$SSH_HOST:${REMOTE_ROOT_POSIX}/scripts/launch-tier1-task.ps1"

set +e
ssh -o BatchMode=yes "$SSH_HOST" \
  "powershell.exe -NoProfile -ExecutionPolicy Bypass -File '${REMOTE_ROOT_WIN}\\scripts\\launch-tier1-task.ps1'; exit \$LASTEXITCODE" \
  2>&1 | tee "$LOCAL_OUT/launcher.log"
LAUNCH_RC="${PIPESTATUS[0]}"
set -e

if [[ -f "$CONSOLE_LOG" ]]; then
  tail -c "+$((HOST_LOG_OFFSET + 1))" "$CONSOLE_LOG" > "$LOCAL_OUT/host-console-delta.log"
fi

if [[ "$LAUNCH_RC" -eq 10 ]] || grep -q 'NO_INTERACTIVE_SESSION=1' "$LOCAL_OUT/launcher.log"; then
  printf 'INCONCLUSIVE: No logged-in interactive Session 1 desktop on %s (login via VNC 127.0.0.1:5901 first).\n' "$SSH_HOST" \
    | tee "$LOCAL_OUT/verdict.txt"
  exit 10
fi

GUEST_OUT_SCP="${GUEST_OUT//\\//}"
scp -q -r -o BatchMode=yes "$SSH_HOST:${GUEST_OUT_SCP}/*" "$LOCAL_OUT/" 2>/dev/null || true

printf '\n=== Tier 1 [%s] Output: %s ===\n' "$SAMPLE_NAME" "$LOCAL_OUT"
for f in summary.json runs.json runner-error.log; do
  if [[ -f "$LOCAL_OUT/$f" ]]; then
    printf '\n--- %s ---\n' "$f"
    cat "$LOCAL_OUT/$f"
  fi
done
