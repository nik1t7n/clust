#!/usr/bin/env python3
"""Send any CLI control command through a clauded socket and print the answer.

  tools/ax/ctl.py <subtype> ['{json body}'] [--session ID] [--cwd DIR] [--timeout S] [--shape]

Default socket: this checkout's test daemon (the one tools/ax/t.sh start uses), so the owner's
daemon and sessions are never touched. Without --session the daemon answers from a short probe
`claude` process in --cwd (default: a temp folder). --shape prints key paths and JSON types
instead of values, for docs and commits (values can hold private names and paths).
Subtypes and their keys: design/control-requests.json (tools/re/gen_control.py).
"""
import argparse, hashlib, json, os, socket, sys, tempfile, uuid

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))


def test_socket():
    h = hashlib.sha1(ROOT.encode()).hexdigest()[:10]
    return f"/private/tmp/claude-native-test/d-{h}/clauded.sock"


def shape(v, p="$", out=None):
    out = {} if out is None else out
    t = {dict: "object", list: "array", str: "string", bool: "bool", type(None): "null"}.get(type(v), "number")
    out.setdefault(p, t)
    if isinstance(v, dict):
        for k, x in v.items():
            shape(x, f"{p}.{k}", out)
    elif isinstance(v, list):
        for x in v[:20]:
            shape(x, f"{p}[]", out)
    return out


def main():
    a = argparse.ArgumentParser()
    a.add_argument("subtype"); a.add_argument("body", nargs="?", default="{}")
    a.add_argument("--session"); a.add_argument("--cwd"); a.add_argument("--timeout", type=int, default=30)
    a.add_argument("--socket", default=os.environ.get("CLAUDE_NATIVE_TEST_SOCKET") or test_socket())
    a.add_argument("--shape", action="store_true")
    o = a.parse_args()
    if o.socket.endswith("/.claude-native/clauded.sock"):
        sys.exit("refusing the owner's daemon socket")
    known = json.load(open(os.path.join(ROOT, "design/control-requests.json")))
    if o.subtype not in known:
        sys.exit(f"unknown subtype {o.subtype}; see design/control-requests.json")
    req = {"id": str(uuid.uuid4()), "op": "control", "subtype": o.subtype, "body": json.loads(o.body),
           "timeout_secs": o.timeout, "cwd": o.cwd or tempfile.mkdtemp(prefix="ctl-")}
    if o.session:
        req["session_id"] = o.session
    s = socket.socket(socket.AF_UNIX); s.settimeout(o.timeout + 10)
    try:
        s.connect(o.socket)
    except OSError as e:
        sys.exit(f"no daemon at {o.socket} ({e}); run tools/ax/t.sh start once")
    s.sendall((json.dumps(req) + "\n").encode())
    buf = b""
    while True:
        chunk = s.recv(65536)
        if not chunk:
            sys.exit("daemon closed the connection")
        buf += chunk
        while b"\n" in buf:
            line, buf = buf.split(b"\n", 1)
            try:
                m = json.loads(line)
            except ValueError:
                continue
            if m.get("id") != req["id"]:
                continue  # events and other answers
            if not m.get("ok"):
                sys.exit(f"error: {m.get('error')}")
            d = m.get("data")
            print(json.dumps(shape(d) if o.shape else d, indent=1, ensure_ascii=False))
            return


if __name__ == "__main__":
    main()
