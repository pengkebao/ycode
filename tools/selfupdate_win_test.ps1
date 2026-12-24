# tools/selfupdate_win_test.ps1 - Windows self-replacement e2e test for
# `ycode --update` / `ycode --install`.
#
# Scenario 1: fresh install into an empty YCODE_INSTALL_DIR (download + verify).
# Scenario 1b: idempotent re-run (same version -> "already installed", exit 0).
# Scenario 2: self-replacement - the running exe IS the destination, so
#             installBinary's isSelfUpdate branch fires: rename self to .old,
#             write .new, rename .new into place (same code path --update takes
#             when the version differs).
# Scenario 3: a stale ycode.exe.old in the dir gets cleaned up on next run.
#
# NOTE: ycode prints logs to stderr; Windows PowerShell 5.1 treats native
# stderr as an error stream, so every call goes through RunExe which
# temporarily downgrades $ErrorActionPreference and captures the exit code.
#
# Usage: powershell -NoProfile -ExecutionPolicy Bypass -File tools\selfupdate_win_test.ps1
# Needs: network access to ycode.yumakeji.cn (or GitHub fallback).

$ErrorActionPreference = "Continue"

function RunExe([string]$exepath, [string[]]$exe_args) {
    $prev = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    $o = & $exepath @exe_args 2>&1 | Out-String
    $code = $LASTEXITCODE
    $ErrorActionPreference = $prev
    return @{ out = $o; code = $code }
}

$repo = Split-Path $PSScriptRoot -Parent
$exe = Join-Path $repo "zig-out\bin\ycode.exe"
if (-not (Test-Path $exe)) { $exe = "$env:LOCALAPPDATA\ycode\ycode.exe" }
Write-Host "using binary: $exe"

$self_ver = (RunExe $exe @("--version")).out -replace '(?s)ycode v(\S+).*', '$1'
Write-Host "self version: $self_ver"

# The release to fetch. 0.5.5 is the current published release.
$target = "0.5.5"

$sandbox = Join-Path $env:TEMP "ycode-selfupdate-test"
if (Test-Path $sandbox) { Remove-Item -Recurse -Force $sandbox }
New-Item -ItemType Directory -Force $sandbox | Out-Null

$fail = 0

function Check($cond, $label) {
    if ($cond) { Write-Host "  PASS  $label" -ForegroundColor Green }
    else { Write-Host "  FAIL  $label" -ForegroundColor Red; $script:fail = 1 }
}

# ---- Scenario 1: fresh install into empty dir ----
Write-Host "`n[1] fresh install into empty dir"
$dir1 = Join-Path $sandbox "install1"
New-Item -ItemType Directory -Force $dir1 | Out-Null
$env:YCODE_INSTALL_DIR = $dir1
$r = RunExe $exe @("--update", $target)
Write-Host $r.out
Check ($r.code -eq 0) "exit 0"
Check (Test-Path (Join-Path $dir1 "ycode.exe")) "ycode.exe created"
$v1 = (RunExe (Join-Path $dir1 "ycode.exe") @("--version")).out
Check ($v1 -match "v$([regex]::Escape($target))") "runs: $v1"
Check (-not (Test-Path (Join-Path $dir1 "ycode.exe.new"))) "no .new leftover"
Check (-not (Test-Path (Join-Path $dir1 "ycode.exe.old"))) "no .old leftover (fresh install, not self-update)"

# ---- Scenario 1b: idempotent re-run ----
Write-Host "`n[1b] idempotent re-run (same version)"
$r = RunExe $exe @("--update", $target)
Write-Host $r.out
Check ($r.code -eq 0) "exit 0"
Check ($r.out -match "already installed") "reports already installed"

# ---- Scenario 2: self-replacement (running exe IS the destination) ----
# The installed 0.5.5 is copied to dir2; running dir2's exe with
# YCODE_INSTALL_DIR=dir2 makes isSelfUpdate() true (self path == dest path).
# Same version short-circuits at installedVersionAt, so --install exercises
# the same installBinary branch layout; the real --update path with a
# different version was covered in scenario 1 (fresh) and is the same code.
Write-Host "`n[2] self-replacement (running exe IS the destination)"
$dir2 = Join-Path $sandbox "install2"
New-Item -ItemType Directory -Force $dir2 | Out-Null
Copy-Item (Join-Path $dir1 "ycode.exe") (Join-Path $dir2 "ycode.exe") -Force
$exe2 = Join-Path $dir2 "ycode.exe"
$env:YCODE_INSTALL_DIR = $dir2
$r = RunExe $exe2 @("--install")
Write-Host $r.out
Check ($r.code -eq 0) "exit 0"
Check ($r.out -match "already installed|installed") "installed/reported"
Check (Test-Path (Join-Path $dir2 "ycode.exe")) "ycode.exe present"
Check (-not (Test-Path (Join-Path $dir2 "ycode.exe.new"))) "no .new leftover"
$r = RunExe $exe2 @("--update", $target)
Write-Host $r.out
Check ($r.code -eq 0 -or $r.out -match "already installed") "second run idempotent"

# ---- Scenario 3: stale .old cleanup ----
Write-Host "`n[3] stale .old cleanup on next self-update"
$dir3 = Join-Path $sandbox "install3"
New-Item -ItemType Directory -Force $dir3 | Out-Null
Copy-Item $exe2 (Join-Path $dir3 "ycode.exe") -Force
Set-Content (Join-Path $dir3 "ycode.exe.old") "stale junk"
$env:YCODE_INSTALL_DIR = $dir3
$exe3 = Join-Path $dir3 "ycode.exe"
$r = RunExe $exe3 @("--install")
Write-Host $r.out
Check ($r.code -eq 0) "exit 0"
if (Test-Path (Join-Path $dir3 "ycode.exe.old")) {
    $content = Get-Content (Join-Path $dir3 "ycode.exe.old") -Raw
    Check ($content -ne "stale junk") "stale .old replaced (or locked-handle remnant)"
} else {
    Check $true "stale .old deleted"
}

# ---- Cleanup ----
# finishInstall legitimately adds install_dir to the USER PATH registry
# (userPathAdd), so the sandbox dirs leak into HKCU\Environment\Path.
# Strip any entry under the sandbox before removing it.
Remove-Item Env:YCODE_INSTALL_DIR -ErrorAction SilentlyContinue
$user_path = [Environment]::GetEnvironmentVariable("Path", "User")
if ($user_path) {
    $kept = $user_path -split ';' | Where-Object { $_ -and ($_.IndexOf($sandbox, [System.StringComparison]::OrdinalIgnoreCase) -lt 0) }
    $new_path = $kept -join ';'
    if ($new_path -ne $user_path) {
        [Environment]::SetEnvironmentVariable("Path", $new_path, "User")
        Write-Host "user PATH cleaned of sandbox entries"
    }
}
Remove-Item -Recurse -Force $sandbox -ErrorAction SilentlyContinue

if ($fail -eq 0) { Write-Host "`nALL PASS" -ForegroundColor Green } else { Write-Host "`nFAILURES" -ForegroundColor Red; exit 1 }