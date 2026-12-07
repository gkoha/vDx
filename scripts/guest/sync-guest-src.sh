#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../env.sh"

SSH_HOST="${WIN11_COMPILE_SSH_HOST:-win11-vdx-compile}"
REMOTE_CODE_POSIX="${WIN11_REMOTE_CODE%/}"
REMOTE_CODE_WIN="${REMOTE_CODE_POSIX//\//\\}"
REMOTE_TMP_POSIX="${WIN11_REMOTE_ROOT%/}/sync-tmp"
REMOTE_TMP_WIN="${REMOTE_TMP_POSIX//\//\\}"

if [[ $# -gt 0 ]]; then
  REPOS=("$@")
else
  REPOS=(virtio-win-mesa kvm-guest-drivers-windows)
fi

TMP_DIR="$(mktemp -d)"
cleanup() {
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

ps_quote() {
  printf "'%s'" "${1//\'/\'\'}"
}

sync_repo() {
  local repo="$1"
  local local_dir="$VDX_GUEST_SRC/$repo"
  local remote_dir_win="${REMOTE_CODE_WIN}\\src\\${repo}"

  if [[ ! -e "$local_dir/.git" ]]; then
    echo "ERROR: Local guest submodule is not initialized: $local_dir" >&2
    exit 1
  fi

  local local_head local_branch
  local_head="$(git -C "$local_dir" rev-parse HEAD)"
  local_branch="$(git -C "$local_dir" symbolic-ref --short -q HEAD || true)"

  local probe_out remote_head remote_has_head remote_dirty
  probe_out="$(ssh -o BatchMode=yes "$SSH_HOST" \
    "\$d=$(ps_quote "$remote_dir_win"); \
    if (-not (Test-Path (Join-Path \$d '.git'))) { Write-Error \"Missing git repo: \$d\"; exit 1 }; \
    \$h=(git -C \$d rev-parse HEAD); if (\$LASTEXITCODE -ne 0) { exit \$LASTEXITCODE }; \$h=\$h.Trim(); \
    git -C \$d cat-file -e '${local_head}^{commit}' 2>\$null; \$has=(\$LASTEXITCODE -eq 0); \
    \$st=(git -C \$d status --porcelain); if (\$LASTEXITCODE -ne 0) { exit \$LASTEXITCODE }; \$dirty=([bool]\$st); \
    Write-Output \"HEAD=\$h\"; Write-Output \"HAS=\$has\"; Write-Output \"DIRTY=\$dirty\"" | tr -d '\r')"

  remote_head="$(printf '%s\n' "$probe_out" | awk -F= '$1=="HEAD"{print $2}')"
  remote_has_head="$(printf '%s\n' "$probe_out" | awk -F= '$1=="HAS"{print $2}')"
  remote_dirty="$(printf '%s\n' "$probe_out" | awk -F= '$1=="DIRTY"{print $2}')"

  if [[ -z "$remote_head" ]]; then
    echo "ERROR: Failed to inspect remote repo $remote_dir_win on $SSH_HOST" >&2
    exit 1
  fi

  if [[ "$remote_dirty" == "True" ]]; then
    echo "[$repo] Resetting previous working-tree overlay on $SSH_HOST..."
    ssh -o BatchMode=yes "$SSH_HOST" \
      "\$d=$(ps_quote "$remote_dir_win"); \
      git -C \$d reset --hard HEAD | Out-Null; if (\$LASTEXITCODE -ne 0) { exit \$LASTEXITCODE }; \
      git -C \$d clean -fd | Out-Null; if (\$LASTEXITCODE -ne 0) { exit \$LASTEXITCODE }"
  fi

  if [[ "$remote_head" != "$local_head" ]]; then
    if [[ "$remote_has_head" != "True" ]]; then
      echo "[$repo] Transferring git commits ($remote_head -> $local_head)..."
      local bundle_local="$TMP_DIR/${repo}.bundle"
      local bundle_remote_posix="${REMOTE_TMP_POSIX}/${repo}.bundle"
      local bundle_remote_win="${REMOTE_TMP_WIN}\\${repo}.bundle"

      if git -C "$local_dir" cat-file -e "${remote_head}^{commit}" 2>/dev/null; then
        git -C "$local_dir" bundle create "$bundle_local" "^$remote_head" HEAD >/dev/null
      else
        git -C "$local_dir" bundle create "$bundle_local" HEAD >/dev/null
      fi

      ssh -o BatchMode=yes "$SSH_HOST" \
        "New-Item -ItemType Directory -Force -Path $(ps_quote "$REMOTE_TMP_WIN") | Out-Null"
      scp -q -o BatchMode=yes "$bundle_local" "$SSH_HOST:${bundle_remote_posix}"
      ssh -o BatchMode=yes "$SSH_HOST" \
        "git -C $(ps_quote "$remote_dir_win") fetch $(ps_quote "$bundle_remote_win") HEAD; \$rc=\$LASTEXITCODE; \
        Remove-Item -Force -ErrorAction SilentlyContinue $(ps_quote "$bundle_remote_win"); \
        if (\$rc -ne 0) { exit \$rc }"
    fi

    echo "[$repo] Checking out $local_head${local_branch:+ ($local_branch)} on $SSH_HOST..."
    if [[ -n "$local_branch" ]]; then
      ssh -o BatchMode=yes "$SSH_HOST" \
        "git -C $(ps_quote "$remote_dir_win") checkout -B $(ps_quote "$local_branch") $(ps_quote "$local_head"); \
        if (\$LASTEXITCODE -ne 0) { exit \$LASTEXITCODE }"
    else
      ssh -o BatchMode=yes "$SSH_HOST" \
        "git -C $(ps_quote "$remote_dir_win") checkout --detach $(ps_quote "$local_head"); \
        if (\$LASTEXITCODE -ne 0) { exit \$LASTEXITCODE }"
    fi
  fi

  local changed_list="$TMP_DIR/${repo}.changed.nul"
  local deleted_list="$TMP_DIR/${repo}.deleted.txt"
  {
    git -C "$local_dir" diff --name-only -z --diff-filter=ACMR HEAD
    git -C "$local_dir" ls-files --others --exclude-standard -z
  } | python3 -c '
import sys
data = sys.stdin.buffer.read().split(b"\0")
seen = set()
out = []
for item in data:
    if item and item not in seen:
        seen.add(item)
        out.append(item)
sys.stdout.buffer.write(b"\0".join(out) + (b"\0" if out else b""))
' > "$changed_list"

  git -C "$local_dir" diff --name-only --diff-filter=D HEAD > "$deleted_list"

  local changed_count deleted_count
  changed_count="$(python3 -c 'import sys; d=open(sys.argv[1],"rb").read(); print(len([x for x in d.split(b"\0") if x]))' "$changed_list")"
  deleted_count="$(wc -l < "$deleted_list" | tr -d ' ')"

  if [[ "$changed_count" -gt 0 ]]; then
    echo "[$repo] Syncing $changed_count uncommitted file(s) to $SSH_HOST..."
    local tar_local="$TMP_DIR/${repo}.overlay.tar"
    local tar_remote_posix="${REMOTE_TMP_POSIX}/${repo}.overlay.tar"
    local tar_remote_win="${REMOTE_TMP_WIN}\\${repo}.overlay.tar"

    tar -C "$local_dir" --null -T "$changed_list" -cf "$tar_local"
    ssh -o BatchMode=yes "$SSH_HOST" \
      "New-Item -ItemType Directory -Force -Path $(ps_quote "$REMOTE_TMP_WIN") | Out-Null"
    scp -q -o BatchMode=yes "$tar_local" "$SSH_HOST:${tar_remote_posix}"
    ssh -o BatchMode=yes "$SSH_HOST" \
      "tar.exe -xf $(ps_quote "$tar_remote_win") -C $(ps_quote "$remote_dir_win"); \$rc=\$LASTEXITCODE; \
      Remove-Item -Force -ErrorAction SilentlyContinue $(ps_quote "$tar_remote_win"); \
      if (\$rc -ne 0) { Write-Error \"tar.exe failed: \$rc\"; exit \$rc }"
  fi

  if [[ "$deleted_count" -gt 0 ]]; then
    echo "[$repo] Removing $deleted_count deleted file(s) on $SSH_HOST..."
    local del_remote_posix="${REMOTE_TMP_POSIX}/${repo}.deleted.txt"
    local del_remote_win="${REMOTE_TMP_WIN}\\${repo}.deleted.txt"

    ssh -o BatchMode=yes "$SSH_HOST" \
      "New-Item -ItemType Directory -Force -Path $(ps_quote "$REMOTE_TMP_WIN") | Out-Null"
    scp -q -o BatchMode=yes "$deleted_list" "$SSH_HOST:${del_remote_posix}"
    ssh -o BatchMode=yes "$SSH_HOST" \
      "\$ErrorActionPreference='Stop'; \
      \$base=$(ps_quote "$remote_dir_win"); \
      foreach (\$rel in Get-Content -LiteralPath $(ps_quote "$del_remote_win")) { \
        if (\$rel) { \
          \$p = Join-Path \$base (\$rel -replace '/', '\\'); \
          if (Test-Path -LiteralPath \$p) { Remove-Item -LiteralPath \$p -Force } \
        } \
      }; \
      Remove-Item -Force $(ps_quote "$del_remote_win")"
  fi

  if [[ "$remote_head" == "$local_head" && "$changed_count" -eq 0 && "$deleted_count" -eq 0 ]]; then
    echo "[$repo] Already in sync at ${local_head:0:12}."
  else
    echo "[$repo] Synced to ${local_head:0:12} (overlay: +${changed_count}/-${deleted_count})."
  fi
}

for repo in "${REPOS[@]}"; do
  sync_repo "$repo"
done
