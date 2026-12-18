# ycode installer for Windows - https://ycode.yumakeji.cn
#
#   irm https://ycode.yumakeji.cn/install.ps1 | iex
#
# Downloads the prebuilt binary for this architecture, verifies SHA256,
# installs to %LOCALAPPDATA%\ycode\ycode.exe, adds that dir to the user PATH
# (current session + persisted; nothing else is modified).
#
# Options (pass via -CmdArgs style env or edit below):
#   $env:YCODE_VERSION = "0.1.0"     exact version (default: latest)
#   $env:YCODE_INSTALL_DIR = "..."   install dir (default %LOCALAPPDATA%\ycode)
#
# Works in Windows PowerShell 5.1 (conhost, the Windows default) and
# PowerShell 7+ (Windows Terminal). No admin rights needed: installs
# per-user, uses HttpClient.
#
# NOTE: keep this file pure ASCII. Windows PowerShell 5.1's Invoke-RestMethod
# decodes a text/plain response as ISO-8859-1 when no charset is declared, so
# a UTF-8 em dash in a comment would surface as mojibake in the user's console.

$ErrorActionPreference = "Stop"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$Version  = if ($env:YCODE_VERSION)     { $env:YCODE_VERSION }     else { "latest" }
$InstallDir = if ($env:YCODE_INSTALL_DIR) { $env:YCODE_INSTALL_DIR } else { Join-Path $env:LOCALAPPDATA "ycode" }

function Fail($msg) { Write-Host ""; Write-Host "!! $msg" -ForegroundColor Red; exit 1 }
function Info($msg) { Write-Host "   $msg" }

# ---- platform ----------------------------------------------------------------
# 32-bit PowerShell on 64-bit Windows reports the real arch in
# PROCESSOR_ARCHITEW6432; a native 64-bit process only has PROCESSOR_ARCHITECTURE.
# (if/else, not `?:`: the null-coalescing operator is PowerShell 7+ only and
# breaks this script on the 5.1 that ships with Windows.)
$ProcArch = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
$arch = switch ($ProcArch) {
    "AMD64" { "x64"; break }
    "ARM64" { "arm64"; break }
    "x86"   { Fail "32-bit Windows is not supported" }
    default { Fail "unsupported architecture: $_" }
}
$Asset = "ycode-windows-$arch.exe"
Write-Host "ycode -> Windows $arch"

# ---- download ----------------------------------------------------------------
# Primary ycode.yumakeji.cn (fast in CN); fallback GitHub Releases. Same bytes
# on both; SHA256SUMS is fetched from the same source as the binary.
$Yumakeji = "https://ycode.yumakeji.cn/dl/"
$Github   = "https://github.com/pengkebao/ycode/releases/download/v"
# System.Net.Http is not loaded by default in Windows PowerShell 5.1; load it
# explicitly so `New-Object Net.Http.HttpClient` works on the 5.1 default.
try { Add-Type -AssemblyName System.Net.Http } catch {}
$client = New-Object Net.Http.HttpClient
$client.Timeout = [TimeSpan]::FromSeconds(60)
$client.DefaultRequestHeaders.UserAgent.ParseAdd("ycode-install")

function Get-String($url) {
    try { $client.GetStringAsync($url).GetAwaiter().GetResult() }
    catch { return $null }
}
function Get-File($url, $dest) {
    try {
        $bytes = $client.GetByteArrayAsync($url).GetAwaiter().GetResult()
        [IO.File]::WriteAllBytes($dest, $bytes)
        return $true
    } catch { return $false }
}

function Get-LatestFromGithub {
    $json = Get-String "https://api.github.com/repos/pengkebao/ycode/releases/latest"
    if (-not $json) { return $null }
    try { return (($json | ConvertFrom-Json).tag_name -replace '^v', '') } catch { return $null }
}

$tmp = Join-Path ([IO.Path]::GetTempPath()) ("ycode-install-" + [Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $tmp | Out-Null
$bin = Join-Path $tmp "ycode.exe"
$ver = $null; $source = $null

foreach ($pair in @(@("yumakeji", $Yumakeji), @("github", $Github))) {
    $label = $pair[0]; $base = $pair[1]
    $v = $Version
    if ($v -eq "latest") {
        if ($label -eq "yumakeji") {
            $vt = Get-String "${base}latest/version.txt"
            if ($vt) { $v = ($vt -split '\s+')[0] }
        } else {
            $v = Get-LatestFromGithub
        }
    }
    if (-not $v -or $v -eq "latest") { continue }
    $sums = Get-String "${base}${v}/SHA256SUMS"
    if (-not $sums) { continue }
    Info "downloading $Asset ($v, from $label)"
    if (-not (Get-File "${base}${v}/$Asset" $bin)) { continue }
    $ver = $v; $source = $label
    $expected = ($sums -split "`n" | Where-Object { $_ -match "\s$([regex]::Escape($Asset))$" } | Select-Object -First 1) -split '\s+' | Select-Object -First 1
    break
}
if (-not $source) { Fail "download failed from both ycode.yumakeji.cn and GitHub" }
if (-not $expected) { Fail "no checksum for $Asset in SHA256SUMS" }

# ---- verify ------------------------------------------------------------------
$actual = (Get-FileHash -Algorithm SHA256 $bin).Hash.ToLower()
if ($actual -ne $expected.ToLower()) {
    Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
    Fail "checksum mismatch for $Asset`n     expected $expected`n     received $actual`n   corrupted download or tampered file - not installing."
}
Info "sha256 ok"

# ---- install -----------------------------------------------------------------
New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null
$dest = Join-Path $InstallDir "ycode.exe"
# Write beside the target and move over it: replacing a running exe fails,
# and this way a failed install never leaves a half-written ycode.exe.
Copy-Item $bin "$dest.new" -Force
Move-Item "$dest.new" $dest -Force
Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
Info "installed -> $dest"

# ---- PATH --------------------------------------------------------------------
# Match an existing entry tolerantly: users often hand-edit the registry with a
# trailing backslash ("...\ycode\") or different casing, and a naive -contains
# would miss it and append a duplicate. Compare trimmed, separator-stripped,
# case-insensitively.
function Test-PathEntry($list, $dir) {
    $t = $dir.TrimEnd('\','/').ToLower()
    foreach ($e in ($list -split ';')) {
        if ($e.Trim().TrimEnd('\','/').ToLower() -eq $t) { return $true }
    }
    return $false
}
$userPath = [Environment]::GetEnvironmentVariable("Path", "User")
if (-not (Test-PathEntry $userPath $InstallDir)) {
    $sep = if ($userPath -and -not $userPath.EndsWith(';')) { ';' } else { '' }
    [Environment]::SetEnvironmentVariable("Path", "$userPath$sep$InstallDir", "User")
    Write-Host ""
    Write-Host "Added $InstallDir to your user PATH (new terminals will see it)."
}
$env:Path = "$InstallDir;$env:Path"

Write-Host ""
Write-Host "Run 'ycode' to start. First time: /login to add a provider (API key), then just talk."
& $dest --version
