"""Trash e2e: two-level project deletion.

  1. delete_project moves the session bucket to <base_dir>/trash/ (recoverable)
  2. list_trash enumerates it (cwd decoded from session headers)
  3. restore_trash moves it back under sessions/
  4. purge_trash deletes it permanently (deleteTree)
  5. guard: the active session's project is refused

usage: python3 tools/trash_e2e.py   (needs ./zig-out/bin/ycode built)
"""
import json, os, socket, subprocess, time, tempfile, shutil, threading, http.client, sys
from http.server import BaseHTTPRequestHandler, HTTPServer

def free_port():
    s = socket.socket(); s.bind(("127.0.0.1", 0)); p = s.getsockname()[1]; s.close(); return p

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
    root = tempfile.mkdtemp(prefix="ycode-trash.")
    agent = os.path.join(root, "agent"); os.makedirs(agent)
    proj = os.path.join(root, "proj"); os.makedirs(proj)
    mock_port, gui_port = free_port(), free_port()
    GUI_PORT[0] = gui_port
    open(os.path.join(agent, "settings.json"), "w").write(json.dumps({
        "defaultProvider": "mock", "defaultModel": "m", "defaultProjectTrust": "trusted"}))
    open(os.path.join(agent, "models.json"), "w").write(json.dumps({"providers": {"mock": {
        "baseUrl": f"http://127.0.0.1:{mock_port}/v1", "api": "openai-completions", "apiKey": "x",
        "models": [{"id": "m", "name": "m", "contextWindow": 200000, "maxTokens": 8000}]}}}))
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
    t0 = time.time()
    while time.time() - t0 < 15:
        try:
            with socket.create_connection(("127.0.0.1", gui_port), 0.3): break
        except OSError:
            if gui.poll() is not None: print("gui failed"); print(open(os.path.join(root,"gui.log")).read()[-400:]); return 1
            time.sleep(0.2)
    time.sleep(0.4)
    threading.Thread(target=sse, daemon=True).start(); time.sleep(0.4)

    fails = []
    # Setup: create a project with a persisted session
    rpc(gui_port, "new_session", cwd="trashproj")
    rpc(gui_port, "set_model", modelId="mock/m")
    rpc(gui_port, "prompt", message="hi")
    time.sleep(1.2)
    r = rpc(gui_port, "list_projects")
    projs = (r.get("data") or {}).get("projects", [])
    print("1. projects before:", [p.get("cwd","").split("/")[-1] for p in projs])
    if not any(p.get("cwd","").endswith("trashproj") for p in projs): fails.append("setup: trashproj missing")
    trashproj_cwd = next((p["cwd"] for p in projs if p["cwd"].endswith("trashproj")), None)

    # 2. delete_project → trash (move the active session out first, like the UI's newChatHere)
    rpc(gui_port, "new_session")
    time.sleep(0.3)
    r = rpc(gui_port, "delete_project", name=trashproj_cwd)
    print("2. delete_project:", json.dumps(r)[:200])
    if not r.get("success"): fails.append("delete_project failed")
    # project files intact?
    if not os.path.isdir(os.path.join(proj, "trashproj")): fails.append("delete_project: project dir gone!")
    # bucket gone from sessions?
    r = rpc(gui_port, "list_projects")
    projs = (r.get("data") or {}).get("projects", [])
    if any(p.get("cwd","").endswith("trashproj") for p in projs): fails.append("delete_project: still in list_projects")
    print("   projects after delete:", [p.get("cwd","").split("/")[-1] for p in projs])

    # 3. list_trash shows it
    r = rpc(gui_port, "list_trash")
    items = (r.get("data") or {}).get("items", [])
    print("3. list_trash:", [(i.get("name","")[-30:], i.get("sessions"), (i.get("cwd") or "").split("/")[-1]) for i in items])
    if not items: fails.append("list_trash empty")
    else:
        it = items[0]
        if it.get("sessions", 0) < 1: fails.append("list_trash: sessions count 0")
        if not (it.get("cwd") or "").endswith("trashproj"): fails.append("list_trash: cwd wrong")

        # 4. restore_trash
        r = rpc(gui_port, "restore_trash", name=it["name"])
        print("4. restore_trash:", r.get("success"))
        if not r.get("success"): fails.append("restore_trash failed")
        r = rpc(gui_port, "list_projects")
        projs = (r.get("data") or {}).get("projects", [])
        if not any(p.get("cwd","").endswith("trashproj") for p in projs): fails.append("restore: not back in list_projects")
        r = rpc(gui_port, "list_trash")
        items = (r.get("data") or {}).get("items", [])
        if items: fails.append("restore: still in trash")
        print("   projects after restore:", [p.get("cwd","").split("/")[-1] for p in projs])

        # 5. delete again → purge
        r = rpc(gui_port, "delete_project", name=trashproj_cwd)
        if not r.get("success"): fails.append("re-delete failed")
        r = rpc(gui_port, "list_trash")
        items = (r.get("data") or {}).get("items", [])
        if not items: fails.append("re-delete: trash empty")
        else:
            r = rpc(gui_port, "purge_trash", name=items[0]["name"])
            print("5. purge_trash:", r.get("success"))
            if not r.get("success"): fails.append("purge_trash failed")
            r = rpc(gui_port, "list_trash")
            items = (r.get("data") or {}).get("items", [])
            if items: fails.append("purge: still in trash")
            # trash dir empty or gone
            trash_path = os.path.join(agent, "trash")
            left = os.listdir(trash_path) if os.path.isdir(trash_path) else []
            print("   trash dir left:", left)

    # 6. guards: active session refused
    rpc(gui_port, "new_session", cwd="guardproj")
    rpc(gui_port, "set_model", modelId="mock/m")
    rpc(gui_port, "prompt", message="hi")
    time.sleep(1.0)
    r = rpc(gui_port, "list_projects")
    projs = (r.get("data") or {}).get("projects", [])
    gp = next((p["cwd"] for p in projs if p["cwd"].endswith("guardproj")), None)
    # guardproj is NOT active (we're in trashproj's session? no — new_session switched to guardproj).
    # Switch to another session first... actually the active session IS guardproj now.
    # delete_project(guardproj) should be refused (active session inside).
    r = rpc(gui_port, "delete_project", name=gp)
    print("6. delete_project(active):", r.get("success"), r.get("error"))
    if r.get("success"): fails.append("guard: active session delete NOT refused")

    gui.terminate()
    try: gui.wait(timeout=5)
    except Exception: gui.kill()
    mock_srv.shutdown(); log.close()
    shutil.rmtree(root, ignore_errors=True)
    print("\nRESULT:", "ALL PASS" if not fails else f"FAILS: {fails}")
    return 0 if not fails else 1

sys.exit(main())
