#!/usr/bin/env python3
"""Deterministic mock CLI subprocesses for buffer-chat headless tests.

Usage: mock_cli_servers.py <agy|claude|codex>
"""

import json
import signal
import sys


def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()


def read_msg():
    line = sys.stdin.readline()
    if not line:
        return None
    return json.loads(line)


def run_agy():
    cancel_mode = {"kind": "cancelled"}

    def on_sigint(_sig, _frame):
        if cancel_mode["kind"] == "interrupted":
            send({"event": "result", "result": {"status": "ERROR", "error": "interrupted", "conversation_id": "agy-conv-1"}})
            sys.stderr.write("error: interrupted\n")
            sys.stderr.flush()
            sys.exit(1)
        send({"event": "result", "result": {"status": "CANCELLED", "conversation_id": "agy-conv-1"}})
        sys.exit(0)

    signal.signal(signal.SIGINT, on_sigint)

    while True:
        msg = read_msg()
        if msg is None:
            break
        if msg.get("event") != "user":
            sys.stderr.write('error: stream input message is missing the "event" field\n')
            sys.stderr.flush()
            sys.exit(1)
        content = (msg.get("message") or {}).get("content")
        if not isinstance(content, str):
            sys.stderr.write("error: expected string message.content\n")
            sys.stderr.flush()
            sys.exit(1)
        text = content

        if text == "TRIGGER_CANCEL":
            cancel_mode["kind"] = "cancelled"
            send({"event": "init", "init": {"conversation_id": "agy-conv-1", "model": "gemini-4-neon"}})
            send({"event": "step_update", "step_update": {"step_index": 1, "state": "ACTIVE", "step_type": "planner_response", "text_delta": "Working..."}})
            while True:
                signal.pause()

        if text == "TRIGGER_CANCEL_INTERRUPTED":
            cancel_mode["kind"] = "interrupted"
            send({"event": "init", "init": {"conversation_id": "agy-conv-1", "model": "gemini-4-neon"}})
            send({"event": "step_update", "step_update": {"step_index": 1, "state": "ACTIVE", "step_type": "planner_response", "text_delta": "Working interrupted..."}})
            while True:
                signal.pause()

        if text == "TRIGGER_FINAL_ONLY":
            send({
                "event": "result",
                "result": {
                    "status": "SUCCESS",
                    "conversation_id": "agy-conv-1",
                    "response": "Final-only reply",
                    "usage": {"input_tokens": 100, "output_tokens": 25, "total_tokens": 125},
                },
            })
            continue

        send({"event": "init", "init": {"conversation_id": "agy-conv-1", "model": "gemini-4-neon"}})
        send({"event": "step_update", "step_update": {"conversation_id": "agy-conv-1", "step_index": 0, "state": "DONE", "step_type": "user_input"}})
        send({
            "event": "step_update",
            "step_update": {
                "conversation_id": "agy-conv-1",
                "step_index": 1,
                "state": "ACTIVE",
                "step_type": "run_command",
                "tool_info": {"name": "read_file", "parameters": {"path": "README.md"}},
            },
        })
        send({
            "event": "step_update",
            "step_update": {
                "conversation_id": "agy-conv-1",
                "step_index": 1,
                "state": "DONE",
                "step_type": "run_command",
                "tool_info": {"name": "read_file", "parameters": {"path": "README.md"}, "output": "# buffer-chat"},
            },
        })
        send({
            "event": "step_update",
            "step_update": {
                "conversation_id": "agy-conv-1",
                "step_index": 3,
                "state": "DONE",
                "step_type": "write_file",
                "tool_info": {
                    "name": "write_file",
                    "parameters": {"Path": "lua/example.lua", "Content": "local x = 1\nreturn x"},
                },
            },
        })
        send({"event": "step_update", "step_update": {"step_index": 2, "state": "ACTIVE", "step_type": "planner_response", "thinking_delta": "Thinking line 1\nThinking line 2"}})
        send({"event": "step_update", "step_update": {"step_index": 2, "state": "ACTIVE", "step_type": "planner_response", "text_delta": "Here is code:\n```lua\nlocal a = 1\n"}})
        send({"event": "step_update", "step_update": {"step_index": 2, "state": "DONE", "step_type": "planner_response", "text_delta": "print(a)\n```\nDone!"}})
        send({
            "event": "result",
            "result": {
                "status": "SUCCESS",
                "conversation_id": "agy-conv-1",
                "response": "Should not duplicate streamed text",
                "usage": {"input_tokens": 200, "output_tokens": 50, "total_tokens": 250},
            },
        })


def run_claude():
    session_id = "claude-sess-1"
    model = "sonnet"
    perm_mode = "manual"
    active_cancel = False

    while True:
        msg = read_msg()
        if msg is None:
            break

        mtype = msg.get("type")
        if mtype == "control_request":
            req_id = msg.get("request_id")
            req = msg.get("request") or {}
            subtype = req.get("subtype")
            if subtype == "initialize":
                send({
                    "type": "control_response",
                    "response": {
                        "subtype": "success",
                        "request_id": req_id,
                        "response": {
                            "models": [
                                {"value": "sonnet", "displayName": "Claude Sonnet"},
                                {"value": "opus", "displayName": "Claude Opus"},
                            ],
                            "commands": [
                                {"name": "compact", "description": "Compact conversation history", "argumentHint": "[instructions]"},
                                {"name": "review", "description": "Review pending changes"},
                            ],
                        },
                    },
                })
            elif subtype == "set_permission_mode":
                perm_mode = req.get("mode", perm_mode)
                send({
                    "type": "control_response",
                    "response": {"subtype": "success", "request_id": req_id, "response": {"mode": perm_mode}},
                })
            elif subtype == "set_model":
                model = req.get("model", model)
                send({
                    "type": "control_response",
                    "response": {"subtype": "success", "request_id": req_id, "response": {"model": model}},
                })
            elif subtype == "set_effort":
                send({
                    "type": "control_response",
                    "response": {"subtype": "success", "request_id": req_id, "response": {"effort": req.get("effort")}},
                })
            elif subtype == "interrupt":
                if active_cancel:
                    active_cancel = False
                    send({"type": "result", "subtype": "success", "session_id": session_id, "stop_reason": "cancelled", "result": ""})
                send({
                    "type": "control_response",
                    "response": {"subtype": "success", "request_id": req_id, "response": {}},
                })
            continue

        if mtype == "control_response":
            resp = msg.get("response") or {}
            inner = resp.get("response") or {}
            behavior = inner.get("behavior", "deny")
            updated = inner.get("updatedInput")
            send({
                "type": "assistant",
                "session_id": session_id,
                "message": {
                    "role": "assistant",
                    "content": [{"type": "text", "text": f"Permission:{behavior}:{str(bool(updated)).lower()}"}],
                },
            })
            send({"type": "result", "subtype": "success", "session_id": session_id, "stop_reason": "end_turn"})
            continue

        if mtype == "user":
            content = (msg.get("message") or {}).get("content") or []
            text = "".join(item.get("text", "") for item in content if isinstance(item, dict))

            send({
                "type": "system",
                "subtype": "init",
                "session_id": session_id,
                "model": model,
                "permissionMode": perm_mode,
                "slash_commands": ["compact", "extra-cmd"],
                "skills": ["my-skill"],
            })

            if text == "TRIGGER_PERM":
                send({
                    "type": "control_request",
                    "request_id": "perm-1",
                    "request": {
                        "subtype": "can_use_tool",
                        "tool_name": "Bash",
                        "tool_use_id": "tu-perm",
                        "input": {"command": "pytest -q"},
                        "permission_suggestions": [{"type": "addRules", "rules": []}],
                    },
                })
                continue

            if text == "TRIGGER_CANCEL":
                active_cancel = True
                send({
                    "type": "stream_event",
                    "event": {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "Working on it..."}},
                })
                continue

            # Stream event with thinking, tool_use partial JSON, TodoWrite plan, and text delta
            send({"type": "stream_event", "event": {"type": "message_start"}})
            send({
                "type": "stream_event",
                "event": {"type": "content_block_delta", "index": 0, "delta": {"type": "thinking_delta", "thinking": "Line 1\nLine 2"}},
            })
            send({
                "type": "stream_event",
                "event": {"type": "content_block_start", "index": 1, "content_block": {"type": "tool_use", "id": "tu-1", "name": "Read"}},
            })
            send({
                "type": "stream_event",
                "event": {"type": "content_block_delta", "index": 1, "delta": {"type": "input_json_delta", "partial_json": '{"file_path":"README.md"}'}},
            })
            send({"type": "stream_event", "event": {"type": "content_block_stop", "index": 1}})
            send({
                "type": "user",
                "session_id": session_id,
                "message": {
                    "role": "user",
                    "content": [{"type": "tool_result", "tool_use_id": "tu-1", "content": "# buffer-chat\nhello"}],
                },
            })
            send({
                "type": "assistant",
                "session_id": session_id,
                "message": {
                    "role": "assistant",
                    "content": [
                        {
                            "type": "tool_use",
                            "id": "tu-todo",
                            "name": "TodoWrite",
                            "input": {
                                "todos": [
                                    {"content": "Inspect files", "status": "completed"},
                                    {"content": "Answer user", "status": "in_progress"},
                                ]
                            },
                        },
                    ],
                },
            })
            send({"type": "stream_event", "event": {"type": "message_start"}})
            send({
                "type": "stream_event",
                "event": {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "Claude reply done!"}},
            })
            send({
                "type": "assistant",
                "session_id": session_id,
                "message": {"role": "assistant", "content": [{"type": "text", "text": "Should not duplicate"}]},
            })
            send({
                "type": "result",
                "subtype": "success",
                "session_id": session_id,
                "stop_reason": "end_turn",
                "result": "Should not duplicate",
                "total_cost_usd": 0.01,
                "usage": {"input_tokens": 1000, "output_tokens": 200, "cache_read_input_tokens": 0, "cache_creation_input_tokens": 0},
            })


def run_codex():
    thread_id = "codex-thread-1"
    active_turn_id = None
    pending_perm = None
    turn_seq = 0
    skills_version = 1

    while True:
        msg = read_msg()
        if msg is None:
            break

        method = msg.get("method")
        msg_id = msg.get("id")
        params = msg.get("params") or {}

        # Response to approval request
        if method is None and msg_id is not None and pending_perm and msg_id == pending_perm["req_id"]:
            decision = (msg.get("result") or {}).get("decision", "decline")
            send({
                "method": "item/agentMessage/delta",
                "params": {
                    "threadId": thread_id,
                    "turnId": pending_perm["turn_id"],
                    "itemId": "msg-perm",
                    "delta": f"Approved via {decision}.",
                },
            })
            send({
                "method": "turn/completed",
                "params": {
                    "threadId": thread_id,
                    "turn": {"id": pending_perm["turn_id"], "status": "completed", "items": []},
                },
            })
            pending_perm = None
            active_turn_id = None
            continue

        if method == "initialize":
            send({
                "id": msg_id,
                "result": {
                    "userAgent": "mock-codex",
                    "platformFamily": "unix",
                },
            })
        elif method == "initialized":
            continue
        elif method == "model/list":
            send({
                "id": msg_id,
                "result": {
                    "data": [
                        {
                            "id": "gpt-5-codex",
                            "model": "gpt-5-codex",
                            "displayName": "GPT-5 Codex",
                            "description": "Default Codex model",
                            "hidden": False,
                            "isDefault": True,
                            "defaultReasoningEffort": "medium",
                            "supportedReasoningEfforts": [
                                {"reasoningEffort": "low", "description": "Fast"},
                                {"reasoningEffort": "medium", "description": "Balanced"},
                                {"reasoningEffort": "high", "description": "Deep"},
                            ],
                        }
                    ]
                },
            })
        elif method == "skills/list":
            skill_list = [
                {
                    "name": "repo-check",
                    "description": "Legacy desc",
                    "shortDescription": "Run repo checks",
                    "enabled": True,
                    "path": "/tmp/skills/repo-check/SKILL.md",
                    "scope": "repo",
                    "interface": {
                        "displayName": "Repo Check",
                        "shortDescription": "Verify repository tests and lint",
                    },
                },
                {
                    "name": "disabled-skill",
                    "description": "Should be ignored",
                    "enabled": False,
                    "path": "/tmp/skills/disabled/SKILL.md",
                    "scope": "user",
                },
            ]
            if params.get("forceReload") or skills_version > 1:
                skill_list.append({
                    "name": "reloaded-skill",
                    "description": "Reloaded after skills/changed",
                    "enabled": True,
                    "path": "/tmp/skills/reloaded/SKILL.md",
                    "scope": "user",
                })
            send({
                "id": msg_id,
                "result": {
                    "data": [
                        {
                            "cwd": (params.get("cwds") or [""])[0],
                            "errors": [],
                            "skills": skill_list,
                        }
                    ]
                },
            })
        elif method == "thread/list":
            send({
                "id": msg_id,
                "result": {
                    "data": [
                        {
                            "id": "codex-saved-1",
                            "name": "Saved Codex Thread",
                            "preview": "Old prompt",
                            "cwd": params.get("cwd", ""),
                            "createdAt": 1700000000,
                        }
                    ]
                },
            })
        elif method == "thread/start":
            send({
                "id": msg_id,
                "result": {
                    "thread": {"id": thread_id, "name": "New Codex Thread", "turns": []},
                    "model": "gpt-5-codex",
                    "modelProvider": "openai",
                    "reasoningEffort": "medium",
                    "approvalPolicy": "on-request",
                    "approvalsReviewer": "user",
                    "sandbox": {"type": "workspaceWrite"},
                    "cwd": params.get("cwd", ""),
                },
            })
        elif method == "thread/resume":
            tid = params.get("threadId", "codex-saved-1")
            thread_id = tid
            send({
                "id": msg_id,
                "result": {
                    "thread": {
                        "id": tid,
                        "name": "Saved Codex Thread",
                        "turns": [
                            {
                                "id": "t0",
                                "status": "completed",
                                "items": [
                                    {"type": "userMessage", "id": "u0", "content": [{"type": "text", "text": "Old question"}]},
                                    {"type": "agentMessage", "id": "a0", "text": "Old answer"},
                                ],
                            }
                        ],
                    },
                    "model": "gpt-5-codex",
                    "modelProvider": "openai",
                    "reasoningEffort": "high",
                    "approvalPolicy": "on-request",
                    "approvalsReviewer": "user",
                    "sandbox": {"type": "workspaceWrite"},
                    "cwd": params.get("cwd", ""),
                },
            })
        elif method == "turn/start":
            turn_seq += 1
            active_turn_id = f"turn-{turn_seq}"
            send({
                "id": msg_id,
                "result": {"turn": {"id": active_turn_id, "status": "inProgress", "items": []}},
            })
            inputs = params.get("input") or []
            text = "".join(i.get("text", "") for i in inputs if isinstance(i, dict) and i.get("type") == "text")
            skill_refs = [f"{i.get('name')}:{i.get('path')}" for i in inputs if isinstance(i, dict) and i.get("type") == "skill"]

            if text == "TRIGGER_SKILLS_CHANGED":
                skills_version += 1
                send({"method": "skills/changed", "params": {}})
                send({
                    "method": "item/agentMessage/delta",
                    "params": {"threadId": thread_id, "turnId": active_turn_id, "itemId": "msg-sc", "delta": "Skills refreshed."},
                })
                send({
                    "method": "turn/completed",
                    "params": {"threadId": thread_id, "turn": {"id": active_turn_id, "status": "completed", "items": []}},
                })
                active_turn_id = None
                continue

            if skill_refs:
                send({
                    "method": "item/agentMessage/delta",
                    "params": {"threadId": thread_id, "turnId": active_turn_id, "itemId": "msg-sk", "delta": "Skills=" + ",".join(skill_refs)},
                })
                send({
                    "method": "turn/completed",
                    "params": {"threadId": thread_id, "turn": {"id": active_turn_id, "status": "completed", "items": []}},
                })
                active_turn_id = None
                continue

            if text == "TRIGGER_PERM":
                pending_perm = {"req_id": 500 + turn_seq, "turn_id": active_turn_id}
                send({
                    "id": pending_perm["req_id"],
                    "method": "item/commandExecution/requestApproval",
                    "params": {
                        "threadId": thread_id,
                        "turnId": active_turn_id,
                        "itemId": "cmd-perm",
                        "command": "pytest -q",
                        "cwd": "/tmp",
                        "startedAtMs": 1,
                    },
                })
                continue

            if text == "TRIGGER_CANCEL":
                send({
                    "method": "item/agentMessage/delta",
                    "params": {"threadId": thread_id, "turnId": active_turn_id, "itemId": "msg-c", "delta": "Working on it..."},
                })
                continue

            if text == "TRIGGER_QUOTA":
                send({
                    "method": "item/agentMessage/delta",
                    "params": {"threadId": thread_id, "turnId": active_turn_id, "itemId": "msg-q", "delta": "You hit your usage limit.\n"},
                })
                send({
                    "method": "turn/completed",
                    "params": {
                        "threadId": thread_id,
                        "turn": {
                            "id": active_turn_id,
                            "status": "failed",
                            "items": [],
                            "error": {"message": "You hit your usage limit."},
                        },
                    },
                })
                active_turn_id = None
                continue

            send({
                "method": "turn/plan/updated",
                "params": {
                    "threadId": thread_id,
                    "turnId": active_turn_id,
                    "plan": [
                        {"step": "Inspect files", "status": "completed"},
                        {"step": "Answer user", "status": "inProgress"},
                    ],
                },
            })
            send({
                "method": "item/reasoning/summaryTextDelta",
                "params": {"threadId": thread_id, "turnId": active_turn_id, "itemId": "r1", "summaryIndex": 0, "delta": "Codex thought 1\nCodex thought 2"},
            })
            send({
                "method": "item/started",
                "params": {
                    "threadId": thread_id,
                    "turnId": active_turn_id,
                    "startedAtMs": 1,
                    "item": {"type": "commandExecution", "id": "cmd-1", "command": "ls -la", "cwd": "/tmp", "status": "inProgress"},
                },
            })
            send({
                "method": "item/commandExecution/outputDelta",
                "params": {"threadId": thread_id, "turnId": active_turn_id, "itemId": "cmd-1", "delta": "file1\n"},
            })
            send({
                "method": "item/commandExecution/outputDelta",
                "params": {"threadId": thread_id, "turnId": active_turn_id, "itemId": "cmd-1", "delta": "file2\n"},
            })
            send({
                "method": "item/completed",
                "params": {
                    "threadId": thread_id,
                    "turnId": active_turn_id,
                    "completedAtMs": 2,
                    "item": {"type": "commandExecution", "id": "cmd-1", "command": "ls -la", "cwd": "/tmp", "status": "completed"},
                },
            })
            send({
                "method": "item/completed",
                "params": {
                    "threadId": thread_id,
                    "turnId": active_turn_id,
                    "completedAtMs": 3,
                    "item": {
                        "type": "fileChange",
                        "id": "fc-1",
                        "status": "completed",
                        "changes": [{"path": "a.lua", "kind": {"type": "update"}, "diff": "@@ -1 +1 @@\n-return 1\n+return 2"}],
                    },
                },
            })
            send({
                "method": "item/agentMessage/delta",
                "params": {"threadId": thread_id, "turnId": active_turn_id, "itemId": "msg-1", "delta": "Codex reply!\n```lua\nlocal x = 1\n"},
            })
            send({
                "method": "item/agentMessage/delta",
                "params": {"threadId": thread_id, "turnId": active_turn_id, "itemId": "msg-1", "delta": "print(x)\n```\nDone!"},
            })
            send({
                "method": "thread/tokenUsage/updated",
                "params": {
                    "threadId": thread_id,
                    "turnId": active_turn_id,
                    "tokenUsage": {
                        "total": {"inputTokens": 800, "cachedInputTokens": 0, "outputTokens": 400, "reasoningOutputTokens": 0, "totalTokens": 1200},
                        "last": {"inputTokens": 800, "cachedInputTokens": 0, "outputTokens": 400, "reasoningOutputTokens": 0, "totalTokens": 1200},
                        "modelContextWindow": 100000,
                    },
                },
            })
            send({
                "method": "turn/completed",
                "params": {"threadId": thread_id, "turn": {"id": active_turn_id, "status": "completed", "items": []}},
            })
            active_turn_id = None

        elif method == "turn/interrupt":
            send({"id": msg_id, "result": {}})
            if active_turn_id is not None:
                send({
                    "method": "turn/completed",
                    "params": {"threadId": thread_id, "turn": {"id": active_turn_id, "status": "interrupted", "items": []}},
                })
                active_turn_id = None
        else:
            if msg_id is not None:
                send({"id": msg_id, "error": {"code": -32601, "message": f"Unknown method: {method}"}})


if __name__ == "__main__":
    mode = sys.argv[1] if len(sys.argv) > 1 else ""
    if mode == "agy":
        run_agy()
    elif mode == "claude":
        run_claude()
    elif mode == "codex":
        run_codex()
    else:
        sys.stderr.write(f"Unknown mode: {mode}\n")
        sys.exit(2)
