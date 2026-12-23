#!/usr/bin/env python3
"""TUI approval dialog, end to end through a real pty.

A permission rule says "ask" for `touch*`. The mock model asks for exactly
one bash call. The harness waits for the y/n dialog to appear on screen,
sends a key, and checks the side effect:

  y      → the command runs (marker file exists)
  n      → denied  (no marker; the model received "user denied")
  Esc    → denied
  ctrl+c → denied, and ycode is STILL RUNNING (ctrl+c cancels the call, it
           does not exit — a second ctrl+c would)

Also proves the dialog really was on screen (so the test cannot pass by the
call silently running), and that strict mode never shows it.
"""
import os, pty, select, sys, time, json, threading, fcntl, struct, termios, re
from http.server import BaseHTTPRequestHandler, HTTPServer
import pyte

BIN = os.path.abspath(sys.argv[1])
ROWS, COLS = 30, 110

def run_case(key_name: str, mode: str, want_dialog: bool, want_ran: bool) -> bool:
    W = f"/tmp/ycode-tui-approval-{key_name}-{mode}"; os.system(f"rm -rf {W} && mkdir -p {W}/agent {W}/proj")
    MARKER = f"{W}/proj/ran"
    state = {"hits": 0, "tool_result": None}
    class H(BaseHTTPRequestHandler):
        def log_message(self, *a): pass
        def do_POST(self):
            body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
            state["hits"] += 1
            msgs = body.get("messages", [])
            last = msgs[-1] if msgs else {}
            self.send_response(200); self.send_header("Content-Type", "text/event-stream"); self.end_headers()
            def ch(o): self.wfile.write(b"data: " + json.dumps(o).encode() + b"\n\n"); self.wfile.flush()
            if last.get("role") == "tool":
                state["tool_result"] = str(last.get("content", ""))[:120]
                ch({"choices": [{"delta": {"content": "done"}, "finish_reason": "stop"}]})
            elif state["hits"] == 1:
                ch({"choices": [{"delta": {"tool_calls": [{"index": 0, "id": "c1", "type": "function",
                     "function": {"name": "bash", "arguments": json.dumps({"command": f"touch {MARKER}"})}}]}}]})
                ch({"choices": [{"delta": {}, "finish_reason": "tool_calls"}]})
            else:
                ch({"choices": [{"delta": {"content": "done"}, "finish_reason": "stop"}]})
            self.wfile.write(b"data: [DONE]\n\n"); self.wfile.flush()
    srv = HTTPServer(("127.0.0.1", 0), H); MP = srv.server_address[1]
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    open(f"{W}/agent/models.json", "w").write(json.dumps({"providers": {"mock": {"baseUrl": f"http://127.0.0.1:{MP}/v1",
        "api": "openai-completions", "apiKey": "x", "models": [{"id": "m", "name": "m", "contextWindow": 200000, "maxTokens": 8000}]}}}))
    open(f"{W}/agent/settings.json", "w").write(json.dumps({"defaultProvider": "mock", "defaultModel": "m",
        "permissionMode": mode, "permission": {"tools": {}, "bash": {"touch*": "ask"}}}))
    env = dict(HOME=W, YCODE_AGENT_DIR=f"{W}/agent", TERM="xterm-256color", PATH=os.environ["PATH"])
    pid, fd = pty.fork()
    if pid == 0:
        os.chdir(f"{W}/proj"); os.execve(BIN, [BIN], env)
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", ROWS, COLS, 0, 0))
    screen = pyte.Screen(COLS, ROWS); stream = pyte.ByteStream(screen)
    APC = re.compile(rb"\x1b_[^\x07\x1b]*(?:\x07|\x1b\\)?", re.S)
    def pump(t):
        end = time.time() + t
        while time.time() < end:
            r, _, _ = select.select([fd], [], [], 0.05)
            if r:
                try: d = os.read(fd, 65536)
                except OSError: return
                try: stream.feed(APC.sub(b"", d))
                except Exception: pass
    def text(): return "\n".join("".join(screen.buffer[y][x].data or " " for x in range(COLS)) for y in range(ROWS))

    pump(2.5)
    os.write(fd, b"go\r")
    # wait for the dialog
    dialog = False; t0 = time.time()
    while time.time() - t0 < 6:
        pump(0.1)
        if "Permission required" in text(): dialog = True; break
        if state["tool_result"]: break
    if dialog:
        if   key_name == "y":   os.write(fd, b"y")
        elif key_name == "n":   os.write(fd, b"n")
        elif key_name == "esc": os.write(fd, b"\x1b")
        elif key_name == "ctrlc": os.write(fd, b"\x03")
        pump(4.0)
    else:
        pump(3.0)
    ran = os.path.exists(MARKER)
    alive = True
    try: os.kill(pid, 0)
    except OSError: alive = False
    os.kill(pid, 9); pump(0.2)
    res = state["tool_result"] or ""
    ok = (dialog == want_dialog) and (ran == want_ran) and (not dialog or alive)
    print(f"{'ok  ' if ok else 'FAIL'} mode={mode:6s} key={key_name:6s} dialog={dialog!s:5s} ran={ran!s:5s} alive={alive!s:5s} result={res[:48]!r}")
    os.system(f"rm -rf {W}")
    return ok

cases = [
    ("y",     "custom", True,  True),
    ("n",     "custom", True,  False),
    ("esc",   "custom", True,  False),
    ("ctrlc", "custom", True,  False),
    ("y",     "strict", False, False),   # strict: ask → deny, never prompts
]
results = [run_case(*c) for c in cases]
print("RESULT:", "PASS" if all(results) else "FAIL")
sys.exit(0 if all(results) else 1)
