#!/usr/bin/env python3
"""PTY E2E: /settings -> Tools sub-menu -> toggle a tool -> settings.json.

Drives the real ycode binary through a pty:
  1. start ycode in a temp dir (fresh .ycode/settings.json baseline)
  2. open /settings, search "Tools", Enter -> Tools sub-menu
  3. verify the tool rows render (read/bash/... + on/off)
  4. move to a tool row, Enter (toggle), capture the new on/off state
  5. Esc back to top level, Esc to close
  6. assert <cwd>/.ycode/settings.json defaultTools changed accordingly

usage: python3 tools/tui_tools_pty.py [path-to-ycode]
"""
import os, pty, select, sys, time, json, re, shutil, tempfile

BIN = sys.argv[1] if len(sys.argv) > 1 else os.path.expanduser("~/.local/bin/ycode")
BIN = os.path.abspath(BIN)
ROWS, COLS = 34, 110

def read_all(fd, timeout=0.4):
    out = b""
    end = time.time() + timeout
    while time.time() < end:
        r, _, _ = select.select([fd], [], [], 0.08)
        if not r:
            continue
        try:
            chunk = os.read(fd, 65536)
        except OSError:
            break
        if not chunk:
            break
        out += chunk
        end = time.time() + timeout
    return out

def strip_ansi(raw):
    txt = re.sub(rb"\x1b\[[0-9;?]*[a-zA-Z]", b"", raw)
    txt = re.sub(rb"\x1b\][^\x07]*\x07", b"", txt)
    txt = txt.replace(b"\x1b", b"")
    return txt.decode("utf-8", "replace")

def screen_text(fd, settle=0.5):
    """Drain + return the last full-frame text (ANSI stripped, lines kept)."""
    return strip_ansi(read_all(fd, settle))

def send(fd, data):
    os.write(fd, data)
    return read_all(fd, 0.35)

def send_and_settle(fd, data, settle=0.6):
    """Write, then drain everything the frame produces (no early return)."""
    os.write(fd, data)
    time.sleep(settle)
    return read_all(fd, 0.5)

def main():
    tmp = tempfile.mkdtemp(prefix="ycode_tools_pty_")
    settings_dir = os.path.join(tmp, ".ycode")
    os.makedirs(settings_dir)
    # Baseline settings.json: a provider + a model so ycode starts clean,
    # defaultTools unset (built-in default set).
    with open(os.path.join(settings_dir, "settings.json"), "w") as f:
        json.dump({
            "defaultProvider": "mock",
            "defaultModel": "m",
            "providers": {"mock": {"baseUrl": "http://127.0.0.1:9/v1", "apiKey": "x"}},
        }, f)

    pid, fd = pty.fork()
    if pid == 0:
        os.chdir(tmp)
        os.environ["TERM"] = "xterm-256color"
        os.environ["LINES"] = str(ROWS)
        os.environ["COLUMNS"] = str(COLS)
        # Point the agent dir at the temp .ycode so settings.json (global scope
        # for the TUI) lands somewhere we can inspect, not the real ~/.ycode.
        os.environ["YCODE_AGENT_DIR"] = settings_dir
        try:
            os.execv(BIN, [BIN])
        except Exception:
            os._exit(127)

    try:
        # Wait for the TUI to paint (first frame).
        time.sleep(1.2)
        first = read_all(fd, 0.6)
        first_txt = re.sub(rb"\x1b\[[0-9;?]*[a-zA-Z]", b"", first).replace(b"\x1b", b"").decode("utf-8", "replace")
        # A fresh temp dir is untrusted: ycode opens the Project trust menu
        # first. Confirm it (Enter = "Trust parent folder") so /settings works.
        if "Project trust" in first_txt or "Trust parent folder" in first_txt:
            send(fd, b"\r")
            time.sleep(0.8)
            read_all(fd, 0.8)
            print("[ok] project trust confirmed")

        # Open /settings.
        txt = strip_ansi(send_and_settle(fd, b"/settings\r", 0.7))
        assert "(1/35)" in txt or "1/35" in txt, f"settings list not 35 items:\n{txt[-600:]}"
        print("[ok] settings list shows 35 items")

        # Search "Tools" to filter to the Tools row.
        txt = strip_ansi(send_and_settle(fd, b"Tools", 0.5))
        assert "Tools" in txt, f"Tools row not found:\n{txt[-400:]}"
        print("[ok] Tools row found")

        # Enter -> Tools sub-menu.
        txt = strip_ansi(send_and_settle(fd, b"\r", 0.6))
        # The sub-menu lists tool names with on/off. Check a few known ones.
        found = [t for t in ("read", "bash", "edit", "write", "memory", "tool_search") if t in txt]
        print(f"[ok] sub-menu tool rows: {found}")
        assert len(found) >= 4, f"sub-menu missing tool rows:\n{txt[-600:]}"

        # Capture the on/off of a known row (read) by scanning lines.
        def row_state(name):
            for line in txt.splitlines():
                if name in line:
                    m = re.search(r"\b(on|off)\b", line)
                    if m:
                        return m.group(1)
            return None

        before_read = row_state("read")
        print(f"[info] read row before: {before_read}")

        # Navigate: the sub-menu opens at row 0. DEFAULT_TOOL_NAMES order is
        # read,bash,edit,write,todo,web_search,fetch_content,subagent,memory.
        # "read" is row 0 — already selected. Toggle it.
        txt = strip_ansi(send_and_settle(fd, b"\r", 0.6))  # toggle row 0 (read)
        after_read = row_state("read")
        print(f"[info] read row after toggle: {after_read}")
        assert before_read is not None and after_read is not None and before_read != after_read, \
            f"read row did not toggle: {before_read} -> {after_read}"
        print(f"[ok] read toggled {before_read} -> {after_read}")

        # Esc back to top level, then Esc to close settings.
        send_and_settle(fd, b"\x1b", 0.4)
        send_and_settle(fd, b"\x1b", 0.4)

        # Verify settings.json.
        sp = os.path.join(settings_dir, "settings.json")
        with open(sp) as f:
            cfg = json.load(f)
        dt = cfg.get("defaultTools")
        print(f"[info] settings.json defaultTools = {dt}")
        # We turned OFF "read" (in the default set) -> "-read". tool_search is
        # registered active but NOT in the default set, so the diff keeps it as
        # "+tool_search" (same semantics as the web saveToolSwitches path).
        assert "-read" in dt, f"expected '-read' in defaultTools, got {dt}"
        assert "+tool_search" in dt, f"expected '+tool_search' in defaultTools, got {dt}"
        print("[ok] settings.json defaultTools contains -read and +tool_search")

        # Toggle read back on -> the "-read" diff disappears; tool_search
        # stays "+tool_search" (still outside the default set, still active).
        send_and_settle(fd, b"/settings\r", 0.6)
        send_and_settle(fd, b"Tools", 0.4)
        send_and_settle(fd, b"\r", 0.5)  # open sub-menu
        send_and_settle(fd, b"\r", 0.5)  # toggle read back on
        send_and_settle(fd, b"\x1b", 0.3)
        send_and_settle(fd, b"\x1b", 0.3)
        with open(sp) as f:
            cfg = json.load(f)
        dt2 = cfg.get("defaultTools")
        print(f"[info] after toggling back: defaultTools = {dt2}")
        assert dt2 == ["+tool_search"], f"expected ['+tool_search'], got {dt2}"
        print("[ok] toggling read back on left only +tool_search")

        print("\nALL CHECKS PASSED")
    finally:
        try:
            os.write(fd, b"\x1b")
            time.sleep(0.2)
            os.close(fd)
        except OSError:
            pass
        try:
            os.kill(pid, 9)
            os.waitpid(pid, 0)
        except (OSError, ChildProcessError):
            pass
        shutil.rmtree(tmp, ignore_errors=True)

if __name__ == "__main__":
    main()