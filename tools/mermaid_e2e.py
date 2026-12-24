#!/usr/bin/env python3
"""pty E2E: mermaid code blocks render as compact Unicode diagrams.

Drives the REAL ycode TUI through a pty with a mock OpenAI-compatible server
whose assistant reply contains:
  1. a flowchart mermaid block  → must appear as "Start ──▶ Ready?" rows,
     with the source lines (flowchart TD / A((Start)) ...) HIDDEN
  2. a sequenceDiagram block    → must appear as "Alice ──▶ Bob: Hello"
  3. a pie block (unsupported)  → must fall back to the source (visible)

usage: python3 tools/mermaid_e2e.py [path-to-ycode]
"""
import os, pty, select, sys, time, json, threading
from http.server import BaseHTTPRequestHandler, HTTPServer

BIN = sys.argv[1] if len(sys.argv) > 1 else os.path.expanduser("~/.local/bin/ycode")
# Absolute path: the child chdirs into the scratch project before execve,
# so a relative BIN would not resolve there.
BIN = os.path.abspath(BIN)
ROWS, COLS = 40, 120

MERMAID = (
    "Here is a diagram:\n"
    "```mermaid\n"
    "flowchart TD\n"
    "A((Start)) --> B{Ready?}\n"
    "B --> C[Done]\n"
    "```\n"
    "And a sequence:\n"
    "```mermaid\n"
    "sequenceDiagram\n"
    "Alice->>Bob: Hello\n"
    "Bob-->>Alice: Hi\n"
    "```\n"
    "Unsupported kind:\n"
    "```mermaid\n"
    "pie\n"
    '  "A" : 50\n'
    "```\n"
)

class Handler(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        self.send_response(200); self.send_header("Content-Type", "application/json"); self.end_headers()
        self.wfile.write(json.dumps({"data": [{"id": "m", "object": "model"}]}).encode())
    def do_POST(self):
        n = int(self.headers.get("Content-Length", 0)); self.rfile.read(n)
        self.send_response(200); self.send_header("Content-Type", "text/event-stream"); self.end_headers()
        for i in range(0, len(MERMAID), 24):
            self.wfile.write(b"data: " + json.dumps(
                {"choices": [{"delta": {"content": MERMAID[i:i+24]}, "finish_reason": None}]}).encode() + b"\n\n")
            self.wfile.flush(); time.sleep(0.01)
        self.wfile.write(b"data: " + json.dumps({"choices": [{"delta": {}, "finish_reason": "stop"}]}).encode() + b"\n\n")
        self.wfile.write(b"data: [DONE]\n\n"); self.wfile.flush()

srv = HTTPServer(("127.0.0.1", 0), Handler)
port = srv.server_address[1]
threading.Thread(target=srv.serve_forever, daemon=True).start()

home = "/tmp/ycode-mermaid-home"; os.system(f"rm -rf {home} && mkdir -p {home}/.ycode {home}/Projects/p")
open(f"{home}/.ycode/models.json", "w").write(json.dumps({"providers": {"mock": {
    "baseUrl": f"http://127.0.0.1:{port}/v1", "api": "openai-completions", "apiKey": "x",
    "models": [{"id": "m", "name": "m", "contextWindow": 200000, "maxTokens": 8000}]}}}))
open(f"{home}/.ycode/settings.json", "w").write(json.dumps({
    "tuiMode": "fullscreen", "defaultProvider": "mock", "defaultModel": "m",
    "markdown": {"mermaid": "streaming"},
}))
env = dict(HOME=home, YCODE_AGENT_DIR=f"{home}/.ycode", TERM="xterm-256color",
           COLUMNS=str(COLS), LINES=str(ROWS), PATH=os.environ["PATH"], YCODE_NO_UPDATE_CHECK="1")

pid, fd = pty.fork()
if pid == 0:
    os.chdir(f"{home}/Projects/p"); os.execve(BIN, [BIN], env)

buf = b""
def pump(timeout):
    global buf
    end = time.time() + timeout
    while time.time() < end:
        r, _, _ = select.select([fd], [], [], 0.05)
        if r:
            try: buf += os.read(fd, 65536)
            except OSError: return

def screen_text():
    import pyte
    s = pyte.Screen(COLS, ROWS); st = pyte.ByteStream(s)
    st.feed(buf); return s.display

pump(4.0)
os.write(fd, "go\r".encode())
t0 = time.time()
while time.time() - t0 < 15.0:
    pump(0.2)
    if "Done" in "".join(screen_text()):
        time.sleep(1.0); pump(0.5)
        break

lines = screen_text()
text = "\n".join(l.rstrip() for l in lines)
if os.environ.get("PTY_DEBUG"):
    for i, l in enumerate(lines): print(f"{i:2d} |{l.rstrip()[:118]}")
    sys.exit(0)

fails = []
# 1) flowchart rendered, source hidden
if "Start ──▶ Ready?" not in text: fails.append("flowchart arrow row missing")
if "Ready? ──▶ Done" not in text: fails.append("flowchart second edge missing")
if "A((Start))" in text: fails.append("flowchart source leaked (A((Start)))")
if "flowchart TD" in text: fails.append("flowchart header leaked")
# 2) sequence rendered
if "Alice ──▶ Bob: Hello" not in text: fails.append("sequence row missing")
if "Alice->>Bob" in text: fails.append("sequence source leaked")
# 3) pie falls back to source
if '"A" : 50' not in text: fails.append("pie fallback source missing")
if "pie" not in text: fails.append("pie header missing (fallback)")

os.write(fd, b"\x03"); time.sleep(0.3); os.write(fd, b"\x03")
try: os.kill(pid, 9)
except ProcessLookupError: pass

if fails:
    print("FAIL:")
    for f in fails: print("  -", f)
    sys.exit(1)
print("PASS: flowchart + sequence render as unicode; pie falls back to source")