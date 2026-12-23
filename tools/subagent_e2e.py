"""Subagent e2e: foreground / unknown agent / bg_wait unknown / background
start via the real GUI binary + a scripted mock model. The mock answers the
FIRST turn with a subagent tool_call, replies to a CHILD turn (system prompt
contains 'You are "name"') with a plain report, and echoes any tool result so
we can assert what the tool returned actually reached the model.

usage: python3 tools/subagent_e2e.py '{"agent":"reviewer","task":"x"}' [parallel]
  parallel: turn 1 issues TWO subagent calls at once (needs the openai
  tool_calls index fix); asserts both tool results come back.

The mock answers the FIRST turn with a subagent tool_call; the SECOND turn
(when the tool result arrives) echoes the result's first 60 chars, so we can
assert what the tool returned actually reached the model.
"""
import json, os, socket, subprocess, time, tempfile, shutil, threading, http.client, sys
from http.server import BaseHTTPRequestHandler, HTTPServer

BIN = "/Users/pengkebao/Projects/rpi-zig/zig-out/bin/ycode"
TOKEN = "0123456789abcdef0123456789abcdef"

def free_port():
    s = socket.socket(); s.bind(("127.0.0.1", 0)); p = s.getsockname()[1]; s.close(); return p

SCRIPT = json.loads(sys.argv[1]) if len(sys.argv) > 1 else {"agent": "reviewer", "task": "look"}
PARALLEL = len(sys.argv) > 2 and sys.argv[2] == "parallel"
STATE = {"parallel_done": False}

class Mock(BaseHTTPRequestHandler):
    proto = "openai"
    def log_message(self, *a): pass
    def do_GET(self):
        self.send_response(200); self.send_header("Content-Type","application/json"); self.end_headers()
        self.wfile.write(json.dumps({"data":[{"id":"m","object":"model"}]}).encode())
    def do_POST(self):
        n = int(self.headers.get("Content-Length", 0)); body = self.rfile.read(n).decode("utf-8","replace")
        try: req = json.loads(body)
        except Exception: req = {}
        msgs = req.get("messages", [])
        got_tool_result = any(m.get("role") == "tool" for m in msgs)
        # Is this a CHILD turn? Its system prompt starts with You are "name".
        sys_text = " ".join((m.get("content") or "") for m in msgs if m.get("role") == "system")
        is_child = 'You are "' in sys_text
        self.send_response(200); self.send_header("Content-Type","text/event-stream"); self.end_headers()
        if is_child:
            # Child: reply with its report directly (never call tools).
            chunk = {"choices":[{"delta":{"content":"CHILD_REPORT done"},"finish_reason":"stop"}]}
        elif got_tool_result:
            tr = [m for m in msgs if m.get("role") == "tool"][-1]
            echo = json.dumps(tr.get("content",""))[:120]
            chunk = {"choices":[{"delta":{"content":"RESULT:" + echo},"finish_reason":"stop"}]}
        elif PARALLEL and STATE["parallel_done"] == False:
            STATE["parallel_done"] = True
            tcs = [
                {"id":"c1","type":"function","function":{"name":"subagent","arguments":json.dumps({"agent":"reviewer","task":"p1"})}},
                {"id":"c2","type":"function","function":{"name":"subagent","arguments":json.dumps({"agent":"reviewer","task":"p2"})}},
            ]
            chunk = {"choices":[{"delta":{"tool_calls":tcs},"finish_reason":"tool_calls"}]}
        else:
            tc = {"id":"c1","type":"function","function":{"name":"subagent","arguments":json.dumps(SCRIPT)}}
            chunk = {"choices":[{"delta":{"tool_calls":[tc]},"finish_reason":"tool_calls"}]}
        self.wfile.write(b"data: " + json.dumps(chunk).encode() + b"\n\n")
        self.wfile.write(b"data: [DONE]\n\n"); self.wfile.flush()

def main():
    root = tempfile.mkdtemp(prefix="ycode-sa.")
    agent = os.path.join(root, "agentdir"); os.makedirs(agent)
    proj = os.path.join(root, "proj"); os.makedirs(proj)
    # one real agent def
    os.makedirs(os.path.join(agent, "agents"))
    open(os.path.join(agent, "agents", "reviewer.md"), "w").write(
        "---\nname: reviewer\ndescription: reviews stuff\ntools: read, ls\n---\nYou are reviewer.")
    mock_port, gui_port = free_port(), free_port()
    open(os.path.join(agent, "settings.json"), "w").write(json.dumps({
        "defaultProvider": "mock", "defaultModel": "m", "defaultProjectTrust": "trusted"}))
    open(os.path.join(agent, "models.json"), "w").write(json.dumps({"providers": {"mock": {
        "baseUrl": f"http://127.0.0.1:{mock_port}/v1", "api": "openai-completions", "apiKey": "x",
        "models": [{"id": "m", "name": "m", "contextWindow": 200000, "maxTokens": 8000}]}}}))
    srv = HTTPServer(("127.0.0.1", mock_port), Mock)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    time.sleep(0.3)
    env = dict(os.environ, YCODE_AGENT_DIR=agent, YCODE_GUI_TOKEN=TOKEN)
    log = open(os.path.join(root, "gui.log"), "wb")
    gui = subprocess.Popen([BIN, "gui", "--port", str(gui_port), "--no-browser"], cwd=proj, env=env, stdout=log, stderr=subprocess.STDOUT)
    t0 = time.time()
    while time.time() - t0 < 15:
        try:
            with socket.create_connection(("127.0.0.1", gui_port), 0.3): break
        except OSError:
            if gui.poll() is not None: print("gui died"); return 1
            time.sleep(0.2)
    time.sleep(0.5)
    Cookie = f"zpi_token={TOKEN}"
    responses = {}
    def sse():
        c = http.client.HTTPConnection("127.0.0.1", gui_port, timeout=120)
        c.request("GET", "/api/events", headers={"cookie": Cookie}); resp = c.getresponse(); buf = b""
        while True:
            ch = resp.read(1)
            if not ch: break
            buf += ch
            if buf.endswith(b"\n\n"):
                for line in buf.decode("utf-8","replace").split("\n"):
                    if not line.startswith("data: "): continue
                    try: d = json.loads(line[6:])
                    except Exception: continue
                    ev = d.get("event", d)
                    if ev.get("type") == "response": responses[ev["id"]] = ev
                buf = b""
    threading.Thread(target=sse, daemon=True).start(); time.sleep(0.4)
    seq = [0]
    def rpc(cmd, timeout=60, **kw):
        seq[0] += 1; rid = f"r{seq[0]}"
        req = http.client.HTTPConnection("127.0.0.1", gui_port, timeout=10)
        req.request("POST", "/api/rpc", json.dumps({"type": cmd, "id": rid, **kw}), {"content-type":"application/json","cookie":Cookie})
        req.getresponse().read(); req.close()
        t0 = time.time()
        while time.time() - t0 < timeout:
            if rid in responses: return responses[rid]
            time.sleep(0.05)
        return {"error": "timeout"}
    def last_assistant():
        r = rpc("get_messages")
        msgs = (r.get("data") or {}).get("messages", [])
        texts = [b.get("text","") for m in msgs if m.get("role") == "assistant" for b in (m.get("blocks") or []) if b.get("type") == "text"]
        return texts[-1] if texts else ""

    fails = []
    # 1. foreground subagent — the model calls subagent(reviewer), the mock
    #    echoes the tool result; the final assistant text must contain RESULT:
    rpc("new_session"); rpc("set_model", modelId="mock/m")
    rpc("prompt", message="go", timeout=90)
    time.sleep(1.0)
    r = rpc("get_last_assistant_text")
    final = (r.get("data") or {}).get("text", "")
    print("1. foreground final:", final[:200])
    if PARALLEL:
        r = rpc("get_messages")
        msgs = (r.get("data") or {}).get("messages", [])
        tool_msgs = [m for m in msgs if m.get("role") == "tool"]
        contents = []
        for m in tool_msgs:
            c = ""
            for b in (m.get("blocks") or []):
                if isinstance(b, dict) and b.get("type") == "toolResult":
                    c = str(b.get("content",""))
            contents.append(c[:60])
        print("   parallel tool results:", len(tool_msgs), contents)
        print("   raw tool msg[0]:", json.dumps(tool_msgs[0], ensure_ascii=False)[:300] if tool_msgs else "none")
        if len(tool_msgs) < 2: fails.append(f"parallel: expected 2 tool results, got {len(tool_msgs)}")
    if "RESULT:" not in final: fails.append("foreground: tool result never reached the model")
    if "reviews stuff" not in final and "reviewer" not in final: fails.append(f"foreground: unexpected content: {final[:100]}")

    # 2. unknown agent → error returned as the tool result (model still answers)
    global SCRIPT
    rpc("new_session")
    rpc("set_model", modelId="mock/m")
    SCRIPT = {"agent": "no-such-agent", "task": "x"}
    rpc("prompt", message="go", timeout=90)
    time.sleep(1.0)
    r = rpc("get_last_assistant_text")
    final = (r.get("data") or {}).get("text", "")
    print("2. unknown agent final:", final[:150])
    if "unknown agent" not in final: fails.append("unknown agent: error not surfaced")

    # 3. bg_wait unknown job
    rpc("new_session")
    rpc("set_model", modelId="mock/m")
    SCRIPT = {"mode": "bg_wait", "job": "bg999"}
    rpc("prompt", message="go", timeout=90)
    time.sleep(1.0)
    r = rpc("get_last_assistant_text")
    final = (r.get("data") or {}).get("text", "")
    print("3. bg_wait unknown:", final[:150])
    if "unknown job" not in final: fails.append("bg_wait unknown job: error not surfaced")

    # 4. background + bg_wait roundtrip
    rpc("new_session")
    rpc("set_model", modelId="mock/m")
    SCRIPT = {"mode": "background", "agent": "reviewer", "task": "bg work"}
    rpc("prompt", message="go", timeout=90)
    time.sleep(1.0)
    r = rpc("get_last_assistant_text")
    final = (r.get("data") or {}).get("text", "")
    print("4. background started:", final[:160])
    if "Background job bg" not in final: fails.append("background: no job id returned")

    gui.terminate()
    try: gui.wait(timeout=5)
    except Exception: gui.kill()
    srv.shutdown(); log.close()
    shutil.rmtree(root, ignore_errors=True)
    print("\nRESULT:", "ALL PASS" if not fails else f"FAILS: {fails}")
    return 0 if not fails else 1

sys.exit(main())
