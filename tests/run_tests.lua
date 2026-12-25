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
    assert_true(agy_res.cmd[1] == "agy" and agy_res.cmd[2] == "acp" and agy_res.cmd[3] == "--stdio", "agy base cmd mismatch")
    assert_true(not vim.tbl_contains(agy_res.cmd, "-p"), "agy acp must not pass -p")
    assert_true(vim.tbl_contains(agy_res.cmd, "--sandbox"), "agy sandbox flag missing")
    assert_true(vim.tbl_contains(agy_res.cmd, "--agent") and vim.tbl_contains(agy_res.cmd, "reviewer"), "agy agent flag missing")
    assert_true(vim.tbl_contains(agy_res.cmd, "--add-dir") and vim.tbl_contains(agy_res.cmd, "/tmp/extra"), "agy add-dir flag missing")
    assert_true(agy_res.provider_cfg.mode == "accept-edits", "agy mode should be preserved in provider_cfg for ACP")
    assert_true(agy_res.provider_cfg.model == "gemini-4-neon", "agy model should be preserved in provider_cfg for ACP")
    assert_true(agy_res.provider_cfg.effort == "high", "agy effort should be preserved in provider_cfg for ACP")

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

  -- Permission request flow (manual response with auto_prompt_permissions disabled)
  local cfg_mod = require("buffer-chat.config")
  local orig_auto_perm = cfg_mod.options.auto_prompt_permissions
  cfg_mod.options.auto_prompt_permissions = false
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
  cfg_mod.options.auto_prompt_permissions = orig_auto_perm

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

  -- Permission request (manual allow_always with auto_prompt_permissions disabled)
  local cfg_mod = require("buffer-chat.config")
  local orig_auto_perm = cfg_mod.options.auto_prompt_permissions
  cfg_mod.options.auto_prompt_permissions = false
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
  cfg_mod.options.auto_prompt_permissions = orig_auto_perm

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

run_test("agy acp lifecycle: streaming, diff, usage, permission, question, cancel", function()
  local v = bc.open({ provider = "mock_agy", cwd = root })
  wait_for(function()
    return v.session.state == "idle"
  end, 5000, "agy ready")
  assert_true(v.session:mode_label() == "auto", "agy new session should default permission mode to auto, got " .. tostring(v.session:mode_label()))

  v:append_prompt_text("Hello agy")
  v:submit()
  wait_for(function()
    return v.session.state == "idle" and buf_text(v.buf):find("Done!", 1, true) ~= nil
  end, 5000, "agy turn finished")

  local text = buf_text(v.buf)
  assert_true(v.session.session_id == "agy-conv-1", "agy sessionId should populate session_id")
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
  assert_true(expanded_agy:find("+local x = 1", 1, true) ~= nil, "expanded write_file should include added line:\n" .. expanded_agy)
  v.session:toggle_block(write_blk_id)
  assert_true(v.session.usage ~= nil and v.session.usage.used == 250, "agy usage mismatch")
  assert_true(v.session.usage.size == 200000 and v.session.usage.cost == 0.015, "agy usage size/cost mismatch")

  -- In-place mode / model / effort switches without restarting process
  v.session:apply_mode("accept-edits")
  v.session:apply_model("gemini-helium-medium")
  v.session:apply_config_option("thought_level", "low")
  wait_for(function()
    return v.session:mode_label() == "accept-edits" and v.session.models.currentModelId == "gemini-helium-medium"
  end, 3000, "agy mode and model switched in-place")

  -- Permission request over ACP (auto-pops up when in the chat buffer)
  local orig_select = vim.ui.select
  local perm_select_calls = 0
  local perm_prompt_seen = nil
  vim.ui.select = function(items, opts, on_choice)
    perm_select_calls = perm_select_calls + 1
    perm_prompt_seen = opts and opts.prompt or nil
    on_choice(items[1])
  end
  v:clear_prompt()
  v:append_prompt_text("TRIGGER_PERM")
  v:submit()
  wait_for(function()
    return v.session.state == "idle" and buf_text(v.buf):find("Permission:selected:allow_once", 1, true) ~= nil
  end, 5000, "agy permission auto-resolved in current buffer")
  vim.ui.select = orig_select
  assert_true(perm_select_calls == 1, "expected permission auto-popup select to fire once, got " .. tostring(perm_select_calls))
  assert_true(type(perm_prompt_seen) == "string" and perm_prompt_seen:find("^Permission: ") ~= nil, "unexpected permission prompt: " .. tostring(perm_prompt_seen))

  -- Question request over ACP (auto-pops up when in the chat buffer)
  local select_calls = 0
  vim.ui.select = function(items, _, on_choice)
    select_calls = select_calls + 1
    on_choice(items[2])
  end
  v:clear_prompt()
  v:append_prompt_text("TRIGGER_QUESTION")
  v:submit()
  wait_for(function()
    return v.session.state == "idle" and buf_text(v.buf):find("Answer:blue", 1, true) ~= nil
  end, 5000, "agy question auto-resolved in current buffer")
  vim.ui.select = orig_select
  assert_true(select_calls == 1, "expected auto-popup select to fire once, got " .. tostring(select_calls))

  -- Elicitation form request over ACP (single-select, multi-select, boolean, integer, optional string)
  local orig_input = vim.ui.input
  local elicit_select_step = 0
  local elicit_input_step = 0
  vim.ui.select = function(items, _, on_choice)
    elicit_select_step = elicit_select_step + 1
    if elicit_select_step == 1 then
      -- style: pick Detailed (2)
      on_choice(items[2])
    elseif elicit_select_step == 2 then
      -- tasks multi-select: toggle Coding (1)
      on_choice(items[1])
    elseif elicit_select_step == 3 then
      -- tasks multi-select: toggle Docs (3)
      on_choice(items[3])
    elseif elicit_select_step == 4 then
      -- tasks multi-select: Done (last item)
      on_choice(items[#items])
    elseif elicit_select_step == 5 then
      -- confirm boolean: No (false) (2)
      on_choice(items[2])
    else
      on_choice(nil)
    end
  end
  vim.ui.input = function(_, on_confirm)
    elicit_input_step = elicit_input_step + 1
    if elicit_input_step == 1 then
      -- retries integer
      on_confirm("3")
    else
      -- optional note: empty skips optional key
      on_confirm("")
    end
  end
  v:clear_prompt()
  v:append_prompt_text("TRIGGER_ELICITATION")
  v:submit()
  wait_for(function()
    return v.session.state == "idle" and buf_text(v.buf):find("Elicitation:accept:", 1, true) ~= nil
  end, 5000, "agy elicitation auto-resolved")
  vim.ui.select = orig_select
  vim.ui.input = orig_input
  local elicit_text = buf_text(v.buf)
  assert_true(
    elicit_text:find('Elicitation:accept:{"confirm": false, "retries": 3, "style": "detailed", "tasks": ["code", "docs"]}', 1, true) ~= nil,
    "unexpected elicitation response:\n" .. elicit_text
  )

  -- Question does NOT auto-popup when user is in another buffer, then resolves manually
  local other_buf = vim.api.nvim_create_buf(false, true)
  local bg_select_calls = 0
  vim.ui.select = function(items, _, on_choice)
    bg_select_calls = bg_select_calls + 1
    on_choice(items[1])
  end
  v:clear_prompt()
  v:append_prompt_text("TRIGGER_QUESTION")
  v:submit()
  vim.api.nvim_set_current_buf(other_buf)
  wait_for(function()
    return v.session.state == "permission" and #v.session.pending_permissions == 1
  end, 5000, "agy background question pending without auto-popup")
  vim.wait(80, function()
    return false
  end, 20)
  assert_true(bg_select_calls == 0, "question should not auto-popup while in another buffer")
  permission.respond(v.session, "select")
  wait_for(function()
    return v.session.state == "idle" and buf_text(v.buf):find("Answer:red", 1, true) ~= nil
  end, 5000, "agy background question resolved manually")
  vim.ui.select = orig_select
  vim.api.nvim_set_current_buf(v.buf)
  vim.api.nvim_buf_delete(other_buf, { force = true })

  -- Cancel via session/cancel notification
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
  assert_true(v.session.driver:is_running(), "agy ACP process should stay alive after cancel")
  assert_true(buf_text(v.buf):find("Error:", 1, true) == nil, "agy cancel should not emit error notice:\n" .. buf_text(v.buf))

  vim.api.nvim_buf_delete(v.buf, { force = true })
end)

run_test("commands and plugin entrypoint load cleanly", function()
  dofile(root .. "/plugin/buffer-chat.lua")
  local global_cmds = vim.api.nvim_get_commands({})
  local buf_only = {
    "BufferChatSend",
    "BufferChatStop",
    "BufferChatConfig",
    "BufferChatRef",
  }
  local removed = {
    "BufferChatMode",
    "BufferChatModel",
    "BufferChatCancel",
    "BufferChatApprove",
  }
  for _, name in ipairs({ "BufferChat", "BufferChatResume", "BufferChatLog" }) do
    assert_true(global_cmds[name] ~= nil, "missing global command: " .. name)
  end
  for _, name in ipairs(buf_only) do
    assert_true(global_cmds[name] == nil, "command should be buffer-local only: " .. name)
  end
  for _, name in ipairs(removed) do
    assert_true(global_cmds[name] == nil, name .. " should be removed")
  end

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
  for _, name in ipairs(removed) do
    assert_true(chat_cmds[name] == nil, name .. " should be removed from chat buffer")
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

    -- Verify cached models are preserved when session/new returns no models
    local d = agy_driver.new({
      cmd = { fake_agy },
      cwd = root,
      provider_cfg = { mode = "auto", model = "gemini-helium-medium" },
    })
    local built = d:_build_models()
    assert_true(built ~= nil and built.currentModelId == "gemini-helium-medium", "build_models should preserve selected model")
    assert_true(#built.availableModels >= 3, "build_models must preserve cached availableModels instead of overwriting with 1 item")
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

run_test("agy list_sessions calls ACP session/list and sorts newest-first", function()
  local agy_driver = drivers.get("agy")
  local list_err, list_items
  agy_driver.list_sessions({ cmd = { "python3", "-u", root .. "/tests/mock_cli_servers.py", "agy" } }, root, function(e, s)
    list_err = e or false
    list_items = s
  end)
  wait_for(function()
    return list_err ~= nil
  end, 5000, "agy list_sessions acp")
  assert_true(list_err == false, "unexpected agy list_sessions error: " .. tostring(list_err))
  assert_true(#list_items == 2, "expected 2 agy sessions, got " .. tostring(#list_items))
  assert_true(list_items[1].session_id == "agy-new", "newest session should sort first")
  assert_true(list_items[1].title == "Newest", "newest title mismatch")
  assert_true(list_items[1].updated_at == "2026-12-19 19:59", "newest updated_at mismatch")
  assert_true(list_items[2].session_id == "agy-old", "oldest session should sort last")
end)

run_test("agy resume uses ACP session/load and replays history locked", function()
  local v = bc.open({ provider = "mock_agy", cwd = root, load_session_id = "agy-replay-1" })
  wait_for(function()
    return v.session.state == "idle" and v.session.session_id == "agy-replay-1"
  end, 5000, "agy replay ready")

  local text = buf_text(v.buf)
  assert_true(text:find("Old agy prompt", 1, true) ~= nil, "replayed user message missing")
  assert_true(text:find("Old agy answer", 1, true) ~= nil, "replayed assistant reply missing")

  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  vim.api.nvim_exec_autocmds("CursorMoved", { buffer = v.buf })
  assert_true(vim.bo[v.buf].modifiable == false, "replayed history should be locked")
  v:focus_prompt(false)
  assert_true(vim.bo[v.buf].modifiable == true, "prompt should remain editable")

  vim.api.nvim_buf_delete(v.buf, { force = true })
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
    for _, opt in ipairs(v.session.config_options or {}) do
      if opt.id == "model" then
        opt.currentValue = nil
      end
    end
    v:select_config()
    vim.api.nvim_buf_delete(v.buf, { force = true })
    assert_true(formatted == "Model = default", "expected 'Model = default', got: " .. tostring(formatted))
    assert_true(#agy_ids == 3 and vim.tbl_contains(agy_ids, "mode") and vim.tbl_contains(agy_ids, "model") and vim.tbl_contains(agy_ids, "thought_level"), "expected agy ACP config options to include mode, model, and thought_level, got: " .. table.concat(agy_ids, ", "))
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
    assert_true(calls[2].prompt:find("^Thinking Level ") ~= nil or calls[2].prompt:find("^Effort ") ~= nil, "expected Thinking Level / Effort picker on agy ACP, got: " .. tostring(calls[2].prompt))
    assert_true(#v_agy.session.blocks == block_count_before, "/effort must not send a prompt block")

    -- On agy, /model <exact-value> applies directly without opening picker
    local applied_model = nil
    local orig_apply_model = v_agy.session.apply_model
    local orig_apply_opt = v_agy.session.apply_config_option
    v_agy.session.apply_model = function(_, model_id)
      applied_model = model_id
    end
    v_agy.session.apply_config_option = function(_, cid, val)
      if cid == "model" then
        applied_model = val
      end
    end
    v_agy:append_prompt_text("/model gemini-helium-medium")
    v_agy:submit()
    v_agy.session.apply_model = orig_apply_model
    v_agy.session.apply_config_option = orig_apply_opt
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

run_test("agy acp notifications handle thoughts, tools, plan, commands, and usage", function()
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

  d:_on_notification("session/update", {
    update = { sessionUpdate = "agent_thought_chunk", content = { type = "text", text = "Thinking first." } },
  })
  d:_on_notification("session/update", {
    update = {
      sessionUpdate = "tool_call",
      toolCallId = "tc-1",
      title = "run_command: ls",
      kind = "execute",
      status = "in_progress",
      _meta = { parentToolCallId = "tc-parent" },
    },
  })
  d:_on_notification("session/update", {
    update = {
      sessionUpdate = "tool_call_update",
      toolCallId = "tc-1",
      status = "failed",
      rawOutput = "No such file",
    },
  })
  d:_on_notification("session/update", {
    update = {
      sessionUpdate = "plan",
      entries = { { content = "Step A", status = "completed" } },
    },
  })
  d:_on_notification("session/update", {
    update = {
      sessionUpdate = "available_commands_update",
      availableCommands = { { name = "review", description = "Review changes" } },
    },
  })
  d:_on_notification("session/update", {
    update = {
      sessionUpdate = "usage_update",
      used = 150,
      size = 200000,
      cost = { amount = 0.015, currency = "USD" },
    },
  })

  local found_thought, found_tool_start, found_tool_fail, found_plan, found_cmds, found_usage = false, false, false, false, false, false
  for _, e in ipairs(events) do
    if e.type == "thought_delta" and e.text == "Thinking first." then
      found_thought = true
    elseif e.type == "tool_call" and e.id == "tc-1" and e.status == "in_progress" and e.parent_id == "tc-parent" then
      found_tool_start = true
    elseif e.type == "tool_call" and e.id == "tc-1" and e.status == "failed" and e.raw_output == "No such file" then
      found_tool_fail = true
    elseif e.type == "plan" and e.entries[1].status == "completed" then
      found_plan = true
    elseif e.type == "commands" and e.commands[1].name == "review" then
      found_cmds = true
    elseif e.type == "usage" and e.used == 150 and e.size == 200000 and e.cost == 0.015 then
      found_usage = true
    end
  end
  assert_true(found_thought, "agy ACP thought missing")
  assert_true(found_tool_start and found_tool_fail, "agy ACP tool_call lifecycle missing")
  assert_true(found_plan, "agy ACP plan missing")
  assert_true(found_cmds, "agy ACP commands missing")
  assert_true(found_usage, "agy ACP usage missing")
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

run_test("toggling tool block keeps cursor in place even when transcript bottom is visible", function()
  local v = bc.open({ provider = "mock_codex", cwd = root })
  assert_true(v ~= nil, "view should open")

  wait_for(function()
    return v.session.state == "idle" and v.session.session_id == "codex-thread-1"
  end, 5000, "codex session ready")

  v:append_prompt_text("Hello codex")
  v:submit()
  wait_for(function()
    return v.session.state == "idle" and buf_text(v.buf):find("Done!", 1, true) ~= nil
  end, 5000, "codex turn finished")

  -- Find the collapsed command tool_call range
  local cmd_range = nil
  for _, r in ipairs(v._ranges) do
    local line = vim.api.nvim_buf_get_lines(v.buf, r.start_row, r.start_row + 1, false)[1] or ""
    if r.collapsible and line:find("ls %-la") then
      cmd_range = r
      break
    end
  end
  assert_true(cmd_range ~= nil, "expected collapsible ls -la tool block range")

  local hdr_row1 = cmd_range.start_row + 1
  local target_col = 4
  vim.api.nvim_win_set_cursor(0, { hdr_row1, target_col })

  -- Verify precondition: bottom of transcript is visible (at_bottom = true)
  local win = vim.api.nvim_get_current_win()
  local orig_lines = vim.o.lines
  vim.o.lines = 60
  vim.cmd("redraw")
  local sep_row = v:_get_sep_row()
  local last_vis = vim.fn.line("w$", win) - 1
  assert_true(last_vis >= math.max(0, sep_row - 2), string.format("expected transcript bottom to be visible (last_vis=%d, sep_row=%d)", last_vis, sep_row))

  -- Expand the tool block
  assert_true(v:toggle_block_at_cursor() == true, "expand should succeed")
  local after_expand = vim.api.nvim_win_get_cursor(0)
  assert_true(
    after_expand[1] == hdr_row1 and after_expand[2] == target_col,
    string.format("cursor moved on expand: expected {%d, %d}, got {%d, %d}", hdr_row1, target_col, after_expand[1], after_expand[2])
  )
  local expand_line = vim.api.nvim_buf_get_lines(v.buf, after_expand[1] - 1, after_expand[1], false)[1] or ""
  assert_true(expand_line:find("▾ %[completed%] ls %-la") ~= nil, "cursor should remain on expanded header line: " .. expand_line)

  -- Collapse the tool block from its header line
  assert_true(v:toggle_block_at_cursor() == true, "collapse should succeed")
  local after_collapse = vim.api.nvim_win_get_cursor(0)
  assert_true(
    after_collapse[1] == hdr_row1 and after_collapse[2] == target_col,
    string.format("cursor moved on collapse: expected {%d, %d}, got {%d, %d}", hdr_row1, target_col, after_collapse[1], after_collapse[2])
  )

  vim.o.lines = orig_lines
  vim.api.nvim_buf_delete(v.buf, { force = true })
end)

run_test("agent output fixes: diff, fences, ANSI, UTF-8, pretty_json, raw_output, thinking", function()
  -- ANSI stripping
  assert_true(util.strip_ansi("\27[32mOK\27[0m done") == "OK done", "strip_ansi should remove CSI colors")

  -- UTF-8 safe truncation + omitted line count
  local cn = "你好世界测试文本一二三四"
  local cut, was_cut = util.truncate_chars(cn, 4)
  assert_true(was_cut and cut == "你好世界", "truncate_chars should cut cleanly on UTF-8 boundary: " .. tostring(cut))
  local tlines, ttrunc, omitted = util.truncate_text("l1\nl2\nl3\nl4\nl5", 2, 100)
  assert_true(ttrunc and #tlines == 2 and omitted == 3, "truncate_text should report omitted lines")

  -- Pretty JSON
  local pj = util.pretty_json({ b = 1, a = { 2, 3 }, e = vim.empty_dict() })
  assert_true(pj:find("\n", 1, true) ~= nil, "pretty_json should be multiline")
  assert_true(pj:find('"a": [', 1, true) ~= nil and pj:find('"e": {}', 1, true) ~= nil, "pretty_json should preserve arrays and empty dicts:\n" .. pj)

  -- Dynamic fence, raw unified diff, raw_output alongside diff, exit_code, Thinking...
  local fake_session = {
    provider_name = "test",
    state = "thinking",
    blocks = {
      {
        id = "u1",
        kind = "user",
        text = "run edit",
      },
    },
  }
  local think_lines = render.build_transcript(fake_session)
  local think_text = table.concat(think_lines, "\n")
  assert_true(think_text:find("Thinking...", 1, true) ~= nil, "should show Thinking... placeholder before first assistant output")

  fake_session.state = "idle"
  fake_session.blocks[#fake_session.blocks + 1] = {
    id = "t1",
    kind = "tool_call",
    tool_call_id = "t1",
    title = "File changes",
    tool_kind = "edit",
    status = "failed",
    exit_code = 1,
    expanded = true,
    content = {
      {
        type = "diff",
        path = "a.lua",
        diff = "--- a.lua\n+++ a.lua\n@@ -1 +1 @@\n-old\n+new",
      },
    },
    raw_output = "\27[31merror:\27[0m patch failed\n```lua\nlocal x = 1\n```",
  }
  fake_session.blocks[#fake_session.blocks + 1] = {
    id = "t2",
    kind = "tool_call",
    tool_call_id = "t2",
    title = "run_command: ls",
    tool_kind = "execute",
    status = "failed",
    exit_code = 2,
    expanded = false,
    raw_output = "line1\nline2\nline3",
  }

  local lines = render.build_transcript(fake_session)
  local txt = table.concat(lines, "\n")
  assert_true(txt:find("+new", 1, true) ~= nil and txt:find("+ +new", 1, true) == nil, "raw unified diff must not be double-prefixed:\n" .. txt)
  assert_true(txt:find("error: patch failed", 1, true) ~= nil, "raw_output must render even when diff content is present:\n" .. txt)
  assert_true(txt:find("\27[31m", 1, true) == nil, "ANSI escapes must be stripped from tool output")
  assert_true(txt:find("````text", 1, true) ~= nil, "nested triple backticks should use 4-backtick outer fence:\n" .. txt)
  assert_true(txt:find("▸ [failed] run_command: ls (exit 2, 3 lines)", 1, true) ~= nil, "collapsed header should show exit code and line count:\n" .. txt)

  local full = table.concat(render.build_tool_full_output(fake_session.blocks[2]), "\n")
  assert_true(full:find("## Content", 1, true) ~= nil and full:find("## Output", 1, true) ~= nil, "build_tool_full_output should include full sections")
end)

run_test("render supports winbar cost, compaction divider, subagent prefix, question card, and media content", function()
  local fake_session = {
    provider_name = "mock_claude",
    title = nil,
    state = "permission",
    usage = { used = 2000, size = 100000, cost = 0.0042 },
    model_label = function() return "Sonnet" end,
    mode_label = function() return "manual" end,
    blocks = {
      { id = "n1", kind = "notice", level = "info", tag = "compaction", text = "Context compacted (from 50.0k tokens)" },
      { id = "a1", kind = "assistant", text = "Subagent output", parent_id = "task_1" },
      {
        id = "t1",
        kind = "tool_call",
        tool_call_id = "t1",
        title = "read_file img",
        status = "completed",
        expanded = true,
        content = {
          { type = "content", content = { type = "image", media_type = "image/png" } },
          { type = "content", content = { type = "resource", uri = "file:///tmp/a.txt" } },
        },
      },
      {
        id = "q1",
        kind = "permission",
        is_question = true,
        perm_state = "pending",
        tool_call = { title = "Pick mode" },
        questions = {
          {
            id = "mode",
            question = "Which approach?",
            options = {
              { label = "Fast", description = "Minimal changes", value = "fast" },
              { label = "Full", value = "full" },
            },
          },
        },
      },
    },
  }
  local wb = render.build_winbar(fake_session)
  assert_true(wb:find("$0.0042", 1, true) ~= nil, "winbar should include formatted cost: " .. wb)
  local txt = table.concat(render.build_transcript(fake_session), "\n")
  assert_true(txt:find("─── Context compacted (from 50.0k tokens) ───", 1, true) ~= nil, "compaction divider missing:\n" .. txt)
  assert_true(txt:find("  │ Subagent output", 1, true) ~= nil, "subagent prefix missing:\n" .. txt)
  assert_true(txt:find("[image: image/png]", 1, true) ~= nil, "image placeholder missing:\n" .. txt)
  assert_true(txt:find("[resource: file:///tmp/a.txt]", 1, true) ~= nil, "resource placeholder missing:\n" .. txt)
  assert_true(txt:find("### Question", 1, true) ~= nil and txt:find("Which approach?", 1, true) ~= nil, "question card missing:\n" .. txt)
end)

run_test("codex driver handles exitCode, turn diff, compaction, mcp progress, collab item, and requestUserInput", function()
  local events = {}
  local drv = drivers.get("codex").new({
    cwd = root,
    provider_cfg = {},
    on_event = function(ev)
      events[#events + 1] = ev
    end,
  })
  drv:_on_notification("turn/diff/updated", { turnId = "t1", diff = "--- a\n+++ a\n+hi" })
  drv:_on_notification("thread/compacted", {})
  drv:_on_notification("item/mcpToolCall/progress", { itemId = "mcp1", message = "50%" })
  drv:_handle_item({ id = "cmd9", type = "commandExecution", command = "false", status = "failed", exitCode = 127 }, true, false)
  drv:_handle_item({ id = "sub1", type = "collabAgentToolCall", tool = "spawn", prompt = "Check tests", status = "completed" }, true, false)
  local replied = nil
  drv:_on_server_request("item/tool/requestUserInput", {
    questions = {
      { id = "q1", question = "Continue?", options = { { label = "Yes" }, { label = "No" } } },
    },
  }, function(res)
    replied = res
  end)

  local found_diff, found_compact, found_prog, found_exit, found_collab, found_q = false, false, false, false, false, nil
  for _, e in ipairs(events) do
    if e.type == "tool_call" and e.id == "turn_diff_t1" and e.content and e.content[1].diff:find("+hi", 1, true) then
      found_diff = true
    elseif e.type == "notice" and e.tag == "compaction" then
      found_compact = true
    elseif e.type == "tool_call" and e.id == "mcp1" and e.append_output == "50%\n" then
      found_prog = true
    elseif e.type == "tool_call" and e.id == "cmd9" and e.exit_code == 127 then
      found_exit = true
    elseif e.type == "tool_call" and e.id == "sub1" and e.title:find("Check tests", 1, true) then
      found_collab = true
    elseif e.type == "question" then
      found_q = e
    end
  end
  assert_true(found_diff, "codex turn/diff/updated not emitted")
  assert_true(found_compact, "codex thread/compacted not emitted")
  assert_true(found_prog, "codex mcp progress not emitted")
  assert_true(found_exit, "codex commandExecution exit_code not emitted")
  assert_true(found_collab, "codex collabAgentToolCall not emitted")
  assert_true(found_q ~= nil, "codex requestUserInput not emitted")
  found_q.respond({ answers = { q1 = "Yes" } })
  assert_true(replied and replied.answers and replied.answers.q1 and replied.answers.q1.answers[1] == "Yes", "codex question respond format mismatch")
end)

run_test("claude driver handles system events, parent_tool_use_id, redacted_thinking, tool titles, and AskUserQuestion", function()
  local events = {}
  local sent = {}
  local drv = drivers.get("claude").new({
    cwd = root,
    provider_cfg = {},
    on_event = function(ev)
      events[#events + 1] = ev
    end,
  })
  drv._send_json = function(_, payload)
    sent[#sent + 1] = payload
    return true
  end
  drv:_on_line(vim.json.encode({ type = "system", subtype = "compact_boundary", compact_metadata = { pre_tokens = 42000 } }))
  drv:_on_line(vim.json.encode({ type = "system", subtype = "task_started", description = "Run checks" }))
  drv:_on_line(vim.json.encode({
    type = "assistant",
    parent_tool_use_id = "task_1",
    message = {
      content = {
        { type = "redacted_thinking" },
        { type = "text", text = "Nested answer" },
        { type = "tool_use", id = "ws1", name = "WebSearch", input = { query = "neovim 0.13" } },
      },
    },
  }))
  drv:_on_line(vim.json.encode({
    type = "assistant",
    message = {
      content = {
        { type = "tool_use", id = "m1", name = "mcp__github__list_prs", input = {} },
      },
    },
  }))
  drv:_on_line(vim.json.encode({
    type = "control_request",
    request_id = "req_ask",
    request = {
      subtype = "can_use_tool",
      tool_name = "AskUserQuestion",
      input = {
        questions = {
          { question = "Color?", options = { { label = "Red" }, { label = "Blue" } } },
        },
      },
    },
  }))

  local found_compact, found_task, found_redacted, found_parent_text, found_ws, found_mcp, found_q = false, false, false, false, false, false, nil
  for _, e in ipairs(events) do
    if e.type == "notice" and e.tag == "compaction" then
      found_compact = true
    elseif e.type == "notice" and e.text:find("Run checks", 1, true) then
      found_task = true
    elseif e.type == "thought_delta" and e.text == "[redacted thinking]" and e.parent_id == "task_1" then
      found_redacted = true
    elseif e.type == "assistant_delta" and e.text == "Nested answer" and e.parent_id == "task_1" then
      found_parent_text = true
    elseif e.type == "tool_call" and e.id == "ws1" and e.tool_kind == "read" and e.title:find("neovim 0.13", 1, true) then
      found_ws = true
    elseif e.type == "tool_call" and e.id == "m1" and e.title == "github.list_prs" then
      found_mcp = true
    elseif e.type == "question" then
      found_q = e
    end
  end
  assert_true(found_compact, "claude compact_boundary missing")
  assert_true(found_task, "claude task_started missing")
  assert_true(found_redacted, "claude redacted_thinking missing")
  assert_true(found_parent_text, "claude parent_tool_use_id missing")
  assert_true(found_ws, "claude WebSearch tool title/kind missing")
  assert_true(found_mcp, "claude MCP tool title formatting missing")
  assert_true(found_q ~= nil, "claude AskUserQuestion not emitted")
  found_q.respond({ answers = { ["Color?"] = "Blue" } })
  assert_true(#sent == 1 and sent[1].response.response.behavior == "allow", "claude question response mismatch")
  assert_true(sent[1].response.response.updatedInput.answers["Color?"] == "Blue", "claude question answers missing")
end)

run_test("agy acp driver handles request_permission and request_user_input", function()
  local events = {}
  local replied = nil
  local drv = drivers.get("agy").new({
    cwd = root,
    provider_cfg = {},
    on_event = function(ev)
      events[#events + 1] = ev
    end,
  })
  drv:_on_request("session/request_permission", {
    toolCall = { toolCallId = "tc-p", title = "run_command: rm -rf", kind = "execute" },
    options = {
      { optionId = "allow_once", name = "Allow once", kind = "allow_once" },
      { optionId = "reject_once", name = "Reject", kind = "reject_once" },
    },
  }, function(res)
    replied = res
  end)
  assert_true(#events == 1 and events[1].type == "permission", "expected permission event")
  events[1].respond({ optionId = "allow_once" })
  assert_true(replied and replied.outcome and replied.outcome.outcome == "selected" and replied.outcome.optionId == "allow_once", "permission response mismatch")

  events = {}
  replied = nil
  drv:_on_request("session/request_user_input", {
    title = "Choose option",
    questions = {
      {
        id = "q1",
        question = "Color?",
        options = { { label = "Red", value = "red" }, { label = "Blue", value = "blue" } },
      },
    },
  }, function(res)
    replied = res
  end)
  assert_true(#events == 1 and events[1].type == "question", "expected question event")
  events[1].respond({ answers = { q1 = "blue" } })
  assert_true(replied and replied.answers and replied.answers.q1 == "blue", "question response mismatch")

  -- elicitation/create form mode: ordering, oneOf/anyOf/Other, accept/cancel/decline, url rejection
  events = {}
  replied = nil
  local err_replied = nil
  drv:_on_request("elicitation/create", {
    mode = "url",
    url = "https://example.com/auth",
  }, function(res, err)
    replied = res
    err_replied = err
  end)
  assert_true(err_replied ~= nil and err_replied.code == -32602, "url elicitation mode should return -32602")

  events = {}
  replied = nil
  drv:_on_request("elicitation/create", {
    mode = "form",
    message = "Answer survey",
    requestedSchema = {
      type = "object",
      properties = {
        q2 = { type = "array", title = "Second", items = { anyOf = { { const = "a", title = "A" }, { const = "b", title = "B" } } } },
        q1_other = { type = "string", title = "First other" },
        q1 = { type = "string", title = "First", oneOf = { { const = "x", title = "X" }, { type = "string", title = "Other" } } },
      },
      required = { "q1", "q2" },
    },
  }, function(res)
    replied = res
  end)
  assert_true(#events == 1 and events[1].type == "question" and events[1].is_elicitation == true, "expected elicitation question event")
  assert_true(#events[1].questions == 3, "expected 3 schema questions")
  assert_true(events[1].questions[1].id == "q1" and events[1].questions[1].is_other == true, "q1 should be first with is_other")
  assert_true(events[1].questions[2].id == "q1_other" and events[1].questions[2].required == false, "q1_other should follow q1")
  assert_true(events[1].questions[3].id == "q2" and events[1].questions[3].is_multi_select == true, "q2 should be multi-select")
  events[1].respond({ answers = { q1 = "x", q2 = { "a", "b" } } })
  assert_true(replied and replied.action == "accept" and replied.content.q1 == "x" and #replied.content.q2 == 2, "elicitation accept mismatch")

  events = {}
  replied = nil
  drv:_on_request("elicitation/create", {
    mode = "form",
    message = "Confirm?",
    requestedSchema = { type = "object", properties = {} },
  }, function(res)
    replied = res
  end)
  assert_true(#events == 1 and events[1].is_elicitation == true and #events[1].questions == 0, "empty schema elicitation should emit confirm question")
  events[1].respond(nil)
  assert_true(replied and replied.action == "cancel", "elicitation cancel mismatch")
end)

run_test("agy and codex reuse live driver for list_sessions without spawning a new process", function()
  local spawn_log = vim.fn.tempname()
  local cfg_mod = require("buffer-chat.config")
  local orig_providers = vim.deepcopy(cfg_mod.options.providers)
  local orig_select = vim.ui.select
  cfg_mod.options.providers.mock_agy_counted = {
    adapter = "agy",
    cmd = { "python3", "-u", mock_cli, "agy" },
    env = { MOCK_AGY_SPAWN_LOG = spawn_log },
  }

  local v_agy, v_codex
  local ok_run, err_run = pcall(function()
    v_agy = bc.open({ provider = "mock_agy_counted", cwd = root })
    wait_for(function()
      return v_agy.session.state == "idle"
    end, 5000, "counted agy session ready")
    assert_true(#vim.fn.readfile(spawn_log) == 1, "expected 1 agy spawn after open")

    local picked_items = nil
    vim.ui.select = function(items, _, on_choice)
      picked_items = items
      on_choice(nil)
    end
    vim.cmd("BufferChatResume")
    wait_for(function()
      return picked_items ~= nil
    end, 5000, "live agy resume list")
    assert_true(#picked_items == 2 and picked_items[1].session_id == "agy-new", "live agy list_sessions items mismatch")
    assert_true(#vim.fn.readfile(spawn_log) == 1, "live agy list_sessions must reuse running ACP process without spawning")

    -- Codex live driver list_sessions reuse
    v_codex = bc.open({ provider = "mock_codex", cwd = root })
    wait_for(function()
      return v_codex.session.state == "idle"
    end, 5000, "codex session ready")
    local codex_items = nil
    v_codex.session.driver:list_sessions(root, function(err, items)
      assert_true(err == nil, "live codex list_sessions failed: " .. tostring(err))
      codex_items = items
    end)
    wait_for(function()
      return codex_items ~= nil
    end, 5000, "live codex list_sessions")
    assert_true(#codex_items == 1 and codex_items[1].session_id == "codex-saved-1", "live codex list_sessions mismatch")
  end)

  vim.ui.select = orig_select
  cfg_mod.options.providers = orig_providers
  if v_agy and vim.api.nvim_buf_is_valid(v_agy.buf) then
    vim.api.nvim_buf_delete(v_agy.buf, { force = true })
  end
  if v_codex and vim.api.nvim_buf_is_valid(v_codex.buf) then
    vim.api.nvim_buf_delete(v_codex.buf, { force = true })
  end
  os.remove(spawn_log)
  if not ok_run then
    error(err_run, 0)
  end
end)

run_test("cold agy BufferChatResume reuses warm ACP client for session/load, discards on cancel, and deduplicates concurrent calls", function()
  local spawn_log = vim.fn.tempname()
  local cfg_mod = require("buffer-chat.config")
  local orig_providers = vim.deepcopy(cfg_mod.options.providers)
  local orig_select = vim.ui.select
  local orig_input = vim.ui.input
  cfg_mod.options.providers.mock_agy_warm = {
    adapter = "agy",
    cmd = { "python3", "-u", mock_cli, "agy" },
    env = { MOCK_AGY_SPAWN_LOG = spawn_log, MOCK_AGY_LIST_DELAY_MS = "200" },
  }

  local target_buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(target_buf)

  local ok_run, err_run = pcall(function()
    -- 1. Concurrent calls while cold list_sessions is in flight deduplicate to 1 spawn and 1 picker,
    --    and selecting a session reuses the warm ACP client (still only 1 spawn total!)
    local select_calls = 0
    vim.ui.select = function(items, _, on_choice)
      select_calls = select_calls + 1
      on_choice(items[1])
    end

    vim.cmd("BufferChatResume mock_agy_warm")
    vim.cmd("BufferChatResume mock_agy_warm")

    local view_mod = require("buffer-chat.view")
    wait_for(function()
      local v = view_mod.get(target_buf)
      return v ~= nil
        and v.session.state == "idle"
        and v.session.session_id == "agy-new"
        and buf_text(target_buf):find("Old agy answer", 1, true) ~= nil
    end, 5000, "cold agy resume with warm client reuse")

    assert_true(select_calls == 1, "concurrent BufferChatResume should only open 1 picker, got " .. tostring(select_calls))
    local spawns = vim.fn.readfile(spawn_log)
    assert_true(#spawns == 1, "expected 1 total agy spawn across list_sessions + session/load, got " .. tostring(#spawns))

    -- Reused warm client must still have elicitation.form capability from initialize
    local v = view_mod.get(target_buf)
    local step = 0
    vim.ui.select = function(items, _, on_choice)
      step = step + 1
      if step == 1 then
        on_choice(items[1]) -- style: concise
      elseif step == 2 then
        on_choice(items[1]) -- tasks: code
      elseif step == 3 then
        on_choice(items[#items]) -- tasks: Done
      elseif step == 4 then
        on_choice(items[1]) -- confirm: true
      else
        on_choice(nil)
      end
    end
    vim.ui.input = function(_, on_confirm)
      on_confirm("1")
    end
    v:clear_prompt()
    v:append_prompt_text("TRIGGER_ELICITATION")
    v:submit()
    wait_for(function()
      return v.session.state == "idle" and buf_text(target_buf):find("Elicitation:accept:", 1, true) ~= nil
    end, 5000, "elicitation works on reused warm ACP client")

    vim.api.nvim_buf_delete(target_buf, { force = true })

    -- 2. Cancelling picker cleanly discards warm_client (process stops)
    local warm_seen = nil
    local agy_drv = drivers.get("agy")
    local resolved = providers.resolve("mock_agy_warm", cfg_mod.options.providers.mock_agy_warm)
    local done_cancel = false
    agy_drv.list_sessions(resolved, root, function(err, items, meta)
      assert_true(err == nil and #items == 2, "list_sessions keep_client failed")
      warm_seen = meta and meta.warm_client
      assert_true(warm_seen ~= nil and warm_seen:is_running(), "warm_client should be running before discard")
      warm_seen:discard()
      done_cancel = true
    end, { keep_client = true })
    wait_for(function()
      return done_cancel
    end, 5000, "warm_client discard test")
    assert_true(not warm_seen:is_running(), "warm_client should stop immediately on discard")
  end)

  vim.ui.select = orig_select
  vim.ui.input = orig_input
  cfg_mod.options.providers = orig_providers
  if vim.api.nvim_buf_is_valid(target_buf) then
    vim.api.nvim_buf_delete(target_buf, { force = true })
  end
  os.remove(spawn_log)
  if not ok_run then
    error(err_run, 0)
  end
end)

run_test("util.extract_command_prefix generalizes safe tools and keeps dangerous/complex commands exact", function()
  local p, is_p = util.extract_command_prefix("pytest -q tests/run_tests.lua")
  assert_true(p == "pytest" and is_p == true, "expected pytest prefix, got " .. tostring(p))

  p, is_p = util.extract_command_prefix("git status -s")
  assert_true(p == "git status" and is_p == true, "expected git status prefix, got " .. tostring(p))

  p, is_p = util.extract_command_prefix("npm run test -- --watch")
  assert_true(p == "npm run test" and is_p == true, "expected npm run test prefix, got " .. tostring(p))

  p, is_p = util.extract_command_prefix("sudo pacman -Syu")
  assert_true(p == "sudo pacman" and is_p == true, "expected sudo pacman prefix, got " .. tostring(p))

  p, is_p = util.extract_command_prefix("rm -rf /tmp/foo")
  assert_true(p == "rm -rf /tmp/foo" and is_p == false, "expected exact rm command, got " .. tostring(p))

  p, is_p = util.extract_command_prefix("python3 script.py")
  assert_true(p == "python3 script.py" and is_p == false, "expected exact python3 command, got " .. tostring(p))

  p, is_p = util.extract_command_prefix("git status && git diff")
  assert_true(p == "git status && git diff" and is_p == false, "expected exact chained command, got " .. tostring(p))

  p, is_p = util.extract_command_prefix("echo $(whoami)")
  assert_true(p == nil and is_p == false, "expected nil for command containing parentheses, got " .. tostring(p))
end)

run_test("agy acp driver synthesizes allow_always synced to settings.json and auto-approves session repeats", function()
  local tmp_dir = vim.fn.tempname()
  vim.fn.mkdir(tmp_dir, "p")
  local settings_path = tmp_dir .. "/settings.json"
  vim.fn.writefile({
    vim.json.encode({
      model = "Gemini Neon (High)",
      trustedWorkspaces = { root },
    }),
  }, settings_path)

  local ok_run, err_run = pcall(function()
    local events = {}
    local replied = nil
    local drv = drivers.get("agy").new({
      cwd = root,
      provider_cfg = { settings_path = settings_path },
      on_event = function(ev)
        events[#events + 1] = ev
      end,
    })

    -- Real agy acp sends only allow + deny
    drv:_on_request("session/request_permission", {
      toolCall = {
        toolCallId = "tc-1",
        name = "run_command",
        kind = "execute",
        title = "git status -s",
        rawInput = { CommandLine = "git status -s" },
      },
      options = {
        { optionId = "allow", name = "Allow", kind = "allow_once" },
        { optionId = "deny", name = "Deny", kind = "reject_once" },
      },
    }, function(res)
      replied = res
    end)

    assert_true(#events == 1 and events[1].type == "permission", "expected 1 permission event")
    local opts = events[1].options
    assert_true(#opts == 3, "expected 3 options including synthesized allow_always, got " .. tostring(#opts))
    assert_true(opts[2].kind == "allow_always" and opts[2].name == "Always allow: command(git status)", "unexpected allow_always option: " .. tostring(opts[2].name))

    events[1].respond(opts[2])
    assert_true(
      replied and replied.outcome and replied.outcome.outcome == "selected" and replied.outcome.optionId == "allow",
      "synthetic allow_always must reply with server allow_once optionId"
    )

    local saved = vim.json.decode(table.concat(vim.fn.readfile(settings_path), "\n"))
    assert_true(saved.model == "Gemini Neon (High)", "existing settings keys must be preserved")
    assert_true(
      type(saved.permissions) == "table" and type(saved.permissions.allow) == "table" and saved.permissions.allow[1] == "command(git status)",
      "expected command(git status) persisted in agy settings.json"
    )

    -- Subsequent matching command in the same session auto-approves without prompting again
    events = {}
    replied = nil
    drv:_on_request("session/request_permission", {
      toolCall = {
        toolCallId = "tc-2",
        name = "run_command",
        kind = "execute",
        title = "git status --porcelain",
        rawInput = { CommandLine = "git status --porcelain" },
      },
      options = {
        { optionId = "allow", name = "Allow", kind = "allow_once" },
        { optionId = "deny", name = "Deny", kind = "reject_once" },
      },
    }, function(res)
      replied = res
    end)
    assert_true(#events == 0, "matching always-approved rule should auto-approve without re-prompting")
    assert_true(replied and replied.outcome and replied.outcome.optionId == "allow", "auto-approve should reply allow")

    -- Verify write_file, read_url, and mcp rule derivation
    events = {}
    drv:_on_request("session/request_permission", {
      toolCall = {
        toolCallId = "tc-w",
        name = "write_file",
        kind = "edit",
        rawInput = { Path = "lua/foo.lua" },
      },
      options = {
        { optionId = "allow", name = "Allow", kind = "allow_once" },
        { optionId = "deny", name = "Deny", kind = "reject_once" },
      },
    }, function() end)
    assert_true(events[1].options[2].name == ("Always allow: write_file(" .. root .. "/lua/foo.lua)"), "write_file rule mismatch: " .. tostring(events[1].options[2].name))

    events = {}
    drv:_on_request("session/request_permission", {
      toolCall = {
        toolCallId = "tc-u",
        name = "read_url_content",
        rawInput = { Url = "https://docs.github.com/en/rest" },
      },
      options = {
        { optionId = "allow", name = "Allow", kind = "allow_once" },
        { optionId = "deny", name = "Deny", kind = "reject_once" },
      },
    }, function() end)
    assert_true(events[1].options[2].name == "Always allow: read_url(docs.github.com)", "read_url rule mismatch: " .. tostring(events[1].options[2].name))

    events = {}
    drv:_on_request("session/request_permission", {
      toolCall = {
        toolCallId = "tc-m",
        name = "mcp__github__list_issues",
        kind = "mcp",
      },
      options = {
        { optionId = "allow", name = "Allow", kind = "allow_once" },
        { optionId = "deny", name = "Deny", kind = "reject_once" },
      },
    }, function() end)
    assert_true(events[1].options[2].name == "Always allow: mcp(github/list_issues)", "mcp rule mismatch: " .. tostring(events[1].options[2].name))

    -- Native allow_always from ACP server is preserved without duplicating
    events = {}
    replied = nil
    drv:_on_request("session/request_permission", {
      toolCall = { toolCallId = "tc-native", name = "run_command", kind = "execute", rawInput = { CommandLine = "ls -la" } },
      options = {
        { optionId = "allow_once", name = "Allow once", kind = "allow_once" },
        { optionId = "native_always", name = "Native always", kind = "allow_always" },
        { optionId = "reject_once", name = "Reject", kind = "reject_once" },
      },
    }, function(res)
      replied = res
    end)
    assert_true(#events[1].options == 3 and events[1].options[2].optionId == "native_always", "native allow_always should be preserved")
    events[1].respond(events[1].options[2])
    assert_true(replied and replied.outcome and replied.outcome.optionId == "native_always", "native allow_always optionId should be sent")
  end)

  vim.fn.delete(tmp_dir, "rf")
  if not ok_run then
    error(err_run, 0)
  end
end)

run_test("claude driver always provides CLI-synced allow_always with or without permission_suggestions", function()
  local events = {}
  local sent = {}
  local drv = drivers.get("claude").new({
    cwd = root,
    provider_cfg = {},
    on_event = function(ev)
      events[#events + 1] = ev
    end,
  })
  drv._send_json = function(_, payload)
    sent[#sent + 1] = payload
    return true
  end

  -- 1. Without permission_suggestions: synthesizes localSettings addRules for Bash
  drv:_on_line(vim.json.encode({
    type = "control_request",
    request_id = "req-bash",
    request = {
      subtype = "can_use_tool",
      tool_name = "Bash",
      tool_use_id = "tu-bash",
      input = { command = "pytest -q" },
    },
  }))
  assert_true(#events == 1 and events[1].type == "permission", "expected claude bash permission")
  local always_opt = events[1].options[2]
  assert_true(always_opt and always_opt.kind == "allow_always", "expected allow_always even without permission_suggestions")
  assert_true(always_opt.name == "Always allow: Bash(pytest:*)", "unexpected claude bash label: " .. tostring(always_opt.name))
  events[1].respond(always_opt)
  local resp = sent[1] and sent[1].response and sent[1].response.response
  assert_true(resp and resp.behavior == "allow" and type(resp.updatedPermissions) == "table", "expected updatedPermissions in claude response")
  assert_true(
    resp.updatedPermissions[1].type == "addRules"
      and resp.updatedPermissions[1].destination == "localSettings"
      and resp.updatedPermissions[1].rules[1].toolName == "Bash"
      and resp.updatedPermissions[1].rules[1].ruleContent == "pytest:*",
    "unexpected synthesized claude updatedPermissions"
  )

  -- 2. MCP tool without permission_suggestions omits ruleContent
  events = {}
  sent = {}
  drv:_on_line(vim.json.encode({
    type = "control_request",
    request_id = "req-mcp",
    request = {
      subtype = "can_use_tool",
      tool_name = "mcp__github__get_issue",
      tool_use_id = "tu-mcp",
      input = { number = 42 },
    },
  }))
  events[1].respond(events[1].options[2])
  local mcp_rule = sent[1].response.response.updatedPermissions[1].rules[1]
  assert_true(mcp_rule.toolName == "mcp__github__get_issue" and mcp_rule.ruleContent == nil, "MCP allow rule should omit ruleContent")

  -- 3. With permission_suggestions: preserves suggestions verbatim and formats label
  events = {}
  sent = {}
  local raw_suggestions = {
    {
      type = "addRules",
      behavior = "allow",
      destination = "localSettings",
      rules = { { toolName = "Bash", ruleContent = "git diff:*" } },
    },
  }
  drv:_on_line(vim.json.encode({
    type = "control_request",
    request_id = "req-sugg",
    request = {
      subtype = "can_use_tool",
      tool_name = "Bash",
      tool_use_id = "tu-sugg",
      input = { command = "git diff" },
      permission_suggestions = raw_suggestions,
    },
  }))
  assert_true(events[1].options[2].name == "Always allow: Bash(git diff:*)", "unexpected suggestion label: " .. tostring(events[1].options[2].name))
  events[1].respond(events[1].options[2])
  assert_true(vim.deep_equal(sent[1].response.response.updatedPermissions, raw_suggestions), "claude should send permission_suggestions verbatim")
end)

run_test("codex driver syncs proposedExecpolicyAmendment and proposedNetworkPolicyAmendments on allow_always", function()
  local events = {}
  local replied = nil
  local drv = drivers.get("codex").new({
    cwd = root,
    provider_cfg = {},
    on_event = function(ev)
      events[#events + 1] = ev
    end,
  })

  -- 1. With proposedExecpolicyAmendment
  drv:_on_server_request("item/commandExecution/requestApproval", {
    itemId = "cmd-1",
    command = "pytest -q",
    proposedExecpolicyAmendment = { "pytest" },
  }, function(res)
    replied = res
  end)
  assert_true(#events == 1 and events[1].type == "permission", "expected codex permission event")
  local opts = events[1].options
  assert_true(opts[2].kind == "allow_always" and opts[2].name == "Always allow: pytest", "expected execpolicy always option first")
  assert_true(opts[3].kind == "allow_always" and opts[3].optionId == "acceptForSession", "expected acceptForSession also available")
  events[1].respond(opts[2])
  assert_true(
    replied
      and type(replied.decision) == "table"
      and type(replied.decision.acceptWithExecpolicyAmendment) == "table"
      and vim.deep_equal(replied.decision.acceptWithExecpolicyAmendment.execpolicy_amendment, { "pytest" }),
    "expected acceptWithExecpolicyAmendment decision"
  )

  -- 2. With proposedNetworkPolicyAmendments
  events = {}
  replied = nil
  drv:_on_server_request("item/commandExecution/requestApproval", {
    itemId = "cmd-2",
    command = "curl https://api.github.com",
    proposedNetworkPolicyAmendments = {
      { host = "api.github.com", action = "allow" },
    },
  }, function(res)
    replied = res
  end)
  assert_true(events[1].options[2].kind == "allow_always" and events[1].options[2].name == "Always allow host: api.github.com", "expected network allow option")
  events[1].respond(events[1].options[2])
  assert_true(
    replied
      and type(replied.decision) == "table"
      and type(replied.decision.applyNetworkPolicyAmendment) == "table"
      and replied.decision.applyNetworkPolicyAmendment.network_policy_amendment.host == "api.github.com",
    "expected applyNetworkPolicyAmendment decision"
  )

  -- 3. Without amendments: falls back to acceptForSession
  events = {}
  replied = nil
  drv:_on_server_request("item/commandExecution/requestApproval", {
    itemId = "cmd-3",
    command = "ls",
  }, function(res)
    replied = res
  end)
  assert_true(events[1].options[2].kind == "allow_always" and events[1].options[2].optionId == "acceptForSession", "expected acceptForSession fallback")
  events[1].respond(events[1].options[2])
  assert_true(replied and replied.decision == "acceptForSession", "expected acceptForSession decision")

  -- 4. bc.approve("allow_always") resolves pending permission via allow_always
  local cfg_mod = require("buffer-chat.config")
  local orig_auto_perm = cfg_mod.options.auto_prompt_permissions
  cfg_mod.options.auto_prompt_permissions = false
  local v = bc.open({ provider = "mock_codex", cwd = root })
  wait_for(function()
    return v.session.state == "idle"
  end, 5000, "codex ready for allow_always")
  v:append_prompt_text("TRIGGER_PERM")
  v:submit()
  wait_for(function()
    return v.session.state == "permission" and #v.session.pending_permissions == 1
  end, 5000, "codex perm pending for allow_always")
  bc.approve("allow_always")
  wait_for(function()
    return v.session.state == "idle" and buf_text(v.buf):find("Approved via acceptForSession.", 1, true) ~= nil
  end, 5000, "allow_always should send acceptForSession")
  cfg_mod.options.auto_prompt_permissions = orig_auto_perm
  vim.api.nvim_buf_delete(v.buf, { force = true })
end)

run_test("permission requests auto-popup in chat buffer, on BufEnter, on queue, and respect dismiss and config", function()
  local cfg_mod = require("buffer-chat.config")
  assert_true(cfg_mod.options.auto_prompt_permissions == true, "auto_prompt_permissions should default to true")

  local orig_select = vim.ui.select
  local orig_auto_perm = cfg_mod.options.auto_prompt_permissions
  local v = bc.open({ provider = "mock_agy", cwd = root })
  wait_for(function()
    return v.session.state == "idle"
  end, 5000, "agy ready for permission auto-popup tests")

  local other_buf = vim.api.nvim_create_buf(false, true)
  local ok_run, err_run = pcall(function()
    -- 1. Background permission does not auto-popup in another buffer, then pops up on BufEnter
    local calls = 0
    local last_prompt = nil
    local last_kind = nil
    local next_choice = nil
    vim.ui.select = function(items, opts, on_choice)
      calls = calls + 1
      last_prompt = opts and opts.prompt or nil
      last_kind = opts and opts.kind or nil
      if type(next_choice) == "function" then
        next_choice(items, on_choice)
      else
        on_choice(items[1])
      end
    end

    vim.api.nvim_set_current_buf(other_buf)
    local resolved_1 = nil
    v.session:_on_event({
      type = "permission",
      tool_call = { title = "run_command", rawInput = { CommandLine = "echo\nhello" } },
      options = {
        { optionId = "allow_once", name = "Allow once", kind = "allow_once" },
        { optionId = "reject_once", name = "Reject", kind = "reject_once" },
      },
      respond = function(opt)
        resolved_1 = opt and opt.optionId or "cancelled"
      end,
    })
    vim.wait(80, function()
      return false
    end, 20)
    assert_true(calls == 0, "permission should not auto-popup while in another buffer")
    assert_true(#v.session.pending_permissions == 1, "permission should remain pending in background")

    -- Dismiss first auto-popup on BufEnter -> stays pending and does not re-pop on second BufEnter
    next_choice = function(_, on_choice)
      on_choice(nil)
    end
    vim.api.nvim_set_current_buf(v.buf)
    wait_for(function()
      return calls == 1
    end, 2000, "permission auto-popup on BufEnter")
    assert_true(last_prompt == "Permission: run_command: echo hello", "unexpected formatted permission prompt: " .. tostring(last_prompt))
    assert_true(last_kind == "buffer_chat_permission", "expected buffer_chat_permission kind")
    assert_true(#v.session.pending_permissions == 1 and resolved_1 == nil, "dismissed permission should remain pending")

    vim.api.nvim_set_current_buf(other_buf)
    vim.api.nvim_set_current_buf(v.buf)
    vim.wait(80, function()
      return false
    end, 20)
    assert_true(calls == 1, "dismissed permission should not re-popup on BufEnter")

    -- Manual select re-opens picker and resolves it
    next_choice = function(items, on_choice)
      on_choice(items[1])
    end
    permission.respond(v.session, "select")
    assert_true(calls == 2 and resolved_1 == "allow_once", "manual select should resolve dismissed permission")
    assert_true(#v.session.pending_permissions == 0, "pending permissions should be empty after resolve")

    -- 2. Queued permissions auto-popup sequentially
    calls = 0
    local resolved_q = {}
    local held_cb = nil
    local held_items = nil
    next_choice = function(items, on_choice)
      if calls == 1 then
        held_items = items
        held_cb = on_choice
      else
        on_choice(items[1])
      end
    end
    v.session:_on_event({
      type = "permission",
      tool_call = { title = "run_command: first" },
      options = { { optionId = "a1", name = "Allow 1", kind = "allow_once" } },
      respond = function(opt)
        resolved_q[#resolved_q + 1] = opt and opt.optionId
      end,
    })
    v.session:_on_event({
      type = "permission",
      tool_call = { title = "run_command: second" },
      options = { { optionId = "a2", name = "Allow 2", kind = "allow_once" } },
      respond = function(opt)
        resolved_q[#resolved_q + 1] = opt and opt.optionId
      end,
    })
    wait_for(function()
      return calls == 1 and held_cb ~= nil
    end, 2000, "first queued permission popped up")
    vim.wait(60, function()
      return false
    end, 20)
    assert_true(calls == 1, "second queued permission should wait until first resolves")
    held_cb(held_items[1])
    wait_for(function()
      return calls == 2 and #resolved_q == 2
    end, 2000, "second queued permission popped up after first resolved")
    assert_true(resolved_q[1] == "a1" and resolved_q[2] == "a2", "queued permissions resolved out of order")

    -- 3. Disabling auto_prompt_permissions suppresses auto-popup
    calls = 0
    cfg_mod.options.auto_prompt_permissions = false
    v.session:_on_event({
      type = "permission",
      tool_call = { title = "run_command: manual" },
      options = { { optionId = "am", name = "Allow manual", kind = "allow_once" } },
      respond = function() end,
    })
    vim.wait(80, function()
      return false
    end, 20)
    assert_true(calls == 0, "auto_prompt_permissions = false should suppress auto-popup")
    permission.respond(v.session, "allow_once")
    assert_true(#v.session.pending_permissions == 0, "manual allow_once should resolve when auto_prompt_permissions = false")
  end)

  vim.ui.select = orig_select
  cfg_mod.options.auto_prompt_permissions = orig_auto_perm
  if vim.api.nvim_buf_is_valid(other_buf) then
    vim.api.nvim_buf_delete(other_buf, { force = true })
  end
  if vim.api.nvim_buf_is_valid(v.buf) then
    vim.api.nvim_buf_delete(v.buf, { force = true })
  end
  if not ok_run then
    error(err_run, 0)
  end
end)

run_test("thinking persists across turn phases and animates thought and tool calls", function()
  local now = 10 * 1e9
  local base_blocks = {
    { id = "u1", kind = "user", text = "inspect repo" },
    { id = "th1", kind = "thought", text = "first thought\nsecond line", expanded = true },
    {
      id = "tc1",
      kind = "tool_call",
      tool_call_id = "tc1",
      title = "run_command: ls",
      tool_kind = "execute",
      status = "completed",
      started_ns = now - 1.5e9,
      ended_ns = now,
    },
  }
  local s = {
    provider_name = "test",
    state = "thinking",
    _thinking_started_ns = now - 2e9,
    blocks = vim.deepcopy(base_blocks),
  }

  -- 1. Thinking... stays visible after completed tool_call (not only after user)
  local lines, _, _, anim_targets, decor = render.build_transcript(s)
  local txt = table.concat(lines, "\n")
  assert_true(txt:find("Thinking...", 1, true) ~= nil, "Thinking... should persist after completed tool_call:\n" .. txt)
  local has_think_target = false
  for _, t in ipairs(anim_targets) do
    if t.kind == "thinking" then
      has_think_target = true
    end
  end
  assert_true(has_think_target, "expected thinking anim target")
  local has_border, has_dur = false, false
  for _, d in ipairs(decor) do
    if d.virt_text_pos == "overlay" and d.virt_text[1][1] == "│" then
      has_border = true
    elseif d.virt_text_pos == "eol" and d.virt_text[1][1]:find("1.5s", 1, true) then
      has_dur = true
    end
  end
  assert_true(has_border, "expanded thought should have vertical border decoration")
  assert_true(has_dur, "completed tool_call should show duration eol decoration")

  -- 2. Active thought header gets thought shimmer target + Thinking... stays visible
  s.blocks[#s.blocks + 1] = { id = "th2", kind = "thought", text = "second thought", expanded = false }
  lines, _, _, anim_targets = render.build_transcript(s)
  assert_true(table.concat(lines, "\n"):find("Thinking...", 1, true) ~= nil, "Thinking... should stay visible during thought block")
  local found_thought_anim, found_think_anim = false, false
  for _, t in ipairs(anim_targets) do
    if t.kind == "thought" then
      found_thought_anim = true
    elseif t.kind == "thinking" then
      found_think_anim = true
    end
  end
  assert_true(found_thought_anim and found_think_anim, "expected both thought and thinking anim targets")

  -- 3. Running tool call animates and suppresses duplicate bottom Thinking...
  s.blocks[#s.blocks + 1] = {
    id = "tc2",
    kind = "tool_call",
    tool_call_id = "tc2",
    title = "read_file foo.lua",
    tool_kind = "read",
    status = "in_progress",
    started_ns = now - 0.8e9,
  }
  lines, _, _, anim_targets = render.build_transcript(s)
  assert_true(table.concat(lines, "\n"):find("Thinking...", 1, true) == nil, "Thinking... should yield to running tool spinner")
  assert_true(#anim_targets == 1 and anim_targets[1].kind == "tool", "expected single running tool anim target")

  -- 4. Subagent tool_call shifts anim_target columns by sub_prefix
  local sub_s = {
    provider_name = "test",
    state = "thinking",
    blocks = {
      { id = "u1", kind = "user", text = "hi" },
      {
        id = "tc_sub",
        kind = "tool_call",
        tool_call_id = "tc_sub",
        title = "read_file bar.lua",
        tool_kind = "read",
        status = "in_progress",
        parent_id = "p1",
      },
    },
  }
  local sub_lines, _, _, sub_anim = render.build_transcript(sub_s)
  assert_true(#sub_anim == 1, "expected subagent tool anim target")
  local sub_line = sub_lines[sub_anim[1].row + 1] or ""
  assert_true(sub_line:sub(sub_anim[1].col_start + 1, sub_anim[1].col_end) == "[in_progress]", "subagent anim span misaligned: " .. sub_line)
  assert_true(sub_anim[1].spinner_col == sub_anim[1].col_start, "subagent spinner_col misaligned")

  -- 5. build_animation_extmarks advances spinner, shimmer, elapsed, and tool bar
  local t_think = { row = 0, kind = "thinking", spinner_col = 0, col_start = 0, col_end = 11, started_ns = now - 1.2e9 }
  local m0 = render.build_animation_extmarks(t_think, "Thinking...", 0, now)
  local m1 = render.build_animation_extmarks(t_think, "Thinking...", 1, now)
  assert_true(m0[1].opts.virt_text[1][1] ~= m1[1].opts.virt_text[1][1], "thinking spinner should advance per frame")
  assert_true(m0[#m0].opts.virt_text_pos == "eol" and m0[#m0].opts.virt_text[1][1]:find("1.2s", 1, true) ~= nil, "thinking elapsed eol missing")
  local t_tool = { row = 0, kind = "tool", spinner_col = 4, col_start = 4, col_end = 17, started_ns = now - 0.6e9 }
  local tm0 = render.build_animation_extmarks(t_tool, "▸ [in_progress] ls", 0, now)
  local tm2 = render.build_animation_extmarks(t_tool, "▸ [in_progress] ls", 2, now)
  assert_true(tm0[#tm0].opts.virt_text[2][1] ~= tm2[#tm2].opts.virt_text[2][1], "tool activity bar should animate")

  -- 6. Session transitions streaming -> thinking on subsequent thought_delta and completed tool_call
  local session_mod = require("buffer-chat.session")
  local sess = session_mod.new("mock_codex", {
    adapter = "codex",
    cmd = { "python3", mock_cli, "codex" },
    cwd = root,
  })
  sess._started = true
  sess._turn_active = true
  sess:_set_state("thinking")
  sess.blocks[#sess.blocks + 1] = { id = "u1", kind = "user", text = "hi" }
  sess:_on_event({ type = "assistant_delta", text = "first text" })
  assert_true(sess.state == "streaming" and sess._thinking_started_ns == nil, "assistant_delta should switch to streaming and clear thinking timer")
  sess:_on_event({ type = "thought_delta", text = "subsequent thought" })
  assert_true(sess.state == "thinking" and type(sess._thinking_started_ns) == "number", "thought_delta should switch back to thinking")
  sess:_on_event({ type = "assistant_delta", text = "more text" })
  assert_true(sess.state == "streaming", "assistant_delta should switch back to streaming")
  sess:_on_event({ type = "tool_call", id = "t1", title = "ls", status = "in_progress" })
  assert_true(sess.state == "streaming", "starting tool_call during streaming keeps streaming until completion")
  sess:_on_event({ type = "tool_call", id = "t1", status = "completed" })
  assert_true(sess.state == "thinking" and type(sess._thinking_started_ns) == "number", "completing last tool_call should return to thinking")

  -- 7. Live View animation extmarks update without modifying buffer lines and clear on idle
  local v = bc.open({ provider = "mock_codex", cwd = root })
  wait_for(function()
    return v.session.state == "idle"
  end, 5000, "codex ready for anim test")
  local anim_ns = vim.api.nvim_get_namespaces()["buffer_chat_anim"]
  assert_true(anim_ns ~= nil, "buffer_chat_anim namespace should exist")
  v.session._turn_active = true
  v.session:_set_state("thinking")
  v.session.blocks[#v.session.blocks + 1] = { id = "u_anim", kind = "user", text = "hi" }
  v:render_now()
  local before_lines = vim.api.nvim_buf_get_lines(v.buf, 0, -1, false)
  local marks_f0 = vim.api.nvim_buf_get_extmarks(v.buf, anim_ns, 0, -1, { details = true })
  assert_true(#marks_f0 > 0, "expected anim extmarks while thinking")
  v._anim_frame = v._anim_frame + 1
  v:_render_animation_frame()
  local marks_f1 = vim.api.nvim_buf_get_extmarks(v.buf, anim_ns, 0, -1, { details = true })
  local after_lines = vim.api.nvim_buf_get_lines(v.buf, 0, -1, false)
  assert_true(vim.deep_equal(before_lines, after_lines), "animation frame must not modify buffer lines")
  local function find_inline_spinner(marks)
    for _, m in ipairs(marks) do
      if m[4] and m[4].virt_text_pos == "inline" and m[4].virt_text then
        return m[4].virt_text[1][1]
      end
    end
    return nil
  end
  local sp0 = find_inline_spinner(marks_f0)
  local sp1 = find_inline_spinner(marks_f1)
  assert_true(sp0 ~= nil and sp1 ~= nil and sp0 ~= sp1, "view animation frame should advance spinner")
  v.session._turn_active = false
  v.session:_set_state("idle")
  v:render_now()
  local marks_idle = vim.api.nvim_buf_get_extmarks(v.buf, anim_ns, 0, -1, { details = true })
  assert_true(#marks_idle == 0, "anim extmarks should clear when idle")
  vim.api.nvim_buf_delete(v.buf, { force = true })
end)

run_test("handoff drafts in the source chat and fills the new chat without sending", function()
  local relay = require("buffer-chat.relay")
  local p, rest = relay._parse_args("mock_codex run phase 100%")
  assert_true(p == "mock_codex" and rest == "run phase 100%", "provider should be split from goal")
  p, rest = relay._parse_args("run phase one")
  assert_true(p == nil and rest == "run phase one", "goal without provider should stay whole")
  assert_true(relay._extract_draft("Sure:\n<handoff>\nDo X\n</handoff>\nok") == "Do X", "draft tags should be stripped")
  assert_true(relay._extract_draft("Do X") == "Do X", "untagged draft should be kept")

  local src = bc.open({ provider = "mock_claude" })
  wait_for(function() return src.session.state == "idle" end, 5000, "source ready")
  vim.cmd("BufferChatHandoff mock_codex too early")
  assert_true(vim.api.nvim_get_current_buf() == src.buf, "handoff needs an answer first")
  src.session:send_prompt("hello")
  wait_for(function() return not src.session:is_busy() end, 5000, "source answered")

  vim.cmd("BufferChatHandoff mock_codex run phase 100%")
  local dst = require("buffer-chat.view").get(vim.api.nvim_get_current_buf())
  assert_true(dst and dst ~= src and dst.session.provider_name == "mock_codex", "new chat should open")
  assert_true(dst.session.cwd == src.session.cwd, "handoff should keep cwd")
  wait_for(function() return dst:get_prompt_text() == "Claude reply done!" end, 5000, "draft in prompt")
  wait_for(function() return dst.session.state == "idle" end, 5000, "target ready")
  assert_true(buf_text(src.buf):find("run phase 100%", 1, true) ~= nil, "goal should be in the source request")
  for _, blk in ipairs(dst.session.blocks) do
    assert_true(blk.kind ~= "user", "draft must not be sent automatically")
  end
  vim.api.nvim_buf_delete(dst.buf, { force = true })

  -- Without a provider, the source chat's provider is used, not default_provider.
  vim.api.nvim_set_current_buf(src.buf)
  vim.cmd("BufferChatHandoff keep going")
  local same = require("buffer-chat.view").get(vim.api.nvim_get_current_buf())
  assert_true(same ~= src and same.session.provider_name == "mock_claude", "handoff should default to the source provider")
  wait_for(function() return same:get_prompt_text() == "Claude reply done!" end, 5000, "same-provider draft")
  vim.api.nvim_buf_delete(same.buf, { force = true })

  -- Failed turn: nothing is inserted.
  vim.api.nvim_set_current_buf(src.buf)
  local orig = src.session.driver.send_prompt
  src.session.driver.send_prompt = function(_, _, cb) cb({ message = "boom" }, nil) end
  vim.cmd("BufferChatHandoff mock_codex go")
  src.session.driver.send_prompt = orig
  local failed_dst = require("buffer-chat.view").get(vim.api.nvim_get_current_buf())
  assert_true(failed_dst:get_prompt_text() == "", "failed handoff must not insert text")
  if failed_dst ~= src then
    vim.api.nvim_buf_delete(failed_dst.buf, { force = true })
  end
  vim.api.nvim_buf_delete(src.buf, { force = true })
end)

run_test("review sends the last exchange to a restricted reviewer", function()
  local config = require("buffer-chat.config")
  local views = require("buffer-chat.view")
  assert_true(config.defaults.review_provider == "claude", "claude should review by default")
  local default_reviewer = config.options.review_provider
  local modes = { mock_codex = "read-only", mock_claude = "manual", mock_agy = "default" }
  for provider, mode in pairs(modes) do
    -- Looser user settings must not win over the review mode.
    config.options.providers.mock_codex.sandbox = "danger-full-access"
    config.options.providers.mock_codex.approval_policy = "never"
    local src = bc.open({ provider = "mock_claude" })
    wait_for(function() return src.session.state == "idle" end, 5000, "source ready")
    src.session:send_prompt("original request")
    wait_for(function() return not src.session:is_busy() end, 5000, "source answered")
    config.options.review_provider = provider
    vim.cmd("BufferChatReview check races")
    config.options.review_provider = default_reviewer
    local dst = views.get(vim.api.nvim_get_current_buf())
    assert_true(dst ~= src and dst.session.provider_name == provider, "reviewer should open: " .. provider)
    local cfg = dst._resolved.provider_cfg
    assert_true((cfg.initial_mode or cfg.permission_mode or cfg.mode) == mode, "review mode for " .. provider)
    if provider == "mock_codex" then
      local d = dst.session.driver
      assert_true(d._sandbox == "read-only" and d._approval_policy == "on-request", "codex review must stay read-only")
    end
    config.options.providers.mock_codex.sandbox = nil
    config.options.providers.mock_codex.approval_policy = nil
    wait_for(function()
      return #dst.session.input_history == 1 and not dst.session:is_busy()
    end, 5000, "review sent by " .. provider)
    local sent = dst.session.input_history[1]
    for _, want in ipairs({ "Focus on: check races", "> original request", "> Claude reply done!" }) do
      assert_true(sent:find(want, 1, true) ~= nil, "review prompt should contain " .. want)
    end
    assert_true(dst:get_prompt_text() == "", "prompt should be cleared after sending")
    assert_true(config.options.providers[provider].initial_mode == nil, "user config must not change")
    vim.api.nvim_buf_delete(dst.buf, { force = true })

    -- false asks, and an explicit provider wins over the configured one.
    vim.api.nvim_set_current_buf(src.buf)
    local orig_select, asked = vim.ui.select, nil
    vim.ui.select = function(items) asked = items end
    config.options.review_provider = false
    vim.cmd("BufferChatReview")
    vim.ui.select = orig_select
    config.options.review_provider = default_reviewer
    assert_true(asked and not vim.tbl_contains(asked, "mock_claude"), "false should ask among other providers")
    vim.cmd("BufferChatReview " .. provider)
    local named = views.get(vim.api.nvim_get_current_buf())
    assert_true(named ~= src and named.session.provider_name == provider, "named provider should win")
    vim.api.nvim_buf_delete(named.buf, { force = true })
    vim.api.nvim_buf_delete(src.buf, { force = true })
  end
end)

run_test("messages sent mid-turn reach the agent and the turn ends once", function()
  local config = require("buffer-chat.config")
  config.options.providers.mock_claude_steer = {
    adapter = "claude",
    cmd = { "python3", "-u", mock_cli, "claude", "--replay-user-messages" },
  }
  local function hold(provider, trigger)
    local v = bc.open({ provider = provider })
    wait_for(function() return v.session.state == "idle" end, 5000, provider .. " ready")
    local ends = {}
    assert_true(v.session:send_prompt(trigger, function(err, res) ends[#ends + 1] = { err = err, res = res } end), "hold sent")
    wait_for(function() return buf_text(v.buf):find("Wor", 1, true) ~= nil end, 5000, "partial text")
    return v, ends
  end
  local function type_and_send(v, text)
    v:append_prompt_text(text)
    v:submit()
  end
  local function kinds(v)
    return vim.tbl_map(function(b) return b.kind .. ":" .. (b.text or "") end, v.session.blocks)
  end

  for _, case in ipairs({
    { "mock_claude_steer", "HOLD_MERGE" },
    { "mock_claude_steer", "HOLD_SEPARATE" },
    { "mock_agy", "TRIGGER_HOLD" },
  }) do
    local v, ends = hold(case[1], case[2])
    type_and_send(v, "/compact")
    assert_true(v:get_prompt_text() == "/compact", "slash command must stay in the prompt")
    v:clear_prompt()
    type_and_send(v, "extra")
    assert_true(v:get_prompt_text() == "", "sent message should leave the prompt")
    assert_true(v.session.blocks[#v.session.blocks].steer == "waiting", "message should wait first")
    assert_true(buf_text(v.buf):find("## You (mid-turn, waiting)", 1, true) ~= nil, "waiting label")
    wait_for(function() return not v.session:is_busy() end, 5000, case[2] .. " finished")
    vim.wait(150)
    local want = { "user:" .. case[2], "assistant:Working.", "user:extra", "assistant:Got extra" }
    assert_true(vim.deep_equal(kinds(v), want), case[2] .. " order: " .. vim.inspect(kinds(v)))
    assert_true(#ends == 1 and not ends[1].err, "turn must end exactly once")
    assert_true(v.session.blocks[3].steer == "applied" and v.session.state == "idle", "message should be applied")
    vim.api.nvim_buf_delete(v.buf, { force = true })
  end

  for _, case in ipairs({
    { "mock_claude_steer", "HOLD_QUEUE", "extra" },
    { "mock_claude_steer", "HOLD_BETWEEN", "extra" },
    { "mock_agy", "TRIGGER_HOLD", "STEER_CANCEL" },
  }) do
    local v, ends = hold(case[1], case[2])
    type_and_send(v, case[3])
    vim.wait(150)
    assert_true(v.session:is_busy(), case[2] .. " should still be running")
    v.session:cancel()
    assert_true(not v.session:steer("late"), "no message while cancelling")
    wait_for(function() return not v.session:is_busy() end, 5000, case[2] .. " cancelled")
    assert_true(#ends == 1 and ends[1].res.stop_reason == "cancelled", "cancel must end the turn once")
    assert_true(buf_text(v.buf):find("## You (mid-turn, not applied)", 1, true) ~= nil, "dropped label")
    vim.api.nvim_buf_delete(v.buf, { force = true })
  end

  -- agy refuses messages for a moment after an answer; they are sent again, even past the end of the turn.
  local rv, rends = hold("mock_agy", "TRIGGER_HOLD")
  type_and_send(rv, "REFUSE_TWICE")
  wait_for(function() return not rv.session:is_busy() end, 5000, "refused message delivered")
  assert_true(
    vim.deep_equal(kinds(rv), { "user:TRIGGER_HOLD", "assistant:Wor", "user:REFUSE_TWICE", "assistant:Got REFUSE_TWICE" }),
    vim.inspect(kinds(rv))
  )
  assert_true(#rends == 1 and not rends[1].err and rv.session.blocks[3].steer == "applied", vim.inspect(rends))
  vim.api.nvim_buf_delete(rv.buf, { force = true })

  rv, rends = hold("mock_agy", "TRIGGER_HOLD")
  type_and_send(rv, "REFUSE_ALWAYS")
  vim.wait(250)
  assert_true(rv.session:is_busy() and rv.session.blocks[3].steer == "waiting", "refused message should keep waiting")
  rv.session:cancel()
  wait_for(function() return not rv.session:is_busy() end, 2000, "cancel while refused")
  vim.wait(250)
  assert_true(#rends == 1 and rends[1].res.stop_reason == "cancelled", vim.inspect(rends))
  assert_true(rv.session.blocks[3].steer == "dropped", "refused message should be marked as not applied")
  vim.api.nvim_buf_delete(rv.buf, { force = true })

  -- Without the echo flag, the message is refused and kept in the prompt.
  local v = hold("mock_claude", "HOLD_MERGE")
  type_and_send(v, "extra")
  assert_true(v:get_prompt_text() == "extra", "refused message should stay in the prompt")
  vim.api.nvim_buf_delete(v.buf, { force = true })
end)

run_test("claude resume shows CLI tags as readable text", function()
  local claude = require("buffer-chat.drivers.claude")
  local old_home = vim.env.HOME
  local home = vim.fn.tempname()
  local dir = home .. "/.claude/projects/-tmp-tagged"
  vim.fn.mkdir(dir, "p")
  local function user(content, meta)
    return vim.json.encode({ type = "user", isMeta = meta, message = { role = "user", content = content } })
  end
  local function note(status, summary)
    return "<task-notification>\n<task-id>x1</task-id>\n<status>" .. status .. "</status>\n<summary>"
      .. summary .. "</summary>\n<note>internal</note>\n</task-notification>"
  end
  local pasted = "<div>my own markup</div>\n<task-id>keep</task-id>"
  vim.fn.writefile({
    user("<local-command-caveat>hidden</local-command-caveat>", true),
    user({ { type = "text", text = note("stopped", "Shell &lt;a&gt; stopped") } }),
    user(note("failed", "Build broke")),
    user("<command-name>/model</command-name>\n  <command-message>model</command-message>\n  <command-args>opus</command-args>"),
    user("<local-command-stdout>Model set</local-command-stdout>"),
    user("<system-reminder>secret</system-reminder>\nreal question"),
    user(pasted),
  }, dir .. "/sess.jsonl")

  local events, sessions = {}, nil
  local ok, err = pcall(function()
    vim.env.HOME = home
    local drv = claude.new({ cwd = "/tmp/tagged", cmd = { "true" }, on_event = function() end })
    drv._emit = function(_, ev) events[#events + 1] = (ev.level or ev.type) .. ":" .. ev.text end
    drv:_replay_transcript("sess")
    claude.list_sessions({}, "/tmp/tagged", function(a, b) sessions = type(a) == "table" and a or b end)
    wait_for(function() return sessions ~= nil end, 2000, "session list")
  end)
  vim.env.HOME = old_home
  vim.fn.delete(home, "rf")
  assert_true(ok, tostring(err))
  local want = {
    "info:Task update: Shell <a> stopped",
    "error:Task update: Build broke",
    "user:/model opus",
    "info:Model set",
    "user:real question",
    "user:" .. pasted,
  }
  assert_true(vim.deep_equal(events, want), "replayed events: " .. vim.inspect(events))
  assert_true(vim.inspect(sessions):find('"/model opus"', 1, true) ~= nil, "title: " .. vim.inspect(sessions))
end)

run_test("permission requests show file changes as a diff", function()
  local changes = require("buffer-chat.changes")
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  local function write(name, text)
    local f = assert(io.open(dir .. "/" .. name, "wb"))
    f:write(text)
    f:close()
  end
  write("a.lua", "one\ntwo\nthree\nfour\nfive\nsix\nseven\n")
  write("dup.txt", "x\nx\n")
  write("crlf.txt", "a\r\nb\r\n")

  local function item(name, extra)
    return vim.tbl_extend("force", { type = "diff", path = name, file = dir .. "/" .. name }, extra)
  end
  local function first(items)
    return changes.build(items, dir)[1]
  end

  -- Several edits of one file become one diff with real line numbers.
  local multi = changes.build({
    item("a.lua", { oldText = "two", newText = "TWO" }),
    item("a.lua", { oldText = "six\nseven", newText = "6" }),
  }, dir)
  assert_true(#multi == 1, "edits of one file should be grouped")
  assert_true(multi[1].after == "one\nTWO\nthree\nfour\nfive\n6\n", "after: " .. vim.inspect(multi[1].after))
  assert_true(multi[1].items[1].diff:find("@@ -1,7 +1,6 @@", 1, true) ~= nil, multi[1].items[1].diff)

  -- An overwrite shows what is lost, and a new file has no old side.
  local over = first({ item("a.lua", { whole = true, oldText = "", newText = "one\n" }) })
  assert_true(over.items[1].diff:find("\n-two", 1, true) ~= nil, "overwrite should show removed lines")
  local new = first({ item("new.txt", { whole = true, oldText = "", newText = "hi\n" }) })
  assert_true(new.items[1].diff:find("--- /dev/null", 1, true) == 1, "new file header")

  -- Edits that cannot be placed with certainty fall back to the raw snippets.
  assert_true(first({ item("dup.txt", { oldText = "x", newText = "y" }) }).after == nil, "ambiguous edit")
  assert_true(first({ item("dup.txt", { oldText = "x", newText = "y", replace_all = true }) }).after == "y\ny\n", "replace_all")
  assert_true(first({ item("a.lua", { oldText = "nope", newText = "y" }) }).after == nil, "missing text")
  assert_true(first({ item("crlf.txt", { oldText = "a\nb", newText = "c" }) }).after == "c\n", "CRLF file")

  -- Unified diffs, as sent by codex.
  local uni = first({ item("a.lua", { diff = "@@ -2,2 +2,2 @@\n two\n-three\n+THREE\n@@ -7,0 +8 @@\n+eight\n" }) })
  assert_true(uni.after == "one\ntwo\nTHREE\nfour\nfive\nsix\nseven\neight\n", "unified: " .. vim.inspect(uni.after))
  assert_true(first({ item("a.lua", { diff = "@@ -2 +2 @@\n-wrong\n+x\n" }) }).after == nil, "stale unified diff")

  -- Through the real event flow: codex sends the changes with the tool call, not with the approval.
  local cfg = require("buffer-chat.config")
  local auto = cfg.options.auto_prompt_permissions
  cfg.options.auto_prompt_permissions = false
  local v = bc.open({ provider = "mock_codex", cwd = dir })
  wait_for(function() return v.session:is_started() end, 5000, "codex ready")
  local drv = v.session.driver
  drv:_on_notification("item/started", { item = {
    type = "fileChange", id = "fc1", status = "inProgress",
    changes = {
      { path = dir .. "/a.lua", kind = { type = "update" }, diff = "@@ -3 +3 @@\n-three\n+THREE\n" },
      { path = dir .. "/added.txt", kind = { type = "add" }, diff = "new line\n" },
    },
  } })
  drv:_on_server_request("item/fileChange/requestApproval", { itemId = "fc1", grantRoot = "/extra" }, function() end)
  local blk = v.session.pending_permissions[1]
  assert_true(blk and #blk.changes == 2, "codex approval should carry two changes")
  v:render_now()
  local text = buf_text(v.buf)
  local card = text:sub((assert(text:find("### Permission Required", 1, true))))
  for _, want in ipairs({ "```diff", "+THREE", "+new line", "/extra", "reject with reason" }) do
    assert_true(card:find(want, 1, true) ~= nil, "card misses " .. want .. "\n" .. card)
  end
  assert_true(card:find("itemId", 1, true) == nil, "raw JSON should be replaced by the diff")

  cfg.options.auto_prompt_permissions = auto
  v.session:stop()
  vim.fn.delete(dir, "rf")
end)

run_test("rejecting with a reason tells the agent why", function()
  local orig_input = vim.ui.input
  local answer
  vim.ui.input = function(_, cb) cb(answer) end
  local session_mod = require("buffer-chat.session")

  local function setup(name, driver)
    local s = session_mod.new(name, { adapter = "claude", cmd = { "true" } }, { cwd = root, on_change = function() end })
    s.driver = driver
    s._started = true
    return s
  end
  local options = {
    { optionId = "cancel", name = "Cancel turn", kind = "reject_always" },
    { optionId = "no", name = "Deny", kind = "reject_once" },
  }
  local log
  local function ask(s)
    s:_on_event({ type = "permission", tool_call = { title = "Edit a.txt" }, options = options, respond = function(o)
      log[#log + 1] = "respond:" .. tostring(o and o.optionId) .. ":" .. tostring(o and o.reason)
    end })
    return s.pending_permissions[1]
  end
  local function fake(can_steer)
    local d = {}
    function d:is_running() return true end
    function d:can_steer() return can_steer end
    function d:steer(text) log[#log + 1] = "steer:" .. text return true end
    function d:send_prompt(text, cb) log[#log + 1] = "prompt:" .. text self.finish = cb end
    function d:cancel() end
    function d:stop() end
    return d
  end

  local ok, err = pcall(function()
    -- Claude takes the reason in its response.
    local sent = {}
    local claude = drivers.get("claude").new({ cwd = root, provider_cfg = {}, on_event = function() end })
    claude._send_json = function(_, m) sent[#sent + 1] = m.response.response end
    local ev
    claude._emit = function(_, e) ev = e end
    claude:_handle_control_request({ request_id = "r", request = {
      subtype = "can_use_tool", tool_name = "Edit",
      input = { file_path = "/x/a", old_string = "a", new_string = "b" },
    } })
    assert_true(ev.tool_call.content[1].newText == "b", "claude request should carry the edit")
    log = {}
    local cs = setup("c", claude)
    cs:_on_event(ev)
    answer = "use X instead"
    permission.respond(cs, "reject_reason")
    assert_true(sent[1].behavior == "deny" and sent[1].message:find("use X instead", 1, true) ~= nil, vim.inspect(sent))
    assert_true(#cs._reject_reasons == 0, "claude reason must not be sent twice")

    -- Agents that accept mid-turn messages get it once no request is open.
    log = {}
    local s = setup("steer", fake(true))
    s:send_prompt("go")
    ask(s)
    ask(s)
    permission.respond(s, "reject_reason")
    assert_true(#log == 2 and log[2] == "respond:no:use X instead", vim.inspect(log))
    permission.respond(s, "reject")
    assert_true(log[3] == "respond:no:nil", vim.inspect(log))
    assert_true(#log == 4 and log[4] == 'steer:I rejected "Edit a.txt". Reason: use X instead', vim.inspect(log))

    -- A message typed while agy waits for an answer is held until then.
    log = {}
    s = setup("held", fake(true))
    function s.driver:steer_needs_answers() return true end
    s:send_prompt("go")
    local held_blk = ask(s)
    assert_true(s:steer("hello") and #log == 1, "message should be held: " .. vim.inspect(log))
    s:resolve_permission(held_blk, options[2])
    assert_true(log[2] == "respond:no:nil" and log[3] == "steer:hello" and #log == 3, vim.inspect(log))

    -- Others get it when the turn ends.
    log = {}
    s = setup("queue", fake(false))
    s:send_prompt("go")
    ask(s)
    permission.respond(s, "reject_reason")
    assert_true(#log == 2 and log[2] == "respond:no:use X instead", vim.inspect(log))
    s.driver.finish(nil, { stop_reason = "end_turn" })
    assert_true(log[3] == 'prompt:I rejected "Edit a.txt". Reason: use X instead', vim.inspect(log))

    -- A cancelled turn drops it and says so.
    ask(s)
    permission.respond(s, "reject_reason")
    local n = #log
    s.driver.finish(nil, { stop_reason = "cancelled" })
    assert_true(#log == n, "cancelled turn must not start another one")
    assert_true(s.blocks[#s.blocks].text:find("not sent", 1, true) ~= nil, "missing notice")

    -- Dismissing keeps the request; an empty reason is a plain rejection.
    log = {}
    s:send_prompt("again")
    local blk = ask(s)
    answer = nil
    permission.respond(s, "reject_reason")
    assert_true(blk.perm_state == "pending" and not blk._prompting, "dismiss should keep the request")
    answer = "  "
    permission.respond(s, "reject_reason")
    assert_true(log[2] == "respond:no:nil", vim.inspect(log))
  end)
  vim.ui.input = orig_input
  assert_true(ok, tostring(err))
end)

run_test("turns end with the edited files, which open in quickfix", function()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  dir = vim.uv.fs_realpath(dir)
  local function write(name, text)
    local f = assert(io.open(dir .. "/" .. name, "wb"))
    f:write(text)
    f:close()
  end
  write("clean.txt", "1\n2\n3\n4\n5\n")
  write("dirty.txt", "1\n2\n3\n")
  local autoread = vim.o.autoread
  vim.o.autoread = true
  vim.cmd("edit " .. dir .. "/clean.txt")
  local clean = vim.api.nvim_get_current_buf()
  vim.cmd("edit " .. dir .. "/dirty.txt")
  local dirty = vim.api.nvim_get_current_buf()
  vim.api.nvim_buf_set_lines(dirty, 0, 1, false, { "mine" })

  local v = bc.open({ provider = "mock_codex", cwd = dir })
  wait_for(function() return v.session:is_started() end, 5000, "ready")
  local s, finish = v.session, nil
  local real = s.driver.send_prompt
  s.driver.send_prompt = function(_, _, cb) finish = cb end
  assert_true(s:send_prompt("edit things"))
  local function edit(id, status, name, extra)
    s:_on_event({ type = "tool_call", id = id, title = "Edit " .. name, tool_kind = "edit", status = status, content = {
      vim.tbl_extend("force", { type = "diff", path = name, file = dir .. "/" .. name }, extra),
    } })
  end
  write("clean.txt", "1\n2\n3\nFOUR\nfive\nsix\n")
  write("dirty.txt", "1\n3\n")
  edit("e1", "completed", "clean.txt", { oldText = "4\n5", newText = "FOUR\nfive\nsix" })
  edit("e2", "completed", "dirty.txt", { diff = "@@ -1,3 +1,2 @@\n 1\n-2\n 3\n" })
  edit("e3", "failed", "rejected.txt", { oldText = "a", newText = "b" })
  edit("e4", "completed", "new.txt", { whole = true, oldText = "", newText = "x\n" })
  s:_on_event({ type = "tool_call", id = "td", title = "Turn diff", tool_kind = "edit", status = "completed",
    content = { { type = "diff", path = "turn diff", diff = "@@ -1 +1 @@\n-a\n+b\n" } } })
  finish(nil, { stop_reason = "end_turn" })

  local ok, err = pcall(function()
    local text = buf_text(v.buf)
    for _, want in ipairs({ "Edited 3 files", "clean.txt  +3 -2", "dirty.txt  +0 -1  (this file has unsaved", "new.txt  written" }) do
      assert_true(text:find(want, 1, true) ~= nil, "missing " .. want .. "\n" .. text)
    end
    assert_true(vim.api.nvim_buf_get_lines(clean, 3, 4, false)[1] == "FOUR", "clean buffer should be reloaded")
    assert_true(vim.api.nvim_buf_get_lines(dirty, 0, 1, false)[1] == "mine", "unsaved changes must survive")

    local chat_win = vim.api.nvim_get_current_win()
    assert_true(v:open_changed_files(), "quickfix")
    local qf = vim.fn.getqflist()
    local got = vim.tbl_map(function(i) return vim.fs.basename(vim.api.nvim_buf_get_name(i.bufnr)) .. ":" .. i.lnum .. ":" .. i.text end, qf)
    assert_true(vim.deep_equal(got, { "clean.txt:4:+ FOUR", "dirty.txt:2:- 2", "new.txt:1:written" }), vim.inspect(got))
    vim.cmd("cc 1")
    assert_true(vim.api.nvim_win_get_buf(chat_win) == v.buf, "opening an entry must not replace the chat")
    assert_true(vim.api.nvim_get_current_buf() == clean, "entry should open the file")
    vim.cmd("cclose")
    if vim.api.nvim_get_current_win() ~= chat_win then vim.cmd("close") end
    vim.api.nvim_set_current_win(chat_win)

    -- Jumps, with the edit rows rather than the role header above them.
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    local function line() return vim.api.nvim_get_current_line() end
    v:jump("prompt", 1)
    assert_true(line() == "## You", line())
    v:jump("change", 1)
    assert_true(line():find("Edit clean.txt", 1, true) ~= nil, line())
    v:jump("error", 1)
    assert_true(line():find("Edit rejected.txt", 1, true) ~= nil, line())
    v:jump("prompt", 1)
    assert_true(v:is_cursor_in_prompt(), "after the last message comes the input area")
    v:jump("prompt", -1)
    assert_true(line() == "## You", line())
  end)
  s.driver.send_prompt = real
  s:stop()
  vim.o.autoread = autoread
  vim.api.nvim_buf_delete(v.buf, { force = true })
  vim.api.nvim_buf_delete(clean, { force = true })
  vim.api.nvim_buf_delete(dirty, { force = true })
  vim.fn.delete(dir, "rf")
  assert_true(ok, tostring(err))
end)

run_test("quotes collect in the prompt, and hidden chats announce the end of a turn", function()
  local v = bc.open({ provider = "mock_codex" })
  wait_for(function() return v.session:is_started() end, 5000, "ready")
  local s, finish = v.session, nil
  s.driver.send_prompt = function(_, _, cb) finish = cb end
  local orig_input, orig_notify, notes = vim.ui.input, vim.notify, {}
  local answer = "why?"
  vim.ui.input = function(_, cb) cb(answer) end
  vim.notify = function(m) notes[#notes + 1] = m end
  local other
  local ok, err = pcall(function()
    s:send_prompt("go")
    s:_on_event({ type = "assistant_delta", text = "first line\nsecond line" })
    s:_on_event({ type = "tool_call", id = "t", title = "Edit a.txt", tool_kind = "edit", status = "completed", raw_output = "OUT" })
    s:toggle_block(s.blocks[#s.blocks].id)
    v:render_now()

    vim.fn.search("^first line", "w")
    vim.api.nvim_feedkeys(vim.keycode("Vj<localleader>q"), "xt", false)
    assert_true(v:get_prompt_text() == "> first line\n> second line\n\nwhy?", vim.inspect(v:get_prompt_text()))
    assert_true(vim.api.nvim_get_mode().mode == "n", "visual mode should end")
    vim.fn.search("^OUT", "w")
    answer = ""
    vim.cmd("BufferChatQuote")
    assert_true(v:get_prompt_text():sub(-#"why?\n\nAbout Edit a.txt:\n> OUT") == "why?\n\nAbout Edit a.txt:\n> OUT", vim.inspect(v:get_prompt_text()))
    local before = v:get_prompt_text()
    answer = nil
    vim.cmd("BufferChatQuote")
    v:focus_prompt(false)
    answer = "x"
    vim.cmd("BufferChatQuote")
    assert_true(v:get_prompt_text() == before, "dismissing, or quoting the prompt, adds nothing")

    vim.wait(50)
    notes = {}
    finish(nil, { stop_reason = "end_turn" })
    vim.wait(50)
    assert_true(#notes == 0, "a visible chat needs no notification")
    s:send_prompt("again")
    vim.cmd("enew")
    other = vim.api.nvim_get_current_buf()
    finish(nil, { stop_reason = "end_turn" })
    vim.wait(50)
    assert_true(#notes == 1 and notes[1]:find("finished", 1, true) ~= nil, vim.inspect(notes))
    vim.cmd("BufferChatNext")
    assert_true(vim.api.nvim_get_current_buf() == v.buf and not v._unseen, "should open the finished chat")
  end)
  vim.ui.input, vim.notify = orig_input, orig_notify
  s:stop()
  vim.api.nvim_buf_delete(v.buf, { force = true })
  if other then pcall(vim.api.nvim_buf_delete, other, { force = true }) end
  assert_true(ok, tostring(err))
end)

---Run fn with a group chat whose providers are driven by the test.
local function with_group(fn)
  local group = require("buffer-chat.group")
  local tmp = vim.fn.tempname()
  local cwd = tmp .. "/project"
  vim.fn.mkdir(cwd, "p")
  local orig_stdpath, orig_notify = vim.fn.stdpath, vim.notify
  vim.fn.stdpath = function(what)
    return what == "state" and tmp .. "/state" or orig_stdpath(what)
  end
  local h = { cwd = cwd, group = group, views = {}, prompts = {}, finish = {}, notes = {} }
  vim.notify = function(m) table.insert(h.notes, m) end
  function h.open()
    h.v = bc.open_group({ cwd = cwd })
    h.g = h.v.session
    table.insert(h.views, h.v)
    -- Some CLIs are ready at once, so capture prompts from the moment a member exists.
    h.g._new_member = function(self, name, provider)
      local m, e = group._Group._new_member(self, name, provider)
      m.driver.send_prompt = function(_, p, cb)
        h.prompts[name] = h.prompts[name] or {}
        table.insert(h.prompts[name], p)
        h.finish[name] = cb
      end
      return m, e
    end
  end
  function h.say(text)
    h.v:clear_prompt()
    h.v:append_prompt_text(text)
    h.v:submit()
  end
  function h.wait_prompt(name, n)
    wait_for(function() return h.prompts[name] and #h.prompts[name] == n end, 5000, name .. " prompt " .. n)
    return h.prompts[name][n]
  end
  function h.done(name, text)
    if text then
      h.g.members[name]:_on_event({ type = "assistant_delta", text = text })
    end
    h.finish[name](nil, { stop_reason = "end_turn" })
    vim.wait(30)
  end
  function h.text()
    h.v:render_now()
    return buf_text(h.v.buf)
  end
  function h.has(part)
    local text = h.text()
    assert_true(text:find(part, 1, true) ~= nil, "missing: " .. part .. "\nin:\n" .. text)
  end
  function h.lacks(part)
    local text = h.text()
    assert_true(text:find(part, 1, true) == nil, "unexpected: " .. part .. "\nin:\n" .. text)
  end
  local ok, err = pcall(function()
    h.open()
    fn(h)
  end)
  for _, v in ipairs(h.views) do
    pcall(vim.api.nvim_buf_delete, v.buf, { force = true })
  end
  vim.wait(20)
  vim.fn.stdpath, vim.notify = orig_stdpath, orig_notify
  vim.fn.delete(tmp, "rf")
  assert_true(ok, tostring(err))
end

run_test("group chat: notes, mentions, shared history, queueing, restore, and clear", function()
  with_group(function(h)
    local group, g = h.group, h.g
    local mentions = group.parse_mentions("请@mock_claude看看, me@mock_agy @mock_agy/x.lua @mock_codex2 (@mock_codex). @mock_claude\n> @mock_agy")
    assert_true(vim.deep_equal(mentions, { "mock_claude", "mock_codex" }), vim.inspect(mentions))
    assert_true(bc.open_group({ cwd = h.cwd }) == h.v, "one group per directory")

    h.say("note: use tabs")
    assert_true(h.v:get_prompt_text() == "", "prompt should be cleared")
    assert_true(next(g.members) == nil and not g:is_busy(), "a note starts nobody")
    h.say("@mock_claude pick a name")
    local p = h.wait_prompt("mock_claude", 1)
    assert_true(p:find("note: use tabs", 1, true) and p:find('needs_reply="true">\n@mock_claude pick', 1, true), p)
    h.has("## You → mock_claude\n@mock_claude pick a name\n\n## mock_claude\nThinking... · [log](buffer-chat://mock_claude/")

    -- A second provider works at the same time; more work for a busy one is a separate task.
    h.say("@mock_codex and @mock_claude#1 more")
    p = h.wait_prompt("mock_codex", 1)
    assert_true(p:find("- mock_claude (in progress): @mock_claude pick a name", 1, true) ~= nil, p)
    h.has("## mock_claude\nQueued")
    h.done("mock_codex", "codex says hi")
    h.done("mock_claude", "call it Foo")
    p = h.wait_prompt("mock_claude", 2)
    assert_true(p:find('needs_reply="true">\n@mock_codex and @mock_claude#1 more', 1, true) ~= nil, p)
    assert_true(p:find('<message from="mock_codex"[^\n]*>\ncodex says hi') ~= nil, p)
    assert_true(not p:find("call it Foo", 1, true) and not p:find("use tabs", 1, true) and not p:find("You are", 1, true), "only unread messages: " .. p)
    h.lacks("Queued")

    -- Cancelling ends the turn and drops queued work.
    h.say("@mock_claude#1 later")
    g.members.mock_claude.driver.cancel = function() h.finish.mock_claude(nil, { stop_reason = "cancelled" }) end
    g:cancel()
    wait_for(function() return not g:is_busy() end, 5000, "cancelled")
    vim.wait(50)
    assert_true(#h.prompts.mock_claude == 2, "queued work should be dropped")
    h.has("Cancelled before it started")

    -- After a stop, the next mention starts a session that gets the whole chat.
    local claude = g.members.mock_claude
    g:stop()
    h.say("@mock_claude again")
    p = h.wait_prompt("mock_claude", 3)
    assert_true(g.members.mock_claude ~= claude and p:find("use tabs", 1, true) and p:find("call it Foo", 1, true), p)
    group.MAX_UNREAD_BYTES = 10
    g._read.mock_codex = 0
    local short = g:_build_prompt({ name = "mock_codex", msg = g.messages[2], deps = {} })
    group.MAX_UNREAD_BYTES = 60000
    assert_true(short:find("older messages are left out", 1, true) and short:find(group.log_path(h.cwd), 1, true), short)

    -- Messages survive closing the buffer; the agents' logs do not.
    local log_buf = h.v._logs[g.members.mock_claude].buf
    vim.api.nvim_buf_delete(h.v.buf, { force = true })
    wait_for(function() return not vim.api.nvim_buf_is_valid(log_buf) end, 1000, "logs deleted with the group")
    h.open()
    h.has("note: use tabs")
    assert_true(h.text():find("## mock_claude\nDone · %d%d%d%d%-[^\n]*\n\ncall it Foo") ~= nil, h.text())

    local items
    require("buffer-chat.completion").get_completions(h.g, "@mock_c", 0, 7, function(res) items = res.items end)
    wait_for(function() return items end, 5000, "completion")
    assert_true(vim.iter(items):any(function(i) return i.label == "@mock_claude" end), "providers should be completed")

    h.say("/clear")
    assert_true(#h.v.session.messages == 0, "clear should empty the chat")
    h.lacks("use tabs")
    assert_true(vim.fn.filereadable(group.log_path(h.cwd)) == 0, "clear should delete the log")
  end)
end)

run_test("group chat: agents show one status line, then their output; the rest is in their log", function()
  with_group(function(h)
    local g = h.g
    h.say("@mock_claude fix it")
    h.wait_prompt("mock_claude", 1)
    local claude = g.members.mock_claude
    claude:_on_event({ type = "thought_delta", text = "SECRET" })
    claude:_on_event({ type = "assistant_delta", text = "Let me look." })
    h.has("## mock_claude\nWriting... · [log]")
    claude:_on_event({ type = "tool_call", id = "t", title = "Read\na.lua", status = "in_progress" })
    h.has("## mock_claude\nRead a.lua · 1 tool call · [log]")
    claude:_on_event({ type = "plan", entries = { { content = "one", status = "completed" }, { content = "two", status = "in_progress" } } })
    h.has("## mock_claude\n[2/2] two · Read a.lua · 1 tool call · [log]")
    claude:_on_event({ type = "tool_call", id = "t", status = "completed", raw_output = "OUT" })
    h.lacks("SECRET")
    h.lacks("Let me look")

    -- An open question is shown and answered in the group, and gone afterwards.
    local answered
    claude:_on_event({ type = "permission", tool_call = { title = "Run x" }, options = { { optionId = "y", kind = "allow_once", name = "Yes" } }, respond = function(o) answered = o end })
    h.has("Needs your answer: Run x")
    h.has("### Permission Required\nRun x")
    permission.respond(g, "allow_once")
    assert_true(answered and answered.optionId == "y" and #g.pending_permissions == 0, "permission should be answered")
    h.lacks("Run x")

    h.done("mock_claude", "All fixed.")
    assert_true(h.text():find("## mock_claude\nDone in 0s · %[log%]%b()\n\nAll fixed%.\n") ~= nil, h.text())
    h.lacks("Let me look")
    assert_true(g.messages[2].text == "All fixed.", "others get the final output only: " .. g.messages[2].text)

    -- The link names a real buffer, and <CR> and gf open it at the task.
    local url = h.text():match("%[log%]%((.-)%)")
    for _, key in ipairs({ "<CR>", "gf" }) do
      vim.api.nvim_set_current_buf(h.v.buf)
      vim.fn.search("^Done in", "w")
      vim.api.nvim_feedkeys(vim.keycode(key), "x", false)
      local log = vim.api.nvim_get_current_buf()
      assert_true(vim.api.nvim_buf_get_name(log) == url, key .. " should open " .. url)
      local text = buf_text(log)
      for _, part in ipairs({ "SECRET", "Let me look.", "[completed] Read", "Run x", "All fixed." }) do
        assert_true(text:find(part, 1, true) ~= nil, "log should have " .. part .. ": " .. text)
      end
      assert_true(not text:find("needs_reply", 1, true), "the log shows the user's message, not the whole prompt")
      assert_true(vim.api.nvim_get_current_line() == "## You", vim.api.nvim_get_current_line())
    end

    -- A log follows its session, and what is typed there goes through the group.
    local log = require("buffer-chat.view").get(vim.api.nvim_get_current_buf())
    log:append_prompt_text("and now the tests")
    log:submit()
    h.wait_prompt("mock_claude", 2)
    assert_true(g.messages[3].text == "@mock_claude and now the tests", g.messages[3].text)
    claude:_on_event({ type = "assistant_delta", text = "live text" })
    wait_for(function() return buf_text(log.buf):find("live text", 1, true) end, 1000, "log is live")
    log:clear()
    assert_true(log.session == claude and #g.messages == 3, "clear in a log should do nothing")

    -- Closing a log does not stop the agent; the link opens it again.
    vim.api.nvim_buf_delete(log.buf, { force = true })
    assert_true(claude:is_busy(), "agent should go on")
    vim.api.nvim_set_current_buf(h.v.buf)
    h.v:render_now()
    vim.fn.search("^Writing", "w")
    assert_true(h.v:open_log_at_cursor() and buf_text(0):find("live text", 1, true) ~= nil, "log should reopen")

    -- A failure is explained in the status line.
    h.finish.mock_claude({ message = "boom" }, nil)
    vim.wait(30)
    h.has("Failed: Prompt failed: boom")
  end)
end)

run_test("group chat: tasks wait for other agents", function()
  with_group(function(h)
    local g, parse = h.g, h.group.parse_mentions
    local _, after = parse("@mock_claude fix, @mock_codex after:mock_claude,@mock_agy review")
    assert_true(vim.deep_equal(after, { mock_claude = {}, mock_codex = { "mock_claude", "mock_agy" } }), vim.inspect(after))
    local names
    names, after = parse("after:mock_agy @mock_claude @mock_codex go hereafter:mock_claude")
    assert_true(#names == 2 and vim.deep_equal(after, { mock_claude = { "mock_agy" }, mock_codex = { "mock_agy" } }), vim.inspect(after))

    -- The user names the dependency.
    h.say("@mock_claude fix, @mock_codex after:mock_claude review")
    h.wait_prompt("mock_claude", 1)
    h.has("## mock_codex\nWaiting for mock_claude\n")
    assert_true(h.prompts.mock_claude[1]:find("- mock_codex (waiting for you to finish)", 1, true) ~= nil, h.prompts.mock_claude[1])
    assert_true(not h.prompts.mock_claude[1]:find("WAIT_FOR", 1, true), "waiting back would never end")
    -- Unrelated work does not have to wait, and leaves the waiting task alone.
    h.say("@mock_codex what time is it?")
    local p = h.wait_prompt("mock_codex", 1)
    assert_true(p:find('later="true">\n@mock_claude fix', 1, true) ~= nil, p)
    h.done("mock_codex", "noon")
    assert_true(#h.prompts.mock_codex == 1, "still waiting")
    h.done("mock_claude", "FIXED")
    p = h.wait_prompt("mock_codex", 2)
    assert_true(p:find('needs_reply="true">\n@mock_claude fix', 1, true) and p:find(">\nFIXED\n", 1, true), p)
    h.done("mock_codex", "looks good")

    -- The agent decides to wait, and its status line is reused.
    h.say("@mock_claude refactor")
    h.wait_prompt("mock_claude", 2)
    h.say("@mock_codex document the refactoring")
    p = h.wait_prompt("mock_codex", 3)
    assert_true(p:find("- mock_claude (in progress): @mock_claude refactor", 1, true) and p:find("WAIT_FOR: name", 1, true), p)
    local items = #g._items
    h.done("mock_codex", "I need the result.\nWAIT_FOR: mock_claude")
    assert_true(h.text():find("## mock_codex\nWaiting for mock_claude · [log]", 1, true) ~= nil and #g._items == items, h.text())
    assert_true(not vim.iter(g.messages):any(function(m) return m.text:find("WAIT_FOR", 1, true) end), "waiting is not an answer")
    h.done("mock_claude", "REFACTORED")
    p = h.wait_prompt("mock_codex", 4)
    assert_true(p:find(">\nREFACTORED\n", 1, true) and p:find('needs_reply="true">\n@mock_codex document', 1, true), p)
    h.done("mock_codex", "WAIT_FOR: mock_claude")
    assert_true(not g:is_busy(), "there is nothing left to wait for")

    -- Circles are refused, and work is not built on something that failed.
    h.v:clear_prompt()
    h.say("@mock_claude after:mock_codex a @mock_codex after:mock_claude b")
    assert_true(not g:is_busy() and h.v:get_prompt_text():find("after:", 1, true), "a circle should not be sent")
    h.say("@mock_claude x @mock_codex after:mock_claude y")
    h.wait_prompt("mock_claude", 3)
    h.finish.mock_claude({ message = "boom" }, nil)
    vim.wait(30)
    h.has("Not run: mock_claude did not finish.")
    assert_true(#h.prompts.mock_codex == 4 and not g:is_busy(), "dependent task should not run")
  end)
end)

run_test("group chat: a busy provider takes new tasks in another session", function()
  with_group(function(h)
    local g = h.g
    local names, after = h.group.parse_mentions("@mock_claude#2 a @mock_claude#123 b @mock_claude#2x c after:mock_claude#1")
    assert_true(vim.deep_equal(names, { "mock_claude#2", "mock_claude" }), vim.inspect(names))
    assert_true(vim.deep_equal(after.mock_claude, { "mock_claude#1" }), vim.inspect(after))

    h.say("@mock_claude first")
    h.wait_prompt("mock_claude", 1)
    h.say("@mock_claude second")
    local p = h.wait_prompt("mock_claude#2", 1)
    assert_true(p:find('You are "mock_claude#2"', 1, true) and p:find("- mock_claude (in progress): @mock_claude first", 1, true), p)
    assert_true(p:find('needs_reply="true">\n@mock_claude second', 1, true) and not p:find('later="true">', 1, true), p)
    h.has("## mock_claude#2\nThinking... · [log](buffer-chat://mock_claude-2/")

    -- after: its own name queues instead, for all its sessions, and does not hold up others.
    h.say("@mock_claude after:mock_claude#1 third")
    h.say("@mock_codex after:mock_claude check")
    h.has("Waiting for mock_claude, mock_claude#2")
    assert_true(not g.members["mock_claude#3"], "third should wait")

    -- The log of a busy session queues for that session.
    local log = h.v._logs[g.members["mock_claude#2"]]
    log:append_prompt_text("more")
    log:submit()
    assert_true(g.messages[#g.messages].text == "@mock_claude#2 more", g.messages[#g.messages].text)
    assert_true(g:mention_of(g.members.mock_claude) == "@mock_claude#1", "busy first session")
    h.has("## mock_claude#2\nQueued")

    -- Sessions finish independently and see each other's output.
    h.done("mock_claude#2", "SECOND")
    p = h.wait_prompt("mock_claude#2", 2)
    assert_true(p:find("@mock_claude#2 more", 1, true) and not p:find("SECOND", 1, true), p)
    assert_true(#h.prompts.mock_claude == 1, "first is still running")
    h.done("mock_claude", "FIRST")
    p = h.wait_prompt("mock_claude", 2)
    assert_true(p:find('<message from="mock_claude#2"[^\n]*>\nSECOND') ~= nil and p:find("after:mock_claude#1 third", 1, true), p)
    assert_true(not h.prompts.mock_codex, "check waits for every session")
    h.done("mock_claude#2", "MORE")
    h.done("mock_claude", "THIRD")
    p = h.wait_prompt("mock_codex", 1)
    assert_true(p:find("FIRST", 1, true) and p:find("MORE", 1, true), p)
    h.done("mock_codex", "ok")

    -- Idle sessions are reused, and a session that waits for another agent is not taken.
    h.say("@mock_codex work")
    h.wait_prompt("mock_codex", 2)
    h.say("@mock_claude depends")
    h.wait_prompt("mock_claude", 3)
    h.done("mock_claude", "WAIT_FOR: mock_codex")
    h.say("@mock_claude other")
    h.wait_prompt("mock_claude#2", 3)
    h.done("mock_codex", "WORKED")
    p = h.wait_prompt("mock_claude", 4)
    assert_true(p:find("WORKED", 1, true) ~= nil, p)
    h.done("mock_claude", "a")
    h.done("mock_claude#2", "b")
    assert_true(not g:is_busy() and vim.tbl_count(g.members) == 3, "sessions should be reused")

    local items
    require("buffer-chat.completion").get_completions(g, "@mock_c", 0, 7, function(res) items = res.items end)
    wait_for(function() return items end, 5000, "completion")
    assert_true(vim.iter(items):any(function(i) return i.label == "@mock_claude#2" end), "sessions should be completed")
  end)
end)

print(string.format("\nSummary: %d passed, %d failed", passed, failed))
if failed > 0 then
  vim.cmd("cq 1")
end
