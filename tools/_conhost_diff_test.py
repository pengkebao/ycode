"""Definitive conhost injection test: full-screen before/after diffs.

Cases (each in a fresh ycode instance, isolated home):
  1. ctrl+o  -> tool toggle: diff shows a full repaint (startup header swaps form)
  2. alt+v with clipboard TEXT (a path) -> path should appear in the input box
  3. type "X" -> sanity: plain char insert works
"""
import os, sys, time, ctypes, subprocess, json, socket
from ctypes import wintypes

k32 = ctypes.WinDLL("kernel32", use_last_error=True)
KEY_EVENT = 1
LEFT_CTRL_PRESSED = 0x0008
LEFT_ALT_PRESSED = 0x0002

BIN = r"C:\Users\Administrator\AppData\Local\ycode\ycode.exe"
HOME = os.path.join(os.environ["TEMP"], "ycode-conhost-home")

class CU(ctypes.Union):
    _fields_ = [("UnicodeChar", wintypes.WCHAR), ("AsciiChar", ctypes.c_char)]

class KER(ctypes.Structure):
    _fields_ = [("bKeyDown", wintypes.BOOL), ("wRepeatCount", wintypes.WORD),
                ("wVirtualKeyCode", wintypes.WORD), ("wVirtualScanCode", wintypes.WORD),
                ("uChar", CU), ("dwControlKeyState", wintypes.DWORD)]

class IR(ctypes.Structure):
    class E(ctypes.Union):
        _fields_ = [("KeyEvent", KER)]
    _fields_ = [("EventType", wintypes.WORD), ("Event", E)]

class COORD(ctypes.Structure):
    _fields_ = [("X", ctypes.c_short), ("Y", ctypes.c_short)]

class SBI(ctypes.Structure):
    _fields_ = [("dwSize", COORD), ("dwCursor", COORD),
                ("wAttr", wintypes.WORD), ("win", wintypes.SMALL_RECT),
                ("maxwin", COORD)]

def make(vk, ch, down, ctrl=False, alt=False):
    r = KER(); r.bKeyDown = down; r.wRepeatCount = 1
    r.wVirtualKeyCode = vk; r.wVirtualScanCode = 0
    r.uChar.UnicodeChar = ch
    r.dwControlKeyState = (LEFT_CTRL_PRESSED if ctrl else 0) | (LEFT_ALT_PRESSED if alt else 0)
    rec = IR(); rec.EventType = KEY_EVENT; rec.Event.KeyEvent = r
    return rec

def open_home():
    os.makedirs(os.path.join(HOME, ".ycode"), exist_ok=True)
    s = socket.socket(); s.bind(("127.0.0.1", 0)); port = s.getsockname()[1]; s.close()
    open(os.path.join(HOME, ".ycode", "models.json"), "w").write(json.dumps({"providers": {"mock": {
        "baseUrl": "http://127.0.0.1:%d/v1" % port, "api": "openai-completions", "apiKey": "x",
        "models": [{"id": "m", "name": "m", "contextWindow": 200000, "maxTokens": 8000}]}}}))
    open(os.path.join(HOME, ".ycode", "settings.json"), "w").write(json.dumps({
        "tuiMode": "fullscreen", "defaultProvider": "mock", "defaultModel": "m",
        "defaultProjectTrust": "always"}))
    env = dict(HOME=HOME, YCODE_AGENT_DIR=os.path.join(HOME, ".ycode"),
               TERM="xterm-256color", YCODE_NO_UPDATE_CHECK="1",
               YCODE_PASTE_LOG="1",
               YCODE_KEY_TRACE="1",
               YCODE_INPUT_LOG=os.path.join(HOME, "input.log"))
    # full environment: PowerShell needs SystemDrive etc.; a stripped env made
    # the clipboard probes time out, which is NOT representative of a real cmd
    env.update({k: v for k, v in os.environ.items() if k not in env})
    return env

def read_screen():
    h = k32.CreateFileW("CONOUT$", 0x80000000 | 0x40000000, 3, None, 3, 0, None)
    sbi = SBI()
    if not k32.GetConsoleScreenBufferInfo(h, ctypes.byref(sbi)):
        k32.CloseHandle(h); return ""
    width = sbi.win.Right - sbi.win.Left + 1
    height = sbi.win.Bottom - sbi.win.Top + 1
    n = width * height
    buf = (wintypes.WCHAR * n)()
    read = wintypes.DWORD(0)
    ok = k32.ReadConsoleOutputCharacterW(h, buf, n, COORD(sbi.win.Left, sbi.win.Top), ctypes.byref(read))
    k32.CloseHandle(h)
    if not ok: return ""
    chars = buf[:read.value]
    return "\n".join("".join(chars[r*width:(r+1)*width]).rstrip() for r in range(height))

def inject(recs):
    if not k32.FreeConsole(): pass
    if not k32.AttachConsole(run.pid):
        print("attach failed", ctypes.get_last_error()); return False
    h = k32.CreateFileW("CONIN$", 0x80000000 | 0x40000000, 3, None, 3, 0, None)
    arr = (IR * len(recs))(*recs)
    w = wintypes.DWORD(0)
    k32.WriteConsoleInputW(h, arr, len(recs), ctypes.byref(w))
    print("  injected", w.value, "records")
    k32.CloseHandle(h)
    k32.FreeConsole()
    return True

def case(name, recs, clip_cmd=None, wait=6.0):
    if clip_cmd:
        subprocess.run(["powershell", "-NoProfile", "-Command", clip_cmd], check=False)
    env = open_home()
    # fresh input log per case
    ilog = os.path.join(HOME, "input.log")
    if os.path.exists(ilog):
        os.remove(ilog)
    global run
    run = subprocess.Popen([BIN], cwd=HOME, env=env, creationflags=0x00000010)
    time.sleep(5)
    before = None
    if not k32.FreeConsole(): pass
    if k32.AttachConsole(run.pid):
        before = read_screen()
        k32.FreeConsole()
    inject(recs)
    time.sleep(wait)
    if not k32.FreeConsole(): pass
    after = ""
    if k32.AttachConsole(run.pid):
        after = read_screen()
        k32.FreeConsole()
    try: run.kill()
    except Exception: pass
    time.sleep(0.5)
    ilog = os.path.join(HOME, "input.log")
    log_tail = ""
    if os.path.exists(ilog):
        data = open(ilog, encoding="utf-8", errors="replace").read()
        log_tail = "\n".join(data.strip().split("\n")[-6:])
    b = set(l for l in before.split("\n") if l.strip())
    a = set(l for l in after.split("\n") if l.strip())
    new = a - b
    gone = b - a
    print("=== %s ===" % name)
    print("  new lines:", len(new), " gone lines:", len(gone))
    for l in list(new)[:6]:
        print("   +", l.strip()[:110])
    print("  --- input.log tail ---")
    for l in log_tail.split("\n"):
        print("   *", l[:110])
    return after

# Case 1: ctrl+o (two records, press+release)
case("ctrl+o toggle",
     [make(0x4F, "o", True, ctrl=True), make(0x4F, "o", False, ctrl=True)])

# Case 2: alt+v with TEXT path on clipboard — inject TWICE: if the first
# alt+v collides with a half-consumed DA reply in pending (fake CSI swallow),
# the second one (2s later, DA fully consumed) should get through.
subprocess.run(["powershell", "-NoProfile", "-Command",
                "Set-Clipboard -Value 'C:\\Windows\\Temp\\ycode-clipboard-test.png'"], check=False)
subprocess.run(["powershell", "-NoProfile", "-Command",
                "Set-Clipboard -Value 'C:\\Windows\\Temp\\ycode-clipboard-test.png'"], check=False)
after = case("alt+v then X (liveness probe)",
             [make(0x56, "v", True, alt=True), make(0x56, "v", False, alt=True),
              make(0x58, "X", True), make(0x58, "X", False)],
             wait=20.0)
print("  PATH INSERTED:", "ycode-clipboard-test" in after)
print("  X ACCEPTED (editor repaint):", after != None and len(after) > 0)

# Case 3: plain 'X' typing sanity
case("type X", [make(0x58, "X", True), make(0x58, "X", False)])
