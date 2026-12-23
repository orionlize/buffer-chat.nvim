local script_path = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(script_path, ":p:h:h")
vim.opt.rtp:prepend(root)

local bc = require("buffer-chat")
local drivers = require("buffer-chat.drivers")
local permission = require("buffer-chat.permission")
local providers = require("buffer-chat.providers")
local render = require("buffer-chat.render")
local util = require("buffer-chat.util")

local mock_cli = root .. "/tests/mock_cli_servers.py"
local log_file = vim.fn.tempname() .. ".log"

local passed = 0
local failed = 0

local function assert_true(cond, msg)
  if not cond then
    error("ASSERTION FAILED: " .. msg, 2)
  end
end

local function wait_for(pred, timeout_ms, desc)
  local ok = vim.wait(timeout_ms or 5000, pred, 20)
  if not ok then
    error("TIMEOUT waiting for: " .. (desc or "condition"), 2)
  end
end

local function buf_text(buf)
  return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
end

local function run_test(name, fn)
  local ok, err = pcall(fn)
  if ok then
    passed = passed + 1
    print("PASS: " .. name)
  else
    failed = failed + 1
    print("FAIL: " .. name .. "\n  " .. tostring(err))
  end
end

bc.setup({
  default_provider = "mock_codex",
  log_file = log_file,
  render_throttle_ms = 10,
  providers = {
    mock_agy = {
      adapter = "agy",
      cmd = { "python3", "-u", mock_cli, "agy" },
    },
    mock_claude = {
      adapter = "claude",
      cmd = { "python3", "-u", mock_cli, "claude" },
    },
    mock_codex = {
      adapter = "codex",
      cmd = { "python3", "-u", mock_cli, "codex" },
    },
  },
})

run_test("util helpers handle caps, redaction, and statusline escape", function()
  assert_true(util.has_cap({}) == true, "empty table cap should be truthy")
  assert_true(util.has_cap(true) == true, "true cap should be truthy")
  assert_true(util.has_cap(false) == false, "false cap should be falsy")
  assert_true(util.has_cap(vim.NIL) == false, "vim.NIL cap should be falsy")
  assert_true(util.escape_statusline("100% ok\nline2") == "100%% ok line2", "escape_statusline mismatch")
  assert_true(util.format_tokens(1500) == "1.5k", "format_tokens 1.5k")
  assert_true(util.format_tokens(1048576) == "1.0M", "format_tokens 1.0M")
  local grouped = util.flatten_select_options({
    { group = "fast", name = "Fast", options = { { value = "m1", name = "Model 1" } } },
    { value = "m2", name = "Model 2" },
  })
  assert_true(#grouped == 2, "flatten_select_options count mismatch")
  assert_true(grouped[1].value == "m1" and grouped[1]._group == "Fast", "grouped option metadata mismatch")
  assert_true(grouped[2].value == "m2" and grouped[2]._group == nil, "flat option mismatch")
end)

run_test("providers resolve direct agy, claude, codex CLIs without ACP adapters", function()
  local orig_executable = vim.fn.executable
  local function with_mock_bins(map, fn)
    vim.fn.executable = function(bin)
      if map[bin] ~= nil then
        return map[bin]
      end
      return orig_executable(bin)
    end
    local ok, err = pcall(fn)
    vim.fn.executable = orig_executable
    if not ok then
      error(err, 0)
    end
  end

  with_mock_bins({ agy = 1, claude = 1, codex = 1 }, function()
    local agy_res, agy_err = providers.resolve("agy", {
      adapter = "agy",
      sandbox = true,
      agent = "reviewer",
      mode = "accept-edits",
      model = "gemini-4-neon",
      effort = "high",
      add_dirs = { "/tmp/extra" },
    })
    assert_true(agy_res ~= nil and agy_err == nil, "agy resolve failed: " .. tostring(agy_err))
    assert_true(agy_res.cmd[1] == "agy" and agy_res.cmd[2] == "--input-format", "agy base cmd mismatch")
    assert_true(not vim.tbl_contains(agy_res.cmd, "-p"), "agy stream-json must not pass -p")
    assert_true(vim.tbl_contains(agy_res.cmd, "--input-format") and vim.tbl_contains(agy_res.cmd, "stream-json"), "agy stream-json flags missing")
    assert_true(not vim.tbl_contains(agy_res.cmd, "acp"), "agy must not use acp")
    assert_true(vim.tbl_contains(agy_res.cmd, "--sandbox"), "agy sandbox flag missing")
    assert_true(vim.tbl_contains(agy_res.cmd, "--agent") and vim.tbl_contains(agy_res.cmd, "reviewer"), "agy agent flag missing")
    assert_true(vim.tbl_contains(agy_res.cmd, "--mode") and vim.tbl_contains(agy_res.cmd, "accept-edits"), "agy mode flag missing")
    assert_true(vim.tbl_contains(agy_res.cmd, "--model") and vim.tbl_contains(agy_res.cmd, "gemini-4-neon"), "agy model flag missing")
    assert_true(vim.tbl_contains(agy_res.cmd, "--effort") and vim.tbl_contains(agy_res.cmd, "high"), "agy effort flag missing")
    assert_true(vim.tbl_contains(agy_res.cmd, "--add-dir") and vim.tbl_contains(agy_res.cmd, "/tmp/extra"), "agy add-dir flag missing")

    local claude_res, claude_err = providers.resolve("claude", { adapter = "claude", args = { "--verbose" } })
    assert_true(claude_res ~= nil and claude_err == nil, "claude resolve failed: " .. tostring(claude_err))
    assert_true(claude_res.cmd[1] == "claude", "claude must launch claude CLI directly")
    assert_true(vim.tbl_contains(claude_res.cmd, "--permission-prompt-tool") and vim.tbl_contains(claude_res.cmd, "stdio"), "claude permission prompt flag missing")
    assert_true(vim.tbl_contains(claude_res.cmd, "--include-partial-messages"), "claude partial messages flag missing")
    assert_true(not tostring(table.concat(claude_res.cmd, " ")):find("acp", 1, true), "claude must not reference acp")

    local codex_res, codex_err = providers.resolve("codex", { adapter = "codex", initial_mode = "read-only" })
    assert_true(codex_res ~= nil and codex_err == nil, "codex resolve failed: " .. tostring(codex_err))
    assert_true(codex_res.cmd[1] == "codex" and codex_res.cmd[2] == "app-server" and codex_res.cmd[3] == "--stdio", "codex must launch app-server --stdio directly")
    assert_true(not tostring(table.concat(codex_res.cmd, " ")):find("acp", 1, true), "codex must not reference acp")
  end)

  with_mock_bins({ agy = 0, claude = 0, codex = 0 }, function()
    local c_res, c_err = providers.resolve("claude", { adapter = "claude" })
    assert_true(c_res == nil and c_err:find("claude", 1, true) ~= nil, "missing claude binary should fail")

    local x_res, x_err = providers.resolve("codex", { adapter = "codex" })
    assert_true(x_res == nil and x_err:find("codex", 1, true) ~= nil, "missing codex binary should fail")
  end)

  local bad_res, bad_err = providers.resolve("unknown", { adapter = "acp" })
  assert_true(bad_res == nil and bad_err:find("unknown CLI adapter", 1, true) ~= nil, "unknown adapter should be rejected")
end)

run_test("render closes unclosed code fence during streaming", function()
  local fake_session = {
    provider_name = "mock_codex",
    title = nil,
    state = "streaming",
    blocks = {
      { id = "b1", kind = "assistant", text = "Intro\n```lua\nlocal a = 1" },
    },
  }
  local lines = render.build_transcript(fake_session)
  local joined = table.concat(lines, "\n")
  local count = 0
  for _ in joined:gmatch("```") do
    count = count + 1
  end
  assert_true(count == 2, "expected balanced code fences, got " .. tostring(count) .. ":\n" .. joined)
  for _, l in ipairs(lines) do
    assert_true(not l:find("\n", 1, true), "rendered line contains raw newline")
  end
end)

run_test("codex app-server lifecycle: stream, tool output delta, diff, plan, approval, cancel, view", function()
  local v = bc.open({ provider = "mock_codex", cwd = root })
  assert_true(v ~= nil, "view should open")

  wait_for(function()
    return v.session.state == "idle" and v.session.session_id == "codex-thread-1"
  end, 5000, "codex session ready")

  assert_true(v.session:model_label() == "GPT-5 Codex", "unexpected model label: " .. v.session:model_label())
  assert_true(v.session:mode_label() == "workspace-write", "unexpected mode label: " .. v.session:mode_label())

  v:append_prompt_text("Hello codex")
  v:submit()
  v:append_prompt_text("Draft next message")

  wait_for(function()
    return v.session.state == "idle" and buf_text(v.buf):find("Done!", 1, true) ~= nil
  end, 5000, "codex turn finished")

  local text = buf_text(v.buf)
  assert_true(text:find("## You", 1, true) ~= nil, "missing user header")
  assert_true(text:find("## Assistant", 1, true) ~= nil, "missing assistant header")
  assert_true(text:find("▸ Thought %(2 lines%)") ~= nil, "thought should start collapsed")
  assert_true(text:find("▸ %[completed%] ls %-la") ~= nil, "commandExecution tool call missing")
  assert_true(text:find("▸ %[completed%] File changes") ~= nil, "fileChange tool call missing")
  assert_true(text:find("%[x%] Inspect files") ~= nil, "plan completed item missing")
  assert_true(text:find("%[~%] Answer user") ~= nil, "plan in_progress item missing")
  assert_true(v.session.usage ~= nil and v.session.usage.used == 1200, "usage should populate")
  assert_true(v:get_prompt_text() == "Draft next message", "draft in prompt should not be clobbered")

  -- Verify prompt cursor tracks transcript expansion
  v:focus_prompt(false)
  local before_row = vim.api.nvim_win_get_cursor(0)[1]
  local thought_id, cmd_id, fc_id
  for _, b in ipairs(v.session.blocks) do
    if b.kind == "thought" then
      thought_id = b.id
    elseif b.tool_call_id == "cmd-1" then
      cmd_id = b.id
    elseif b.tool_call_id == "fc-1" then
      fc_id = b.id
    end
  end
  assert_true(thought_id and cmd_id and fc_id, "expected thought, cmd, and fileChange blocks")
  v.session:toggle_block(thought_id)
  v.session:toggle_block(cmd_id)
  v.session:toggle_block(fc_id)
  local after_row = vim.api.nvim_win_get_cursor(0)[1]
  local after_line = vim.api.nvim_buf_get_lines(v.buf, after_row - 1, after_row, false)[1]
  assert_true(after_row > before_row and after_line == "Draft next message", "cursor should remain pinned to draft")
  local expanded = buf_text(v.buf)
  assert_true(expanded:find("Codex thought 2", 1, true) ~= nil, "expanded thought missing")
  assert_true(expanded:find("file1", 1, true) ~= nil and expanded:find("file2", 1, true) ~= nil, "appended command output delta missing")
  assert_true(expanded:find("```diff", 1, true) ~= nil and expanded:find("+return 2", 1, true) ~= nil, "fileChange diff missing")

  -- Separator deletion recovery
  local sep_row = v:_get_sep_row()
  vim.api.nvim_buf_set_lines(v.buf, sep_row, sep_row + 1, false, {})
  v:render_now()
  assert_true(buf_text(v.buf):find(render.SEPARATOR, 1, true) ~= nil, "separator should be restored")
  assert_true(buf_text(v.buf):find(render.PROMPT_HEADER, 1, true) ~= nil, "prompt header should be restored")

  -- Mode switch
  v.session:apply_mode("read-only")
  assert_true(v.session:mode_label() == "read-only", "codex mode should update to read-only")

  -- Permission request flow
  v:clear_prompt()
  v:append_prompt_text("TRIGGER_PERM")
  v:submit()
  wait_for(function()
    return v.session.state == "permission" and #v.session.pending_permissions == 1
  end, 5000, "codex approval requested")
  permission.respond(v.session, "allow_once")
  wait_for(function()
    return v.session.state == "idle" and buf_text(v.buf):find("Approved via accept.", 1, true) ~= nil
  end, 5000, "codex approval resolved")

  -- Deduplicated quota error
  v:clear_prompt()
  v:append_prompt_text("TRIGGER_QUOTA")
  v:submit()
  wait_for(function()
    return v.session.state == "idle" and buf_text(v.buf):find("Error: Prompt failed", 1, true) ~= nil
  end, 5000, "codex quota error handled")
  local last_notice = v.session.blocks[#v.session.blocks]
  assert_true(last_notice.text == "Prompt failed", "duplicate streamed error should not repeat message: " .. tostring(last_notice.text))

  -- Cancel flow
  v:clear_prompt()
  v:append_prompt_text("TRIGGER_CANCEL")
  v:submit()
  wait_for(function()
    return buf_text(v.buf):find("Working on it...", 1, true) ~= nil
  end, 5000, "codex cancel turn started")
  v.session:cancel()
  wait_for(function()
    return v.session.state == "idle" and buf_text(v.buf):find("Turn stopped: cancelled", 1, true) ~= nil
  end, 5000, "codex turn cancelled")

  -- list_sessions
  local listed = nil
  local codex_resolved = providers.resolve("mock_codex", {
    adapter = "codex",
    cmd = { "python3", "-u", mock_cli, "codex" },
  })
  drivers.get("codex").list_sessions(codex_resolved, root, function(err, items)
    assert_true(err == nil, "codex list_sessions failed: " .. tostring(err))
    listed = items
  end)
  wait_for(function()
    return listed ~= nil
  end, 5000, "codex list_sessions completed")
  assert_true(#listed == 1 and listed[1].session_id == "codex-saved-1", "unexpected codex session list")

  vim.api.nvim_buf_delete(v.buf, { force = true })
  assert_true(v.session.state == "stopped", "session should stop on buffer wipeout")
end)

run_test("codex thread/resume replays history", function()
  local v = bc.open({ provider = "mock_codex", cwd = root, load_session_id = "codex-saved-1" })
  wait_for(function()
    return v.session.state == "idle" and v.session.session_id == "codex-saved-1"
  end, 5000, "codex resume ready")
  local text = buf_text(v.buf)
  assert_true(text:find("Old question", 1, true) ~= nil, "replayed user message missing")
  assert_true(text:find("Old answer", 1, true) ~= nil, "replayed assistant message missing")
  vim.api.nvim_buf_delete(v.buf, { force = true })
end)

run_test("claude stream-json lifecycle: partial deltas, dedup, TodoWrite, permission, controls, cancel", function()
  local v = bc.open({ provider = "mock_claude", cwd = root })
  wait_for(function()
    return v.session.state == "idle"
  end, 5000, "claude ready")

  wait_for(function()
    return v.session.models and #v.session.models.availableModels == 2
  end, 3000, "claude initialize models discovered")

  v:append_prompt_text("Hello claude")
  v:submit()
  wait_for(function()
    return v.session.state == "idle" and buf_text(v.buf):find("Claude reply done!", 1, true) ~= nil
  end, 5000, "claude turn finished")

  local text = buf_text(v.buf)
  assert_true(v.session.session_id == "claude-sess-1", "claude session_id should be captured")
  assert_true(text:find("Should not duplicate", 1, true) == nil, "claude assistant/result must not duplicate streamed text")
  assert_true(text:find("▸ %[completed%] Read README.md") ~= nil, "claude Read tool block missing")
  assert_true(text:find("%[x%] Inspect files") ~= nil, "claude TodoWrite plan missing")
  assert_true(v.session.usage ~= nil and v.session.usage.used == 1200, "claude usage mismatch")

  v.session:apply_mode("acceptEdits")
  v.session:apply_model("opus")
  wait_for(function()
    return v.session:mode_label() == "acceptEdits" and v.session.models.currentModelId == "opus"
  end, 3000, "claude mode and model switched")

  -- Permission request
  v:clear_prompt()
  v:append_prompt_text("TRIGGER_PERM")
  v:submit()
  wait_for(function()
    return v.session.state == "permission" and #v.session.pending_permissions == 1
  end, 5000, "claude permission requested")
  permission.respond(v.session, "allow_always")
  wait_for(function()
    return v.session.state == "idle" and buf_text(v.buf):find("Permission:allow:true", 1, true) ~= nil
  end, 5000, "claude permission allowed with updatedInput")

  -- Cancel
  v:clear_prompt()
  v:append_prompt_text("TRIGGER_CANCEL")
  v:submit()
  wait_for(function()
    return buf_text(v.buf):find("Working on it...", 1, true) ~= nil
  end, 5000, "claude cancel turn started")
  v.session:cancel()
  wait_for(function()
    return v.session.state == "idle" and buf_text(v.buf):find("Turn stopped: cancelled", 1, true) ~= nil
  end, 5000, "claude turn cancelled")

  vim.api.nvim_buf_delete(v.buf, { force = true })
end)

run_test("agy stream-json lifecycle: streaming, final-only fallback, usage, SIGINT cancel", function()
  local v = bc.open({ provider = "mock_agy", cwd = root })
  wait_for(function()
    return v.session.state == "idle"
  end, 5000, "agy ready")

  v:append_prompt_text("Hello agy")
  v:submit()
  wait_for(function()
    return v.session.state == "idle" and buf_text(v.buf):find("Done!", 1, true) ~= nil
  end, 5000, "agy turn finished")

  local text = buf_text(v.buf)
  assert_true(v.session.session_id == "agy-conv-1", "agy conversation_id should populate session_id")
  assert_true(text:find("Should not duplicate", 1, true) == nil, "agy result must not duplicate streamed text")
  assert_true(text:find("%[completed%] Step") == nil, "agy non-tool step_update must not render Step block:\n" .. text)
  assert_true(text:find("▸ %[completed%] read_file README%.md") ~= nil, "agy read_file title should include file path:\n" .. text)
  assert_true(text:find("▸ %[completed%] write_file lua/example%.lua") ~= nil, "agy write_file title should include file path:\n" .. text)
  local write_blk_id = nil
  for _, b in ipairs(v.session.blocks) do
    if b.kind == "tool_call" and b.title == "write_file lua/example.lua" then
      write_blk_id = b.id
      break
    end
  end
  assert_true(write_blk_id ~= nil, "expected agy write_file tool_call block")
  v.session:toggle_block(write_blk_id)
  local expanded_agy = buf_text(v.buf)
  assert_true(expanded_agy:find("```diff", 1, true) ~= nil, "expanded write_file should render diff fence:\n" .. expanded_agy)
  assert_true(expanded_agy:find("+ local x = 1", 1, true) ~= nil, "expanded write_file should include added line:\n" .. expanded_agy)
  assert_true(expanded_agy:find("  input:", 1, true) == nil, "expanded write_file should not duplicate raw JSON input:\n" .. expanded_agy)
  v.session:toggle_block(write_blk_id)
  assert_true(v.session.usage ~= nil and v.session.usage.used == 250, "agy usage mismatch")

  v:clear_prompt()
  v:append_prompt_text("TRIGGER_FINAL_ONLY")
  v:submit()
  wait_for(function()
    return v.session.state == "idle" and buf_text(v.buf):find("Final%-only reply") ~= nil
  end, 5000, "agy final-only fallback reply rendered")

  v:clear_prompt()
  v:append_prompt_text("TRIGGER_CANCEL")
  v:submit()
  wait_for(function()
    return buf_text(v.buf):find("Working...", 1, true) ~= nil
  end, 5000, "agy cancel turn started")
  v.session:cancel()
  wait_for(function()
    return v.session.state == "idle" and buf_text(v.buf):find("Turn stopped: cancelled", 1, true) ~= nil
  end, 5000, "agy cancel handled cleanly")
  -- Wait briefly so mock_agy's exit after CANCELLED is processed and respawn completes
  wait_for(function()
    return v.session.driver:is_running() and v.session.state == "idle"
  end, 5000, "agy respawned and idle after cancel")
  assert_true(buf_text(v.buf):find("Error:", 1, true) == nil, "agy cancel should not emit error notice:\n" .. buf_text(v.buf))

  -- Continue chatting in the same session after cancel
  v:clear_prompt()
  v:append_prompt_text("TRIGGER_FINAL_ONLY")
  v:submit()
  wait_for(function()
    local _, count = buf_text(v.buf):gsub("Final%-only reply", "")
    return v.session.state == "idle" and count >= 2
  end, 5000, "agy should continue conversation in same session after cancel")

  -- Cancel when agy reports status=ERROR, error="interrupted", stderr="error: interrupted", exit(1)
  v:clear_prompt()
  v:append_prompt_text("TRIGGER_CANCEL_INTERRUPTED")
  v:submit()
  wait_for(function()
    return buf_text(v.buf):find("Working interrupted...", 1, true) ~= nil
  end, 5000, "agy interrupted cancel turn started")
  v.session:cancel()
  wait_for(function()
    local _, count = buf_text(v.buf):gsub("Turn stopped: cancelled", "")
    return v.session.state == "idle" and count >= 2
  end, 5000, "agy interrupted cancel handled cleanly")
  assert_true(v.session.driver:is_running(), "agy should be running after interrupted cancel")
  assert_true(buf_text(v.buf):find("Error:", 1, true) == nil, "agy interrupted cancel should not emit error notice:\n" .. buf_text(v.buf))

  -- Continue chatting after interrupted cancel
  v:clear_prompt()
  v:append_prompt_text("TRIGGER_FINAL_ONLY")
  v:submit()
  wait_for(function()
    local _, count = buf_text(v.buf):gsub("Final%-only reply", "")
    return v.session.state == "idle" and count >= 3
  end, 5000, "agy should continue conversation in same session after interrupted cancel")

  vim.api.nvim_buf_delete(v.buf, { force = true })
end)

run_test("commands and plugin entrypoint load cleanly", function()
  dofile(root .. "/plugin/buffer-chat.lua")
  local global_cmds = vim.api.nvim_get_commands({})
  local buf_only = {
    "BufferChatSend",
    "BufferChatCancel",
    "BufferChatStop",
    "BufferChatConfig",
    "BufferChatApprove",
    "BufferChatRef",
  }
  for _, name in ipairs({ "BufferChat", "BufferChatResume", "BufferChatLog" }) do
    assert_true(global_cmds[name] ~= nil, "missing global command: " .. name)
  end
  for _, name in ipairs(buf_only) do
    assert_true(global_cmds[name] == nil, "command should be buffer-local only: " .. name)
  end
  assert_true(global_cmds["BufferChatMode"] == nil, "BufferChatMode should be removed")
  assert_true(global_cmds["BufferChatModel"] == nil, "BufferChatModel should be removed")

  local regular_buf = vim.api.nvim_create_buf(false, true)
  local regular_cmds = vim.api.nvim_buf_get_commands(regular_buf, {})
  for _, name in ipairs(buf_only) do
    assert_true(regular_cmds[name] == nil, "regular buffer should not have command: " .. name)
  end
  vim.api.nvim_buf_delete(regular_buf, { force = true })

  local v = bc.open({ provider = "mock_codex", cwd = root })
  local chat_cmds = vim.api.nvim_buf_get_commands(v.buf, {})
  for _, name in ipairs(buf_only) do
    assert_true(chat_cmds[name] ~= nil, "missing buffer-local command in chat buffer: " .. name)
  end
  vim.api.nvim_buf_delete(v.buf, { force = true })
end)

run_test("select_config unifies mode, model, and thought_level options", function()
  local v = bc.open({ provider = "mock_codex", cwd = root })
  wait_for(function()
    return v.session.state == "idle" and v.session.models ~= nil
  end, 5000, "codex ready for unified config test")

  local orig_select = vim.ui.select
  local seen_items = nil
  local calls = 0
  vim.ui.select = function(items, opts, on_choice)
    calls = calls + 1
    if calls == 1 then
      seen_items = items
      for _, item in ipairs(items) do
        if item.id == "model" then
          on_choice(item)
          return
        end
      end
      on_choice(nil)
    else
      for _, item in ipairs(items) do
        if item.value == "gpt-5-codex" or item.value == "gpt-5" then
          on_choice(item)
          return
        end
      end
      on_choice(items[1])
    end
  end

  local ok, err = pcall(function()
    v:select_config()
    assert_true(seen_items ~= nil, "select_config should open picker")
    local ids = vim.tbl_map(function(i)
      return i.id
    end, seen_items)
    assert_true(ids[1] == "mode" and ids[2] == "model" and ids[3] == "thought_level", "expected mode, model, thought_level order, got: " .. table.concat(ids, ", "))
    assert_true(calls == 2, "selecting model should open model choices picker")
  end)

  vim.ui.select = orig_select
  vim.api.nvim_buf_delete(v.buf, { force = true })
  if not ok then
    error(err, 0)
  end
end)

run_test("agy list_models parses TSV and space-separated models and preserves list across init", function()
  local agy_driver = drivers.get("agy")
  local tmp_dir = vim.fn.tempname()
  vim.fn.mkdir(tmp_dir, "p")
  local ok_run, err_run = pcall(function()
    local fake_agy = tmp_dir .. "/fake-agy-models"
    vim.fn.writefile({
      "#!/usr/bin/env python3",
      "import os, sys",
      "assert sys.argv[1:] == ['models'], f'unexpected args: {sys.argv[1:]}'",
      "mode = os.environ.get('FAKE_AGY_MODE', 'tsv')",
      "if mode == 'fail':",
      "    sys.stderr.write('models fetch error\\n')",
      "    sys.exit(2)",
      "elif mode == 'space':",
      "    print('\\rFetching available models...\\r', end='')",
      "    print('gemini-4-neon-high    Gemini Neon (High)')",
      "    print('claude-sonnet-5-5     Claude Sonnet 5.5')",
      "else:",
      "    print('gemini-4-neon-high\\tGemini Neon (High)')",
      "    print('gemini-4-neon-medium\\tGemini Neon (Medium)')",
      "    print('gemini-helium-medium\\tGemini Helium (Medium)')",
    }, fake_agy)
    vim.fn.setfperm(fake_agy, "rwxr-xr-x")

    -- TSV mode
    local tsv_err, tsv_models
    agy_driver.list_models({ cmd = { fake_agy }, env = { FAKE_AGY_MODE = "tsv" } }, root, function(e, m)
      tsv_err = e or false
      tsv_models = m
    end)
    wait_for(function()
      return tsv_err ~= nil
    end, 5000, "agy list_models tsv")
    assert_true(tsv_err == false, "unexpected list_models error: " .. tostring(tsv_err))
    assert_true(#tsv_models == 3, "expected 3 models with effort variants preserved, got " .. tostring(#tsv_models))
    assert_true(tsv_models[1].modelId == "gemini-4-neon-high" and tsv_models[1].name == "Gemini Neon (High)", "first TSV model mismatch")
    assert_true(tsv_models[2].modelId == "gemini-4-neon-medium" and tsv_models[2].name == "Gemini Neon (Medium)", "second TSV model mismatch")
    assert_true(tsv_models[3].modelId == "gemini-helium-medium" and tsv_models[3].name == "Gemini Helium (Medium)", "third TSV model mismatch")

    -- Space-separated with spinner line
    local sp_err, sp_models
    agy_driver.list_models({ cmd = { fake_agy }, env = { FAKE_AGY_MODE = "space" } }, root, function(e, m)
      sp_err = e or false
      sp_models = m
    end)
    wait_for(function()
      return sp_err ~= nil
    end, 5000, "agy list_models space")
    assert_true(sp_err == false and #sp_models == 2, "expected 2 space-separated models")
    assert_true(sp_models[1].modelId == "gemini-4-neon-high" and sp_models[1].name == "Gemini Neon (High)", "first space model mismatch")
    assert_true(sp_models[2].modelId == "claude-sonnet-5-5" and sp_models[2].name == "Claude Sonnet 5.5", "second space model mismatch")

    -- Error mode
    local fail_err
    agy_driver.list_models({ cmd = { fake_agy }, env = { FAKE_AGY_MODE = "fail" } }, root, function(e)
      fail_err = e
    end)
    wait_for(function()
      return fail_err ~= nil
    end, 5000, "agy list_models fail")
    assert_true(fail_err.message:find("models fetch error", 1, true) ~= nil, "list_models error should include stderr")

    -- Verify init event preserves discovered model list and exact model ID
    local emitted = nil
    local d = agy_driver.new({
      cmd = { fake_agy },
      cwd = root,
      provider_cfg = { mode = "auto", model = "gemini-helium-medium" },
      on_event = function(ev)
        if ev.type == "config" and ev.models then
          emitted = ev.models
        end
      end,
    })
    d:_on_line(vim.json.encode({ event = "init", model = "gemini-helium-medium" }))
    assert_true(emitted ~= nil and emitted.currentModelId == "gemini-helium-medium", "init should emit current model")
    assert_true(#emitted.availableModels >= 3, "init must preserve cached availableModels instead of overwriting with 1 item")
  end)

  vim.fn.delete(tmp_dir, "rf")
  if not ok_run then
    error(err_run, 0)
  end
end)

run_test("session startup error cleans up subprocess without duplicate notices", function()
  local session_mod = require("buffer-chat.session")

  local s_err = session_mod.new("init_err", {
    name = "init_err",
    adapter = "codex",
    cmd = {
      "python3",
      "-u",
      "-c",
      "import json, sys; msg = json.loads(sys.stdin.readline()); print(json.dumps({'id':msg['id'],'error':{'code':-32022,'message':'Bad init'}}), flush=True); sys.stdin.read()",
    },
    cwd = root,
  })
  s_err:start()
  wait_for(function()
    return s_err.state == "error"
  end, 3000, "codex initialize error state")
  assert_true(not s_err.driver:is_running(), "driver should stop after init error")
  vim.wait(250, function()
    return false
  end, 20)
  local notices = {}
  for _, b in ipairs(s_err.blocks) do
    if b.kind == "notice" then
      notices[#notices + 1] = b.text
    end
  end
  assert_true(#notices == 1, "expected 1 notice on init error, got " .. tostring(#notices))
  assert_true(notices[1]:find("Bad init", 1, true) ~= nil, "notice missing init error text")
  assert_true(notices[1]:find("code=-32022", 1, true) ~= nil, "notice missing error code")

  local s_crash = session_mod.new("init_crash", {
    name = "init_crash",
    adapter = "codex",
    cmd = {
      "python3",
      "-u",
      "-c",
      "import sys; sys.stderr.write('boom_stderr\\n'); sys.stderr.flush(); sys.exit(2)",
    },
    cwd = root,
  })
  s_crash:start()
  wait_for(function()
    return s_crash.state == "error"
  end, 3000, "codex startup crash error state")
  vim.wait(200, function()
    return false
  end, 20)
  local crash_notices = {}
  for _, b in ipairs(s_crash.blocks) do
    if b.kind == "notice" then
      crash_notices[#crash_notices + 1] = b.text
    end
  end
  assert_true(#crash_notices == 1, "expected 1 notice on crash, got " .. tostring(#crash_notices))
  assert_true(crash_notices[1]:find("boom_stderr", 1, true) ~= nil, "crash notice should include stderr tail")
end)

run_test("debug log file records trace and redacts secrets", function()
  util.log("redact_check", {
    empty_obj = vim.empty_dict(),
    empty_arr = {},
    api_key = "secret123",
  })
  assert_true(vim.fn.filereadable(log_file) == 1, "log file should exist")
  local content = table.concat(vim.fn.readfile(log_file), "\n")
  assert_true(content:find("initialize", 1, true) ~= nil, "log should record initialize frame")
  assert_true(content:find('"empty_obj":{}', 1, true) ~= nil, "log should preserve empty_obj as {}")
  assert_true(content:find('"empty_arr":[]', 1, true) ~= nil, "log should preserve empty_arr as []")
  assert_true(content:find('"api_key":"[REDACTED]"', 1, true) ~= nil, "log should redact api_key")
  assert_true(content:find("secret123", 1, true) == nil, "log must not contain raw secret")
  os.remove(log_file)
end)

run_test("completion trigger parsing handles /, @, $, CJK offsets, and negatives", function()
  local completion = require("buffer-chat.completion")

  local t1 = completion.parse_trigger("/", 1, "claude")
  assert_true(t1 and t1.kind == "command" and t1.trigger == "/" and t1.query == "" and t1.start_col0 == 0, "bare slash trigger")

  local t2 = completion.parse_trigger("  /rev", 6, "agy")
  assert_true(t2 and t2.kind == "command" and t2.query == "rev" and t2.start_col0 == 2, "indented slash trigger")

  assert_true(completion.parse_trigger("/usr/bin", 8, "claude") == nil, "nested slash path should not trigger command")
  assert_true(completion.parse_trigger("see /etc", 8, "claude") == nil, "mid-line slash should not trigger command")
  assert_true(completion.parse_trigger("https://foo", 11, "claude") == nil, "URL should not trigger command")

  local t3 = completion.parse_trigger("check @lua/buf", 14, "agy")
  assert_true(t3 and t3.kind == "file" and t3.trigger == "@" and t3.query == "lua/buf" and t3.start_col0 == 6, "file trigger")

  local t4 = completion.parse_trigger("@lua/", 5, "claude")
  assert_true(t4 and t4.kind == "file" and t4.query == "lua/" and t4.start_col0 == 0, "@lua/ must stay in file mode")

  local cjk = "请看 @lua/view"
  local t5 = completion.parse_trigger(cjk, #cjk, "codex")
  assert_true(t5 and t5.kind == "file" and t5.query == "lua/view" and t5.start_col0 == #"请看 ", "CJK space @ offset mismatch")

  local cjk_tight = "看下@README"
  local t6 = completion.parse_trigger(cjk_tight, #cjk_tight, "agy")
  assert_true(t6 and t6.kind == "file" and t6.query == "README" and t6.start_col0 == #"看下", "CJK tight @ offset mismatch")

  assert_true(completion.parse_trigger("user@example.com", 16, "agy") == nil, "email should not trigger file completion")
  assert_true(completion.parse_trigger("@@foo", 5, "agy") == nil, "double @ should not trigger")

  local t7 = completion.parse_trigger("use $repo-ch", 12, "codex")
  assert_true(t7 and t7.kind == "skill" and t7.trigger == "$" and t7.query == "repo-ch" and t7.start_col0 == 4, "codex $ trigger")

  local cjk_dollar = "使用$pdf"
  local t8 = completion.parse_trigger(cjk_dollar, #cjk_dollar, "codex")
  assert_true(t8 and t8.kind == "skill" and t8.query == "pdf" and t8.start_col0 == #"使用", "CJK tight $ offset mismatch")

  assert_true(completion.parse_trigger("echo $HOME", 10, "claude") == nil, "$ must not trigger skill in claude")
  assert_true(completion.parse_trigger("echo $HOME", 10, "agy") == nil, "$ must not trigger skill in agy")
end)

run_test("completion discovers frontmatter, skills, commands, and respects precedence", function()
  local completion = require("buffer-chat.completion")
  local tmp = vim.fn.tempname()
  local orig_home = vim.env.HOME
  local fake_home = tmp .. "/home"
  local repo = tmp .. "/repo"
  local sub = repo .. "/sub"

  local function write_file(path, text)
    vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
    vim.fn.writefile(vim.split(text, "\n", { plain = true }), path)
  end

  write_file(repo .. "/.git/HEAD", "ref: refs/heads/main")
  write_file(sub .. "/.agents/skills/deploy/SKILL.md", table.concat({
    "---",
    "name: deploy",
    "description: >-",
    "  Workspace deploy",
    "  procedure.",
    "argument-hint: <env>",
    "---",
    "# Deploy",
  }, "\n"))
  write_file(fake_home .. "/.gemini/config/skills/deploy/SKILL.md", "---\nname: deploy\ndescription: Global shadowed\n---\n")
  write_file(fake_home .. "/.gemini/config/skills/helper/SKILL.md", '---\nname: helper\ndescription: "Global helper"\n---\n')
  write_file(repo .. "/.claude/commands/git/commit.md", "---\ndescription: Commit staged changes\nargument-hint: [msg]\n---\n")
  write_file(repo .. "/.claude/skills/lint/SKILL.md", "---\nname: lint\ndescription: Run linter\n---\n")
  write_file(fake_home .. "/.codex/prompts/explain.md", "---\ndescription: Explain code\n---\n")

  vim.env.HOME = fake_home
  completion.invalidate_cache()

  local ok, err = pcall(function()
    local agy_cmds = completion.get_command_entries({ adapter = "agy", cwd = sub, commands = {}, skills = {} })
    local by_name = {}
    for _, e in ipairs(agy_cmds) do
      by_name[e.name] = e
    end
    assert_true(by_name.deploy and by_name.deploy.description == "Workspace deploy procedure.", "agy workspace skill should override global")
    assert_true(by_name.deploy.argument_hint == "<env>", "frontmatter argument-hint parsed")
    assert_true(by_name.helper and by_name.helper.description == "Global helper", "agy global quoted skill parsed")

    local claude_cmds = completion.get_command_entries({
      adapter = "claude",
      cwd = repo,
      commands = {
        { name = "git:commit", description = "Dynamic CLI desc", source = "cli" },
      },
      skills = {},
    })
    local c_map = {}
    for _, e in ipairs(claude_cmds) do
      c_map[e.name] = e
    end
    assert_true(c_map["git:commit"] and c_map["git:commit"].description == "Dynamic CLI desc", "dynamic claude command must take precedence")
    assert_true(c_map.lint and c_map.lint.is_skill == true, "claude local skill discovered")

    local codex_cmds = completion.get_command_entries({ adapter = "codex", cwd = repo, commands = {}, skills = {} })
    local x_map = {}
    for _, e in ipairs(codex_cmds) do
      x_map[e.name] = e
    end
    assert_true(x_map["prompts:explain"] and x_map["prompts:explain"].description == "Explain code", "codex prompt discovered")
  end)

  vim.env.HOME = orig_home
  completion.invalidate_cache()
  vim.fn.delete(tmp, "rf")
  if not ok then
    error(err, 0)
  end
end)

run_test("codex skills/list, skills/changed, structured $skill turn/start, and blink source", function()
  local blink_src = require("buffer-chat.completion.blink")
  local completion = require("buffer-chat.completion")

  -- Mock blink.cmp registration
  local registered = { provider = nil, ft = nil }
  local orig_blink = package.loaded["blink.cmp"]
  package.loaded["blink.cmp"] = {
    add_source_provider = function(id, cfg)
      registered.provider = { id = id, cfg = cfg }
    end,
    add_filetype_source = function(ft, id)
      registered.ft = { ft = ft, id = id }
    end,
  }
  local reg_ok = blink_src.register()
  package.loaded["blink.cmp"] = orig_blink
  assert_true(reg_ok, "blink source registration should succeed when blink.cmp is loaded")
  assert_true(registered.provider and registered.provider.id == "buffer_chat" and registered.provider.cfg.min_keyword_length == 0, "provider config mismatch")
  assert_true(registered.ft and registered.ft.ft == "markdown" and registered.ft.id == "buffer_chat", "filetype registration mismatch")

  -- Regular markdown buffer must stay disabled
  local md_buf = vim.api.nvim_create_buf(true, true)
  vim.bo[md_buf].filetype = "markdown"
  vim.api.nvim_set_current_buf(md_buf)
  local src = blink_src.new()
  assert_true(src:enabled() == false, "blink source must be disabled outside buffer-chat")
  assert_true(vim.deep_equal(src:get_trigger_characters(), { "/", "@", "$" }), "unexpected trigger characters")

  -- Open codex session
  local v = bc.open({ provider = "mock_codex", cwd = root })
  wait_for(function()
    return v.session.state == "idle" and v.session.skills_loaded == true
  end, 5000, "codex skills/list loaded")

  -- Transcript area must keep source disabled
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  assert_true(src:enabled() == false, "blink source must be disabled in transcript area")

  -- Prompt area enables source and completes $skills
  v:focus_prompt(false)
  assert_true(src:enabled() == true, "blink source must be enabled in prompt area")
  local prompt_row = vim.api.nvim_win_get_cursor(0)[1]
  local skill_resp = nil
  src:get_completions({
    bufnr = v.buf,
    cursor = { prompt_row, 8 },
    line = "run $rep",
  }, function(r)
    skill_resp = r
  end)
  assert_true(skill_resp ~= nil, "skill completion should invoke callback synchronously")
  local labels = vim.tbl_map(function(i)
    return i.label
  end, skill_resp.items)
  assert_true(vim.tbl_contains(labels, "$repo-check"), "missing $repo-check completion")
  assert_true(not vim.tbl_contains(labels, "$disabled-skill"), "disabled skill must be filtered out")
  local rc_item = nil
  for _, i in ipairs(skill_resp.items) do
    if i.label == "$repo-check" then
      rc_item = i
    end
  end
  assert_true(rc_item.textEdit.newText == "$repo-check ", "skill insert text should include trailing space")
  assert_true(rc_item.textEdit.range.start.character == 4 and rc_item.textEdit.range["end"].character == 8, "skill textEdit range mismatch")
  assert_true(rc_item.documentation and rc_item.documentation.value:find("Verify repository tests", 1, true) ~= nil, "skill doc should use interface.shortDescription")

  -- Trigger skills/changed notification and confirm refresh
  v:clear_prompt()
  v:append_prompt_text("TRIGGER_SKILLS_CHANGED")
  v:submit()
  wait_for(function()
    for _, s in ipairs(v.session.skills) do
      if s.name == "reloaded-skill" then
        return true
      end
    end
    return false
  end, 5000, "codex skills/changed reload")

  -- Submit prompt with $repo-check and verify structured UserInput { type = "skill" } is sent
  v:clear_prompt()
  v:append_prompt_text("please use $repo-check now")
  v:submit()
  wait_for(function()
    return v.session.state == "idle" and buf_text(v.buf):find("Skills=repo-check:/tmp/skills/repo-check/SKILL.md", 1, true) ~= nil
  end, 5000, "codex structured skill input sent")

  -- Stale row inside transcript area must return empty completions
  local stale_resp = nil
  src:get_completions({
    bufnr = v.buf,
    cursor = { 1, 5 },
    line = "@READ",
  }, function(r)
    stale_resp = r
  end)
  assert_true(stale_resp ~= nil and #stale_resp.items == 0, "transcript row must return no completions")

  -- File @ completion with CJK prefix and open buffer boost
  local open_file = root .. "/README.md"
  local readme_buf = vim.fn.bufadd(open_file)
  vim.fn.bufload(readme_buf)
  vim.bo[readme_buf].buflisted = true
  completion.invalidate_cache(root)

  v:focus_prompt(false)
  prompt_row = vim.api.nvim_win_get_cursor(0)[1]
  local file_line = "请看 @READ"
  local file_resp = nil
  src:get_completions({
    bufnr = v.buf,
    cursor = { prompt_row, #file_line },
    line = file_line,
  }, function(r)
    file_resp = r
  end)
  wait_for(function()
    return file_resp ~= nil
  end, 5000, "async file completion")

  local readme_item = nil
  local lua_dir_item = nil
  for _, i in ipairs(file_resp.items) do
    if i.label == "@README.md" then
      readme_item = i
    elseif i.label == "@lua/" then
      lua_dir_item = i
    end
  end
  assert_true(readme_item ~= nil, "expected @README.md in file completions")
  assert_true(readme_item.detail == "buffer", "open buffer should be marked as buffer")
  assert_true(readme_item.sortText:sub(1, 2) == "0_", "open buffer should sort first")
  assert_true(readme_item.textEdit.range.start.character == #"请看 ", "file textEdit CJK start mismatch")
  assert_true(readme_item.textEdit.range["end"].character == #file_line, "file textEdit CJK end mismatch")
  assert_true(lua_dir_item ~= nil and lua_dir_item.detail == "dir", "expected @lua/ directory entry")

  vim.api.nvim_buf_delete(readme_buf, { force = true })
  vim.api.nvim_buf_delete(md_buf, { force = true })
  vim.api.nvim_buf_delete(v.buf, { force = true })
end)

run_test("claude dynamic commands and skills merge without losing metadata", function()
  local completion = require("buffer-chat.completion")
  local v = bc.open({ provider = "mock_claude", cwd = root })
  wait_for(function()
    return v.session.state == "idle" and #v.session.commands >= 2
  end, 5000, "claude initialize commands loaded")

  -- Trigger system.init containing slash_commands & skills
  v:append_prompt_text("Hello claude")
  v:submit()
  wait_for(function()
    return v.session.state == "idle" and #v.session.skills >= 1
  end, 5000, "claude system.init commands and skills loaded")

  local entries = completion.get_command_entries(v.session)
  local map = {}
  for _, e in ipairs(entries) do
    map[e.name] = e
  end
  assert_true(map.compact and map.compact.description == "Compact conversation history", "initialize description must be preserved")
  assert_true(map.compact.argument_hint == "[instructions]", "initialize argument_hint must be preserved")
  assert_true(map.review ~= nil, "missing review command")
  assert_true(map["extra-cmd"] ~= nil, "missing system.init slash command")
  assert_true(map["my-skill"] and map["my-skill"].is_skill == true, "missing system.init skill")

  local blink_src = require("buffer-chat.completion.blink")
  local src = blink_src.new()
  v:focus_prompt(false)
  local row = vim.api.nvim_win_get_cursor(0)[1]
  local resp = nil
  src:get_completions({ bufnr = v.buf, cursor = { row, 3 }, line = "/co" }, function(r)
    resp = r
  end)
  assert_true(resp ~= nil, "claude slash completion returned nil")
  local compact_item = nil
  for _, i in ipairs(resp.items) do
    if i.label == "/compact" then
      compact_item = i
    end
  end
  assert_true(compact_item ~= nil and compact_item.textEdit.newText == "/compact ", "compact item with arg hint should append space")
  assert_true(compact_item.labelDetails and compact_item.labelDetails.detail == " [instructions]", "labelDetails should include argument hint")

  vim.api.nvim_buf_delete(v.buf, { force = true })
end)

run_test("view locks history via dynamic modifiable while allowing programmatic updates", function()
  local v = bc.open({ provider = "mock_codex", cwd = root })
  wait_for(function()
    return v.session.state == "idle"
  end, 5000, "codex ready for modifiable test")

  -- Initially focused in prompt -> modifiable
  assert_true(vim.bo[v.buf].modifiable == true, "prompt area should be modifiable on open")

  -- Move cursor onto transcript, separator, and prompt header -> locked
  local sep_row = v:_get_sep_row()
  for _, row1 in ipairs({ 1, sep_row + 1, sep_row + 2 }) do
    vim.api.nvim_win_set_cursor(0, { row1, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = v.buf })
    assert_true(vim.bo[v.buf].modifiable == false, "row " .. tostring(row1) .. " should lock modifiable")
  end

  -- Normal-mode edits in history should be blocked
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  local before_line = vim.api.nvim_buf_get_lines(v.buf, 0, 1, false)[1]
  pcall(vim.cmd, "normal! dd")
  pcall(vim.cmd, "normal! x")
  local after_line = vim.api.nvim_buf_get_lines(v.buf, 0, 1, false)[1]
  assert_true(before_line == after_line, "history line should remain unchanged after dd/x")

  -- Programmatic writes while locked must succeed and preserve locked state
  v:append_prompt_text("queued text")
  assert_true(v:get_prompt_text() == "queued text", "append_prompt_text should work while history is locked")
  assert_true(vim.bo[v.buf].modifiable == false, "append_prompt_text should preserve modifiable=false")

  v:render_now()
  assert_true(vim.bo[v.buf].modifiable == false, "render_now should preserve modifiable=false when cursor is in history")

  v:clear_prompt()
  assert_true(v:get_prompt_text() == "", "clear_prompt should work while history is locked")
  assert_true(vim.bo[v.buf].modifiable == false, "clear_prompt should preserve modifiable=false")

  -- Cross-buffer append_prompt_text while locked must also succeed and keep lock
  local other_buf = vim.api.nvim_create_buf(true, true)
  vim.api.nvim_set_current_buf(other_buf)
  v:append_prompt_text("@README.md")
  assert_true(v:get_prompt_text() == "@README.md", "cross-buffer append_prompt_text should succeed")
  assert_true(vim.bo[v.buf].modifiable == false, "cross-buffer append should preserve modifiable=false")

  -- Returning to chat buffer on history keeps lock; pressing `i` jumps to prompt, unlocks, and allows typing
  vim.api.nvim_set_current_buf(v.buf)
  assert_true(vim.bo[v.buf].modifiable == false, "BufEnter on history should stay locked")
  v:focus_prompt(true)
  assert_true(vim.bo[v.buf].modifiable == true, "focus_prompt(true) should unlock modifiable")
  vim.cmd("stopinsert")

  -- Verify `i` keymap from history jumps to prompt, unlocks, and inserts text
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  vim.api.nvim_exec_autocmds("CursorMoved", { buffer = v.buf })
  assert_true(vim.bo[v.buf].modifiable == false, "moving back to history should lock modifiable")
  local i_keys = vim.api.nvim_replace_termcodes("i!", true, false, true)
  vim.api.nvim_feedkeys(i_keys, "x", false)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "x", false)
  assert_true(vim.bo[v.buf].modifiable == true, "keymap i from history should leave cursor in prompt unlocked")
  assert_true(v:get_prompt_text() == "@README.md!", "keymap i from history should append to prompt, got: " .. tostring(v:get_prompt_text()))

  -- Also verify focus_prompt(false) unlocks from history
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  vim.api.nvim_exec_autocmds("CursorMoved", { buffer = v.buf })
  assert_true(vim.bo[v.buf].modifiable == false, "moving back to history should lock modifiable again")
  v:focus_prompt(false)
  assert_true(vim.bo[v.buf].modifiable == true, "focus_prompt(false) should unlock modifiable")

  vim.api.nvim_buf_delete(other_buf, { force = true })
  vim.api.nvim_buf_delete(v.buf, { force = true })
end)

run_test("view guards prompt header, separator, and history against prompt boundary edits", function()
  local orig_bs = vim.o.backspace
  vim.o.backspace = "indent,eol,start"
  local v = bc.open({ provider = "mock_codex", cwd = root })

  local ok, err = pcall(function()
    wait_for(function()
      return v.session.state == "idle"
    end, 5000, "codex ready for boundary guard test")

    v:append_prompt_text("hello")
    local function reset_and_check(keys, expected_prompt, label)
      v:focus_prompt(false)
      local sep_row = v:_get_sep_row()
      vim.api.nvim_win_set_cursor(0, { sep_row + 3, 0 })
      vim.api.nvim_exec_autocmds("CursorMoved", { buffer = v.buf })
      assert_true(vim.bo[v.buf].modifiable == true, label .. ": prompt should start modifiable")

      vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "x", false)
      wait_for(function()
        return not v._restore_pending
      end, 1000, label .. ": restore pending cleared")

      local cur_sep = v:_get_sep_row()
      local hdr = vim.api.nvim_buf_get_lines(v.buf, cur_sep + 1, cur_sep + 2, false)[1]
      assert_true(hdr == render.PROMPT_HEADER, label .. ": prompt header corrupted: " .. tostring(hdr))
      assert_true(vim.api.nvim_buf_get_lines(v.buf, cur_sep, cur_sep + 1, false)[1] == render.SEPARATOR, label .. ": separator missing")
      assert_true(v:get_prompt_text() == expected_prompt, label .. ": expected prompt '" .. expected_prompt .. "', got '" .. v:get_prompt_text() .. "'")
      assert_true(vim.api.nvim_win_get_cursor(0)[1] == cur_sep + 3, label .. ": cursor should be on prompt line")
      assert_true(vim.bo[v.buf].modifiable == true, label .. ": prompt should remain modifiable after restore")
    end

    reset_and_check("i<BS><Esc>", "hello", "BS at col 0")
    reset_and_check("i<C-w><Esc>", "hello", "C-w at col 0")
    reset_and_check("i<C-u><Esc>", "hello", "C-u at col 0")
    reset_and_check("dk", "hello", "dk from prompt")
    reset_and_check("d2k", "hello", "d2k from prompt")
    reset_and_check("Vkd", "hello", "Vkd from prompt")
    reset_and_check("dgg", "hello", "dgg from prompt")
    reset_and_check("dd", "", "dd single prompt line")

    -- Normal editing inside prompt still works
    v:append_prompt_text("abc")
    v:focus_prompt(false)
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("a<BS>d<Esc>", true, false, true), "x", false)
    assert_true(v:get_prompt_text() == "abd", "normal prompt edit broken: " .. tostring(v:get_prompt_text()))

    -- Prompt text must not be parsed as a Markdown blockquote (@markup.quote)
    local ok_parser, parser = pcall(vim.treesitter.get_parser, v.buf, "markdown")
    if ok_parser and parser then
      vim.treesitter.start(v.buf, "markdown")
      parser:parse()
      local cur_sep = v:_get_sep_row()
      local captures = vim.treesitter.get_captures_at_pos(v.buf, cur_sep + 2, 0)
      for _, c in ipairs(captures) do
        assert_true(c.capture ~= "markup.quote", "prompt text should not inherit markup.quote capture")
      end
    end
  end)

  vim.o.backspace = orig_bs
  if v and vim.api.nvim_buf_is_valid(v.buf) then
    vim.api.nvim_buf_delete(v.buf, { force = true })
  end
  if not ok then
    error(err, 0)
  end
end)

run_test("resumed codex, claude, and agy sessions enforce history lock and boundary guard", function()
  local orig_bs = vim.o.backspace
  vim.o.backspace = "indent,eol,start"

  local function find_row1(buf, needle)
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    for i, line in ipairs(lines) do
      if line:find(needle, 1, true) then
        return i
      end
    end
    return nil
  end

  local function assert_history_locked_and_guarded(v, label, history_needles, draft)
    local sep_row = v:_get_sep_row()
    for _, needle in ipairs(history_needles) do
      local r1 = find_row1(v.buf, needle)
      assert_true(r1 ~= nil and r1 <= sep_row, label .. ": missing history line '" .. needle .. "'")
      local before = vim.api.nvim_buf_get_lines(v.buf, r1 - 1, r1, false)[1]
      vim.api.nvim_win_set_cursor(0, { r1, 0 })
      vim.api.nvim_exec_autocmds("CursorMoved", { buffer = v.buf })
      assert_true(vim.bo[v.buf].modifiable == false, label .. ": history '" .. needle .. "' should be locked")
      pcall(vim.cmd, "normal! dd")
      pcall(vim.cmd, "normal! x")
      local after = vim.api.nvim_buf_get_lines(v.buf, r1 - 1, r1, false)[1]
      assert_true(before == after, label .. ": history '" .. needle .. "' should survive dd/x")
    end

    for _, row1 in ipairs({ sep_row + 1, sep_row + 2 }) do
      vim.api.nvim_win_set_cursor(0, { row1, 0 })
      vim.api.nvim_exec_autocmds("CursorMoved", { buffer = v.buf })
      assert_true(vim.bo[v.buf].modifiable == false, label .. ": boundary row " .. tostring(row1) .. " should be locked")
    end

    -- Pressing `i` from locked history jumps to prompt, unlocks, and allows typing
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = v.buf })
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("i" .. draft .. "<Esc>", true, false, true), "x", false)
    assert_true(vim.bo[v.buf].modifiable == true, label .. ": prompt should unlock via i")
    assert_true(v:get_prompt_text() == draft, label .. ": draft mismatch after typing, got '" .. v:get_prompt_text() .. "'")

    -- Prompt text must not inherit Markdown blockquote highlight
    local ok_parser, parser = pcall(vim.treesitter.get_parser, v.buf, "markdown")
    if ok_parser and parser then
      vim.treesitter.start(v.buf, "markdown")
      parser:parse()
      local cur_sep = v:_get_sep_row()
      for _, c in ipairs(vim.treesitter.get_captures_at_pos(v.buf, cur_sep + 2, 0)) do
        assert_true(c.capture ~= "markup.quote", label .. ": prompt text should not have markup.quote")
      end
    end

    -- Boundary-crossing edits from prompt must preserve history, separator, prompt header, and draft
    for _, keys in ipairs({ "i<BS><Esc>", "dk", "dgg" }) do
      v:focus_prompt(false)
      local cur_sep = v:_get_sep_row()
      vim.api.nvim_win_set_cursor(0, { cur_sep + 3, 0 })
      vim.api.nvim_exec_autocmds("CursorMoved", { buffer = v.buf })
      vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "x", false)
      wait_for(function()
        return not v._restore_pending
      end, 1000, label .. ": restore after " .. keys)
      local s = v:_get_sep_row()
      assert_true(vim.api.nvim_buf_get_lines(v.buf, s, s + 1, false)[1] == render.SEPARATOR, label .. ": separator missing after " .. keys)
      assert_true(vim.api.nvim_buf_get_lines(v.buf, s + 1, s + 2, false)[1] == render.PROMPT_HEADER, label .. ": prompt header missing after " .. keys)
      assert_true(v:get_prompt_text() == draft, label .. ": draft lost after " .. keys)
      for _, needle in ipairs(history_needles) do
        assert_true(buf_text(v.buf):find(needle, 1, true) ~= nil, label .. ": history '" .. needle .. "' lost after " .. keys)
      end
      assert_true(vim.bo[v.buf].modifiable == true, label .. ": prompt should stay modifiable after " .. keys)
    end

    -- dd on the single prompt line keeps prompt header and an editable empty line
    v:focus_prompt(false)
    local cur_sep = v:_get_sep_row()
    vim.api.nvim_win_set_cursor(0, { cur_sep + 3, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = v.buf })
    vim.api.nvim_feedkeys("dd", "x", false)
    wait_for(function()
      return not v._restore_pending
    end, 1000, label .. ": restore after dd")
    local s = v:_get_sep_row()
    assert_true(vim.api.nvim_buf_get_lines(v.buf, s + 1, s + 2, false)[1] == render.PROMPT_HEADER, label .. ": prompt header missing after dd")
    assert_true(v:get_prompt_text() == "", label .. ": prompt should be empty after dd")
    assert_true(vim.bo[v.buf].modifiable == true, label .. ": empty prompt should remain modifiable after dd")
  end

  local views = {}
  local ok, err = pcall(function()
    -- 1. Codex resume: lock cursor in history BEFORE replay completes
    local v_codex = bc.open({ provider = "mock_codex", cwd = root, load_session_id = "codex-saved-1" })
    views[#views + 1] = v_codex
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = v_codex.buf })
    assert_true(vim.bo[v_codex.buf].modifiable == false, "codex resume: history should lock before replay finishes")
    wait_for(function()
      return v_codex.session.state == "idle"
        and v_codex.session.session_id == "codex-saved-1"
        and buf_text(v_codex.buf):find("Old answer", 1, true) ~= nil
    end, 5000, "codex resume replay while locked")
    assert_true(vim.bo[v_codex.buf].modifiable == false, "codex resume: replay should keep modifiable=false while cursor is in history")
    assert_history_locked_and_guarded(v_codex, "codex resume", { "Old question", "Old answer" }, "follow-up")

    -- Invoking :BufferChatResume from a locked history line resumes in the same buffer cleanly
    local old_codex_buf = v_codex.buf
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = v_codex.buf })
    assert_true(vim.bo[v_codex.buf].modifiable == false, "precondition: cursor on locked history")
    vim.cmd("BufferChatResume mock_codex codex-saved-1")
    local v_cmd = require("buffer-chat.view").get(vim.api.nvim_get_current_buf())
    assert_true(v_cmd == v_codex and v_cmd.buf == old_codex_buf, ":BufferChatResume should resume in the current buffer")
    wait_for(function()
      return v_cmd.session.state == "idle" and buf_text(v_cmd.buf):find("Old answer", 1, true) ~= nil
    end, 5000, "cmd resume codex ready")
    assert_true(vim.bo[v_cmd.buf].modifiable == true, ":BufferChatResume should leave prompt modifiable")

    -- 2. Claude resume: verify new turn locks history and guards boundary
    local v_claude = bc.open({ provider = "mock_claude", cwd = root, load_session_id = "claude-saved-1" })
    views[#views + 1] = v_claude
    wait_for(function()
      return v_claude.session.state == "idle" and v_claude.session.session_id == "claude-saved-1"
    end, 5000, "claude resume ready")
    assert_true(vim.bo[v_claude.buf].modifiable == true, "claude resume: prompt should start modifiable")
    v_claude:append_prompt_text("Hello claude")
    v_claude:submit()
    wait_for(function()
      return v_claude.session.state == "idle" and buf_text(v_claude.buf):find("Claude reply done!", 1, true) ~= nil
    end, 5000, "claude resume turn finished")
    assert_history_locked_and_guarded(v_claude, "claude resume", { "Hello claude", "Claude reply done!" }, "next")

    -- 3. Agy resume: verify new turn locks history and guards boundary
    local v_agy = bc.open({ provider = "mock_agy", cwd = root, load_session_id = "agy-saved-1" })
    views[#views + 1] = v_agy
    wait_for(function()
      return v_agy.session.state == "idle" and v_agy.session.session_id == "agy-saved-1"
    end, 5000, "agy resume ready")
    assert_true(vim.bo[v_agy.buf].modifiable == true, "agy resume: prompt should start modifiable")
    v_agy:append_prompt_text("Hello agy")
    v_agy:submit()
    wait_for(function()
      return v_agy.session.state == "idle" and buf_text(v_agy.buf):find("Done!", 1, true) ~= nil
    end, 5000, "agy resume turn finished")
    assert_history_locked_and_guarded(v_agy, "agy resume", { "Hello agy", "Done!" }, "next")
  end)

  vim.o.backspace = orig_bs
  for _, v in ipairs(views) do
    if v and vim.api.nvim_buf_is_valid(v.buf) then
      vim.api.nvim_buf_delete(v.buf, { force = true })
    end
  end
  if not ok then
    error(err, 0)
  end
end)

run_test("agy list_sessions invokes conversations list, parses rows newest-first, and surfaces errors", function()
  local agy_driver = drivers.get("agy")
  local tmp_dir = vim.fn.tempname()
  vim.fn.mkdir(tmp_dir, "p")
  local ok_run, err_run = pcall(function()
    local fake_agy = tmp_dir .. "/fake-agy"
    vim.fn.writefile({
      "#!/usr/bin/env python3",
      "import os, sys",
      "assert sys.argv[1:] == ['conversations', 'list', '--sort', 'age', '--limit', '0'], f'unexpected args: {sys.argv[1:]}'",
      "mode = os.environ.get('FAKE_AGY_MODE', 'list')",
      "if mode == 'empty':",
      "    print('No saved conversations found.')",
      "elif mode == 'fail':",
      "    sys.stderr.write('boom list error\\n')",
      "    sys.exit(2)",
      "else:",
      "    print('Saved conversations: 3 (total 4.0 MB)')",
      "    print('')",
      "    print('ID                                    SIZE      MODIFIED          STATUS  TITLE')",
      "    print('eb661e45-a42e-49af-9fd6-bc8583707f4a  2.2 MB    2026-12-17 08:12  idle    Older Conversation')",
      "    print('02b13f37-a6e0-46c1-abb3-adf9f6cca733  2.6 MB    2026-12-19 19:59  running Newest Conversation')",
      "    print('b07ff317-2425-424e-ae9b-910912890447  480.0 KB  2026-12-18 20:41  idle    ')",
      "    print('')",
      "    print('Showing 3 of 3 conversations (use --limit 0 to show all).')",
    }, fake_agy)
    vim.fn.setfperm(fake_agy, "rwxr-xr-x")

    -- List mode
    local list_err, list_items
    agy_driver.list_sessions({ cmd = { fake_agy }, env = { FAKE_AGY_MODE = "list" } }, root, function(e, s)
      list_err = e or false
      list_items = s
    end)
    wait_for(function()
      return list_err ~= nil
    end, 5000, "agy list_sessions list mode")
    assert_true(list_err == false, "unexpected agy list_sessions error: " .. tostring(list_err))
    assert_true(#list_items == 3, "expected 3 agy sessions, got " .. tostring(#list_items))
    assert_true(list_items[1].session_id == "02b13f37-a6e0-46c1-abb3-adf9f6cca733", "newest session should sort first")
    assert_true(list_items[1].title == "Newest Conversation", "newest title mismatch: " .. tostring(list_items[1].title))
    assert_true(list_items[1].updated_at == "2026-12-19 19:59", "newest updated_at mismatch")
    assert_true(list_items[1].cwd == root, "cwd mismatch")
    assert_true(list_items[2].session_id == "b07ff317-2425-424e-ae9b-910912890447", "second session id mismatch")
    assert_true(list_items[2].title == "b07ff317-2425-424e-ae9b-910912890447", "empty title should fall back to id")
    assert_true(list_items[3].session_id == "eb661e45-a42e-49af-9fd6-bc8583707f4a", "oldest session should sort last")

    -- Empty mode
    local empty_err, empty_items
    agy_driver.list_sessions({ cmd = { fake_agy }, env = { FAKE_AGY_MODE = "empty" } }, root, function(e, s)
      empty_err = e or false
      empty_items = s
    end)
    wait_for(function()
      return empty_err ~= nil
    end, 5000, "agy list_sessions empty mode")
    assert_true(empty_err == false and #empty_items == 0, "empty output should return 0 sessions")

    -- Error mode
    local fail_err
    agy_driver.list_sessions({ cmd = { fake_agy }, env = { FAKE_AGY_MODE = "fail" } }, root, function(e)
      fail_err = e
    end)
    wait_for(function()
      return fail_err ~= nil
    end, 5000, "agy list_sessions fail mode")
    assert_true(fail_err.message:find("boom list error", 1, true) ~= nil, "error should include stderr: " .. tostring(fail_err.message))
  end)

  vim.fn.delete(tmp_dir, "rf")
  if not ok_run then
    error(err_run, 0)
  end
end)

run_test("agy resume replays local transcript history and locks it", function()
  local tmp_home = vim.fn.tempname()
  local orig_home = vim.env.HOME
  local logs_full = tmp_home .. "/.gemini/antigravity-cli/brain/agy-replay-1/.system_generated/logs"
  local logs_compact = tmp_home .. "/.gemini/antigravity-cli/brain/agy-replay-compact/.system_generated/logs"
  vim.fn.mkdir(logs_full, "p")
  vim.fn.mkdir(logs_compact, "p")

  vim.fn.writefile({
    vim.json.encode({
      step_index = 0,
      source = "USER_EXPLICIT",
      type = "USER_INPUT",
      status = "DONE",
      content = "<USER_REQUEST>\nCheck the README\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\nlocal time\n</ADDITIONAL_METADATA>",
    }),
    vim.json.encode({
      step_index = 1,
      source = "MODEL",
      type = "PLANNER_RESPONSE",
      status = "DONE",
      thinking = "Need to inspect README\nand run a quick command.",
      tool_calls = {
        { name = "read_file", args = { Path = '"/tmp/README.md"' } },
        { name = "run_command", args = { CommandLine = '"false"', WaitMsBeforeAsync = "5000" } },
      },
    }),
    vim.json.encode({
      step_index = 2,
      source = "MODEL",
      type = "GENERIC",
      status = "DONE",
      exit_code = 0,
      content = "README body line",
    }),
    vim.json.encode({
      step_index = 3,
      source = "MODEL",
      type = "GENERIC",
      status = "DONE",
      exit_code = 1,
      content = "command failed output",
    }),
    vim.json.encode({
      step_index = 4,
      source = "MODEL",
      type = "PLANNER_RESPONSE",
      status = "DONE",
      content = "All done reviewing README.",
    }),
  }, logs_full .. "/transcript_full.jsonl")

  vim.fn.writefile({
    vim.json.encode({
      step_index = 0,
      source = "USER_EXPLICIT",
      type = "USER_INPUT",
      status = "DONE",
      content = "<USER_REQUEST>\nFallback question\n</USER_REQUEST>",
    }),
    vim.json.encode({
      step_index = 1,
      source = "MODEL",
      type = "PLANNER_RESPONSE",
      status = "DONE",
      content = "Fallback answer",
    }),
  }, logs_compact .. "/transcript.jsonl")

  vim.env.HOME = tmp_home
  local views = {}
  local ok_run, err_run = pcall(function()
    local v1 = bc.open({ provider = "mock_agy", cwd = root, load_session_id = "agy-replay-1" })
    views[#views + 1] = v1
    wait_for(function()
      return v1.session.state == "idle" and v1.session.session_id == "agy-replay-1"
    end, 5000, "agy replay ready")

    local text = buf_text(v1.buf)
    assert_true(text:find("Check the README", 1, true) ~= nil, "replayed user message missing")
    assert_true(text:find("<USER_REQUEST>", 1, true) == nil, "USER_REQUEST tag should be stripped")
    assert_true(text:find("ADDITIONAL_METADATA", 1, true) == nil, "ADDITIONAL_METADATA should be stripped")
    assert_true(text:find("▸ Thought %(2 lines%)") ~= nil, "replayed thought missing")
    assert_true(text:find("▸ %[completed%] read_file /tmp/README%.md") ~= nil, "replayed read_file tool call missing")
    assert_true(text:find("▸ %[failed%] run_command: false") ~= nil, "replayed failed run_command status mismatch")
    assert_true(text:find("All done reviewing README.", 1, true) ~= nil, "replayed assistant reply missing")

    -- Expand replayed tool call and confirm decoded args & output
    for _, b in ipairs(v1.session.blocks) do
      if b.kind == "tool_call" and b.title == "read_file /tmp/README.md" then
        v1.session:toggle_block(b.id)
      end
    end
    local expanded = buf_text(v1.buf)
    assert_true(expanded:find('"Path":"/tmp/README.md"', 1, true) ~= nil, "replayed tool args should be decoded:\n" .. expanded)
    assert_true(expanded:find("README body line", 1, true) ~= nil, "replayed tool output missing")

    -- Replayed history must be locked while prompt remains editable
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = v1.buf })
    assert_true(vim.bo[v1.buf].modifiable == false, "replayed history should be locked")
    v1:focus_prompt(false)
    assert_true(vim.bo[v1.buf].modifiable == true, "prompt should remain editable")

    -- Fallback to transcript.jsonl when transcript_full.jsonl is absent
    local v2 = bc.open({ provider = "mock_agy", cwd = root, load_session_id = "agy-replay-compact" })
    views[#views + 1] = v2
    wait_for(function()
      return v2.session.state == "idle"
    end, 5000, "agy fallback replay ready")
    local t2 = buf_text(v2.buf)
    assert_true(t2:find("Fallback question", 1, true) ~= nil and t2:find("Fallback answer", 1, true) ~= nil, "compact transcript fallback failed")

    -- Missing local transcript emits info notice rather than error
    local v3 = bc.open({ provider = "mock_agy", cwd = root, load_session_id = "agy-no-transcript" })
    views[#views + 1] = v3
    wait_for(function()
      return v3.session.state == "idle"
    end, 5000, "agy missing transcript ready")
    local t3 = buf_text(v3.buf)
    assert_true(t3:find("No local transcript found", 1, true) ~= nil, "missing transcript should emit info notice")
    assert_true(t3:find("Error:", 1, true) == nil, "missing transcript must not emit Error notice")
  end)

  vim.env.HOME = orig_home
  for _, v in ipairs(views) do
    if v and vim.api.nvim_buf_is_valid(v.buf) then
      vim.api.nvim_buf_delete(v.buf, { force = true })
    end
  end
  vim.fn.delete(tmp_home, "rf")
  if not ok_run then
    error(err_run, 0)
  end
end)

run_test("model_label omits effort, select_config avoids nil, and last selected model persists", function()
  local state_mod = require("buffer-chat.state")
  local agy_driver = drivers.get("agy")
  local tmp_state = vim.fn.tempname()
  vim.fn.mkdir(tmp_state, "p")
  local orig_stdpath = vim.fn.stdpath
  vim.fn.stdpath = function(what)
    if what == "state" then
      return tmp_state
    end
    return orig_stdpath(what)
  end
  state_mod._reset_cache()

  local orig_select = vim.ui.select
  local ok_run, err_run = pcall(function()
    -- agy _build_models falls back to first available model when state.model is nil
    local d = agy_driver.new({
      cmd = { "agy" },
      cwd = root,
      provider_cfg = { mode = "auto" },
    })
    d._available_models = {
      { modelId = "gemini-4-neon-high", name = "Gemini Neon (High)" },
      { modelId = "gemini-helium-medium", name = "Gemini Helium (Medium)" },
    }
    local built = d:_build_models()
    assert_true(built ~= nil and built.currentModelId == "gemini-4-neon-high", "expected fallback to first model, got " .. tostring(built and built.currentModelId))

    -- Persist and restore last selected model per provider
    assert_true(state_mod.get_last_model("agy_test_persist") == nil, "expected nil before first selection")
    state_mod.set_last_model("agy_test_persist", "gemini-helium-medium")
    state_mod._reset_cache()
    assert_true(state_mod.get_last_model("agy_test_persist") == "gemini-helium-medium", "last model should persist across cache reset")

    -- Session.new applies saved last model when provider_cfg.model is omitted
    local session_mod = require("buffer-chat.session")
    local s1 = session_mod.new("agy_test_persist", {
      name = "agy_test_persist",
      adapter = "agy",
      cmd = { "agy" },
      cwd = root,
      provider_cfg = { mode = "auto" },
    })
    assert_true(s1.driver._state.model == "gemini-helium-medium", "session should inherit last selected model")

    -- Explicit provider_cfg.model overrides saved last model
    local s2 = session_mod.new("agy_test_persist", {
      name = "agy_test_persist",
      adapter = "agy",
      cmd = { "agy" },
      cwd = root,
      provider_cfg = { mode = "auto", model = "claude-sonnet-5-5" },
    })
    assert_true(s2.driver._state.model == "claude-sonnet-5-5", "explicit model must override saved last model")

    -- select_config formats nil currentValue as "default", not "nil", and agy omits separate Effort
    local formatted = nil
    local agy_ids = {}
    vim.ui.select = function(items, opts, on_choice)
      for _, item in ipairs(items) do
        agy_ids[#agy_ids + 1] = item.id
        if item.id == "model" then
          formatted = opts.format_item(item)
        end
      end
      on_choice(nil)
    end
    local v = bc.open({ provider = "mock_agy", cwd = root })
    wait_for(function()
      return v.session.state == "idle"
    end, 5000, "mock_agy ready")
    v.session.models = {
      currentModelId = nil,
      availableModels = {
        { modelId = "gemini-4-neon-high", name = "Gemini Neon (High)" },
      },
    }
    v:select_config()
    vim.api.nvim_buf_delete(v.buf, { force = true })
    assert_true(formatted == "Model = default", "expected 'Model = default', got: " .. tostring(formatted))
    assert_true(#agy_ids == 2 and agy_ids[1] == "mode" and agy_ids[2] == "model", "expected agy config options to be mode and model only, got: " .. table.concat(agy_ids, ", "))
  end)

  vim.ui.select = orig_select
  vim.fn.stdpath = orig_stdpath
  state_mod._reset_cache()
  vim.fn.delete(tmp_state, "rf")
  if not ok_run then
    error(err_run, 0)
  end
end)

run_test("builtin CLI commands are completed and /model /effort trigger BufferChatConfig list", function()
  local completion = require("buffer-chat.completion")

  -- Completion includes built-in commands for agy, claude, codex without overriding dynamic ones
  for _, adapter in ipairs({ "agy", "claude", "codex" }) do
    local entries = completion.get_command_entries({
      adapter = adapter,
      cwd = root,
      commands = { { name = "model", description = "Dynamic model cmd", source = "cli" } },
      skills = {},
    })
    local by_name = {}
    for _, e in ipairs(entries) do
      assert_true(by_name[e.name] == nil, adapter .. " duplicate command entry: " .. tostring(e.name))
      by_name[e.name] = e
    end
    assert_true(by_name.model and by_name.model.description == "Dynamic model cmd", adapter .. " dynamic /model should override builtin")
    assert_true(by_name.effort ~= nil and by_name.effort.scope == "builtin", adapter .. " should include builtin /effort")
    assert_true(by_name.mode ~= nil and by_name.mode.scope == "builtin", adapter .. " should include builtin /mode")
    assert_true(by_name.help ~= nil and by_name.help.scope == "builtin", adapter .. " should include builtin /help")
  end

  local orig_select = vim.ui.select
  local orig_stdpath = vim.fn.stdpath
  local state_mod = require("buffer-chat.state")
  local tmp_state = vim.fn.tempname()
  vim.fn.mkdir(tmp_state, "p")
  vim.fn.stdpath = function(what)
    if what == "state" then
      return tmp_state
    end
    return orig_stdpath(what)
  end
  state_mod._reset_cache()

  local views = {}
  local ok_run, err_run = pcall(function()
    -- On agy (no separate effort option), both /model and /effort open the Model list directly
    local v_agy = bc.open({ provider = "mock_agy", cwd = root })
    views[#views + 1] = v_agy
    wait_for(function()
      return v_agy.session.state == "idle"
    end, 5000, "mock_agy ready for slash commands")
    v_agy.session.models = {
      currentModelId = "gemini-4-neon-high",
      availableModels = {
        { modelId = "gemini-4-neon-high", name = "Gemini Neon (High)" },
        { modelId = "gemini-helium-medium", name = "Gemini Helium (Medium)" },
      },
    }

    local calls = {}
    vim.ui.select = function(items, opts, on_choice)
      calls[#calls + 1] = { prompt = opts.prompt, items = items }
      on_choice(nil)
    end

    local block_count_before = #v_agy.session.blocks
    v_agy:clear_prompt()
    v_agy:append_prompt_text("/model")
    v_agy:submit()
    assert_true(#calls == 1, "expected /model to open vim.ui.select once, got " .. tostring(#calls))
    assert_true(calls[1].prompt:find("^Model ") ~= nil, "expected Model picker, got: " .. tostring(calls[1].prompt))
    assert_true(#calls[1].items == 2, "expected 2 model choices")
    assert_true(v_agy:get_prompt_text() == "", "/model should clear prompt")
    assert_true(#v_agy.session.blocks == block_count_before, "/model must not send a prompt block")

    v_agy:append_prompt_text("/effort")
    v_agy:submit()
    assert_true(#calls == 2, "expected /effort on agy to open vim.ui.select")
    assert_true(calls[2].prompt:find("^Model ") ~= nil, "expected /effort on agy to fall back to Model picker, got: " .. tostring(calls[2].prompt))
    assert_true(#v_agy.session.blocks == block_count_before, "/effort must not send a prompt block")

    -- On agy, /model <exact-value> applies directly without opening picker
    local applied_model = nil
    local orig_apply_model = v_agy.session.apply_model
    v_agy.session.apply_model = function(_, model_id)
      applied_model = model_id
    end
    v_agy:append_prompt_text("/model gemini-helium-medium")
    v_agy:submit()
    v_agy.session.apply_model = orig_apply_model
    assert_true(#calls == 2, "/model <exact-value> should apply directly without picker")
    assert_true(applied_model == "gemini-helium-medium", "expected direct apply of gemini-helium-medium, got " .. tostring(applied_model))

    -- On claude (has separate thought_level option), /effort opens Effort list directly
    local v_claude = bc.open({ provider = "mock_claude", cwd = root })
    views[#views + 1] = v_claude
    wait_for(function()
      return v_claude.session.state == "idle"
    end, 5000, "mock_claude ready for slash commands")
    v_claude:append_prompt_text("/effort")
    v_claude:submit()
    assert_true(#calls == 3, "expected /effort on claude to open vim.ui.select")
    assert_true(calls[3].prompt:find("^Effort ") ~= nil, "expected Effort picker on claude, got: " .. tostring(calls[3].prompt))
  end)

  vim.ui.select = orig_select
  vim.fn.stdpath = orig_stdpath
  state_mod._reset_cache()
  for _, v in ipairs(views) do
    if v and vim.api.nvim_buf_is_valid(v.buf) then
      vim.api.nvim_buf_delete(v.buf, { force = true })
    end
  end
  vim.fn.delete(tmp_state, "rf")
  if not ok_run then
    error(err_run, 0)
  end
end)

run_test("/clear starts a new session and clears Neovim buffer transcript", function()
  local view = bc.open({ provider = "mock_codex", cwd = root })
  local ok_run, err_run = pcall(function()
    wait_for(function()
      return view.session.state == "idle"
    end, 5000, "codex session ready")

    local old_session = view.session
    local old_session_id = old_session.session_id

    view:clear_prompt()
    view:append_prompt_text("remember secret word pineapple")
    view:submit()
    wait_for(function()
      return view.session.state == "idle" and #view.session.blocks >= 2
    end, 5000, "first turn completed")

    local buf_before = buf_text(view.buf)
    assert_true(buf_before:find("pineapple", 1, true) ~= nil, "expected previous prompt in buffer before /clear")

    view.session.title = "Old Conversation"
    view.session.usage = { used = 123, size = 1000 }

    -- Simulate a window scrolled down before /clear (topline within the cleared buffer line count)
    vim.api.nvim_win_set_height(0, 12)
    for i = 1, 8 do
      table.insert(view.session.blocks, { id = "scroll_" .. i, kind = "assistant", text = "scroll line " .. i })
    end
    view:render_now()
    view:focus_prompt(false)
    vim.fn.winrestview({ topline = 4 })
    assert_true(vim.fn.winsaveview().topline > 1, "expected window scrolled down before /clear")

    -- Run /clear
    view:clear_prompt()
    view:append_prompt_text("/clear")
    view:submit()

    assert_true(vim.fn.winsaveview().topline == 1, "/clear should scroll window to top (topline == 1)")

    assert_true(view.session ~= old_session, "/clear should replace the session instance")
    assert_true(old_session.state == "stopped", "/clear should stop the old session")
    assert_true(#view.session.blocks == 0, "/clear should clear session blocks")
    assert_true(view.session.title == nil, "/clear should reset session title")
    assert_true(view.session.usage == nil, "/clear should reset session usage")
    assert_true(view:get_prompt_text() == "", "/clear should clear the prompt")

    local buf_after_immediate = buf_text(view.buf)
    assert_true(buf_after_immediate:find("pineapple", 1, true) == nil, "/clear should clear previous prompt from buffer")
    assert_true(buf_after_immediate:find("Old Conversation", 1, true) == nil, "/clear should clear old title from buffer")
    assert_true(buf_after_immediate:find("/clear", 1, true) == nil, "/clear should not be appended as a chat message")

    wait_for(function()
      return view.session.state == "idle" and view.session.session_id ~= nil
    end, 5000, "new codex session ready after /clear")

    assert_true(view.session.session_id ~= nil, "new session should have a session_id")
    assert_true(#view.session.blocks == 0, "new session should start with empty blocks")

    -- Stale callbacks from old session must not leak into the cleared view/session
    old_session:add_notice("error", "stale error from old session")
    local buf_after_stale = buf_text(view.buf)
    assert_true(buf_after_stale:find("stale error", 1, true) == nil, "stale old session notice must not leak into cleared buffer")

    local _ = old_session_id
  end)

  if view and vim.api.nvim_buf_is_valid(view.buf) then
    vim.api.nvim_buf_delete(view.buf, { force = true })
  end
  if not ok_run then
    error(err_run, 0)
  end
end)

run_test("BufferChatResume in non-chat buffer selects provider then session and reuses current buffer", function()
  local target_buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(target_buf)

  local orig_select = vim.ui.select
  local orig_list_sessions = drivers.get("codex").list_sessions
  local select_prompts = {}
  local selected_provider_items = nil

  drivers.get("codex").list_sessions = function(_, _, cb)
    cb(nil, {
      { session_id = "codex-saved-1", title = "Saved Codex Chat", cwd = root, updated_at = "2026-12-23" },
    })
  end

  vim.ui.select = function(items, opts, on_choice)
    select_prompts[#select_prompts + 1] = opts and opts.prompt or ""
    if #select_prompts == 1 then
      selected_provider_items = items
      on_choice("mock_codex")
    elseif #select_prompts == 2 then
      on_choice(items[1])
    else
      on_choice(nil)
    end
  end

  local ok_run, err_run = pcall(function()
    vim.cmd("BufferChatResume")
    assert_true(#select_prompts == 2, "expected provider select then session select, got " .. tostring(#select_prompts))
    assert_true(type(selected_provider_items) == "table" and vim.tbl_contains(selected_provider_items, "mock_codex"), "provider picker should include mock_codex")
    assert_true(select_prompts[1]:lower():find("provider", 1, true) ~= nil, "first prompt should select provider")
    assert_true(select_prompts[2]:lower():find("session", 1, true) ~= nil, "second prompt should select session")

    assert_true(vim.api.nvim_get_current_buf() == target_buf, "BufferChatResume should reuse current buffer without opening a new one")
    local v = require("buffer-chat.view").get(target_buf)
    assert_true(v ~= nil, "target buffer should now host the resumed buffer-chat view")
    wait_for(function()
      return v.session.state == "idle"
        and v.session.session_id == "codex-saved-1"
        and buf_text(target_buf):find("Old answer", 1, true) ~= nil
    end, 5000, "non-chat BufferChatResume replay ready")
  end)

  vim.ui.select = orig_select
  drivers.get("codex").list_sessions = orig_list_sessions
  if vim.api.nvim_buf_is_valid(target_buf) then
    vim.api.nvim_buf_delete(target_buf, { force = true })
  end
  if not ok_run then
    error(err_run, 0)
  end
end)

run_test("agy live step_update captures thought variants and failed tool calls", function()
  local agy_driver = drivers.get("agy")
  local events = {}
  local d = agy_driver.new({
    cmd = { "agy" },
    cwd = root,
    provider_cfg = { mode = "auto" },
    on_event = function(ev)
      events[#events + 1] = ev
    end,
  })

  -- 1. Full thinking field without thinking_delta
  d:_on_line(vim.json.encode({
    event = "step_update",
    step_update = {
      step_index = 1,
      state = "DONE",
      step_type = "planner_response",
      thinking = "Inspecting workspace first.\n",
    },
  }))

  -- 2. Streamed thinking_delta followed by full thinking on the same step (must not duplicate)
  d:_on_line(vim.json.encode({
    event = "step_update",
    step_update = {
      step_index = 2,
      state = "ACTIVE",
      step_type = "planner_response",
      thinking_delta = "Streamed thought",
    },
  }))
  d:_on_line(vim.json.encode({
    event = "step_update",
    step_update = {
      step_index = 2,
      state = "DONE",
      step_type = "planner_response",
      thinking = "Streamed thought",
    },
  }))

  -- 3. Thought step_type using text_delta (must route to thought_delta, not assistant_delta)
  d:_on_line(vim.json.encode({
    event = "step_update",
    step_update = {
      step_index = 3,
      state = "ACTIVE",
      step_type = "thought",
      text_delta = "Step-typed thought",
    },
  }))

  -- 4. Failed tool call via tool_info.exit_code (state=DONE)
  d:_on_line(vim.json.encode({
    event = "step_update",
    step_update = {
      step_index = 4,
      state = "DONE",
      step_type = "run_command",
      tool_info = {
        name = "run_command",
        parameters = { CommandLine = "ls /missing" },
        exit_code = 1,
        output = "No such file",
      },
    },
  }))

  -- 5. Failed tool call via lowercase status="error" without tool_name on second update (preserve title)
  d:_on_line(vim.json.encode({
    event = "step_update",
    step_update = {
      step_index = 5,
      state = "ACTIVE",
      tool_info = {
        name = "read_file",
        parameters = { Path = root .. "/missing.lua" },
      },
    },
  }))
  d:_on_line(vim.json.encode({
    event = "step_update",
    step_update = {
      step_index = 5,
      status = "error",
      error = "file not found",
    },
  }))

  -- 6. Empty string error must NOT mark tool call as failed
  d:_on_line(vim.json.encode({
    event = "step_update",
    step_update = {
      step_index = 6,
      state = "DONE",
      tool_info = {
        name = "read_file",
        parameters = { Path = root .. "/README.md" },
        error = "",
        output = "ok",
      },
    },
  }))

  local thoughts = {}
  local assistants = {}
  local tools = {}
  for _, ev in ipairs(events) do
    if ev.type == "thought_delta" then
      thoughts[#thoughts + 1] = ev.text
    elseif ev.type == "assistant_delta" then
      assistants[#assistants + 1] = ev.text
    elseif ev.type == "tool_call" then
      tools[#tools + 1] = ev
    end
  end

  assert_true(#thoughts == 3, "expected 3 thought events without duplication, got " .. tostring(#thoughts))
  assert_true(thoughts[1] == "Inspecting workspace first.", "full thinking mismatch: " .. tostring(thoughts[1]))
  assert_true(thoughts[2] == "Streamed thought", "streamed thought mismatch: " .. tostring(thoughts[2]))
  assert_true(thoughts[3] == "Step-typed thought", "step_type=thought mismatch: " .. tostring(thoughts[3]))
  assert_true(#assistants == 0, "thought step_type must not leak into assistant_delta")

  local by_id = {}
  for _, t in ipairs(tools) do
    by_id[t.id] = by_id[t.id] or {}
    for k, v in pairs(t) do
      if v ~= nil then
        by_id[t.id][k] = v
      end
    end
  end
  assert_true(by_id.step_4 and by_id.step_4.status == "failed", "exit_code=1 tool call should be marked failed")
  assert_true(by_id.step_4.raw_output == "No such file", "exit_code=1 output should be preserved")
  assert_true(by_id.step_5 and by_id.step_5.status == "failed", "lowercase status=error should mark failed")
  assert_true(by_id.step_5.title == "read_file missing.lua", "title should be preserved on follow-up update, got: " .. tostring(by_id.step_5.title))
  assert_true(by_id.step_5.raw_output == "file not found", "error output should be preserved")
  assert_true(by_id.step_6 and by_id.step_6.status == "completed", "empty error string must not mark tool call failed")
end)

run_test("render highlights shell commands and file paths accurately", function()
  local fake_session = {
    provider_name = "mock_agy",
    title = nil,
    state = "idle",
    blocks = {
      {
        id = "b1",
        kind = "tool_call",
        tool_call_id = "tc1",
        title = "run_command: git status -sb",
        tool_kind = "execute",
        status = "completed",
      },
      {
        id = "b2",
        kind = "tool_call",
        tool_call_id = "tc2",
        title = "ls -la",
        tool_kind = "execute",
        status = "failed",
      },
      {
        id = "b3",
        kind = "tool_call",
        tool_call_id = "tc3",
        title = "read_file lua/buffer-chat/render.lua:L1-L20",
        tool_kind = "read",
        status = "completed",
        expanded = true,
        locations = {
          { path = "lua/buffer-chat/render.lua", line = 1 },
          { path = "lua/buffer-chat/view.lua" },
        },
      },
      {
        id = "b4",
        kind = "permission",
        perm_state = "pending",
        tool_call = { title = "Command: pytest -q" },
        options = { { optionId = "allow", name = "Allow", kind = "allow_once" } },
      },
    },
  }

  local lines, hls = render.build_transcript(fake_session)
  local found = {}
  for _, h in ipairs(hls) do
    if h.col_end ~= -1 then
      local line = lines[h.row + 1] or ""
      local slice = line:sub(h.col_start + 1, h.col_end)
      found[h.hl_group .. ":" .. slice] = true
    end
  end

  assert_true(found["BufferChatShell:git status -sb"], "expected BufferChatShell on agy run_command")
  assert_true(found["BufferChatShell:ls -la"], "expected BufferChatShell on codex execute command")
  assert_true(found["BufferChatPath:lua/buffer-chat/render.lua:L1-L20"], "expected BufferChatPath on read_file title")
  assert_true(found["BufferChatPath:lua/buffer-chat/render.lua:1"], "expected BufferChatPath on first files: location")
  assert_true(found["BufferChatPath:lua/buffer-chat/view.lua"], "expected BufferChatPath on second files: location")
  assert_true(found["BufferChatShell:pytest -q"], "expected BufferChatShell on permission command title")
end)

run_test("BufferChatResume does not hijack nofile/plugin buffers like snacks_dashboard", function()
  local dash_buf = vim.api.nvim_create_buf(false, true)
  vim.bo[dash_buf].buftype = "nofile"
  vim.bo[dash_buf].filetype = "snacks_dashboard"
  vim.api.nvim_set_current_buf(dash_buf)

  local v = bc.open({ provider = "mock_codex", cwd = root, buf = dash_buf, load_session_id = "codex-saved-1" })
  assert_true(v ~= nil, "view should open")
  assert_true(v.buf ~= dash_buf, "should create a new buffer instead of hijacking nofile/snacks_dashboard buffer")
  assert_true(vim.api.nvim_get_current_buf() == v.buf, "window should switch to the new chat buffer")
  assert_true(vim.bo[dash_buf].filetype == "snacks_dashboard", "original dashboard buffer filetype must be untouched")

  wait_for(function()
    return v.session.state == "idle"
  end, 5000, "resumed session ready")

  vim.api.nvim_buf_delete(v.buf, { force = true })
  if vim.api.nvim_buf_is_valid(dash_buf) then
    vim.api.nvim_buf_delete(dash_buf, { force = true })
  end
end)

print(string.format("\nSummary: %d passed, %d failed", passed, failed))
if failed > 0 then
  vim.cmd("cq 1")
end
