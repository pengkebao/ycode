"""Inject arbitrary text (each char as a key-down/up pair) into a target pid's
console input queue. Usage: python _inject_text.py <pid> <text>"""
import sys, ctypes
from ctypes import wintypes

k32 = ctypes.WinDLL("kernel32", use_last_error=True)
KEY_EVENT = 0x0001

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

def make_key(ch):
    r = KEY_EVENT_RECORD()
    r.bKeyDown = True
    r.wRepeatCount = 1
    r.wVirtualKeyCode = ord(ch.upper())
    r.wVirtualScanCode = 0
    r.uChar.UnicodeChar = ch
    r.dwControlKeyState = 0
    rec = INPUT_RECORD()
    rec.EventType = KEY_EVENT
    rec.Event.KeyEvent = r
    return rec

def main():
    pid = int(sys.argv[1])
    text = sys.argv[2]
    if not k32.FreeConsole():
        pass
    if not k32.AttachConsole(pid):
        print("AttachConsole failed err=%d" % ctypes.get_last_error())
        return 1
    h = k32.CreateFileW("CONIN$", 0x80000000 | 0x40000000, 3, None, 3, 0, None)
    if h in (-1, 0xFFFFFFFFFFFFFFFF):
        print("CONIN$ failed err=%d" % ctypes.get_last_error())
        return 1
    recs = (INPUT_RECORD * (2 * len(text)))()
    i = 0
    for ch in text:
        recs[i] = make_key(ch); i += 1
        down = make_key(ch); down.Event.KeyEvent.bKeyDown = False
        recs[i] = down; i += 1
    w = wintypes.DWORD(0)
    ok = k32.WriteConsoleInputW(h, recs, len(recs), ctypes.byref(w))
    print("wrote %d records ok=%s" % (w.value, bool(ok)))
    k32.CloseHandle(h)
    k32.FreeConsole()
    return 0

if __name__ == "__main__":
    sys.exit(main())
