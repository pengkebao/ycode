#!/usr/bin/env python3
"""Permission-mode matrix against a LIVE ycode GUI (real server, real agent
loop, mock model that issues one tool call per turn).

For each (permissionMode, approval switch, rule) cell, the mock model asks
for one tool call; the harness watches the SSE stream and records what the
agent ACTUALLY did:

  RAN        the tool executed (its result came back) — no prompt
  PROMPTED   an approval_required event reached the browser
             → then the harness answers allow / deny and records the outcome
  DENIED     rejected without a prompt ("blocked by permission rules")

Ground truth for side effects: bash rules are tested with `touch <marker>`;
the marker existing afterwards is what "ran" means.

The harness is meant to be run against a ycode started with
YCODE_AGENT_DIR=<scratch>/.ycode (tools/permission_e2e.sh does this), so the
user's real settings.json / models.json are never touched. Rules and mode
are written at PROJECT scope into <scratch>/.ycode/settings.json.

usage: python3 tools/permission_e2e.py <port> <token>
"""
import json, sys, threading, time, urllib.request, http.client, os, tempfile

PORT = int(sys.argv[1]); TOKEN = sys.argv[2]; HOST = "127.0.0.1"
Cookie = f"zpi_token={TOKEN}"
WORK = tempfile.mkdtemp(prefix="ycode-perm-")
PROJ = os.environ.get("YCODE_PERM_PROJ", f"{WORK}/proj")
os.makedirs(f"{PROJ}/.ycode", exist_ok=True)
MARKER = f"{PROJ}/ran"

# ---- mock model: turn N issues exactly the tool call the harness queued ----
from http.server import BaseHTTPRequestHandler, HTTPServer
queue = []          # [{name, args}] one per turn
results = []        # tool results the model received (what the agent reported)
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        self.send_response(200); self.send_header("Content-Type", "application/json"); self.end_headers()
        self.wfile.write(json.dumps({"data": [{"id": "m", "object": "model"}]}).encode())
    def do_POST(self):
        n = int(self.headers.get("Content-Length", 0)); body = json.loads(self.rfile.read(n) or b"{}")
        msgs = body.get("messages", [])
        # Decide by the LAST message only: a turn is "the tool result came
        # back" when the conversation ENDS with a tool message. Looking at
        # any tool message anywhere (the first version) matched the HISTORY
        # from turn 2 on, so the model never issued another call.
        last = msgs[-1] if msgs else {}
        self.send_response(200); self.send_header("Content-Type", "text/event-stream"); self.end_headers()
        def chunk(obj):
            self.wfile.write(b"data: " + json.dumps(obj).encode() + b"\n\n"); self.wfile.flush()
        if last.get("role") == "tool":
            # This request carries THIS turn's tool result: record it, end.
            results.append(str(last.get("content", ""))[:200])
            chunk({"choices": [{"delta": {"content": "done"}, "finish_reason": "stop"}]})
        elif queue:
            call = queue.pop(0)
            chunk({"choices": [{"delta": {"tool_calls": [{"index": 0, "id": "c1", "type": "function",
                       "function": {"name": call["name"], "arguments": json.dumps(call["args"])}}]}}]})
            chunk({"choices": [{"delta": {}, "finish_reason": "tool_calls"}]})
        else:
            chunk({"choices": [{"delta": {"content": "ok"}, "finish_reason": "stop"}]})
        self.wfile.write(b"data: [DONE]\n\n"); self.wfile.flush()
MP = int(os.environ.get("YCODE_PERM_MOCK_PORT", "0")) or None
srv = HTTPServer((HOST, MP or 0), H); MP = srv.server_address[1]
threading.Thread(target=srv.serve_forever, daemon=True).start()

AGENT = os.environ.get("YCODE_PERM_AGENT_DIR", f"{WORK}/agent")
os.makedirs(AGENT, exist_ok=True)
open(f"{AGENT}/settings.json", "w").write(json.dumps({"defaultProvider": "mock", "defaultModel": "m",
    "defaultProjectTrust": "trusted"}))
open(f"{AGENT}/models.json", "w").write(json.dumps({"providers": {"mock": {
    "baseUrl": f"http://127.0.0.1:{MP}/v1", "api": "openai-completions", "apiKey": "x",
    "models": [{"id": "m", "name": "m", "contextWindow": 200000, "maxTokens": 8000}]}}}))

def post(body, path="/api/rpc"):
    req = urllib.request.Request(f"http://{HOST}:{PORT}{path}", data=json.dumps(body).encode(),
                                 headers={"content-type": "application/json", "cookie": Cookie}, method="POST")
    with urllib.request.urlopen(req, timeout=10) as r: r.read()

responses, approvals, events_seen = {}, [], []
def sse():
    c = http.client.HTTPConnection(HOST, PORT, timeout=120)
    c.request("GET", "/api/events", headers={"cookie": Cookie}); resp = c.getresponse(); buf = b""
    while True:
        ch = resp.read(1)
        if not ch: break
        buf += ch
        if buf.endswith(b"\n\n"):
            for line in buf.decode("utf-8", "replace").split("\n"):
                if not line.startswith("data: "): continue
                try: d = json.loads(line[6:])
                except Exception: continue
                ev = d.get("event", d)
                if ev.get("type") == "response": responses[ev["id"]] = ev
                elif ev.get("type") == "approval_required": approvals.append(ev)
                else: events_seen.append(ev.get("type"))
            buf = b""
threading.Thread(target=sse, daemon=True).start(); time.sleep(0.4)

seq = 0
TAG = [0]   # RPCs address the ACTIVE tab (app.js sends state.activeTag)
def rpc(cmd, wait=True, **kw):
    global seq
    seq += 1; rid = f"p{seq}"
    body = {"type": cmd, "id": rid, **kw}
    if TAG[0]: body["tag"] = TAG[0]
    post(body)
    if not wait: return None
    # open_tab spins up a whole tab (session + MCP connect): give it time.
    budget = 300 if cmd == "open_tab" else 100
    for _ in range(budget):
        if rid in responses: return responses[rid]
        time.sleep(0.1)
    return {"success": False, "error": "timeout", "cmd": cmd}

def set_rule(rule):  # rule = None | {"tools": {...}, "bash": {...}}
    r = rpc("set_setting", key="permission", value=rule, scope="global")
    assert r and r.get("success"), r
    if os.environ.get("PERM_DEBUG"):
        import glob
        for f in glob.glob(os.environ.get("YCODE_PERM_AGENT_DIR", "/nonexistent") + "/settings.json"):
            print(f"    [file] {open(f).read()[:300]!r}")
    if os.environ.get("PERM_DEBUG"):
        r = rpc("get_settings")
        if not r.get("success"): print(f"    [rule] get_settings FAILED: {r.get('error')}")
        else:
            g = r.get("data", {}).get("settings", {})
            print(f"    [rule] merged permission = {json.dumps(g.get('permission'))[:160]}  mode={g.get('permissionMode')}")
def set_mode(mode):
    r = rpc("set_setting", key="permissionMode", value=mode, scope="global")
    assert r and r.get("success"), r
def set_approval(on): post({"type": "set_approval", "id": "ap", "enabled": on})

def run(name, args, answer):
    """One turn. Returns (outcome, detail)."""
    approvals.clear(); results.clear(); queue[:] = [{"name": name, "args": args}]
    try: os.remove(MARKER)
    except FileNotFoundError: pass
    before = MOCK_HITS[0]
    pr = rpc("prompt", wait=False, message="go")
    if os.environ.get("PERM_DEBUG"):
        time.sleep(1.5)
        gs = rpc("get_settings")
        sess = (gs.get("data") or {}).get("session") or {}
        print(f"    [debug] prompt responses so far: {[ (k, v.get('command'), v.get('success'), v.get('error')) for k,v in responses.items() if v.get('command')=='prompt' ]}  events={events_seen[-10:]}")
    # wait for either an approval prompt or the turn to end
    prompted = False
    for _ in range(150):
        if approvals: prompted = True; break
        if results: break
        time.sleep(0.1)
    if prompted:
        a = approvals[0]
        post({"callId": a["callId"], "allow": answer}, "/api/approve")
        for _ in range(150):
            if results: break
            time.sleep(0.1)
    for _ in range(30):
        if results: break
        time.sleep(0.1)
    res = results[0] if results else ""
    if os.environ.get("PERM_DEBUG"):
        print(f"    [debug] {name}: results={len(results)} approvals={len(approvals)} mock_hits={MOCK_HITS[0]} events={events_seen[-10:]}")
        events_seen.clear()
    if not res:
        return ("NO-RESULT/?", "(no tool result reached the model)", len(approvals))
    ran = "ran" if ("blocked by permission" not in res and "denied" not in res and "Permission denied" not in res) else "not-ran"
    return (("PROMPTED" if prompted else "NO-PROMPT") + "/" + ran, res, len(approvals))

fails = []
def expect(label, got, want_contains):
    # exact outcome match (substring matching read "NO-PROMPT" as "PROMPTED")
    ok = got[0] == "/".join(want_contains)
    print(("  ok   " if ok else "  FAIL ") + f"{label:62s} got={got[0]}  | {got[1][:60]!r}")
    if not ok: fails.append(label)

def check(cond, msg):
    print(("  ok   " if cond else "  FAIL ") + msg)
    if not cond: fails.append(msg)

# Point the GUI at the scratch project (its own settings) and trust it.
tab = rpc("open_tab", cwd=PROJ)
assert tab and tab.get("success"), tab
TAG[0] = 0 if os.environ.get("PERM_BOOT") else tab["data"]["tag"]
time.sleep(0.5)   # let the tab's session header settle
print(f"[harness] driving tag {TAG[0]}")
MOCK_HITS = [0]
class _H(H):
    def do_POST(self):
        MOCK_HITS[0] += 1
        super().do_POST()
srv.RequestHandlerClass = _H

Bash = lambda: {"command": f"touch {MARKER}"}
Edit = lambda: {"path": f"{PROJ}/a.txt", "oldText": "x", "newText": "y"}

print("=== A. mode OFF — rules are NOT consulted ===")
set_approval(False); set_mode("off")
set_rule({"tools": {"edit": "ask"}, "bash": {"touch*": "deny"}, "default": "allow"})
expect("off + deny rule, switch OFF  → runs (rules skipped)", run("bash", Bash(), True), ["NO-PROMPT", "ran"])
expect("off + ask rule,  switch OFF  → runs (rules skipped)", run("edit", Edit(), True), ["NO-PROMPT", "ran"])
set_approval(True)
expect("off + deny rule, switch ON   → blanket prompt, ALLOW runs", run("bash", Bash(), True), ["PROMPTED", "ran"])
expect("off + deny rule, switch ON   → blanket prompt, DENY blocks", run("bash", Bash(), False), ["PROMPTED", "not-ran"])

print("=== B. mode STRICT — a rule's ask degrades to deny, never prompts ===")
set_approval(False); set_mode("strict")
set_rule({"tools": {"edit": "ask"}, "bash": {}, "default": "allow"})
expect("strict + ask rule, switch OFF → denied, no prompt", run("edit", Edit(), True), ["NO-PROMPT", "not-ran"])
set_approval(True)
expect("strict + ask rule, switch ON  → rule denies first, no prompt", run("edit", Edit(), True), ["NO-PROMPT", "not-ran"])
set_rule({"tools": {}, "bash": {}, "default": "allow"})
set_approval(False)
expect("strict + no rule, switch OFF  → runs", run("bash", Bash(), True), ["NO-PROMPT", "ran"])
set_approval(True)
expect("strict + no rule, switch ON   → blanket prompt only", run("bash", Bash(), True), ["PROMPTED", "ran"])

print("=== C. mode CUSTOM — a rule's ask prompts; deny denies ===")
set_mode("custom"); set_approval(False)
set_rule({"tools": {"edit": "ask"}, "bash": {}, "default": "allow"})
expect("custom + ask rule, switch OFF, ALLOW", run("edit", Edit(), True), ["PROMPTED", "ran"])
expect("custom + ask rule, switch OFF, DENY", run("edit", Edit(), False), ["PROMPTED", "not-ran"])
set_approval(True)
got_a = run("edit", Edit(), True)
expect("custom + ask rule, switch ON,  ALLOW", got_a, ["PROMPTED", "ran"])
check(got_a[2] == 1, f"custom + ask + switch ON prompts exactly once (got {got_a[2]})")
expect("custom + ask rule, switch ON,  DENY", run("edit", Edit(), False), ["PROMPTED", "not-ran"])
set_approval(False)
set_rule({"tools": {}, "bash": {"touch*": "ask"}, "default": "allow"})
expect("custom + bash ask,  switch OFF, ALLOW", run("bash", Bash(), True), ["PROMPTED", "ran"])
expect("custom + bash ask,  switch OFF, DENY", run("bash", Bash(), False), ["PROMPTED", "not-ran"])
set_rule({"tools": {}, "bash": {"touch*": "deny"}, "default": "allow"})
expect("custom + bash deny, switch OFF → denied, no prompt", run("bash", Bash(), True), ["NO-PROMPT", "not-ran"])
set_rule({"tools": {}, "bash": {}, "default": "deny"})
expect("custom + default deny, no rule → denied", run("bash", Bash(), True), ["NO-PROMPT", "not-ran"])
set_rule({"tools": {}, "bash": {}, "default": "allow"})
expect("custom + no rule, switch OFF → runs, no prompt", run("bash", Bash(), True), ["NO-PROMPT", "ran"])

set_approval(False); set_mode("off"); set_rule(None)
print("RESULT:", "PASS" if not fails else f"FAIL ({len(fails)}): {fails}")
sys.exit(1 if fails else 0)
