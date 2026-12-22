#!/usr/bin/env python3
"""pty E2E: reproduce the "double Working / text inside the editor" TUI bug.

Drives the REAL ycode binary through a pty with a mock OpenAI-compatible
server that (1) streams a long assistant message, (2) calls a slow bash tool
(3 s), (3) streams more. While the tool is pending (the `Elapsed` timer is
re-rendering its row every second) the script scrolls UP so the view is
pinned, then samples the screen every 100 ms for the rest of the turn and
asserts the layout invariant: exactly ONE "Working" border row, and no
transcript text below it.

Status: the harness drives the layout invariant through a real turn, but in
this scripted scenario the Elapsed row never lands inside the pinned viewport,
so it does NOT reproduce the reported double-Working screen. It is kept as a
regression smoke test and a starting point for a tighter reproduction.

usage: python3 tools/tui_pty_check.py [path-to-ycode]
"""
import os, pty, select, sys, time, json, threading, re
from http.server import BaseHTTPRequestHandler, HTTPServer

BIN = sys.argv[1] if len(sys.argv) > 1 else os.path.expanduser("~/.local/bin/ycode")
ROWS, COLS = 30, 120

# ---- mock LLM ---------------------------------------------------------------
class Handler(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        self.send_response(200); self.send_header("Content-Type", "application/json"); self.end_headers()
        self.wfile.write(json.dumps({"data": [{"id": "m", "object": "model"}]}).encode())
    def do_POST(self):
        n = int(self.headers.get("Content-Length", 0)); body = json.loads(self.rfile.read(n) or b"{}")
        msgs = body.get("messages", [])
        n_tool = sum(1 for m in msgs if m.get("role") == "tool")
        last_tool = n_tool >= 1
        self.send_response(200); self.send_header("Content-Type", "text/event-stream"); self.end_headers()
        def chunk(obj):
            self.wfile.write(b"data: " + json.dumps(obj).encode() + b"\n\n"); self.wfile.flush()
        if not last_tool:
            # 1) a few text rows, then a slow bash call (pending 6 s): the
            #    Elapsed timer re-renders the card every second; with the
            #    view pinned the card sits INSIDE the viewport.
            for i in range(30):
                chunk({"choices": [{"delta": {"content": f"line {i:02d} " + "x" * 60 + "\n"}}]})
                time.sleep(0.01)
            chunk({"choices": [{"delta": {"tool_calls": [{"index": 0, "id": "c1", "type": "function",
                       "function": {"name": "bash", "arguments": json.dumps({"command": "sleep 6; echo done"})}}]}}]})
            # 2) long text streams AFTER the tool call (same turn, before the
            #    tool result arrives is impossible; so stream it after)
            chunk({"choices": [{"delta": {}, "finish_reason": "tool_calls"}]}); chunk({"choices": [{"delta": {}, "finish_reason": "stop"}]})
        else:
            for i in range(40):
                chunk({"choices": [{"delta": {"content": f"line {i:02d} " + "x" * 60 + "\n"}}]})
                time.sleep(0.01)
            chunk({"choices": [{"delta": {"tool_calls": [{"index": 0, "id": "c2", "type": "function",
                       "function": {"name": "bash", "arguments": json.dumps({"command": "sleep 6; echo done2"})}}]}}]})
            chunk({"choices": [{"delta": {}, "finish_reason": "tool_calls"}]}); chunk({"choices": [{"delta": {}, "finish_reason": "stop"}]})
        self.wfile.write(b"data: [DONE]\n\n"); self.wfile.flush()

srv = HTTPServer(("127.0.0.1", 0), Handler)
port = srv.server_address[1]
threading.Thread(target=srv.serve_forever, daemon=True).start()

# ---- scratch HOME + settings -------------------------------------------------
home = "/tmp/ycode-pty-home"; os.system(f"rm -rf {home} && mkdir -p {home}/.ycode")
os.makedirs(f"{home}/Projects/p", exist_ok=True)
open(f"{home}/.ycode/models.json", "w").write(json.dumps({"providers": {"mock": {
    "baseUrl": f"http://127.0.0.1:{port}/v1", "api": "openai-completions", "apiKey": "x",
    "models": [{"id": "m", "name": "m", "contextWindow": 200000, "maxTokens": 8000}]}}}))
open(f"{home}/.ycode/settings.json", "w").write(json.dumps({
    "tuiMode": "fullscreen", "defaultProvider": "mock", "defaultModel": "m",
    "fullscreenWheelScrollLines": 2,
}))
env = dict(HOME=home, YCODE_AGENT_DIR=f"{home}/.ycode", TERM="xterm-256color", COLUMNS=str(COLS), LINES=str(ROWS),
           PATH=os.environ["PATH"], YCODE_NO_UPDATE_CHECK="1")

# ---- run under pty ------------------------------------------------------------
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
    """Crude screen reconstruction: replay the byte stream through a tiny VT."""
    import pyte  # optional
    s = pyte.Screen(COLS, ROWS); st = pyte.ByteStream(s)
    st.feed(buf); return s.display

pump(4.0)
os.write(fd, "go\r".encode())         # submit the prompt
time.sleep(1.5); pump(0.3)
# scroll UP while the bash tool is pending (Elapsed timer active) → pinned view
# Scroll up just a few rows (mouse wheel SGR: button 4 = wheel up) so the
# pending tool card + its Elapsed row stay INSIDE the viewport while pinned.
# 1 wheel-up = ~5 rows: the last doc rows (line 3x, the tool card, Elapsed)
# stay in view while the view is pinned just above the end.
os.write(fd, b"\x1b[<64;10;10M\x1b[<64;10;10m"); pump(0.15)

if os.environ.get("PTY_DEBUG"):
    for i, l in enumerate(screen_text()): print(f"{i:2d} |{l.rstrip()[:118]}")
    sys.exit(0)
# sample the screen for the rest of the turn
bad = []; samples = 0; elapsed_seen = 0; pinned = 0; t0 = time.time()
while time.time() - t0 < 12.0:
    pump(0.1)
    try: lines = screen_text()
    except ImportError:
        print("pyte not installed: brew install python-pyte / pip install pyte"); sys.exit(2)
    samples += 1
    if any("Elapsed" in l for l in lines): elapsed_seen += 1
    if any("Jump to latest" in l for l in lines): pinned += 1
    working_rows = [i for i, l in enumerate(lines) if "Working" in l]
    if len(working_rows) != 1:
        bad.append((samples, "Working rows", working_rows, [l.rstrip() for l in lines]))
        continue
    br = working_rows[0]
    # below the border: editor (1+ rows), bottom border, cwd, status. No transcript text.
    for i in range(br + 2, ROWS - 2):
        l = lines[i].rstrip()
        if "Jump to latest" in l or re.match(r"^\s*line \d\d", l) or re.match(r"^\s*tail \d\d", l):
            bad.append((samples, "text below border", i, l)); break
os.kill(pid, 9); pump(0.2)
print(f"samples={samples} elapsed_seen={elapsed_seen} pinned={pinned} bad={len(bad)}")
for b in bad[:4]:
    print("  BAD", b[0], b[1], b[2] if len(b) > 3 else "")
    if len(b) == 4 and isinstance(b[3], list):
        for l in b[3]: print("    |", l[:118])
sys.exit(1 if bad else 0)
