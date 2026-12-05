#!/usr/bin/env python3
"""End-to-end verification suite for clauded + ClaudeNative.app."""
import json
import os
import re
import socket
import subprocess
import sys
import time

SOCK = os.path.expanduser("~/.claude-native/clauded.sock")


def rpc(payload: dict, timeout: float = 15.0) -> dict:
    req_id = f"test-{time.time_ns()}"
    payload = dict(payload)
    payload["id"] = req_id
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(timeout)
    s.connect(SOCK)
    s.sendall((json.dumps(payload) + "\n").encode())
    buf = b""
    while True:
        chunk = s.recv(65536)
        if not chunk:
            break
        buf += chunk
        while b"\n" in buf:
            line, buf = buf.split(b"\n", 1)
            if not line.strip():
                continue
            msg = json.loads(line.decode())
            if msg.get("kind") == "response" and msg.get("id") == req_id:
                s.close()
                return msg
    s.close()
    raise RuntimeError(f"No response for {payload.get('op')}")


def main():
    results = {}

    # 1. get_info
    t0 = time.perf_counter()
    info = rpc({"op": "get_info"})
    assert info["ok"], f"get_info failed: {info}"
    d = info["data"]
    results["get_info_ms"] = round((time.perf_counter() - t0) * 1000, 1)
    results["claude_version"] = d.get("claude_version")
    results["models_count"] = len(d.get("models", []))
    results["commands_count"] = len(d.get("commands", []))
    results["active_workers"] = d.get("active_workers")

    # 2. list_sessions (cold + warm)
    t0 = time.perf_counter()
    ls1 = rpc({"op": "list_sessions", "limit": 300, "include_archived": False})
    assert ls1["ok"], f"list_sessions failed: {ls1}"
    results["list_sessions_first_ms"] = round((time.perf_counter() - t0) * 1000, 1)

    t0 = time.perf_counter()
    ls2 = rpc({"op": "list_sessions", "limit": 300, "include_archived": False})
    assert ls2["ok"]
    results["list_sessions_cached_ms"] = round((time.perf_counter() - t0) * 1000, 1)

    sessions = ls2["data"]["sessions"]
    projects = ls2["data"]["projects"]
    bad_titles = [s["title"] for s in sessions if re.match(r"^Session [0-9a-f]{8}$", s["title"])]
    results["sessions_count"] = len(sessions)
    results["projects_count"] = len(projects)
    results["bad_hex_titles_count"] = len(bad_titles)
    results["top_8_titles"] = [s["title"] for s in sessions[:8]]
    assert len(bad_titles) == 0, f"Found fallback hex titles: {bad_titles[:5]}"

    # 3. get_transcript on top 3 sessions
    transcript_ms = []
    for s in sessions[:3]:
        t0 = time.perf_counter()
        tr = rpc({
            "op": "get_transcript",
            "project_id": s["project_id"],
            "session_id": s["session_id"],
            "tail_limit": 200,
        })
        assert tr["ok"], f"get_transcript failed for {s['session_id']}: {tr}"
        transcript_ms.append(round((time.perf_counter() - t0) * 1000, 1))
    results["get_transcript_top3_ms"] = transcript_ms

    # 4. git_status, git_diff, get_environment, list_files, read_file, run_shell on claude-native repo
    repo = os.path.expanduser("~/Projects/claude-native")
    gs = rpc({"op": "git_status", "cwd": repo})
    assert gs["ok"], f"git_status failed: {gs}"
    results["git_branch"] = gs["data"].get("branch")

    gd = rpc({"op": "git_diff", "cwd": repo})
    assert gd["ok"], f"git_diff failed: {gd}"
    results["git_diff_files"] = len(gd["data"].get("files", []))

    env = rpc({"op": "get_environment", "cwd": repo, "project_id": repo.replace("/", "-")})
    assert env["ok"], f"get_environment failed: {env}"
    results["connectors"] = env["data"].get("connectors", [])

    lf = rpc({"op": "list_files", "cwd": repo, "query": "MainWindow"})
    assert lf["ok"] and any("MainWindowView.swift" in f for f in lf["data"]["files"]), f"list_files failed: {lf}"

    rf = rpc({"op": "read_file", "cwd": repo, "path": "README.md"})
    assert rf["ok"], f"read_file failed: {rf}"

    sh = rpc({"op": "run_shell", "cwd": repo, "command": "echo e2e-ok"})
    assert sh["ok"] and "e2e-ok" in sh["data"].get("stdout", ""), f"run_shell failed: {sh}"

    # 5. Stress test: 20 rapid concurrent/sequential requests
    t0 = time.perf_counter()
    for _ in range(20):
        r = rpc({"op": "get_info"})
        assert r["ok"]
    results["20x_rpc_ms"] = round((time.perf_counter() - t0) * 1000, 1)

    print(json.dumps(results, indent=2, ensure_ascii=False))
    print("\nALL E2E DAEMON CHECKS PASSED")


if __name__ == "__main__":
    main()
