#!/usr/bin/env bash
# Publish the site + download tree to ycode.yumakeji.cn.
#
#   deploy/deploy.sh            site only (index.html / css / js / installers)
#   deploy/deploy.sh --dl       site + dist/ → /srv/ycode/dl/ (run tools/release.sh first)
#   deploy/deploy.sh --nginx    also install deploy/nginx-ycode.conf and reload
#
# Needs SSH access to the box. Set YCODE_HOST (user@host, default root@ycode.yumakeji.cn)
# and optionally YCODE_SSH (extra ssh flags, e.g. "-p 2222"). rsync is --delete
# inside site/ but never inside dl/ (old versions stay downloadable).
set -euo pipefail
cd "$(dirname "$0")/.."

HOST=${YCODE_HOST:-root@ycode.yumakeji.cn}
SSH=${YCODE_SSH:-}
REMOTE_DIR=${YCODE_REMOTE_DIR:-/home/wwwroot/ycode}
DL=0; NGINX=0
for a in "$@"; do case "$a" in --dl) DL=1;; --nginx) NGINX=1;; *) echo "unknown arg $a" >&2; exit 2;; esac; done

echo "==> site → $HOST:$REMOTE_DIR"
ssh -n -o StrictHostKeyChecking=accept-new $SSH "$HOST" "mkdir -p '$REMOTE_DIR' '$REMOTE_DIR/dl'"
rsync -az --delete --timeout=120 -e "ssh -o StrictHostKeyChecking=accept-new $SSH" \
  --exclude shots --exclude 'dl/' \
  site/ "$HOST:$REMOTE_DIR/"
# installers at the root (deploy copies, the repo's copies stay canonical)
rsync -az --timeout=120 -e "ssh -o StrictHostKeyChecking=accept-new $SSH" install.sh install.ps1 "$HOST:$REMOTE_DIR/"

if [ $DL -eq 1 ]; then
  [ -d dist/latest ] || { echo "!! dist/latest missing — run tools/release.sh first" >&2; exit 1; }
  ver=$(readlink dist/latest)
  echo "==> dl/$ver (+ latest → $ver)"
  # 1) new version dir (never deletes older versions)
  rsync -az --timeout=120 -e "ssh -o StrictHostKeyChecking=accept-new $SSH" "dist/$ver/" "$HOST:$REMOTE_DIR/dl/$ver/"
  # 2) flip `latest` atomically on the remote (ln + rename: an installer
  #    reading `latest/` mid-flip sees either the old or the new target,
  #    never nothing)
  ssh -n -o StrictHostKeyChecking=accept-new $SSH "$HOST" "cd '$REMOTE_DIR/dl' && rm -f latest.tmp && ln -s '$ver' latest.tmp && mv -T latest.tmp latest"
fi

if [ $NGINX -eq 1 ]; then
  echo "==> nginx config"
  scp $SSH deploy/nginx-ycode.conf "$HOST:/etc/nginx/conf.d/ycode.conf"
  ssh -n -o StrictHostKeyChecking=accept-new $SSH "$HOST" "nginx -t && (systemctl reload nginx || nginx -s reload)"
fi

echo "==> verifying"
ver=$(curl -fsSL https://ycode.yumakeji.cn/dl/latest/version.txt | cut -d' ' -f1 || true)
[ -n "$ver" ] && echo "    https://ycode.yumakeji.cn  →  dl latest = $ver" || echo "    (https not reachable yet — TLS still to configure?)"
curl -fsSI https://ycode.yumakeji.cn/install.sh | grep -qi "200 OK" && echo "    install.sh served" || true
