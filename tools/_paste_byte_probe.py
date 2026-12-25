# Run THIS inside your Windows Terminal tab (where you normally run ycode):
#   python tools\_paste_byte_probe.py
# Then press Ctrl+V (or right-click paste) with multi-line text on the
# clipboard, wait 2 s, and the script prints exactly which bytes arrived.
#
# It enables bracketed-paste mode first (like ycode does), switches the
# console input mode to raw, reads INPUT_RECORDs for 5 seconds, and prints
# a hex view + classification of the received stream.
import ctypes, os, sys, time
from ctypes import wintypes

k32 = ctypes.WinDLL("kernel32", use_last_error=True)
STD_INPUT_HANDLE = -10
STD_OUTPUT_HANDLE = -11
ENABLE_EXTENDED_FLAGS = 0x0080
ENABLE_MOUSE_INPUT = 0x0010
ENABLE_WINDOW_INPUT = 0x0008
ENABLE_VIRTUAL_TERMINAL_PROCESSING = 0x0004
KEY_EVENT = 0x0001

h_in = k32.GetStdHandle(STD_INPUT_HANDLE)
h_out = k32.GetStdHandle(STD_OUTPUT_HANDLE)

class CHAR_UNION(ctypes.Union):
    _fields_ = [("UnicodeChar", wintypes.WCHAR), ("AsciiChar", ctypes.c_char)]

class KEY_EVENT_RECORD(ctypes.Structure):
    _fields_ = [("bKeyDown", wintypes.BOOL), ("wRepeatCount", wintypes.WORD),
                ("wVirtualKeyCode", wintypes.WORD), ("wVirtualScanCode", wintypes.WORD),
                ("uChar", CHAR_UNION), ("dwControlKeyState", wintypes.DWORD)]

class MOUSE_EVENT_RECORD(ctypes.Structure):
    _fields_ = [("dwMousePosition", wintypes._COORD), ("dwButtonState", wintypes.DWORD),
                ("dwControlKeyState", wintypes.DWORD), ("dwEventFlags", wintypes.DWORD)]

class WINDOW_BUFFER_SIZE_RECORD(ctypes.Structure):
    _fields_ = [("dwSize", wintypes._COORD)]

class EVENT_RECORD(ctypes.Union):
    _fields_ = [("KeyEvent", KEY_EVENT_RECORD), ("MouseEvent", MOUSE_EVENT_RECORD),
                ("WindowBufferSizeEvent", WINDOW_BUFFER_SIZE_RECORD)]

class INPUT_RECORD(ctypes.Structure):
    _fields_ = [("EventType", wintypes.WORD), ("Event", EVENT_RECORD)]

def main():
    is_console = k32.GetConsoleMode(h_in, ctypes.byref(wintypes.DWORD(0)))
    if not is_console:
        print("stdin is NOT a console (piped). Run this directly in the terminal.")
        return
    # VT output on, raw input on (ycode's exact mode)
    m = wintypes.DWORD(0)
    k32.GetConsoleMode(h_out, ctypes.byref(m))
    k32.SetConsoleMode(h_out, m.value | ENABLE_VIRTUAL_TERMINAL_PROCESSING)
    k32.GetConsoleMode(h_in, ctypes.byref(m))
    saved = m.value
    k32.SetConsoleMode(h_in, ENABLE_EXTENDED_FLAGS | ENABLE_MOUSE_INPUT | ENABLE_WINDOW_INPUT)
    # Enable bracketed paste, exactly like ycode
    k32.WriteFile(h_out, b"\x1b[?2004h", 8, ctypes.byref(wintypes.DWORD(0)), None)

    print("NOW paste multi-line text with Ctrl+V (5 s window)...", flush=True)
    out = bytearray()
    deadline = time.time() + 5
    while time.time() < deadline:
        count = wintypes.DWORD(0)
        if k32.GetNumberOfConsoleInputEvents(h_in, ctypes.byref(count)) == 0 or count.value == 0:
            time.sleep(0.03)
            continue
        recs = (INPUT_RECORD * 128)()
        got = wintypes.DWORD(0)
        if k32.ReadConsoleInputW(h_in, recs, 128, ctypes.byref(got)) == 0:
            break
        for i in range(got.value):
            rec = recs[i]
            if rec.EventType != KEY_EVENT:
                out.append(0xF0)  # marker: non-key record
                continue
            ke = rec.Event.KeyEvent
            if ke.bKeyDown == 0:
                continue
            uc = ord(ke.uChar.UnicodeChar) if ke.uChar.UnicodeChar else 0
            if uc == 0:
                out.append(0xF1)  # marker: named key (vk=%d not shown)
            elif uc < 0x80:
                out.append(uc)
            else:
                out.extend(chr(uc).encode("utf-8"))

    k32.WriteFile(h_out, b"\x1b[?2004l", 8, ctypes.byref(wintypes.DWORD(0)), None)
    k32.SetConsoleMode(h_in, saved)

    data = bytes(out)
    print("\nreceived bytes (%d):" % len(data))
    for i in range(0, min(len(data), 512), 24):
        print("  " + data[i:i+24].hex(" "))
    low = data.replace(b"\xf0", b"").replace(b"\xf1", b"")
    print()
    print("ESC[200~ present:", b"\x1b[200~" in data)
    print("raw \\n (0x0a) count:", low.count(b"\x0a"))
    print("raw \\r (0x0d) count:", low.count(b"\x0d"))

if __name__ == "__main__":
    main()
