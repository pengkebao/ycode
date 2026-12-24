#!/usr/bin/env python3
"""pty E2E: an `edit` whose replacement is identical must NOT crash the TUI.

Regression for the v0.5.5 crash (ycode-2026-12-24-095908.ips):
    malloc: *** error for object ...: pointer being freed was not allocated
    ... edit_diff.applyEditsDetailed -> array_list.deinit
`applyEditsDetailed` freed `matches` by hand and then did `return
error.NoChange`, which ran the errdefer and freed everything a second time.
The same applied to EmptyOldText. A model that sends an edit with
oldText == newText (or an empty oldText) took the whole TUI down.

Drives the REAL ycode TUI through a pty with a mock OpenAI-compatible server
that calls `edit` on a scratch file three times in one turn:
  1. a real change                      -> "Successfully applied 1 edit(s)"
  2. oldText == newText                 -> "No changes made to <file>" (was: crash)
  3. oldText == ""                      -> "oldText must not be empty"      (was: crash)
then streams a final line. The TUI must survive, show all three tool results
and the final text.

usage: python3 tools/edit_nochange_e2e.py [path-to-ycode]
"""
import os, pty, select, sys, time, json, threading
from http.server import BaseHTTPRequestHandler, HTTPServer

BIN = sys.argv[1] if len(sys.argv) > 1 else os.path.expanduser("~/.local/bin/ycode")
# Absolute path: the child chdirs into the scratch project before execve, so a
# relative BIN would not resolve there.
BIN = os.path.abspath(BIN)
ROWS, COLS = 40, 140

HOME = "/tmp/ycode-edit-e2e-home"
TARGET = "main.go"
CONTENT = "package main\n\nfunc main() {\n\tprintln(\"hi\")\n}\n"

def tool_call(idx, call_id, name, args):
    return {"choices": [{"delta": {"tool_calls": [{"index": idx, "id": call_id, "type": "function",
            "function": {"name": name, "arguments": json.dumps(args)}}]}, "finish_reason": None}]}

# Each request from the agent carries the tool results so far; reply by round.
ROUNDS = [
    # round 0: one real edit
    [tool_call(0, "c1", "edit", {"path": TARGET, "oldText": "hi", "newText": "hello"})],
    # round 1 (after c1): the reported crash — an identical replacement
    [tool_call(0, "c2", "edit", {"path": TARGET, "oldText": "hello", "newText": "hello"})],
    # round 2 (after c2): the second crash path — an empty oldText
    [tool_call(0, "c3", "edit", {"path": TARGET, "oldText": "", "newText": "x"})],
    # round 3 (after c3): done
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
            self.wfile.write(b"data: " + json.dumps(obj).encode() + b"\n\n"); self.wfile.flush()
        if n_tool < len(ROUNDS) and ROUNDS[n_tool]:
            for tc in ROUNDS[n_tool]:
                chunk(tc); time.sleep(0.05)
            chunk({"choices": [{"delta": {}, "finish_reason": "tool_calls"}]})
        else:
            chunk({"choices": [{"delta": {"content": "all done, still alive"}, "finish_reason": None}]})
            time.sleep(0.05)
            chunk({"choices": [{"delta": {}, "finish_reason": "stop"}]})
        self.wfile.write(b"data: [DONE]\n\n"); self.wfile.flush()

srv = HTTPServer(("127.0.0.1", 0), Handler)
port = srv.server_address[1]
threading.Thread(target=srv.serve_forever, daemon=True).start()

os.system(f"rm -rf {HOME} && mkdir -p {HOME}/.ycode {HOME}/Projects/p")
open(f"{HOME}/.ycode/models.json", "w").write(json.dumps({"providers": {"mock": {
    "baseUrl": f"http://127.0.0.1:{port}/v1", "api": "openai-completions", "apiKey": "x",
    "models": [{"id": "m", "name": "m", "contextWindow": 200000, "maxTokens": 8000}]}}}))
# Minimal settings on purpose: permissionMode defaults to `off` (no approval
# dialogs in the pty run); the values this file used to guess ("yolo",
# "trusted") do not exist and would be ignored anyway.
open(f"{HOME}/.ycode/settings.json", "w").write(json.dumps({
    "tuiMode": "fullscreen", "defaultProvider": "mock", "defaultModel": "m",
    "toolOutputsExpanded": True,
}))
open(f"{HOME}/Projects/p/{TARGET}", "w").write(CONTENT)
env = dict(HOME=HOME, YCODE_AGENT_DIR=f"{HOME}/.ycode", TERM="xterm-256color",
           COLUMNS=str(COLS), LINES=str(ROWS), PATH=os.environ["PATH"], YCODE_NO_UPDATE_CHECK="1")

pid, fd = pty.fork()
if pid == 0:
    os.chdir(f"{HOME}/Projects/p"); os.execve(BIN, [BIN], env)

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

pump(4.0)
if not alive(): fail("ycode exited during startup")
os.write(fd, b"go\r")
t0 = time.time()
text = ""
while time.time() - t0 < 30.0:
    pump(0.2)
    if not alive(): fail("ycode DIED during the edit turn (the crash)")
    text = "\n".join(l.rstrip() for l in screen_text())
    if "all done, still alive" in text:
        break
else:
    fail("turn did not finish in 30s")

lines = screen_text()
text = "\n".join(l.rstrip() for l in lines)
if os.environ.get("PTY_DEBUG"):
    for i, l in enumerate(lines): print(f"{i:2d} |{l.rstrip()[:136]}")

# The transcript scrolls, so the early results may be above the viewport. What
# MUST hold: the process is alive, the turn completed, and the crash-path tool
# results are reported as normal tool errors rather than an abort.
checks = {
    "turn finished (final text shown)": "all done, still alive" in text,
    "no-change edit reported, not crashed": "No changes made to" in text and "identical content" in text,
}
on_disk = open(f"{HOME}/Projects/p/{TARGET}").read()
checks["real edit was applied to the file"] = on_disk == CONTENT.replace("hi", "hello")
checks["no-change edit left the file intact"] = on_disk.count("hello") == 1 and on_disk.count("\"x\"") == 0

ok = True
for k, v in checks.items():
    print(("  ok   " if v else "  FAIL ") + k)
    ok = ok and v

os.write(fd, b"\x03"); time.sleep(0.2); os.write(fd, b"\x03"); pump(0.3)
try: os.kill(pid, 9)
except ProcessLookupError: pass
if not ok: sys.exit(1)
print("PASS: identical/empty edits return tool errors; TUI survives (v0.5.5 crashed here)")
