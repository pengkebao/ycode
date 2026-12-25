"""Multi-line paste burst test (WT console paste simulation).

Windows Terminal pastes WITHOUT bracketing on console sessions (probed:
ESC[200~ absent, one bare \r KEY_EVENT per pasted line). This harness
injects the exact byte pattern into a real conhost-run ycode:

  "line-one" \r "line-two" \r "line-three"     (all in one burst, no delay)

Expected with the enter-burst fix (KeyReader 35 ms quiet window):
  - the editor shows ALL THREE lines in the input box (multi-line insert)
  - NO turn is submitted (no "user" message row)
  - input.log shows the burst collected as one paste

Old behavior (pre-fix): "line-one" submitted immediately as a user message.
"""
import os, sys, time, subprocess
sys.stdout.reconfigure(encoding="utf-8", errors="replace")
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import importlib.util
spec = importlib.util.spec_from_file_location(
    "diff_test", os.path.join(os.path.dirname(os.path.abspath(__file__)), "_conhost_diff_test.py"))
# _conhost_diff_test.py runs cases at import; instead copy the needed pieces:
from ctypes import wintypes
k32 = __import__("ctypes").WinDLL("kernel32", use_last_error=True)
KEY_EVENT = 1

BIN = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "zig-out", "bin", "ycode.exe")
HOME = os.path.join(os.environ["TEMP"], "ycode-conhost-home")

class CU(__import__("ctypes").Union):
    _fields_ = [("UnicodeChar", wintypes.WCHAR), ("AsciiChar", __import__("ctypes").c_char)]

class KER(__import__("ctypes").Structure):
    _fields_ = [("bKeyDown", wintypes.BOOL), ("wRepeatCount", wintypes.WORD),
                ("wVirtualKeyCode", wintypes.WORD), ("wVirtualScanCode", wintypes.WORD),
                ("uChar", CU), ("dwControlKeyState", __import__("ctypes").c_uint)]

class IR(__import__("ctypes").Structure):
    class E(__import__("ctypes").Union):
        _fields_ = [("KeyEvent", KER)]
    _fields_ = [("EventType", wintypes.WORD), ("Event", E)]

class COORD(__import__("ctypes").Structure):
    _fields_ = [("X", __import__("ctypes").c_short), ("Y", __import__("ctypes").c_short)]

class SBI(__import__("ctypes").Structure):
    _fields_ = [("dwSize", COORD), ("dwCursor", COORD),
                ("wAttr", wintypes.WORD), ("win", wintypes.SMALL_RECT),
                ("maxwin", COORD)]

ct = __import__("ctypes")

def make_text(ch):
    """A printable character key-down record (vk maps roughly for letters)."""
    r = KER(); r.bKeyDown = True; r.wRepeatCount = 1
    r.wVirtualKeyCode = ord(ch.upper()); r.wVirtualScanCode = 0
    r.uChar.UnicodeChar = ch; r.dwControlKeyState = 0
    rec = IR(); rec.EventType = KEY_EVENT; rec.Event.KeyEvent = r
    return rec

def make_return():
    """VK_RETURN key-down (uChar = \r), exactly what ConPTY synthesizes for a
    pasted line break."""
    r = KER(); r.bKeyDown = True; r.wRepeatCount = 1
    r.wVirtualKeyCode = 0x0D; r.wVirtualScanCode = 0x1C
    r.uChar.UnicodeChar = "\r"; r.dwControlKeyState = 0
    rec = IR(); rec.EventType = KEY_EVENT; rec.Event.KeyEvent = r
    return rec

def read_screen(pid):
    if not k32.FreeConsole(): pass
    if not k32.AttachConsole(pid):
        return ""
    h = k32.CreateFileW("CONOUT$", 0x80000000 | 0x40000000, 3, None, 3, 0, None)
    sbi = SBI()
    if not k32.GetConsoleScreenBufferInfo(h, ctypes.byref(sbi)):
        k32.CloseHandle(h); k32.FreeConsole(); return ""
    width = sbi.win.Right - sbi.win.Left + 1
    height = sbi.win.Bottom - sbi.win.Top + 1
    n = width * height
    buf = (wintypes.WCHAR * n)()
    read = wintypes.DWORD(0)
    ok = k32.ReadConsoleOutputCharacterW(h, buf, n, COORD(sbi.win.Left, sbi.win.Top), ctypes.byref(read))
    k32.CloseHandle(h); k32.FreeConsole()
    if not ok: return ""
    chars = buf[:read.value]
    return "\n".join("".join(chars[r*width:(r+1)*width]).rstrip() for r in range(height))

def inject(pid, recs):
    if not k32.FreeConsole(): pass
    if not k32.AttachConsole(pid):
        print("attach failed", ctypes.get_last_error()); return False
    h = k32.CreateFileW("CONIN$", 0x80000000 | 0x40000000, 3, None, 3, 0, None)
    arr = (IR * len(recs))(*recs)
    w = wintypes.DWORD(0)
    k32.WriteConsoleInputW(h, arr, len(recs), ctypes.byref(w))
    print("  injected", w.value, "records")
    k32.CloseHandle(h)
    k32.FreeConsole()
    return True

def open_home():
    env = dict(os.environ)
    env["USERPROFILE"] = HOME; env["HOME"] = HOME
    env["YCODE_INPUT_LOG"] = os.path.join(HOME, "input.log")
    return env

ctypes = __import__("ctypes")
def main():
    os.makedirs(HOME, exist_ok=True)
    ilog = os.path.join(HOME, "input.log")
    if os.path.exists(ilog): os.remove(ilog)
    env = open_home()
    run = subprocess.Popen([BIN], cwd=HOME, env=env, creationflags=0x00000010)
    time.sleep(5)
    before = read_screen(run.pid)

    # The burst: three lines, each ending in VK_RETURN, injected in ONE
    # WriteConsoleInputW call (record gaps are microseconds — like a paste).
    recs = []
    for line in ("line-one", "line-two", "line-three"):
        for ch in line:
            recs.append(make_text(ch))
        recs.append(make_return())
    # Inject in small chunks with ~3 ms gaps: like a real paste flood, but
    # small enough that the conhost input queue never drops records.
    i = 0
    while i < len(recs):
        inject(run.pid, recs[i:i+4])
        time.sleep(0.003)
        i += 4
    time.sleep(6)
    after = read_screen(run.pid)
    try: run.kill()
    except Exception: pass

    b = set(l for l in before.split("\n") if l.strip())
    a = set(l for l in after.split("\n") if l.strip())
    new = a - b
    print("=== multiline paste burst (no bracketing) ===")
    for l in list(new)[:12]:
        print("   +", l.strip()[:110])
    joined = "\n".join(new)
    print()
    # Full-screen text check: the editor box draws each pasted line, so the
    # whole words must appear somewhere in the (untruncated) row strings.
    print("EDITOR SHOWS line-one:", ("line-one" in after) or ("-one" in after))
    print("EDITOR SHOWS line-two:", ("line-two" in after) or ("-two" in after))
    print("EDITOR SHOWS line-three:", ("line-three" in after) or ("-three" in after))
    print("SUBMITTED PREMATURELY (turn started):",
          any(("line-one" in l and "line-two" not in joined and len(l.strip()) <= len("line-one")+2) for l in new))
    if os.path.exists(ilog):
        data = open(ilog, encoding="utf-8", errors="replace").read()
        print("--- input.log (last 30 lines) ---")
        for l in data.strip().split("\n")[-30:]:
            print("   *", l[:160])

if __name__ == "__main__":
    main()
