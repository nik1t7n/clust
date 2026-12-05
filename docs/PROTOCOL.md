# Claude Code Local Wire Protocol (Verified via leanrea + Live Execution)

Source: `/Applications/Claude.app/Contents/Resources/app.asar` (`@ant/desktop 18.21953.0`, `.vite/build/index.chunk-CJ57LhJ1.js`, `index.chunk-DumWwv93.js`, `index.chunk-WRDpEGFB.js`) and live execution against `claude 2.1.308`.

## 1. Spawn Arguments

Official `claude` binary is spawned per active turn/session (never replacing or bypassing its built-in OAuth/subscription auth):

```
claude \
  --output-format stream-json \
  --verbose \
  --input-format stream-json \
  --include-partial-messages \
  --permission-prompt-tool=stdio \
  [--resume <session_id>] \
  [--model <model>] \
  [--effort <low|medium|high|xhigh|max>] \
  [--permission-mode <default|acceptEdits|plan|auto|dontAsk|bypassPermissions>] \
  [--thinking=adaptive|--thinking=disabled] \
  [--fork-session]
```

## 2. Host -> CLI NDJSON Messages (stdin)

### Initialize handshake
```json
{"type":"control_request","request_id":"init-1","request":{"subtype":"initialize"}}
```
Returns `control_response` containing `commands` (all skills & slash commands), `models` (with `supportedEffortLevels`, `supportsAdaptiveThinking`, `supportsFastMode`), `account`, `claude_code_version`, `current_permission_mode`, `session_state`.

### User prompt (text + optional base64 images)
```json
{
  "type": "user",
  "session_id": "",
  "message": {
    "role": "user",
    "content": [
      {"type": "text", "text": "Hello"},
      {"type": "image", "source": {"type": "base64", "media_type": "image/png", "data": "..."}}
    ]
  },
  "parent_tool_use_id": null
}
```

### Runtime control requests
- Interrupt active turn: `{"type":"control_request","request_id":"...","request":{"subtype":"interrupt"}}`
- Switch model: `{"type":"control_request","request_id":"...","request":{"subtype":"set_model","model":"sonnet"}}`
- Switch permission mode: `{"type":"control_request","request_id":"...","request":{"subtype":"set_permission_mode","mode":"acceptEdits"}}`

### Permission response (`can_use_tool`)
Allow:
```json
{
  "type": "control_response",
  "response": {
    "subtype": "success",
    "request_id": "<req_id>",
    "response": {
      "behavior": "allow",
      "updatedInput": {},
      "toolUseID": "<tool_use_id>"
    }
  }
}
```
Allow with rule update (Always allow): include `"updatedPermissions": <permission_suggestions>`.

Deny:
```json
{
  "type": "control_response",
  "response": {
    "subtype": "success",
    "request_id": "<req_id>",
    "response": {
      "behavior": "deny",
      "message": "Denied by user",
      "toolUseID": "<tool_use_id>"
    }
  }
}
```

## 3. CLI -> Host NDJSON Messages (stdout)

- `type: "system"` (`subtype: "init"`, `task_started`, `task_progress`, `task_notification`, `compact_boundary`, `ui_toast`, etc.)
- `type: "stream_event"` (Anthropic SSE events: `content_block_start`, `content_block_delta` with `text_delta`/`thinking_delta`/`input_json_delta`, `content_block_stop`, `message_start`, `message_delta`, `message_stop`)
- `type: "assistant"` (complete assistant turn / content blocks; `parent_tool_use_id` non-null for subagents)
- `type: "user"` (tool results and echoed user prompts)
- `type: "result"` (turn complete: `subtype`, `total_cost_usd`, `duration_ms`, `usage`, `session_id`, `is_error`)
- `type: "control_request"` (`request.subtype == "can_use_tool"` for interactive permission approval)
- `type: "control_response"` (replies to host control requests)

## 4. On-Disk History Format

Sessions live in `~/.claude/projects/<encoded-cwd>/<session-uuid>.jsonl`.
Each JSON line contains a `type`:
- `custom-title`: `{ "customTitle": "..." }`
- `summary`: `{ "summary": "..." }`
- `last-prompt`: `{ "lastPrompt": "..." }`
- `user`: `{ "uuid", "parentUuid", "timestamp", "sessionId", "cwd", "gitBranch", "isSidechain", "message": { "role": "user", "content": string | array } }`
- `assistant`: `{ "uuid", "parentUuid", "timestamp", "sessionId", "cwd", "gitBranch", "isSidechain", "message": { "id", "model", "role": "assistant", "content": array, "usage": ... } }`
