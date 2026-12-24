#!/usr/bin/env python3
"""Conpty E2E: does Ctrl+V (byte 0x16) reach ycode's paste_clipboard action?

Drives the REAL ycode.exe through a Windows pseudo-console (ConPTY) with a
mock OpenAI-compatible server, waits for the TUI to paint, then writes 0x16
to the pty input and checks whether a clipboard-image temp file appears.

Scenarios:
  A. clipboard has an IMAGE  -> expect %TEMP%\ycode-clipboard-*.png after 0x16
  B. clipboard has TEXT only -> expect the text in the editor after 0x16
  C. (sanity) no 0x16        -> expect neither (control)

usage: python tools/ctrlv_conpty_test.py [path-to-ycode]
"""
import os, sys, time, json, threading, ctypes, subprocess, tempfile

BIN = sys.argv[1] if len(sys.argv) > 1 else os.path.expandvars(r"%LOCALAPPDATA%\ycode\ycode.exe")
ROWS, COLS = 30, 120
HOME = os.path.expandvars(r"%TEMP%\ycode-ctrlv-home")

# ---- mock LLM --------------------------------------------------------------
from http.server import BaseHTTPRequestHandler, HTTPServer

class Handler(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        self.send_response(200); self.send_header("Content-Type", "application/json"); self.end_headers()
        self.wfile.write(json.dumps({"data": [{"id": "m", "object": "model"}]}).encode())
    def do_POST(self):
        n = int(self.headers.get("Content-Length", 0)); self.rfile.read(n)
        self.send_response(200); self.send_header("Content-Type", "text/event-stream"); self.end_headers()
        self.wfile.write(b'data: {"choices":[{"delta":{"content":"mock reply"}}]}\n\n')
        self.wfile.write(b'data: [DONE]\n\n'); self.wfile.flush()

srv = HTTPServer(("127.0.0.1", 0), Handler)
port = srv.server_address[1]
threading.Thread(target=srv.serve_forever, daemon=True).start()

# ---- scratch HOME + settings -------------------------------------------------
os.makedirs(HOME, exist_ok=True)
os.makedirs(f"{HOME}/.ycode", exist_ok=True)
open(f"{HOME}/.ycode/models.json", "w").write(json.dumps({"providers": {"mock": {
    "baseUrl": f"http://127.0.0.1:{port}/v1", "api": "openai-completions", "apiKey": "x",
    "models": [{"id": "m", "name": "m", "contextWindow": 200000, "maxTokens": 8000}]}}}))
open(f"{HOME}/.ycode/settings.json", "w").write(json.dumps({
    "tuiMode": "fullscreen", "defaultProvider": "mock", "defaultModel": "m",
    "defaultProjectTrust": "always",
}))

# ---- conpty ------------------------------------------------------------------
kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)

class COORD(ctypes.Structure):
    _fields_ = [("X", ctypes.c_short), ("Y", ctypes.c_short)]

class SECURITY_ATTRIBUTES(ctypes.Structure):
    _fields_ = [("nLength", ctypes.c_ulong),
                ("lpSecurityDescriptor", ctypes.c_void_p),
                ("bInheritHandle", ctypes.c_int)]

def mkpipe():
    """Inheritable pipe pair (CreatePseudoConsole needs inheritable handles)."""
    r = ctypes.c_void_p(); w = ctypes.c_void_p()
    sa = SECURITY_ATTRIBUTES(); sa.nLength = ctypes.sizeof(SECURITY_ATTRIBUTES); sa.bInheritHandle = 1
    ok = kernel32.CreatePipe(ctypes.byref(r), ctypes.byref(w), ctypes.byref(sa), 0)
    assert ok, "CreatePipe failed"
    return r.value, w.value

def handle_to_fd(h):
    import msvcrt
    return msvcrt.open_osfhandle(h, os.O_RDONLY | os.O_BINARY)

class PTY:
    """Minimal ConPTY wrapper: run a child, write input, read output."""
    def __init__(self, cols, rows):
        self.out_r, self.out_w = mkpipe()   # pty output  (app stdout -> us)
        self.in_r, self.in_w = mkpipe()     # pty input   (us -> app stdin)
        hpc = ctypes.c_void_p()
        ok = kernel32.CreatePseudoConsole(COORD(cols, rows), self.out_r, self.in_w, 0, ctypes.byref(hpc))
        assert ok == 0, f"CreatePseudoConsole failed err={ctypes.get_last_error()}"
        self.hpc = hpc

    def spawn(self, argv, env, cwd=None):
        si = subprocess.STARTUPINFO()
        si.dwFlags |= subprocess.STARTF_USESTDHANDLES
        si.hStdInput = self.in_r
        si.hStdOutput = self.out_w
        si.hStdError = self.out_w
        self.proc = subprocess.Popen(argv, cwd=cwd, env=env, startupinfo=si,
                                     creationflags=subprocess.CREATE_NO_WINDOW,
                                     close_fds=False)

    def write(self, data):
        fd = handle_to_fd(self.in_w)  # write end: use _write on the fd
        import msvcrt
        # open_osfhandle with O_WRONLY for the write end
        wfd = msvcrt.open_osfhandle(self.in_w, os.O_WRONLY | os.O_BINARY)
        os.write(wfd, data)

    def read(self, timeout=1.0):
        """Non-blocking-ish: PeekNamedPipe until quiet, returns accumulated bytes."""
        kernel32.PeekNamedPipe.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_uint,
                                           ctypes.POINTER(ctypes.c_uint),
                                           ctypes.POINTER(ctypes.c_uint),
                                           ctypes.POINTER(ctypes.c_uint)]
        avail = ctypes.c_uint(0)
        buf = b""
        end = time.time() + timeout
        while time.time() < end:
            ok = kernel32.PeekNamedPipe(self.out_r, None, 0, None, ctypes.byref(avail), None)
            if not ok or avail.value == 0:
                if buf:
                    break
                continue
            fd = handle_to_fd(self.out_r)
            d = os.read(fd, min(avail.value, 65536))
            if not d:
                break
            buf += d
            end = time.time() + 0.5  # extend while data flows
        return buf

    def close(self):
        try:
            self.proc.kill()
        except Exception:
            pass
        kernel32.ClosePseudoConsole(self.hpc)


def run_case(name, inject, wait=6.0, expect=""):
    before = set(f for f, _ in temp_files())
    pty = PTY(COLS, ROWS)
    log = f"{HOME}/ycode-ctrlv.log"
    env = dict(HOME=HOME, YCODE_AGENT_DIR=f"{HOME}/.ycode", TERM="xterm-256color",
               PATH=os.environ.get("PATH", ""), YCODE_NO_UPDATE_CHECK="1",
               YCODE_EDITOR_LOG=log, YCODE_INPUT_LOG=log)
    pty.spawn([BIN], env, cwd=HOME)
    # wait for the TUI to paint, then inject
    time.sleep(wait)
    if inject is not None:
        pty.write(inject)
    time.sleep(2.5)
    snap = pty.read(1.5)
    pty.close()
    time.sleep(1.0)
    after = set(f for f, _ in temp_files())
    new = after - before
    print(f"[{name}] inject={inject!r} expected={expect!r}")
    print(f"    new temp files: {sorted(new) if new else '(none)'}")
    print(f"    output bytes: {len(snap)}")
    if snap:
        open(f"{HOME}/last-output.bin", "wb").write(snap)
    return new


def temp_files(prefix="ycode-clipboard"):
    out = []
    for f in os.listdir(tempfile.gettempdir()):
        if f.startswith(prefix):
            out.append((f, os.path.getsize(os.path.join(tempfile.gettempdir(), f))))
    return out


def clipboard_snapshot():
    """Return (has_image, has_text) via PowerShell (subprocess, no pty)."""
    script = (
        "Add-Type -AssemblyName System.Windows.Forms; "
        "$img = [System.Windows.Forms.Clipboard]::ContainsImage(); "
        "$txt = [System.Windows.Forms.Clipboard]::ContainsText(); "
        "Write-Output \"$img;$txt\""
    )
    r = subprocess.run(["powershell", "-NoProfile", "-Command", script],
                       capture_output=True, text=True, timeout=30)
    return r.stdout.strip()


# ---- scenarios ---------------------------------------------------------------
if __name__ == "__main__":
    img, txt = clipboard_snapshot().split(";")
    print(f"clipboard: image={img} text={txt}")
    print(f"ycode: {BIN}")
    print(f"home:  {HOME}")
    if img == "True":
        run_case("A: image paste", b"\x16", expect="temp file")
    else:
        print("clipboard has no image; scenario A skipped")
    if txt == "True":
        run_case("B: text paste", b"\x16", expect="text in editor")
    run_case("C: control (no inject)", None, expect="nothing")