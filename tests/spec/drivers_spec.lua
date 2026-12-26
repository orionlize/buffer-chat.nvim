local t = require("helpers")
local bc = require("buffer-chat")
local drivers = require("buffer-chat.drivers")
local permission = require("buffer-chat.permission")
local providers = require("buffer-chat.providers")
local render = require("buffer-chat.render")

local root = t.root
local mock_cli = t.mock_cli
local assert_true = t.assert_true
local wait_for = t.wait_for
local buf_text = t.buf_text
local run_test = t.run_test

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
