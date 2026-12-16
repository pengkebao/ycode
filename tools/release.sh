#!/usr/bin/env bash
# Build every shipped target, write the download tree, optionally publish.
#
#   tools/release.sh                 build → dist/ (no publish)
#   tools/release.sh --github        build → dist/, then upload to a GitHub
#                                   Release (needs GITHUB_TOKEN; tag = the
#                                   version, created if missing)
#   tools/release.sh --install-local build the NATIVE target and install it to
#                                   ~/.local/bin/ycode (override dir with
#                                   YCODE_INSTALL_DIR). Re-signs on macOS — a
#                                   plain cp invalidates the ad-hoc signature
#                                   and Gatekeeper SIGKILLs the binary (137).
#
# Output tree (what install.sh expects, mirrored 1:1 under ycode.yumakeji.cn/dl/):
#
#   dist/<version>/ycode-<platform>[.exe]
#   dist/<version>/SHA256SUMS
#   dist/<version>/version.txt          "<version> <commit> <date>"
#   dist/latest -> <version>            (symlink; deploy.sh resolves it)
#
# Platform names are the install.sh contract — do not rename without
# updating install.sh, install.ps1 and the website's download table.
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT=$PWD

# Capture the mode BEFORE the build loop: `set -- $entry` inside the loop
# overwrites the positional parameters, so ${1} can't be consulted after it.
MODE=${1:-}
VERSION=${YCODE_VERSION:-0.1.0}
VERSION=${VERSION#v}                       # tags carry the v, artifacts don't
COMMIT=$(git rev-parse --short HEAD)
DATE=$(date +%F)
JOBS=${JOBS:-4}

if [ "$MODE" = "--install-local" ]; then
  echo "==> ycode local install  ($COMMIT, $DATE)"
  # Pass identity explicitly: Zig 0.17 caches the build graph's configure
  # step, and the git-derived defaults (build.zig gitDescribe/gitShortSha)
  # run inside it — a plain `zig build` right after a commit reuses the
  # PREVIOUS configure result and bakes a stale sha into the binary.
  # Same derivation build.zig uses: exactly on a release tag with a clean
  # tree → the release itself; otherwise <next>-dev.<n>+<sha>.
  # Banner reads "YCODE  v…" (all-caps brand); match either case.
  next_ver=$(sed -n 's/.*[Yy][Cc][Oo][Dd][Ee]  v\([0-9.]*\).*/\1/p' site/index.html | head -1)
  ahead=$(git describe --tags --long 2>/dev/null || echo "")
  desc_n=$(echo "$ahead" | cut -d- -f2)
  dirty=$(git status --porcelain 2>/dev/null | head -1)
  if [ -n "$next_ver" ] && [ "$desc_n" = "0" ] && [ -z "$dirty" ]; then
    local_ver="$next_ver+$COMMIT"
  else
    local_ver="${next_ver:-0.0.0}-dev.${desc_n:-0}+$COMMIT"
  fi
  zig build -Dversion="$local_ver" -Dcommit="$COMMIT" -Dbuild-date="$DATE"
  bin=$ROOT/zig-out/bin/ycode
  [ -x "$bin" ] || { echo "!! build failed — no $bin" >&2; exit 1; }
  dest_dir=${YCODE_INSTALL_DIR:-$HOME/.local/bin}
  mkdir -p "$dest_dir"
  dest=$dest_dir/ycode
  cp "$bin" "$dest"
  chmod +x "$dest"
  # macOS: a plain cp breaks the ad-hoc code signature → Gatekeeper kills the
  # binary with SIGKILL (exit 137) on first run. Re-sign ad-hoc.
  if [ "$(uname -s)" = "Darwin" ] && command -v codesign >/dev/null; then
    codesign --remove-signature "$dest" 2>/dev/null || true
    codesign --force --sign - "$dest"
  fi
  echo "==> installed $dest"
  "$dest" --version
  exit 0
fi

# target zig-triple → artifact platform name
# Linux: static glibc by default (runs on any distro incl. Alpine via its
# glibc-compat, verified in Docker); musl variant for purists / tiny images.
# arm64 Windows is in the matrix because the cross-compile is cheap and the
# result is identical code. windows-x86 (32-bit) is deliberately NOT in the
# matrix: Zig 0.17's x86-windows cross toolchain cannot link shell32
# (ShellExecuteW, used by `ycode gui` to open the browser) — the 32-bit link
# silently drops the def that resolves fine on x64. 32-bit Windows is a
# negligible slice of hosts; x64 + arm64 cover the rest.
TARGETS=(
  "aarch64-macos            macos-arm64"
  "x86_64-macos             macos-x64"
  "x86_64-linux-gnu         linux-x64"
  "aarch64-linux-gnu        linux-arm64"
  "x86_64-linux-musl        linux-x64-musl"
  "aarch64-linux-musl       linux-arm64-musl"
  "x86_64-windows-gnu       windows-x64"
  "aarch64-windows-gnu      windows-arm64"
)
# Extra zig build flags per target (libc choice for Linux).
flags_for() {
  case "$1" in
    *-linux-gnu)   echo "-Dtarget=$1 -Dcpu=baseline" ;;
    *-linux-musl)  echo "-Dtarget=$1 -Dcpu=baseline" ;;
    *-macos)       echo "-Dtarget=$1" ;;
    *-windows-*)   echo "-Dtarget=$1" ;;
  esac
}

DIST=$ROOT/dist
OUT=$DIST/$VERSION
if [ "$MODE" = "--publish-only" ]; then
  # Publish mode must not touch the tree at all — the guard below verifies
  # what a previous build produced. (Without this, --publish-only re-ran the
  # whole build with VERSION defaulting to 0.1.0 and clobbered that dist.)
  :;
else
  rm -rf "$OUT"; mkdir -p "$OUT"
fi

echo "==> ycode $VERSION  ($COMMIT, $DATE)"
fail=0
if [ "$MODE" = "--publish-only" ]; then
  : # no build loop — publish-only verifies + uploads the existing tree
else
for entry in "${TARGETS[@]}"; do
  set -- $entry
  triple=$1; platform=$2
  printf '    %-18s ' "$platform"
  if ! zig build $(flags_for "$triple") -Dstrip=true \
        -Dversion="$VERSION" -Dcommit="$COMMIT" -Dbuild-date="$DATE" \
        --prefix "$DIST/.build/$platform" >/tmp/ycode_build_$platform.log 2>&1; then
    echo "FAIL (see /tmp/ycode_build_$platform.log)"; tail -5 "/tmp/ycode_build_$platform.log" | sed 's/^/        /'
    fail=1; continue
  fi
  bin=$DIST/.build/$platform/bin/ycode
  name=ycode-$platform
  case "$platform" in windows-*) bin=$bin.exe; name=$name.exe ;; esac
  mv "$bin" "$OUT/$name"
  printf '%s\n' "$(du -h "$OUT/$name" | cut -f1)"
done
rm -rf "$DIST/.build"
[ $fail -eq 0 ] || { echo "!! some targets failed — dist/ is incomplete"; exit 1; }

# macOS: ad-hoc codesign (Gatekeeper on arm64 refuses unsigned binaries).
# Done here so the downloaded file is already signed; install.sh re-signs
# after download anyway because the signature can be invalidated by the
# download path's quarantine attribute — belt and braces.
if command -v codesign >/dev/null; then
  for f in "$OUT"/ycode-macos-*; do codesign -f -s - "$f" >/dev/null 2>&1 || true; done
fi
fi

if [ "$MODE" != "--publish-only" ]; then
  (cd "$OUT" && shasum -a 256 ycode-* > SHA256SUMS)
  printf '%s %s %s\n' "$VERSION" "$COMMIT" "$DATE" > "$OUT/version.txt"
  ln -sfn "$VERSION" "$DIST/latest"            # relative symlink → works after rsync
  cat "$OUT/SHA256SUMS"
  echo
  echo "==> dist/latest → $VERSION"
fi
publish_github() {
  [ -n "${GITHUB_TOKEN:-}" ] || { echo "!! GITHUB_TOKEN not set" >&2; exit 1; }
  REPO=${GITHUB_REPO:-pengkebao/ycode}
  TAG=v$VERSION
  echo "==> publishing to github.com/$REPO release $TAG"
  # Create the tag at HEAD (idempotent-ish: fail loudly if it exists elsewhere).
  if git rev-parse -q --verify "refs/tags/$TAG" >/dev/null; then
    echo "    tag $TAG already exists at $(git rev-parse --short "$TAG")"
  else
    git tag -a "$TAG" -m "ycode $TAG" && git push origin "$TAG"
  fi
  # Release notes: subject lines since the previous tag, capped.
  prev=$(git describe --tags --abbrev=0 "$TAG^" 2>/dev/null || true)
  if [ -n "$prev" ]; then
    notes=$(git log --no-merges --format='- %s' "$prev..$TAG")
  else
    notes=$(git log --no-merges --format='- %s' "$TAG" | head -40)
  fi
  api=https://api.github.com/repos/$REPO
  auth="Authorization: Bearer $GITHUB_TOKEN"
  # Release id (create if missing).
  rid=$(curl -fsS -H "$auth" "$api/releases/tags/$TAG" 2>/dev/null | python3 -c 'import sys,json;print(json.load(sys.stdin)["id"])' 2>/dev/null || true)
  if [ -z "$rid" ]; then
    rid=$(curl -fsS -H "$auth" -X POST "$api/releases" \
      -d "$(python3 -c 'import json,sys;print(json.dumps({"tag_name":sys.argv[1],"name":"ycode "+sys.argv[1],"body":sys.argv[2],"draft":False,"prerelease":False}))' "$TAG" "## Changes since ${prev:-initial}

$notes")" | python3 -c 'import sys,json;print(json.load(sys.stdin)["id"])')
  fi
  # Upload every artifact; replace same-named assets on re-run.
  for f in "$OUT"/ycode-* "$OUT"/SHA256SUMS "$OUT"/version.txt; do
    b=$(basename "$f")
    aid=$(curl -fsS -H "$auth" "$api/releases/$rid/assets" | python3 -c 'import sys,json;print(next((a["id"] for a in json.load(sys.stdin) if a["name"]==sys.argv[1]),""))' "$b")
    [ -n "$aid" ] && curl -fsS -H "$auth" -X DELETE "$api/releases/assets/$aid" >/dev/null
    upload_url=$(curl -fsS -H "$auth" "$api/releases/$rid" | python3 -c 'import sys,json;print(json.load(sys.stdin)["upload_url"].split("{")[0])')
    curl -fsS -H "$auth" -H "Content-Type: application/octet-stream" \
      --data-binary @"$f" "$upload_url?name=$b" >/dev/null && echo "    uploaded $b"
  done
  echo "==> https://github.com/$REPO/releases/tag/$TAG"
}
echo "==> done: $OUT"

if [ "$MODE" = "--publish-only" ]; then
  # The publish path must NOT rebuild: it publishes whatever a previous
  # release.sh run produced. Verify the tree matches YCODE_VERSION instead of
  # silently re-building a DIFFERENT (default 0.1.0) tree and overwriting
  # dist/latest (this exact accident happened: --publish-only without
  # YCODE_VERSION clobbered the 0.1.0 dist with a 0.2.0-code build).
  [ -f "$OUT/SHA256SUMS" ] || { echo "!! dist/$VERSION missing — run: YCODE_VERSION=$VERSION bash tools/release.sh first" >&2; exit 1; }
  built_ver=$(cut -d' ' -f1 "$OUT/version.txt" 2>/dev/null || true)
  [ "$built_ver" = "$VERSION" ] || { echo "!! dist/$VERSION/version.txt says '$built_ver' — rebuilt tree mismatch; aborting publish" >&2; exit 1; }
  publish_github
  exit 0
fi
if [ "$MODE" = "--github" ]; then
  publish_github
  exit 0
fi
exit 0

