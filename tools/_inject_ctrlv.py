"""Inject a synthetic Ctrl+V into the running ycode's console input queue.

Steps: FreeConsole (we're attached to the bash-tool console) -> AttachConsole(pid)
-> open CONIN$ -> WriteConsoleInputW (append key-down + key-up, NO flush so we
don't eat the user's pending keystrokes).
"""
import sys, time, ctypes
from ctypes import wintypes

k32 = ctypes.WinDLL("kernel32", use_last_error=True)

KEY_EVENT = 0x0001
LEFT_CTRL_PRESSED = 0x0008
GENERIC_READ = 0x80000000
GENERIC_WRITE = 0x40000000
OPEN_EXISTING = 3

class CHAR_UNION(ctypes.Union):
    _fields_ = [("UnicodeChar", wintypes.WCHAR), ("AsciiChar", ctypes.c_char)]

class KEY_EVENT_RECORD(ctypes.Structure):
    _fields_ = [("bKeyDown", wintypes.BOOL),
                ("wRepeatCount", wintypes.WORD),
                ("wVirtualKeyCode", wintypes.WORD),
                ("wVirtualScanCode", wintypes.WORD),
                ("uChar", CHAR_UNION),
                ("dwControlKeyState", wintypes.DWORD)]

class INPUT_RECORD(ctypes.Structure):
    class Event(ctypes.Union):
        _fields_ = [("KeyEvent", KEY_EVENT_RECORD)]
    _fields_ = [("EventType", wintypes.WORD), ("Event", Event)]

def make_key(ch, vk, scan, down, ctrl=True):
    r = KEY_EVENT_RECORD()
    r.bKeyDown = down
    r.wRepeatCount = 1
    r.wVirtualKeyCode = vk
    r.wVirtualScanCode = scan
    r.uChar.UnicodeChar = ch
    r.dwControlKeyState = LEFT_CTRL_PRESSED if ctrl else 0
    rec = INPUT_RECORD()
    rec.EventType = KEY_EVENT
    rec.Event.KeyEvent = r
    return rec

def main():
    pid = int(sys.argv[1])
    which = sys.argv[2] if len(sys.argv) > 2 else "v"
    ch, vk, scan = {"v": ("v", 0x56, 0x2F), "o": ("o", 0x4F, 0x18)}[which]

    # 1. drop our own console (Access Denied otherwise)
    if not k32.FreeConsole():
        print("FreeConsole failed err=%d" % ctypes.get_last_error())
    # stdout is a pipe, still usable after FreeConsole
    if not k32.AttachConsole(pid):
        print("AttachConsole(%d) failed err=%d" % (pid, ctypes.get_last_error()))
        return 1
    print("attached to console of %d" % pid)

    # 2. open the console input buffer directly
    sa_inherit = None
    h = k32.CreateFileW("CONIN$", GENERIC_READ | GENERIC_WRITE, 0x0001 | 0x0002,
                        None, OPEN_EXISTING, 0, None)
    if h == -1 or h == 0xFFFFFFFFFFFFFFFF:
        print("CreateFileW(CONIN$) failed err=%d" % ctypes.get_last_error())
        return 1
    print("CONIN$ handle:", h)

    cnt = wintypes.DWORD(0)
    k32.GetNumberOfConsoleInputEvents(h, ctypes.byref(cnt))
    print("pending events before:", cnt.value)

    # 3. append our two records (down + up) — no flush, queue is FIFO
    recs = (INPUT_RECORD * 2)()
    recs[0] = make_key(ch, vk, scan, True)
    recs[1] = make_key(ch, vk, scan, False)
    written = wintypes.DWORD(0)
    ok = k32.WriteConsoleInputW(h, recs, 2, ctypes.byref(written))
    print("WriteConsoleInputW ok=%s written=%d err=%d" % (bool(ok), written.value, ctypes.get_last_error()))

    for _ in range(10):
        time.sleep(0.2)
        k32.GetNumberOfConsoleInputEvents(h, ctypes.byref(cnt))
        if cnt.value == 0:
            print("queue drained after %.1fs (ycode consumed the records)" % (0.2 * (_ + 1)))
            break
    else:
        k32.GetNumberOfConsoleInputEvents(h, ctypes.byref(cnt))
        print("still pending after 2s:", cnt.value)

    k32.CloseHandle(h)
    k32.FreeConsole()
    return 0

if __name__ == "__main__":
    sys.exit(main())
