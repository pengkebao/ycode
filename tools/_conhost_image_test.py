"""Case: paste an IMAGE in a real conhost -> does ycode crash (exit)?

Puts a small PNG on the clipboard via PowerShell (Set-Clipboard -Path? no --
use GetImage from a file: Set-Clipboard accepts -Path? Use Add-Type drawing:
create a bitmap, save, then Set-Clipboard -Value with an Image object).
Simplest reliable route: PowerShell reads a PNG file into a Bitmap and puts it
on the clipboard as an image.
"""
import os, sys, time, ctypes, subprocess, json, socket, glob
from ctypes import wintypes

k32 = ctypes.WinDLL("kernel32", use_last_error=True)
KEY_EVENT = 1
LEFT_CTRL_PRESSED = 0x0008
LEFT_ALT_PRESSED = 0x0002
GENERIC_READ_WRITE = 0x80000000 | 0x40000000

BIN = r"C:\Users\Administrator\AppData\Local\ycode\ycode.exe"
HOME = os.path.join(os.environ["TEMP"], "ycode-conhost-home")
PNG = os.path.join(HOME, "clip-test.png")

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

def read_screen():
    h = k32.CreateFileW("CONOUT$", GENERIC_READ_WRITE, 3, None, 3, 0, None)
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

def inject_all(recs):
    if not k32.FreeConsole(): pass
    if not k32.AttachConsole(run.pid):
        print("attach failed", ctypes.get_last_error()); return
    h = k32.CreateFileW("CONIN$", GENERIC_READ_WRITE, 3, None, 3, 0, None)
    arr = (IR * len(recs))(*recs)
    w = wintypes.DWORD(0)
    k32.WriteConsoleInputW(h, arr, len(recs), ctypes.byref(w))
    print("  injected", w.value)
    k32.CloseHandle(h)
    k32.FreeConsole()

# ---- prepare: image on the clipboard ----
os.makedirs(HOME, exist_ok=True)
subprocess.run(["powershell", "-STA", "-NoProfile", "-Command",
    "Add-Type -AssemblyName System.Drawing; "
    "Add-Type -AssemblyName System.Windows.Forms; "
    "$b = New-Object System.Drawing.Bitmap 64,48; "
    "[System.Windows.Forms.Clipboard]::SetImage($b)"], check=False)
r = subprocess.run(["powershell", "-STA", "-NoProfile", "-Command",
    "Add-Type -AssemblyName System.Windows.Forms; "
    "[System.Windows.Forms.Clipboard]::ContainsImage()"], capture_output=True, text=True)
print("clipboard has image:", r.stdout.strip())
if r.stdout.strip() != "True":
    print("FATAL: could not put an image on the clipboard; aborting test")
    sys.exit(1)

# ---- fresh ycode in a real conhost ----
os.makedirs(os.path.join(HOME, ".ycode"), exist_ok=True)
s = socket.socket(); s.bind(("127.0.0.1", 0)); port = s.getsockname()[1]; s.close()
open(os.path.join(HOME, ".ycode", "models.json"), "w").write(json.dumps({"providers": {"mock": {
    "baseUrl": "http://127.0.0.1:%d/v1" % port, "api": "openai-completions", "apiKey": "x",
    "models": [{"id": "m", "name": "m", "contextWindow": 200000, "maxTokens": 8000}]}}}))
open(os.path.join(HOME, ".ycode", "settings.json"), "w").write(json.dumps({
    "tuiMode": "fullscreen", "defaultProvider": "mock", "defaultModel": "m",
    "defaultProjectTrust": "always"}))
ilog = os.path.join(HOME, "input.log")
for f in (ilog, os.path.join(HOME, "editor.log")):
    if os.path.exists(f): os.remove(f)
env = dict(os.environ)
env.update(dict(HOME=HOME, YCODE_AGENT_DIR=os.path.join(HOME, ".ycode"),
                TERM="xterm-256color", YCODE_NO_UPDATE_CHECK="1",
                YCODE_PASTE_LOG="1", YCODE_KEY_TRACE="1",
                YCODE_INPUT_LOG=ilog, YCODE_EDITOR_LOG=os.path.join(HOME, "editor.log")))

run = subprocess.Popen([BIN], cwd=HOME, env=env, creationflags=0x00000010)
print("pid", run.pid)
time.sleep(5)
before = ""
if not k32.FreeConsole(): pass
if k32.AttachConsole(run.pid):
    before = read_screen()
    k32.FreeConsole()

# ctrl+v this time (0x16 byte; also try alt+v after)
inject_all([make(0x56, "v", True, ctrl=True), make(0x56, "v", False, ctrl=True)])
time.sleep(15)
alive1 = run.poll() is None
print("alive after ctrl+v:", alive1, "exit:", run.poll())
after = ""
if not k32.FreeConsole(): pass
if k32.AttachConsole(run.pid):
    after = read_screen()
    k32.FreeConsole()
new = set(l for l in after.split("\n") if l.strip()) - set(l for l in before.split("\n") if l.strip())
print("--- new lines (first 8) ---")
for l in list(new)[:8]:
    print("  +", l.strip()[:110])

if alive1:
    inject_all([make(0x56, "v", True, alt=True), make(0x56, "v", False, alt=True)])
    time.sleep(15)
    alive2 = run.poll() is None
    print("alive after alt+v:", alive2, "exit:", run.poll())

if run.poll() is None:
    run.kill()
print("final exit:", run.poll())
# temp image file written?
files = sorted(glob.glob(r"C:\Windows\Temp\ycode-clipboard-*.png"), key=os.path.getmtime)
if files:
    print("latest clip file:", files[-1], os.path.getsize(files[-1]))
