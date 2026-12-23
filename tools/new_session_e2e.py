"""End-to-end check for new_session cwd handling (GUI).

Covers the four path shapes the "new chat in <project>" box accepts:
  1. relative ("myproj")        → joins the process cwd, dir created
  2. ~-prefixed ("~/tilde-proj")→ home expansion, dir created
  3. absolute existing dir       → passthrough
  4. lexical cleanup ("myproj/../deep") → ".." collapses
Plus: get_state cwd reflects the new session, list_projects claims it
(after the first message persists the session file), and the session's
bash tool actually runs IN the project dir (the ExecOptions.cwd fix).

usage: python3 tools/new_session_e2e.py   (needs ./zig-out/bin/ycode built)
"""
import json, os, socket, subprocess, time, tempfile, shutil, threading, http.client, sys
from http.server import BaseHTTPRequestHandler, HTTPServer

def free_port():
    s = socket.socket(); s.bind(("127.0.0.1", 0)); p = s.getsockname()[1]; s.close(); return p

def wait_port(port, proc, timeout=15):
    t0 = time.time()
    while time.time() - t0 < timeout:
        try:
            with socket.create_connection(("127.0.0.1", port), 0.3): return True
        except OSError:
            if proc.poll() is not None: return False
            time.sleep(0.2)
    return False

TOKEN = "0123456789abcdef0123456789abcdef"
Cookie = f"zpi_token={TOKEN}"
responses = {}

def post(body, port):
    req = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
    req.request("POST", "/api/rpc", json.dumps(body), {"content-type": "application/json", "cookie": Cookie})
    r = req.getresponse(); r.read(); req.close()

GUI_PORT = [0]
def sse(port=None):
    port = GUI_PORT[0] or port
    c = http.client.HTTPConnection("127.0.0.1", port, timeout=180)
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
            buf = b""
seq = [0]
def rpc(port, cmd, wait=True, **kw):
    seq[0] += 1; rid = f"r{seq[0]}"
    post({"type": cmd, "id": rid, **kw}, port)
    if not wait: return None
    t0 = time.time()
    while time.time() - t0 < 10:
        if rid in responses: return responses[rid]
        time.sleep(0.05)
    return {"error": "timeout"}

def main():
    root = tempfile.mkdtemp(prefix="ycode-nsrun3.")
    agent = os.path.join(root, "agent"); os.makedirs(agent)
    proj = os.path.join(root, "proj"); os.makedirs(proj)
    mock_port, gui_port = free_port(), free_port()
    open(os.path.join(agent, "settings.json"), "w").write(json.dumps({
        "defaultProvider": "mock", "defaultModel": "m", "defaultProjectTrust": "trusted"}))
    open(os.path.join(agent, "models.json"), "w").write(json.dumps({"providers": {"mock": {
        "baseUrl": f"http://127.0.0.1:{mock_port}/v1", "api": "openai-completions", "apiKey": "x",
        "models": [{"id": "m", "name": "m", "contextWindow": 200000, "maxTokens": 8000}]}}}))
    # Inline mock model: one "hi" exchange so the session persists.
    class H(BaseHTTPRequestHandler):
        def log_message(self, *a): pass
        def do_GET(self):
            self.send_response(200); self.send_header("Content-Type", "application/json"); self.end_headers()
            self.wfile.write(json.dumps({"data": [{"id": "m", "object": "model"}]}).encode())
        def do_POST(self):
            n = int(self.headers.get("Content-Length", 0)); self.rfile.read(n)
            self.send_response(200); self.send_header("Content-Type", "text/event-stream"); self.end_headers()
            self.wfile.write(b'data: {"choices": [{"delta": {"content": "ok"}, "finish_reason": "stop"}]}\n\n')
            self.wfile.write(b'data: [DONE]\n\n')
            self.wfile.flush()
    mock_srv = HTTPServer(("127.0.0.1", mock_port), H)
    threading.Thread(target=mock_srv.serve_forever, daemon=True).start()
    time.sleep(0.3)
    env = dict(os.environ, YCODE_AGENT_DIR=agent, YCODE_GUI_TOKEN=TOKEN)
    log = open(os.path.join(root, "gui.log"), "wb")
    gui = subprocess.Popen(["/Users/pengkebao/Projects/rpi-zig/zig-out/bin/ycode", "gui", "--port", str(gui_port), "--no-browser"], cwd=proj, env=env, stdout=log, stderr=subprocess.STDOUT)
    GUI_PORT[0] = gui_port
    if not wait_port(gui_port, gui):
        print("gui failed:", open(os.path.join(root,"gui.log")).read()[-400:]); return 1
    time.sleep(0.4)
    threading.Thread(target=sse, daemon=True).start(); time.sleep(0.4)

    fails = []
    # 1) relative path → joins process cwd
    r = rpc(gui_port, "new_session", cwd="myproj")
    print("1. new_session(myproj):", r.get("success", r))
    rpc(gui_port, "bash", command="pwd")
    time.sleep(0.3)
    r = rpc(gui_port, "get_messages")
    print("   get_messages raw:", json.dumps(r)[:400])
    out = ""
    for m in ((r.get("data") or {}).get("messages") or []):
        if m.get("role") == "bash_execution":
            for b in (m.get("blocks") or []):
                out += b.get("text") or b.get("output") or ""
    print("   bash pwd:", out.strip()[:100])
    if not out.strip().endswith("myproj"): fails.append("relative: pwd != proj/myproj")
    if not os.path.isdir(os.path.join(proj, "myproj")): fails.append("relative: dir not created")
    # 2) get_state cwd reflects it
    r = rpc(gui_port, "get_state")
    cwd = (r.get("data") or {}).get("cwd") or r.get("cwd") or ""
    print("2. state cwd:", cwd)
    if not cwd.endswith("myproj"): fails.append("state cwd missing myproj")
    # 3) list_projects claims it (needs a persisted session: prompt once)
    am = rpc(gui_port, "get_available_models")
    print("   models:", json.dumps(am.get("data", {}))[:200])
    sm = rpc(gui_port, "set_model", modelId="mock/m")
    print("   set_model:", json.dumps(sm)[:120])
    pr = rpc(gui_port, "prompt", message="hi")
    print("   prompt resp:", json.dumps(pr)[:150])
    time.sleep(1.5)
    gm = rpc(gui_port, "get_messages")
    print("   msgs after prompt:", json.dumps(gm.get("data", {}))[:200])
    r = rpc(gui_port, "list_projects")
    print("3. list_projects raw:", json.dumps(r)[:400])
    ps = (r.get("data") or {}).get("projects", (r.get("data") or {})) if isinstance(r.get("data"), dict) else r
    paths = [p.get("path") or p.get("cwd") or "" for p in ps] if isinstance(ps, list) else []
    print("3. projects:", paths)
    if not any(p.endswith("myproj") for p in paths): fails.append("list_projects missing myproj")
    # 4) ~ expansion
    r = rpc(gui_port, "new_session", cwd="~/tilde-proj")
    print("4. new_session(~/tilde-proj):", r.get("success", r))
    rpc(gui_port, "bash", command="pwd")
    time.sleep(0.3)
    r = rpc(gui_port, "get_messages")
    out = ""
    for m in ((r.get("data") or {}).get("messages") or []):
        if m.get("role") == "bash_execution":
            for b in (m.get("blocks") or []):
                out += b.get("text") or b.get("output") or ""
    home = os.path.expanduser("~")
    print("   bash pwd:", out.strip()[:100])
    if not out.strip().endswith("tilde-proj"): fails.append("tilde: pwd wrong")
    if not os.path.isdir(os.path.join(home, "tilde-proj")): fails.append("tilde: dir not created")
    else: os.rmdir(os.path.join(home, "tilde-proj"))
    # 5) existing absolute dir passthrough
    exist = os.path.join(root, "existing")
    os.makedirs(exist)
    r = rpc(gui_port, "new_session", cwd=exist)
    print("5. new_session(existing):", r.get("success", r))
    rpc(gui_port, "bash", command="pwd")
    time.sleep(0.3)
    r = rpc(gui_port, "get_messages")
    out = ""
    for m in ((r.get("data") or {}).get("messages") or []):
        if m.get("role") == "bash_execution":
            for b in (m.get("blocks") or []):
                out += b.get("text") or b.get("output") or ""
    if not out.strip().endswith("existing"): fails.append("existing: pwd wrong")
    # 6) .. collapse
    r = rpc(gui_port, "new_session", cwd="myproj/../deep")
    print("6. new_session(myproj/../deep):", r.get("success", r))
    rpc(gui_port, "bash", command="pwd")
    time.sleep(0.3)
    r = rpc(gui_port, "get_messages")
    out = ""
    for m in ((r.get("data") or {}).get("messages") or []):
        if m.get("role") == "bash_execution":
            for b in (m.get("blocks") or []):
                out += b.get("text") or b.get("output") or ""
    if not out.strip().endswith("deep"): fails.append("dotdot: pwd wrong")

    gui.terminate(); gui.wait(timeout=5); mock_srv.shutdown(); log.close()
    shutil.rmtree(root, ignore_errors=True)
    print("\nRESULT:", "ALL PASS" if not fails else f"FAILS: {fails}")
    return 0 if not fails else 1

sys.exit(main())
