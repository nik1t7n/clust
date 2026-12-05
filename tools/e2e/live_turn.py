#!/usr/bin/env python3
"""Live round-trip: send a real message through clauded -> claude, stream events, assert a reply.
Usage: live_turn.py [cwd] [model] [text]"""
import json, os, socket, sys, time, uuid
SOCK = os.path.expanduser("~/.claude-native/clauded.sock")
cwd = sys.argv[1] if len(sys.argv) > 1 else os.getcwd()
model = sys.argv[2] if len(sys.argv) > 2 else "haiku"
text = sys.argv[3] if len(sys.argv) > 3 else "Reply with exactly one word: pong"
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM); s.settimeout(120); s.connect(SOCK)
tab = "test-" + uuid.uuid4().hex[:8]
req = {"op": "send_message", "id": "r1", "client_tab_id": tab, "cwd": cwd, "text": text, "model": model, "permission_mode": "default"}
t0 = time.perf_counter(); s.sendall((json.dumps(req) + "\n").encode())
buf = b""; kinds = {}; sid = None; first_delta = None; deltas = ""; done = None
while done is None:
    chunk = s.recv(65536)
    if not chunk: break
    buf += chunk
    while b"\n" in buf:
        line, buf = buf.split(b"\n", 1)
        if not line.strip(): continue
        m = json.loads(line)
        if m.get("kind") == "response":
            print("response:", json.dumps(m)[:300]); 
            if not m.get("ok"): sys.exit(1)
            continue
        ev = m.get("event", {}); t = ev.get("type"); kinds[t] = kinds.get(t, 0) + 1
        if t == "session_bound" and ev.get("client_tab_id") == tab: sid = ev["session_id"]
        if sid and ev.get("session_id") not in (None, sid): continue
        if t == "stream_delta":
            if first_delta is None: first_delta = time.perf_counter() - t0
            if ev.get("delta_kind") == "text": deltas += ev.get("text", "")
        if t in ("session_error",): print("ERROR", ev); done = False
        if t == "turn_complete": done = not ev.get("is_error"); print("turn_complete", json.dumps(ev)[:300])
print("session", sid, "events", kinds)
print(f"first_token_s={first_delta and round(first_delta,2)} total_s={round(time.perf_counter()-t0,2)} text={deltas.strip()[:80]!r}")
sys.exit(0 if done else 2)
