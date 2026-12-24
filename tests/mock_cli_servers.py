#!/usr/bin/env python3
"""Deterministic mock CLI subprocesses for buffer-chat headless tests.

Usage: mock_cli_servers.py <agy|claude|codex>
"""

import json
import os
import signal
import sys
import time


def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()


def read_msg():
    line = sys.stdin.readline()
    if not line:
        return None
    return json.loads(line)


def run_agy():
    spawn_log = os.environ.get("MOCK_AGY_SPAWN_LOG")
    if spawn_log:
        with open(spawn_log, "a", encoding="utf-8") as f:
            f.write(f"spawn:{os.getpid()}\n")
    session_id = "agy-conv-1"
    current_mode = "default"
    current_model = "gemini-4-neon-high"
    current_effort = "high"
    pending_cancel = {"id": None}
    held = {"id": None}
    refusals = {"count": 0}
    client_caps = {}

    def config_options():
        return [
            {
                "id": "model",
                "name": "Model",
                "category": "model",
                "type": "select",
                "currentValue": current_model,
                "options": [
                    {"value": "gemini-4-neon-high", "name": "Gemini Neon (High)"},
                    {"value": "gemini-helium-medium", "name": "Gemini Helium (Medium)"},
                ],
            },
            {
                "id": "thought_level",
                "name": "Thinking Level",
                "category": "thought_level",
                "type": "select",
                "currentValue": current_effort,
                "options": [
                    {"value": "low", "name": "Low"},
                    {"value": "medium", "name": "Medium"},
                    {"value": "high", "name": "High"},
                    {"value": "xhigh", "name": "Extra"},
                ],
            },
            {
                "id": "mode",
                "name": "Mode",
                "category": "mode",
                "type": "select",
                "currentValue": current_mode,
                "options": [
                    {"value": "default", "name": "Default"},
                    {"value": "accept-edits", "name": "Accept edits"},
                    {"value": "auto", "name": "Auto"},
                    {"value": "plan", "name": "Plan"},
                ],
            },
        ]

    def session_state(sid):
        return {
            "sessionId": sid,
            "models": {
                "currentModelId": current_model,
                "availableModels": [
                    {"modelId": "gemini-4-neon-high", "name": "Gemini Neon (High)"},
                    {"modelId": "gemini-helium-medium", "name": "Gemini Helium (Medium)"},
                ],
            },
            "modes": {
                "currentModeId": current_mode,
                "availableModes": [
                    {"id": "default", "name": "Default"},
                    {"id": "accept-edits", "name": "Accept edits"},
                    {"id": "auto", "name": "Auto"},
                    {"id": "plan", "name": "Plan"},
                ],
            },
            "configOptions": config_options(),
        }

    def send_update(sid, update):
        send({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": sid,
                "update": update,
            },
        })

    while True:
        msg = read_msg()
        if msg is None:
            break
        if msg.get("jsonrpc") != "2.0":
            sys.stderr.write("error: missing jsonrpc 2.0\n")
            sys.stderr.flush()
            sys.exit(1)

        method = msg.get("method")
        mid = msg.get("id")
        params = msg.get("params") or {}

        if method == "initialize":
            client_caps = params.get("clientCapabilities") or {}
            send({
                "jsonrpc": "2.0",
                "id": mid,
                "result": {
                    "protocolVersion": 1,
                    "agentCapabilities": {
                        "loadSession": True,
                        "sessionCapabilities": {"load": {}, "resume": {}, "list": {}, "close": {}},
                    },
                    "agentInfo": {"name": "Mock Antigravity ACP", "version": "1.0.0"},
                },
            })
        elif method == "session/new":
            send({"jsonrpc": "2.0", "id": mid, "result": session_state(session_id)})
        elif method == "session/load" or method == "session/resume":
            session_id = params.get("sessionId") or session_id
            if method == "session/load":
                send_update(session_id, {"sessionUpdate": "user_message_chunk", "content": {"type": "text", "text": "Old agy prompt"}})
                send_update(session_id, {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Old agy answer"}})
            send({"jsonrpc": "2.0", "id": mid, "result": session_state(session_id)})
        elif method == "session/list":
            delay_ms = int(os.environ.get("MOCK_AGY_LIST_DELAY_MS", "0") or "0")
            if delay_ms > 0:
                time.sleep(delay_ms / 1000.0)
            send({
                "jsonrpc": "2.0",
                "id": mid,
                "result": {
                    "sessions": [
                        {"sessionId": "agy-old", "title": "Older", "cwd": params.get("cwd", ""), "updatedAt": "2026-12-17T08:12:00Z"},
                        {"sessionId": "agy-new", "title": "Newest", "cwd": params.get("cwd", ""), "updatedAt": "2026-12-19T19:59:00Z"},
                    ]
                },
            })
        elif method == "session/set_mode":
            current_mode = params.get("modeId") or current_mode
            send({"jsonrpc": "2.0", "id": mid, "result": session_state(session_id)})
        elif method == "session/set_model":
            current_model = params.get("modelId") or current_model
            send({"jsonrpc": "2.0", "id": mid, "result": session_state(session_id)})
        elif method == "session/set_config_option":
            cid = params.get("configId")
            val = params.get("value")
            if cid == "mode":
                current_mode = val
            elif cid == "model":
                current_model = val
            elif cid == "thought_level":
                current_effort = val
            send({"jsonrpc": "2.0", "id": mid, "result": session_state(session_id)})
        elif method == "session/cancel":
            if pending_cancel["id"] is not None:
                send({"jsonrpc": "2.0", "id": pending_cancel["id"], "result": {"stopReason": "cancelled"}})
                pending_cancel["id"] = None
        elif method == "session/prompt":
            prompt_blocks = params.get("prompt") or []
            text = "".join(b.get("text", "") for b in prompt_blocks if isinstance(b, dict))
            if text == "TRIGGER_HOLD":
                held["id"] = mid
                send_update(session_id, {"sessionUpdate": "agent_message_chunk", "messageId": "m1", "content": {"type": "text", "text": "Wor"}})
                continue
            if text.startswith("REFUSE_") and (text == "REFUSE_ALWAYS" or refusals["count"] < 2):
                # Like the real CLI just after a permission answer; the turn may end meanwhile.
                refusals["count"] += 1
                send({"jsonrpc": "2.0", "id": mid, "error": {"code": -32603, "message": "Can't add this prompt: the running prompt is waiting for a permission or question answer; answer it"}})
                if held["id"] is not None:
                    send({"jsonrpc": "2.0", "id": held["id"], "result": {"stopReason": "end_turn"}})
                    held["id"] = None
                continue
            if text == "REFUSE_TWICE":
                send_update(session_id, {"sessionUpdate": "agent_message_chunk", "messageId": "m2", "content": {"type": "text", "text": "Got " + text}})
                send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
                continue
            if held["id"] is not None:
                # Like the real CLI: the earlier request ends at once, the work goes on.
                send({"jsonrpc": "2.0", "id": held["id"], "result": {"stopReason": "end_turn"}})
                held["id"] = None
                if text == "STEER_CANCEL":
                    pending_cancel["id"] = mid
                    continue
                send_update(session_id, {"sessionUpdate": "agent_message_chunk", "messageId": "m1", "content": {"type": "text", "text": "king."}})
                time.sleep(0.1)
                send_update(session_id, {"sessionUpdate": "agent_message_chunk", "messageId": "m2", "content": {"type": "text", "text": "Got " + text}})
                send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
                continue
            if text == "TRIGGER_CANCEL":
                pending_cancel["id"] = mid
                send_update(session_id, {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Working..."}})
                continue
            if text == "TRIGGER_PERM":
                send({
                    "jsonrpc": "2.0",
                    "id": 9001,
                    "method": "session/request_permission",
                    "params": {
                        "sessionId": session_id,
                        "toolCall": {"toolCallId": "tc-perm", "title": "run_command: ls", "kind": "execute"},
                        "options": [
                            {"optionId": "allow_once", "name": "Allow once", "kind": "allow_once"},
                            {"optionId": "allow_always", "name": "Allow always", "kind": "allow_always"},
                            {"optionId": "reject_once", "name": "Reject", "kind": "reject_once"},
                        ],
                    },
                })
                resp = read_msg()
                outcome = ((resp or {}).get("result") or {}).get("outcome") or {}
                send_update(session_id, {
                    "sessionUpdate": "agent_message_chunk",
                    "content": {"type": "text", "text": f"Permission:{outcome.get('outcome')}:{outcome.get('optionId')}"},
                })
                send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
                continue
            if text == "TRIGGER_QUESTION":
                send({
                    "jsonrpc": "2.0",
                    "id": 9002,
                    "method": "session/request_user_input",
                    "params": {
                        "sessionId": session_id,
                        "title": "Pick a color",
                        "questions": [
                            {
                                "id": "color",
                                "question": "Color?",
                                "options": [
                                    {"label": "Red", "value": "red"},
                                    {"label": "Blue", "value": "blue"},
                                ],
                            }
                        ],
                    },
                })
                resp = read_msg()
                answers = ((resp or {}).get("result") or {}).get("answers") or {}
                send_update(session_id, {
                    "sessionUpdate": "agent_message_chunk",
                    "content": {"type": "text", "text": f"Answer:{answers.get('color')}"},
                })
                send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
                continue
            if text == "TRIGGER_ELICITATION":
                elicit_cap = (client_caps.get("elicitation") or {}) if isinstance(client_caps, dict) else {}
                if not isinstance(elicit_cap.get("form"), dict):
                    send_update(session_id, {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": "NoElicitationCapability"},
                    })
                    send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
                    continue
                send({
                    "jsonrpc": "2.0",
                    "id": 9003,
                    "method": "elicitation/create",
                    "params": {
                        "sessionId": session_id,
                        "mode": "form",
                        "message": "Configure test run",
                        "requestedSchema": {
                            "type": "object",
                            "properties": {
                                "style": {
                                    "type": "string",
                                    "title": "Reply style?",
                                    "oneOf": [
                                        {"const": "concise", "title": "Concise"},
                                        {"const": "detailed", "title": "Detailed"},
                                        {"type": "string", "title": "Other"},
                                    ],
                                },
                                "tasks": {
                                    "type": "array",
                                    "title": "Tasks?",
                                    "minItems": 1,
                                    "items": {
                                        "anyOf": [
                                            {"const": "code", "title": "Coding"},
                                            {"const": "debug", "title": "Debugging"},
                                            {"const": "docs", "title": "Docs"},
                                        ]
                                    },
                                },
                                "confirm": {
                                    "type": "boolean",
                                    "title": "Enable verbose?",
                                    "default": True,
                                },
                                "retries": {
                                    "type": "integer",
                                    "title": "Retries?",
                                    "default": 2,
                                },
                                "note": {
                                    "type": "string",
                                    "title": "Optional note",
                                },
                            },
                            "required": ["style", "tasks", "confirm", "retries"],
                        },
                    },
                })
                resp = read_msg()
                res = (resp or {}).get("result") or {}
                action = res.get("action")
                content = res.get("content") or {}
                send_update(session_id, {
                    "sessionUpdate": "agent_message_chunk",
                    "content": {
                        "type": "text",
                        "text": f"Elicitation:{action}:{json.dumps(content, sort_keys=True)}",
                    },
                })
                send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
                continue

            send_update(session_id, {
                "sessionUpdate": "tool_call",
                "toolCallId": "tc-1",
                "title": "read_file README.md",
                "kind": "read",
                "status": "in_progress",
            })
            send_update(session_id, {
                "sessionUpdate": "tool_call_update",
                "toolCallId": "tc-1",
                "status": "completed",
                "rawOutput": "# buffer-chat",
            })
            send_update(session_id, {
                "sessionUpdate": "tool_call",
                "toolCallId": "tc-2",
                "title": "write_file lua/example.lua",
                "kind": "edit",
                "status": "completed",
                "content": [
                    {"type": "diff", "path": "lua/example.lua", "oldText": "", "newText": "local x = 1\nreturn x"},
                ],
            })
            send_update(session_id, {
                "sessionUpdate": "agent_thought_chunk",
                "content": {"type": "text", "text": "Thinking line 1\nThinking line 2"},
            })
            send_update(session_id, {
                "sessionUpdate": "agent_message_chunk",
                "content": {"type": "text", "text": "Here is code:\n```lua\nlocal a = 1\n"},
            })
            send_update(session_id, {
                "sessionUpdate": "agent_message_chunk",
                "content": {"type": "text", "text": "print(a)\n```\nDone!"},
            })
            send_update(session_id, {
                "sessionUpdate": "usage_update",
                "used": 250,
                "size": 200000,
                "cost": {"amount": 0.015, "currency": "USD"},
            })
            send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})


def run_claude():
    session_id = "claude-sess-1"
    model = "sonnet"
    perm_mode = "manual"
    active_cancel = False
    held = None
    queued = None

    def text_delta(text):
        send({"type": "stream_event", "event": {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": text}}})

    def replay(m):
        send({"type": "user", "isReplay": True, "uuid": m.get("uuid"), "message": m.get("message")})

    def finish(reason="end_turn"):
        send({"type": "result", "subtype": "success", "session_id": session_id, "stop_reason": reason})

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
            elif subtype == "apply_flag_settings" and "effortLevel" in (req.get("settings") or {}):
                send({
                    "type": "control_response",
                    "response": {"subtype": "success", "request_id": req_id},
                })
            elif subtype == "cancel_async_message":
                hit = queued is not None and queued.get("uuid") == req.get("message_uuid")
                if hit:
                    queued = None
                send({
                    "type": "control_response",
                    "response": {"subtype": "success", "request_id": req_id, "response": {"cancelled": hit}},
                })
            elif subtype == "interrupt":
                if active_cancel:
                    active_cancel = False
                    send({"type": "result", "subtype": "success", "session_id": session_id, "stop_reason": "cancelled", "result": ""})
                send({
                    "type": "control_response",
                    "response": {"subtype": "success", "request_id": req_id, "response": {}},
                })
            else:
                send({
                    "type": "control_response",
                    "response": {
                        "subtype": "error",
                        "request_id": req_id,
                        "error": f"Unsupported control request subtype: {subtype}",
                    },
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

            if text in ("HOLD_MERGE", "HOLD_SEPARATE", "HOLD_BETWEEN", "HOLD_QUEUE"):
                held = text
                text_delta("Wor")
                continue
            if held:
                mode, held = held, None
                if mode == "HOLD_QUEUE":
                    queued = msg
                    active_cancel = True
                    continue
                text_delta("king.")
                if mode != "HOLD_MERGE":
                    finish()
                if mode == "HOLD_BETWEEN":
                    queued = msg
                    continue
                time.sleep(0.1)
                replay(msg)
                send({"type": "stream_event", "event": {"type": "message_start"}})
                text_delta("Got " + text)
                finish()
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
            client_caps = params.get("clientCapabilities") or {}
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
