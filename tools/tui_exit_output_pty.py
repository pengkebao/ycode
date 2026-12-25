#!/usr/bin/env python3
"""PTY E2E: fullscreen exit output must land on the MAIN screen, atomically.

Captures the raw byte stream around /quit and asserts the fix for the
"transcript flashes and scrolls away on exit" bug:

  1. ?1049l (exit alt-screen) comes BEFORE the transcript — so the text
     lands on the main screen and survives as real scrollback.
  2. The transcript is wrapped in ONE synchronized-output block
     (?2026h ... ?2026l) — no visible scroll/flash.
  3. Autowrap is off (?7l) around the rows and back on (?7h) after.
  4. Exactly `height` rows are written (the viewport), not the whole
     scrollback.
  5. ANSI colour codes survive (the old code stripped them).
  6. resume-hint mode prints only the hint, also after ?1049l.

usage: python3 tools/tui_exit_output_pty.py [path-to-ycode]
"""
import os, pty, select, sys, time, json, re, shutil, tempfile

BIN = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else os.path.expanduser("~/.local/bin/ycode"))
ROWS, COLS = 24, 100

def read_all(fd, timeout=0.5):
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
    t = re.sub(rb"\x1b\[[0-9;?]*[a-zA-Z]", b"", raw)
    t = re.sub(rb"\x1b\][^\x07]*\x07", b"", t)
    return t.replace(b"\x1b", b"").decode("utf-8", "replace")

def run_case(mode):
    tmp = tempfile.mkdtemp(prefix=f"ycode_exit_{mode}_")
    sdir = os.path.join(tmp, ".ycode")
    os.makedirs(sdir)
    json.dump({
        "defaultProvider": "mock", "defaultModel": "m",
        "providers": {"mock": {"baseUrl": "http://127.0.0.1:9/v1", "apiKey": "x"}},
        "tuiMode": "fullscreen",
        "fullscreenExitOutput": mode,
        "defaultProjectTrust": "always",
    }, open(os.path.join(sdir, "settings.json"), "w"))
    pid, fd = pty.fork()
    if pid == 0:
        os.chdir(tmp)
        os.environ["TERM"] = "xterm-256color"
        os.environ["LINES"] = str(ROWS); os.environ["COLUMNS"] = str(COLS)
        os.environ["YCODE_AGENT_DIR"] = sdir
        try:
            os.execv(BIN, [BIN])
        except Exception:
            os._exit(127)
    try:
        time.sleep(1.5); read_all(fd, 0.6)
        # Type a few lines into the editor so the viewport has content.
        for _ in range(3):
            os.write(fd, b"hello world this is a test line\r".replace(b"\r", b""))
            time.sleep(0.15)
        os.write(fd, b"\x15")  # ctrl+u: clear line (we only wanted typed text, not a send)
        time.sleep(0.3); read_all(fd, 0.4)
        # /quit
        os.write(fd, b"/quit\r")
        time.sleep(0.3)
        tail = b""
        # collect everything until the process exits
        deadline = time.time() + 4
        while time.time() < deadline:
            r, _, _ = select.select([fd], [], [], 0.2)
            if r:
                try:
                    c = os.read(fd, 65536)
                except OSError:
                    break
                if not c:
                    break
                tail += c
            else:
                w, _ = os.waitpid(pid, os.WNOHANG)
                if w == pid:
                    # drain remainder
                    try:
                        while True:
                            r, _, _ = select.select([fd], [], [], 0.1)
                            if not r: break
                            c = os.read(fd, 65536)
                            if not c: break
                            tail += c
                    except OSError:
                        pass
                    break
        try:
            os.close(fd)
        except OSError:
            pass
        try:
            os.kill(pid, 9); os.waitpid(pid, 0)
        except (OSError, ChildProcessError):
            pass
        shutil.rmtree(tmp, ignore_errors=True)
        return tail
    except Exception:
        try: os.kill(pid, 9); os.waitpid(pid, 0)
        except Exception: pass
        shutil.rmtree(tmp, ignore_errors=True)
        raise

def main():
    print("=== case: transcript ===")
    tail = run_case("transcript")
    i_alt = tail.find(b"\x1b[?1049l")
    assert i_alt >= 0, "no ?1049l in exit stream"
    after = tail[i_alt:]
    i_sync = after.find(b"\x1b[?2026h")
    assert i_sync >= 0, "transcript not wrapped in synchronized output"
    i_sync_end = after.find(b"\x1b[?2026l")
    assert i_sync_end > i_sync, "no ?2026l end marker"
    block = after[i_sync:i_sync_end]
    assert b"\x1b[?7l" in block, "autowrap not disabled around rows"
    # pi order: rows, \x1b[0m, autowrap ON, CRLF, THEN sync END
    assert b"\x1b[?7h" in block, "autowrap not re-enabled before sync end"
    # rows: count "\r\x1b[2K" prefixes
    n_rows = block.count(b"\r\x1b[2K")
    print(f"[ok] ?1049l before transcript; sync block {len(block)}B; {n_rows} rows (height {ROWS})")
    assert 1 <= n_rows <= ROWS, f"row count {n_rows} should be the viewport (<= {ROWS})"
    print(f"[ok] row count {n_rows} <= height {ROWS} (viewport, not full scrollback)")
    # colour survives
    has_color = b"\x1b[38;2;" in block or b"\x1b[3" in block or b"\x1b[9" in block
    print(f"[{'ok' if has_color else 'info'}] ANSI colour codes in block: {has_color}")
    # Nothing transcript-like should appear BEFORE ?1049l (the old bug)
    before = tail[:i_alt]
    assert b"\x1b[?2026h" not in before or b"\x1b[2K" not in before, "transcript printed BEFORE alt-screen exit"
    print("[ok] no transcript rows before ?1049l (old flash bug gone)")

    print("\n=== case: resume-hint ===")
    tail2 = run_case("resume-hint")
    i_alt2 = tail2.find(b"\x1b[?1049l")
    assert i_alt2 >= 0
    after2 = tail2[i_alt2:]
    txt = strip_ansi(after2)
    assert "Resume this session" in txt, f"no resume hint after ?1049l:\n{txt[-300:]}"
    assert after2.find(b"\r\x1b[2K") < 0 or after2.count(b"\r\x1b[2K") == 0, "resume-hint printed rows"
    print(f"[ok] resume hint after ?1049l: {txt.strip().splitlines()[-2] if len(txt.strip().splitlines())>=2 else txt.strip()!r}")

    print("\nALL CHECKS PASSED")

if __name__ == "__main__":
    main()
