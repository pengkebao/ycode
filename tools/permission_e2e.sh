#!/usr/bin/env bash
# Permission-mode matrix against a throwaway ycode GUI.
# Own agent dir + own project → the user's real config is never touched.
#   1. mock model on a fixed port (the GUI must know it at startup)
#   2. seed <work>/agent/{settings,models}.json
#   3. start the GUI, run the matrix, tear everything down.
set -u
BIN="${1:-$HOME/.local/bin/ycode}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK=$(mktemp -d /tmp/ycode-perm-run.XXXXXX)
MOCK_PORT=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')
TOKEN=0c6f55de5e9d7eefa08a758d697fc607
mkdir -p "$WORK/agent" "$WORK/proj/.ycode"
cat > "$WORK/agent/settings.json" <<JSON
{"defaultProvider":"mock","defaultModel":"m","defaultProjectTrust":"trusted"}
JSON
cat > "$WORK/agent/models.json" <<JSON
{"providers":{"mock":{"baseUrl":"http://127.0.0.1:$MOCK_PORT/v1","api":"openai-completions","apiKey":"x",
 "models":[{"id":"m","name":"m","contextWindow":200000,"maxTokens":8000}]}}}
JSON
( YCODE_DEBUG=1 YCODE_AGENT_DIR="$WORK/agent" YCODE_GUI_TOKEN="$TOKEN" "$BIN" gui > "$WORK/gui.log" 2>&1 & echo $! > "$WORK/pid" )
PORT=""
for _ in $(seq 1 40); do
  PORT=$(lsof -a -p "$(cat "$WORK/pid")" -iTCP -sTCP:LISTEN -P -n 2>/dev/null | awk 'NR>1{split($9,a,":"); print a[2]; exit}')
  [ -n "${PORT:-}" ] && break; sleep 0.25
done
[ -z "${PORT:-}" ] && { echo "GUI did not start:"; cat "$WORK/gui.log"; rm -rf "$WORK"; exit 2; }
echo "gui pid $(cat "$WORK/pid") port $PORT mock $MOCK_PORT work $WORK"
YCODE_PERM_AGENT_DIR="$WORK/agent" YCODE_PERM_MOCK_PORT="$MOCK_PORT" YCODE_PERM_PROJ="$WORK/proj" \
  python3 -u "$ROOT/tools/permission_e2e.py" "$PORT" "$TOKEN"
rc=$?
kill "$(cat "$WORK/pid")" 2>/dev/null; sleep 0.3; kill -9 "$(cat "$WORK/pid")" 2>/dev/null
[ "$rc" -eq 0 ] && rm -rf "$WORK" || echo "kept $WORK for inspection"; grep -a "perm-debug" "$WORK/gui.log" | head -12
exit $rc
