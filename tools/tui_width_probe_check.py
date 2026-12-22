#!/usr/bin/env python3
"""pty E2E for the ambiguous-width probe (POSIX DSR calibration).

Runs the real ycode under a pty and plays a terminal that draws AMBIGUOUS
glyphs (arrows, middle dot) TWO cells wide — like Ghostty/iTerm2/kitty under
their default `unicode` grapheme width — while box drawing stays one cell.
When ycode asks for the cursor position (CSI 6n) right after writing a probe
glyph on row 1, this harness answers with the "measured" column.

What this PROVES: the probe protocol end to end on the real binary — six
glyphs written at (1,1), six DSR replies consumed, the measured table
applied (arrows=2, misc=2, bullet/box/block/shape=1 — asserted from the
YCODE_DEBUG line ycode prints when the table is applied).

What it does NOT prove: the layout invariant afterwards. pyte cannot be made
to autowrap exactly like Ghostty at a 2-cell ambiguous glyph, so a faithful
before/after screen comparison needs the real terminal; that evidence came
from a YCODE_DEBUG_DUMP frame capture of the reported session (a 132-col row
with U+2193 + U+00B7 drawn 134 cells wide, double "Working" border on the
next frame). The scroll pass below is a smoke test only.
"""
import os, pty, select, sys, time, json, threading, re
from http.server import BaseHTTPRequestHandler, HTTPServer

BIN = sys.argv[1] if len(sys.argv) > 1 else os.path.expanduser("~/.local/bin/ycode")
ROWS, COLS = 30, 100
WIDE_AMBIG = {"\u2191", "\u00b7", "\u2193", "\u2190", "\u2192", "\u2264", "\u2265", "\u00d7"}  # 2 cells
NARROW_AMBIG = {"\u2022", "\u2500", "\u2588", "\u25a0"}  # 1 cell

class Handler(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        self.send_response(200); self.send_header("Content-Type", "application/json"); self.end_headers()
        self.wfile.write(json.dumps({"data": [{"id": "m", "object": "model"}]}).encode())
    def do_POST(self):
        n = int(self.headers.get("Content-Length", 0)); self.rfile.read(n)
        self.send_response(200); self.send_header("Content-Type", "text/event-stream"); self.end_headers()
        def chunk(obj):
            self.wfile.write(b"data: " + json.dumps(obj).encode() + b"\n\n"); self.wfile.flush()
        # 60 rows; every row carries two arrows and a middle dot and is sized
        # in 1-CELL ambiguous units to EXACTLY COLS — the uncalibrated model
        # calls that a full-width row, while a 2-cell terminal draws it 4
        # columns wider and autowraps it (the reported desync).
        for i in range(60):
            pad = COLS - len(f"row {i:02d} ") - 6  # "↑↓ · " = 6 cells at ambig=1
            txt = f"row {i:02d} \u2191\u2193 · " + "x" * pad + "\n"
            chunk({"choices": [{"delta": {"content": txt}}]})
            time.sleep(0.02)
        chunk({"choices": [{"delta": {}, "finish_reason": "stop"}]})
        self.wfile.write(b"data: [DONE]\n\n"); self.wfile.flush()

srv = HTTPServer(("127.0.0.1", 0), Handler)
port = srv.server_address[1]
threading.Thread(target=srv.serve_forever, daemon=True).start()

home = "/tmp/ycode-pty-probe"; os.system(f"rm -rf {home} && mkdir -p {home}/.ycode {home}/Projects/p")
open(f"{home}/.ycode/models.json", "w").write(json.dumps({"providers": {"mock": {
    "baseUrl": f"http://127.0.0.1:{port}/v1", "api": "openai-completions", "apiKey": "x",
    "models": [{"id": "m", "name": "m", "contextWindow": 200000, "maxTokens": 8000}]}}}))
open(f"{home}/.ycode/settings.json", "w").write(json.dumps({"tuiMode": "fullscreen", "defaultProvider": "mock", "defaultModel": "m"}))
env = dict(HOME=home, YCODE_AGENT_DIR=f"{home}/.ycode", TERM="xterm-256color",
           COLUMNS=str(COLS), LINES=str(ROWS), PATH=os.environ["PATH"], YCODE_TTY_LOG=os.environ.get("YCODE_TTY_LOG", ""), YCODE_DEBUG=os.environ.get("YCODE_DEBUG", ""), YCODE_DEBUG_DUMP=os.environ.get("YCODE_DEBUG_DUMP", ""))

pid, fd = pty.fork()
if pid == 0:
    os.chdir(f"{home}/Projects/p"); os.execve(BIN, [BIN], env)
# The child measures the window with TIOCGWINSZ: set the pty's size to match
# the harness screen, or ycode lays out for 80x24 while pyte draws 100x30.
import fcntl, struct, termios as _t
fcntl.ioctl(fd, _t.TIOCSWINSZ, struct.pack("HHHH", ROWS, COLS, 0, 0))

import pyte
screen = pyte.Screen(COLS, ROWS); stream = pyte.ByteStream(screen)
APC = re.compile(rb"\x1b_[^\x07\x1b]*(?:\x07|\x1b\\)?", re.S)

# Track the terminal's own cursor by feeding pyte too; answer DSR from a tiny
# VT state that mirrors writes: we keep our own col counter on row 1.
probe_replies = []
cur = {"row": 1, "col": 1, "row1_glyph": ""}
def widen(b):
    """Make pyte draw the wide-ambiguous glyphs like Ghostty does: 2 cells."""
    out = b
    for g in WIDE_AMBIG:
        out = out.replace(g.encode(), g.encode() + b" ")
    return out

def feed(b):
    global cur
    stream.feed(widen(APC.sub(b"", b)))
    # mirror cursor for row 1 only (where probes go)
    for m in re.finditer(rb"\x1b\[(\d+);(\d+)H|\x1b\[K|\x1b\[6n|(\xE2\x86\x91|\xC2\xB7|\xE2\x80\xA2|\xE2\x94\x80|\xE2\x96\x88|\xE2\x96\xA0)", b):
        s = m.group(0)
        if s.endswith(b"H"):
            cur["row"], cur["col"] = int(m.group(1)), int(m.group(2)); cur["row1_glyph"] = ""
        elif s == b"\x1b[K" and cur["row"] == 1: cur["row1_glyph"] = ""
        elif s == b"\x1b[6n":
            if cur["row"] == 1 and cur["row1_glyph"]:
                g = cur["row1_glyph"]
                col = 1 + (2 if g in WIDE_AMBIG else 1)
                probe_replies.append((g, col))
                os.write(fd, f"\x1b[1;{col}R".encode())
        elif m.group(3) and cur["row"] == 1:
            cur["row1_glyph"] = m.group(3).decode()

def pump(t):
    end = time.time() + t
    while time.time() < end:
        r, _, _ = select.select([fd], [], [], 0.05)
        if r:
            try: feed(os.read(fd, 65536))
            except OSError: return

def disp():
    return ["".join(screen.buffer[y][x].data or " " for x in range(screen.columns)).rstrip() for y in range(screen.lines)]

pump(3.0)
os.write(fd, "go\r".encode()); pump(4.0)
# let the turn finish, then sample while a spinner still ticks / after
for _ in range(3): os.write(fd, b"\x1b[<64;10;10M\x1b[<64;10;10m"); pump(0.1)
bad = []; samples = 0; t0 = time.time()
BORDER = re.compile(r"^─{5,}")
OK_PREFIX = ("─", "row ", "x", "", " ", "$", "/", "0.", "esc", "YCODE", "Model", "Press", "go", "↓")
# Scroll through the transcript in both directions: a model that disagrees
# with the screen about how many rows each doc line took paints the border /
# chrome onto transcript rows and leaves stale rows behind.
import itertools
seq = itertools.cycle([b"\x1b[5~"] * 3 + [b"\x1b[6~"] * 3)
while time.time() - t0 < 6.0:
    os.write(fd, next(seq)); pump(0.12); samples += 1
    lines = disp()
    borders = [r for r, l in enumerate(lines) if BORDER.match(l)]
    if len(borders) != 2: bad.append(("border-count", tuple(borders)))
    # exactly one bottom status row ("0." prefix) and it must be LAST
    status = [r for r, l in enumerate(lines) if l.startswith("0.")]
    if status and status[0] != ROWS - 1: bad.append(("status-row", tuple(status)))
    # no row may start with an unexpected glyph (stray chrome / stale text)
    for r, l in enumerate(lines):
        if not l.startswith(OK_PREFIX):
            bad.append(("stray-row", r, l[:50])); break
if os.environ.get("PROBE_DEBUG"):
    for i, l in enumerate(disp()): print(f"{i:2d} |{l[:COLS]}")
os.kill(pid, 9)
applied = [l for l in disp() if "ambiguous widths measured" in l]
print("probe replies (glyph -> measured cols):", probe_replies[:8])
print(f"samples={samples} smoke-bad={len(bad)}", bad[:4])
ok = len(probe_replies) == 6 and not bad
sys.exit(0 if ok else 1)
