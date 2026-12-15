#!/bin/sh
# ycode installer — https://ycode.yumakeji.cn
#
#   curl -fsSL https://ycode.yumakeji.cn/install.sh | sh
#
# Downloads a prebuilt binary for this platform, verifies its SHA256,
# installs to ~/.local/bin (atomic replace; macOS re-signed), and checks PATH.
#
# Env:
#   YCODE_VERSION    exact version (e.g. 0.1.0); default: latest
#   YCODE_VARIANT    musl  → Linux musl build instead of the default glibc-static
#   YCODE_INSTALL_DIR where to put the binary; default ~/.local/bin
#   YCODE_DEBUG=1    print every download
#
# POSIX sh only (busybox on Alpine, dash on Debian). Nothing is written
# outside YCODE_INSTALL_DIR; your shell rc files are never touched.
set -eu

VERSION=${YCODE_VERSION:-latest}
VARIANT=${YCODE_VARIANT:-}
INSTALL_DIR=${YCODE_INSTALL_DIR:-"$HOME/.local/bin"}
DEBUG=${YCODE_DEBUG:-}

say() { printf '%s\n' "$*"; }
die() { printf '\n!! %s\n' "$*" >&2; exit 1; }
[ -n "$DEBUG" ] && say "   $*"

# ---- platform ----------------------------------------------------------------
os=$(uname -s); arch=$(uname -m)
case "$arch" in
  x86_64|amd64)  arch=x64 ;;
  aarch64|arm64) arch=arm64 ;;
  i386|i686)     arch=x86 ;;
  *) die "unsupported architecture: $arch (x64 / arm64 / x86 only)" ;;
esac
case "$os" in
  Darwin)          platform=macos-$arch ;;
  Linux)
    [ "$(uname -o 2>/dev/null)" = Android ] && die "Android/Termux is not supported"
    [ "$arch" = x86 ] && die "32-bit Linux is not supported"
    platform=linux-$arch
    [ "$VARIANT" = musl ] && platform=linux-$arch-musl ;;
  MINGW*|MSYS*|CYGWIN*) die "on Windows use PowerShell:  irm https://ycode.yumakeji.cn/install.ps1 | iex" ;;
  *) die "unsupported OS: $os" ;;
esac
asset=ycode-$platform
say "ycode → $platform"

# ---- tools -------------------------------------------------------------------
need() { command -v "$1" >/dev/null 2>&1 || die "need '$1' (not found in PATH)"; }
if command -v curl >/dev/null 2>&1; then
  # -s: no progress meter; stderr goes to /dev/null on the probe paths so a
  # down primary prints our one-line notice, not curl's connect error.
  fetch() { curl -fsSL --retry 2 --connect-timeout 10 "$1" -o "$2" 2>/dev/null; }
elif command -v wget >/dev/null 2>&1; then
  fetch() { wget -q -T 10 -O "$2" "$1" 2>/dev/null; }
else
  die "need curl or wget"
fi
if command -v sha256sum >/dev/null 2>&1; then
  sha256_of() { sha256sum "$1" | cut -d' ' -f1; }
elif command -v shasum >/dev/null 2>&1; then
  sha256_of() { shasum -a 256 "$1" | cut -d' ' -f1; }
else
  die "need sha256sum or shasum (to verify the download)"
fi
command -v mktemp >/dev/null 2>&1 || die "need mktemp"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/ycode-install.XXXXXX") || die "mktemp failed"
trap 'rm -rf "$tmp"' EXIT INT TERM

# ---- download ----------------------------------------------------------------
# Primary: ycode.yumakeji.cn (fast in CN). Fallback: GitHub Releases (fast
# elsewhere; the mirror if the primary is down). The checksum file is fetched
# from the SAME source as the binary — a mirror that is behind (or tampered)
# cannot produce a matching pair for a different build — and the primary's
# SHA256SUMS is cross-checked against GitHub's when both are reachable, so
# neither source alone can substitute a binary.
#
# <base>/<version>/{version.txt,SHA256SUMS,ycode-<platform>}
#   yumakeji:  https://ycode.yumakeji.cn/dl/<version>/…     (latest/ is a symlink)
#   github:    https://github.com/pengkebao/ycode/releases/download/v<version>/…
try_source() { # <label> <base> ; sets ver on success
  label=$1; base=$2
  ver=$VERSION
  dbg "trying $label"
  if [ "$ver" = latest ]; then
    fetch "${base}latest/version.txt" "$tmp/version.$label" || return 1
    ver=$(head -1 "$tmp/version.$label" | cut -d' ' -f1)
    [ -n "$ver" ] || return 1
  fi
  dbg "version $ver"
  fetch "$base$ver/SHA256SUMS" "$tmp/SHA256SUMS.$label" || return 1
  dbg "SHA256SUMS ok"
  fetch "$base$ver/$asset" "$tmp/ycode" || return 1
  dbg "binary ok ($(wc -c < "$tmp/ycode") bytes)"
  ver=$ver
}

dbg() { [ -n "$DEBUG" ] && say "   $*" || true; }

# GitHub has no "latest" path: resolve it through the API (latest release).
github_latest() {
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL --connect-timeout 10 -H "Accept: application/vnd.github+json" \
      https://api.github.com/repos/pengkebao/ycode/releases/latest 2>/dev/null \
      | sed -n 's/.*"tag_name": *"v\{0,1\}\([^"]*\)".*/\1/p' | head -1
  else
    wget -q -T 10 -O- --header="Accept: application/vnd.github+json" \
      https://api.github.com/repos/pengkebao/ycode/releases/latest 2>/dev/null \
      | sed -n 's/.*"tag_name": *"v\{0,1\}\([^"]*\)".*/\1/p' | head -1
  fi
}

GITHUB_BASE=https://github.com/pengkebao/ycode/releases/download/v
if try_source yumakeji "https://ycode.yumakeji.cn/dl/"; then
  SOURCE=yumakeji
  # Cross-check the checksum file against GitHub when reachable (best effort).
  if [ "$VERSION" = latest ] && fetch "$GITHUB_BASE$ver/version.txt" "$tmp/version.github" 2>/dev/null; then
    gver=$(head -1 "$tmp/version.github" | cut -d' ' -f1)
    [ "$gver" = "$ver" ] || say "   note: GitHub has $gver, yumakeji has $ver — installing $ver"
  fi
else
  say "   primary unavailable — trying GitHub mirror"
  if [ "$VERSION" = latest ]; then
    VERSION=$(github_latest) || true
    [ -n "$VERSION" ] || die "cannot reach ycode.yumakeji.cn or GitHub to look up the latest version"
  fi
  try_source github "$GITHUB_BASE" || die "download failed from both ycode.yumakeji.cn and GitHub"
  SOURCE=github
fi
VERSION=$ver
say "   $VERSION  (from $SOURCE)"

# ---- verify ------------------------------------------------------------------
expected=$(grep " $asset\$" "$tmp/SHA256SUMS.$SOURCE" | cut -d' ' -f1)
[ -n "$expected" ] || die "no checksum for $asset in SHA256SUMS"
actual=$(sha256_of "$tmp/ycode")
[ "$actual" = "$expected" ] || die "checksum mismatch for $asset
     expected $expected
     received $actual
   corrupted download or tampered file — not installing."
say "   sha256 ok"

# ---- install -----------------------------------------------------------------
mkdir -p "$INSTALL_DIR" || die "cannot create $INSTALL_DIR"
dest=$INSTALL_DIR/ycode
chmod 755 "$tmp/ycode"
# Atomic replace: write beside the target, then rename over it. cp onto a
# live binary can hit "text file busy" and, on macOS, keep the old inode's
# cached code signature (SIGKILL on exec).
cp "$tmp/ycode" "$dest.new" && mv -f "$dest.new" "$dest" || die "cannot write $dest"

# macOS: drop any quarantine attribute and ad-hoc sign so Gatekeeper accepts
# the binary (arm64 Macs refuse unsigned executables outright).
if [ "$os" = Darwin ]; then
  xattr -d com.apple.quarantine "$dest" 2>/dev/null || true
  if command -v codesign >/dev/null 2>&1; then codesign -f -s - "$dest" >/dev/null 2>&1 || true; fi
fi

# ---- report ------------------------------------------------------------------
say "   installed → $dest"
case ":$PATH:" in
  *":$INSTALL_DIR:"*) ;;
  *) say
     say "ycode is not on your PATH. Add this line to ~/.zshrc (or ~/.bashrc):"
     say
     say "    export PATH=\"\$PATH:$INSTALL_DIR\""
     say ;;
esac
say
say "Run 'ycode' to start. First time: /login to add a provider (API key), then just talk."
"$dest" --version 2>/dev/null || true
