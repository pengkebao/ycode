"""Subagent background roundtrip e2e: ONE prompt runs the full dance —
mock turn 1 starts a background job, turn 2 bg_waits it (child sleeps 0.8s
so the wait actually parks), turn 3 echoes the collected report.

usage: python3 tools/subagent_bg_e2e.py
"""
import json, os, socket, subprocess, time, tempfile, shutil, threading, http.client, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
BIN = "/Users/pengkebao/Projects/rpi-zig/zig-out/bin/ycode"
TOKEN = "0123456789abcdef0123456789abcdef"
def free_port():
    s = socket.socket(); s.bind(("127.0.0.1", 0)); p = s.getsockname()[1]; s.close(); return p
STATE = {"phase": "start", "job_id": None}
class Mock(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        self.send_response(200); self.send_header("Content-Type","application/json"); self.end_headers()
        self.wfile.write(json.dumps({"data":[{"id":"m","object":"model"}]}).encode())
    def do_POST(self):
        n = int(self.headers.get("Content-Length", 0)); body = self.rfile.read(n).decode("utf-8","replace")
        try: req = json.loads(body)
        except Exception: req = {}
        msgs = req.get("messages", [])
        sys_text = " ".join((m.get("content") or "") for m in msgs if m.get("role") == "system")
        is_child = 'You are "' in sys_text
        got_tool = any(m.get("role") == "tool" for m in msgs)
        n_tools = sum(1 for m in msgs if m.get("role") == "tool")
        self.send_response(200); self.send_header("Content-Type","text/event-stream"); self.end_headers()
        if is_child:
            time.sleep(0.8)  # keep the job busy a moment
            chunk = {"choices":[{"delta":{"content":"BG_CHILD_REPORT finished"},"finish_reason":"stop"}]}
        elif STATE["phase"] == "start":
            STATE["phase"] = "wait"
            tc = {"id":"c1","type":"function","function":{"name":"subagent","arguments":json.dumps({"mode":"background","agent":"reviewer","task":"bg"})}}
            chunk = {"choices":[{"delta":{"tool_calls":[tc]},"finish_reason":"tool_calls"}]}
        elif got_tool and n_tools == 1:
            # first tool result = the background job id line; parse it, then bg_wait
            tr = [m for m in msgs if m.get("role") == "tool"][-1]["content"]
            import re
            mm = re.search(r'job\\"?:\\"?(bg\d+)', tr) or re.search(r'(bg\d+)', tr)
            STATE["job_id"] = mm.group(1) if mm else "bg0"
            tc = {"id":"c2","type":"function","function":{"name":"subagent","arguments":json.dumps({"mode":"bg_wait","job":STATE["job_id"]})}}
            chunk = {"choices":[{"delta":{"tool_calls":[tc]},"finish_reason":"tool_calls"}]}
        else:
            tr = [m for m in msgs if m.get("role") == "tool"][-1]["content"]
            chunk = {"choices":[{"delta":{"content":"WAITED:" + json.dumps(tr)[:120]},"finish_reason":"stop"}]}
        self.wfile.write(b"data: " + json.dumps(chunk).encode() + b"\n\n")
        self.wfile.write(b"data: [DONE]\n\n"); self.wfile.flush()
def main():
    root = tempfile.mkdtemp(prefix="ycode-sabg.")
    agent = os.path.join(root, "agentdir"); os.makedirs(agent)
    proj = os.path.join(root, "proj"); os.makedirs(proj)
    os.makedirs(os.path.join(agent, "agents"))
    open(os.path.join(agent, "agents", "reviewer.md"), "w").write(
        "---\nname: reviewer\ndescription: reviews\n---\nYou are reviewer.")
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
            if gui.poll() is not None: return 1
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
    def rpc(cmd, timeout=90, **kw):
        seq[0] += 1; rid = f"r{seq[0]}"
        req = http.client.HTTPConnection("127.0.0.1", gui_port, timeout=10)
        req.request("POST", "/api/rpc", json.dumps({"type": cmd, "id": rid, **kw}), {"content-type":"application/json","cookie":Cookie})
        req.getresponse().read(); req.close()
        t0 = time.time()
        while time.time() - t0 < timeout:
            if rid in responses: return responses[rid]
            time.sleep(0.05)
        return {"error": "timeout"}
    fails = []
    rpc("new_session"); rpc("set_model", modelId="mock/m")
    rpc("prompt", message="start bg", timeout=120)  # full multi-turn dance in ONE prompt
    time.sleep(1.5)
    r = rpc("get_last_assistant_text")
    final = (r.get("data") or {}).get("text", "")
    print("final:", final[:220])
    if "BG_CHILD_REPORT" not in final: fails.append(f"bg_wait did not collect the child report: {final[:120]}")
    if "WAITED:" not in final: fails.append("bg_wait result never reached the model")
    gui.terminate()
    try: gui.wait(timeout=5)
    except Exception: gui.kill()
    srv.shutdown(); log.close()
    shutil.rmtree(root, ignore_errors=True)
    print("RESULT:", "ALL PASS" if not fails else f"FAILS: {fails}")
    return 0 if not fails else 1
sys.exit(main())
