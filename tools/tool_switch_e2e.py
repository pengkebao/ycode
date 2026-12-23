#!/usr/bin/env python3
"""End-to-end check of the tool on/off switch against a live ycode GUI.

Drives the REAL server over its own protocol (POST /api/rpc + the SSE
/api/events stream the Web UI uses), so what it asserts is what the Web
settings page does — not a unit test's idea of it.

  1. get_settings: every built-in tool is active (baseline).
  2. set_setting defaultTools = default minus "bash" (the page's "off").
     -> get_settings.registryTools: bash.active == false, the rest true,
        command tools still active (regression: the flip used to kill them).
  3. set_setting defaultTools = null (back to defaults): bash active again.
  4. (execution gate) Covered by the agent-level unit test; a live call would
     need a model turn.

usage: python3 tools/tool_switch_e2e.py <port> <token> [cwd]
"""
import json, sys, threading, time, urllib.request, http.client

PORT = int(sys.argv[1]); TOKEN = sys.argv[2]; CWD = sys.argv[3] if len(sys.argv) > 3 else None
HOST = "127.0.0.1"
Cookie = f"zpi_token={TOKEN}"

def post(body):
    req = urllib.request.Request(f"http://{HOST}:{PORT}/api/rpc", data=json.dumps(body).encode(),
                                 headers={"content-type": "application/json", "cookie": Cookie}, method="POST")
    with urllib.request.urlopen(req, timeout=10) as r:
        r.read()

responses = {}
def sse():
    c = http.client.HTTPConnection(HOST, PORT, timeout=60)
    c.request("GET", "/api/events", headers={"cookie": Cookie})
    resp = c.getresponse()
    buf = b""
    while True:
        chunk = resp.read(1)
        if not chunk: break
        buf += chunk
        if buf.endswith(b"\n\n"):
            for line in buf.decode("utf-8", "replace").split("\n"):
                if line.startswith("data:") and '"type":"response"' in line:
                    try:
                        d = json.loads(line[5:].strip())
                        # SSE frames wrap the payload: {"tag":N,"event":{...}}
                        ev = d.get("event", d)
                        if ev.get("type") == "response": responses[ev["id"]] = ev
                    except Exception: pass
            buf = b""

threading.Thread(target=sse, daemon=True).start()
time.sleep(0.5)

seq = 0
def rpc(cmd, **kw):
    global seq
    seq += 1
    rid = f"e2e{seq}"
    post({"type": cmd, "id": rid, **kw})
    for _ in range(100):
        if rid in responses: return responses[rid]
        time.sleep(0.1)
    raise SystemExit(f"no response to {cmd}")

def active_map():
    r = rpc("get_settings", **({"cwd": CWD} if CWD else {}))
    assert r.get("success"), r
    # The tools payload lives inside the "settings" object.
    rt = r["data"]["settings"]["registryTools"]
    return {t["name"]: t["active"] for t in rt}, {t["name"] for t in rt if t.get("mcp")}

# The user's real setting — restored on exit no matter what (the Web page
# writes +/- modifiers; so does this script).
orig = rpc("get_settings", **({"cwd": CWD} if CWD else {}))["data"]["settings"].get("defaultTools")
# A clean agent dir has no defaultTools; the OFF write then resolves to the
# bare 8-item default set (no grep/find/ls/tool_search) and the "non-default
# built-ins stay active" check below would fail for a reason unrelated to
# the switches. Seed the user-typical +tools first so the check exercises
# what it means to exercise (switches must not touch them).
if orig is None:
    post({"type": "set_setting", "id": "e2e-seed", "key": "defaultTools",
          "value": ["+grep", "+find", "+ls", "+tool_search"], "scope": "global"})
    time.sleep(0.3)
    orig = rpc("get_settings", **({"cwd": CWD} if CWD else {}))["data"]["settings"].get("defaultTools")
import atexit
atexit.register(lambda: post({"type": "set_setting", "id": "e2e-restore", "key": "defaultTools", "value": orig, "scope": "global"}))
print("original defaultTools:", orig)

fails = []
def check(cond, msg):
    print(("  ok   " if cond else "  FAIL ") + msg)
    if not cond: fails.append(msg)

base, mcp_names = active_map()
_st = rpc("get_settings", **({"cwd": CWD} if CWD else {}))["data"]["settings"]
builtin = [t["name"] for t in _st["registryTools"] if not t.get("mcp")]
print(f"tools: {len(builtin)} built-in/command, {len(mcp_names)} mcp")
check(base.get("bash") is True, "baseline: bash active")

default = _st["builtinDefaultTools"]
# "-bash" on top of whatever the user already has — exactly what flipping the
# bash switch OFF on the page writes.
off = (list(orig) if orig else []) + ["-bash"]
rpc("set_setting", key="defaultTools", value=off, scope="global")
time.sleep(0.3)
m, _ = active_map()
check(m.get("bash") is False, "after OFF: bash.active == false")
check(all(m.get(t) for t in default if t != "bash"), "after OFF: every other built-in default tool still active")
# Built-ins OUTSIDE the default set (grep/find/ls/tool_search) are not what
# this switch manages either: they are selected by main.zig's `select()` on
# top of the base set. They must stay active — the model needs them to work.
extra_builtin = [t for t in builtin if t not in default]
check(all(m.get(t) for t in extra_builtin), f"after OFF: non-default built-ins stay active {extra_builtin}")

# what the model is declared — the page's own view of it
r = rpc("get_settings", **({"cwd": CWD} if CWD else {}))
check("bash" not in r["data"]["settings"]["defaultToolSet"], "after OFF: defaultToolSet (declared to the model) excludes bash")

rpc("set_setting", key="defaultTools", value=orig, scope="global")
time.sleep(0.3)
m, _ = active_map()
check(m.get("bash") is True, "after re-enabling: bash active again")
check(all(m.get(t[1:]) for t in (orig or []) if t.startswith("+")), "after re-enabling: the user's +tools are back on")

# 4. null = "all switches back to default": must really reset (regression:
#    config.load ignored a JSON null and kept the previous list).
rpc("set_setting", key="defaultTools", value=["-bash"], scope="global"); time.sleep(0.2)
rpc("set_setting", key="defaultTools", value=None, scope="global"); time.sleep(0.3)
m, _ = active_map()
check(m.get("bash") is True, "null resets: bash active again")
check(all(m.get(t) for t in default), "null resets: every built-in default tool active")
print("RESULT:", "PASS" if not fails else f"FAIL ({len(fails)})")
sys.exit(1 if fails else 0)
