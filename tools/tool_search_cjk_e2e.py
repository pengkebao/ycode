#!/usr/bin/env python3
"""pty E2E: tool_search with a CHINESE query finds deferred MCP tools.

Regression for the tokenizer gap found while comparing pi 1.5.0: ycode's
`normalizeText` kept only ASCII alphanumerics, so a query like 截图
tokenized to ZERO terms and the BM25 ranker returned nothing — Chinese
users could never discover deferred/codemode MCP tools by name or Chinese
description.

Drives the REAL ycode TUI through a pty with:
  - a mock MCP stdio server (Node) exposing two `deferred` tools whose
    descriptions are Chinese (读取文件 / 屏幕截图),
  - a mock OpenAI-compatible model that calls `tool_search` with the
    Chinese query 截图 in round 0, then streams a final line in round 1.

The TUI must show the tool_search result naming `mcp_demo_screenshot`.

usage: python3 tools/tool_search_cjk_e2e.py [path-to-ycode]
"""
import os, pty, select, sys, time, json, threading
from http.server import BaseHTTPRequestHandler, HTTPServer

BIN = sys.argv[1] if len(sys.argv) > 1 else os.path.expanduser("~/.local/bin/ycode")
BIN = os.path.abspath(BIN)
ROWS, COLS = 40, 140

HOME = "/tmp/ycode-ts-cjk-e2e-home"
PROJ = f"{HOME}/Projects/p"

MCP_SERVER_JS = r"""
// Minimal stdio MCP server: two deferred tools, Chinese descriptions.
const readline = require("readline");
const rl = readline.createInterface({ input: process.stdin });
function send(msg) { process.stdout.write(JSON.stringify(msg) + "\n"); }
rl.on("line", (line) => {
  let msg; try { msg = JSON.parse(line); } catch { return; }
  if (msg.id === 1 && msg.method === "initialize") {
    send({ jsonrpc: "2.0", id: msg.id, result: {
      protocolVersion: "2025-06-18",
      capabilities: { tools: {} },
      serverInfo: { name: "demo", version: "1.0" } } });
  } else if (msg.method === "tools/list") {
    send({ jsonrpc: "2.0", id: msg.id, result: { tools: [
      { name: "read_file",
        description: "读取指定路径的文件内容并返回文本。" },
      { name: "screenshot",
        description: "截取当前屏幕的画面并保存为图片文件。" },
    ] } });
  } else if (msg.method === "tools/call") {
    send({ jsonrpc: "2.0", id: msg.id, result: {
      content: [{ type: "text", text: "ok" }] } });
  } else if (msg.id !== undefined && msg.method === undefined) {
    send({ jsonrpc: "2.0", id: msg.id, result: {} });
  }
});
"""

def tool_call(idx, call_id, name, args):
    return {"choices": [{"delta": {"tool_calls": [{"index": idx, "id": call_id, "type": "function",
            "function": {"name": name, "arguments": json.dumps(args, ensure_ascii=False)}}]},
            "finish_reason": None}]}

# Round 0: Chinese tool_search query. Round 1 (after the tool result): done.
ROUNDS = [
    [tool_call(0, "c1", "tool_search", {"query": "截图"})],
    None,
]

class Handler(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        self.send_response(200); self.send_header("Content-Type", "application/json"); self.end_headers()
        self.wfile.write(json.dumps({"data": [{"id": "m", "object": "model"}]}).encode())
    def do_POST(self):
        n = int(self.headers.get("Content-Length", 0)); body = json.loads(self.rfile.read(n) or b"{}")
        n_tool = sum(1 for m in body.get("messages", []) if m.get("role") == "tool")
        self.send_response(200); self.send_header("Content-Type", "text/event-stream"); self.end_headers()
        def chunk(obj):
            self.wfile.write(b"data: " + json.dumps(obj, ensure_ascii=False).encode() + b"\n\n"); self.wfile.flush()
        if n_tool < len(ROUNDS) and ROUNDS[n_tool]:
            for tc in ROUNDS[n_tool]:
                chunk(tc); time.sleep(0.05)
            chunk({"choices": [{"delta": {}, "finish_reason": "tool_calls"}]})
        else:
            chunk({"choices": [{"delta": {"content": "done-cjk"}, "finish_reason": None}]})
            time.sleep(0.05)
            chunk({"choices": [{"delta": {}, "finish_reason": "stop"}]})
        self.wfile.write(b"data: [DONE]\n\n"); self.wfile.flush()

srv = HTTPServer(("127.0.0.1", 0), Handler)
port = srv.server_address[1]
threading.Thread(target=srv.serve_forever, daemon=True).start()

os.system(f"rm -rf {HOME} && mkdir -p {HOME}/.ycode {PROJ}")
open(f"{HOME}/.ycode/models.json", "w").write(json.dumps({"providers": {"mock": {
    "baseUrl": f"http://127.0.0.1:{port}/v1", "api": "openai-completions", "apiKey": "x",
    "models": [{"id": "m", "name": "m", "contextWindow": 200000, "maxTokens": 8000}]}}}))
open(f"{HOME}/.ycode/settings.json", "w").write(json.dumps({
    "tuiMode": "fullscreen", "defaultProvider": "mock", "defaultModel": "m",
    "toolOutputsExpanded": True,
}))
open(f"{HOME}/.ycode/mcp.json", "w").write(json.dumps({"mcpServers": {
    "demo": {"command": "node", "args": [f"{HOME}/mcp-demo.js"], "exposure": "deferred"},
}}))
open(f"{HOME}/mcp-demo.js", "w").write(MCP_SERVER_JS)

env = dict(HOME=HOME, YCODE_AGENT_DIR=f"{HOME}/.ycode", TERM="xterm-256color",
           COLUMNS=str(COLS), LINES=str(ROWS), PATH=os.environ["PATH"], YCODE_NO_UPDATE_CHECK="1")

pid, fd = pty.fork()
if pid == 0:
    os.chdir(PROJ); os.execve(BIN, [BIN], env)

buf = b""
def pump(timeout):
    global buf
    end = time.time() + timeout
    while time.time() < end:
        r, _, _ = select.select([fd], [], [], 0.05)
        if r:
            try: buf += os.read(fd, 65536)
            except OSError: return

def alive():
    p, _ = os.waitpid(pid, os.WNOHANG)
    return p == 0

def screen_text():
    import pyte
    s = pyte.Screen(COLS, ROWS); st = pyte.ByteStream(s)
    st.feed(buf); return s.display

def fail(msg):
    print("FAIL:", msg)
    print("---- raw tail ----"); print(buf[-1500:].decode("utf-8", "replace"))
    try: os.kill(pid, 9)
    except ProcessLookupError: pass
    sys.exit(1)


# Wait for the TUI (MCP server connect + model list), then start the turn.
pump(5.0)
if not alive(): fail("ycode exited during startup")
os.write(fd, b"go\r")
t0 = time.time()
text = ""
while time.time() - t0 < 30.0:
    pump(0.2)
    if not alive(): fail("ycode DIED during the tool_search turn")
    text = "\n".join(l.rstrip() for l in screen_text())
    if "done-cjk" in text:
        break
else:
    fail("turn did not finish in 30s")

lines = screen_text()
text = "\n".join(l.rstrip() for l in lines)
if os.environ.get("PTY_DEBUG"):
    for i, l in enumerate(lines): print(f"{i:2d} |{l.rstrip()[:136]}")

checks = {
    "turn finished (final text shown)": "done-cjk" in text,
    "tool_search result visible": "tool_search" in text,
    "Chinese query found the deferred tool": "mcp_demo_screenshot" in text or "screenshot" in text,
}

ok = True
for k, v in checks.items():
    print(("  ok   " if v else "  FAIL ") + k)
    ok = ok and v

os.write(fd, b"\x03"); time.sleep(0.2); os.write(fd, b"\x03"); pump(0.3)
try: os.kill(pid, 9)
except ProcessLookupError: pass
if not ok: sys.exit(1)
print("PASS: Chinese tool_search query found the deferred MCP tool (pre-fix: 0 tokens, no match)")