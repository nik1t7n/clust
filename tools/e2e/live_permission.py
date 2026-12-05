#!/usr/bin/env python3
"""Resume an existing session and exercise the can_use_tool permission round-trip (allow).
Usage: live_permission.py <session_id> <cwd>"""
import json, os, socket, sys, time
SOCK = os.path.expanduser("~/.claude-native/clauded.sock")
sid, cwd = sys.argv[1], sys.argv[2]
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM); s.settimeout(180); s.connect(SOCK)
def send(o): s.sendall((json.dumps(o) + "\n").encode())
send({"op": "send_message", "id": "r1", "session_id": sid, "cwd": cwd, "model": "haiku", "permission_mode": "default",
      "text": sys.argv[3] if len(sys.argv) > 3 else "Use the Bash tool to run exactly: echo native-ok  . Then reply with its output only."})
t0 = time.perf_counter(); buf = b""; perm = 0; res = None
while res is None:
    chunk = s.recv(65536)
    if not chunk: break
    buf += chunk
    while b"\n" in buf:
        line, buf = buf.split(b"\n", 1)
        if not line.strip(): continue
        m = json.loads(line)
        if m.get("kind") == "response":
            if not m.get("ok"): print("FAIL", m); sys.exit(1)
            continue
        ev = m.get("event", {}); t = ev.get("type")
        if ev.get("session_id") not in (None, sid): continue
        if t == "permission_request":
            r = ev["request"]; perm += 1
            print("permission_request:", json.dumps(r)[:260])
            send({"op": "respond_permission", "id": f"p{perm}", "session_id": sid, "request_id": r["request_id"],
                  "tool_use_id": r.get("tool_use_id", ""), "behavior": "allow", "updated_input": r.get("input")})
        if t == "session_error": print("ERROR", ev); res = False
        if t == "turn_complete": res = not ev.get("is_error"); print("turn_complete", json.dumps(ev)[:240])
print(f"permissions={perm} total_s={round(time.perf_counter()-t0,2)}")
sys.exit(0 if res and perm >= 1 else 2)
