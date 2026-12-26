local t = require("helpers")
local bc = require("huddle")
local drivers = require("huddle.drivers")
local render = require("huddle.render")
local util = require("huddle.util")

local root = t.root
local mock_cli = t.mock_cli
local assert_true = t.assert_true
local wait_for = t.wait_for
local buf_text = t.buf_text
local run_test = t.run_test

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

    -- Invoking :Huddle resume from a locked history line resumes in the same buffer cleanly
    local old_codex_buf = v_codex.buf
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = v_codex.buf })
    assert_true(vim.bo[v_codex.buf].modifiable == false, "precondition: cursor on locked history")
    vim.cmd("Huddle resume mock_codex codex-saved-1")
    local v_cmd = require("huddle.view").get(vim.api.nvim_get_current_buf())
    assert_true(v_cmd == v_codex and v_cmd.buf == old_codex_buf, ":Huddle resume should resume in the current buffer")
    wait_for(function()
      return v_cmd.session.state == "idle" and buf_text(v_cmd.buf):find("Old answer", 1, true) ~= nil
    end, 5000, "cmd resume codex ready")
    assert_true(vim.bo[v_cmd.buf].modifiable == true, ":Huddle resume should leave prompt modifiable")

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

run_test("model_label omits effort, select_config avoids nil, and last selected model persists", function()
  local state_mod = require("huddle.state")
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
    local session_mod = require("huddle.session")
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

run_test("Huddle resume in non-chat buffer selects provider then session and reuses current buffer", function()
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
    vim.cmd("Huddle resume")
    assert_true(#select_prompts == 2, "expected provider select then session select, got " .. tostring(#select_prompts))
    assert_true(type(selected_provider_items) == "table" and vim.tbl_contains(selected_provider_items, "mock_codex"), "provider picker should include mock_codex")
    assert_true(select_prompts[1]:lower():find("provider", 1, true) ~= nil, "first prompt should select provider")
    assert_true(select_prompts[2]:lower():find("session", 1, true) ~= nil, "second prompt should select session")

    assert_true(vim.api.nvim_get_current_buf() == target_buf, "Huddle resume should reuse current buffer without opening a new one")
    local v = require("huddle.view").get(target_buf)
    assert_true(v ~= nil, "target buffer should now host the resumed huddle view")
    wait_for(function()
      return v.session.state == "idle"
        and v.session.session_id == "codex-saved-1"
        and buf_text(target_buf):find("Old answer", 1, true) ~= nil
    end, 5000, "non-chat Huddle resume replay ready")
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
        title = "read_file lua/huddle/render.lua:L1-L20",
        tool_kind = "read",
        status = "completed",
        expanded = true,
        locations = {
          { path = "lua/huddle/render.lua", line = 1 },
          { path = "lua/huddle/view.lua" },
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

  assert_true(found["HuddleShell:git status -sb"], "expected HuddleShell on agy run_command")
  assert_true(found["HuddleShell:ls -la"], "expected HuddleShell on codex execute command")
  assert_true(found["HuddlePath:lua/huddle/render.lua:L1-L20"], "expected HuddlePath on read_file title")
  assert_true(found["HuddlePath:lua/huddle/render.lua:1"], "expected HuddlePath on first files: location")
  assert_true(found["HuddlePath:lua/huddle/view.lua"], "expected HuddlePath on second files: location")
  assert_true(found["HuddleShell:pytest -q"], "expected HuddleShell on permission command title")
end)

run_test("Huddle resume does not hijack nofile/plugin buffers like snacks_dashboard", function()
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
  local session_mod = require("huddle.session")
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
  local anim_ns = vim.api.nvim_get_namespaces()["huddle_anim"]
  assert_true(anim_ns ~= nil, "huddle_anim namespace should exist")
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
    vim.api.nvim_feedkeys(vim.keycode("V<localleader>q"), "xt", false)
    assert_true(v:get_prompt_text():sub(-#"why?\n\nAbout Edit a.txt:\n> OUT") == "why?\n\nAbout Edit a.txt:\n> OUT", vim.inspect(v:get_prompt_text()))
    vim.api.nvim_feedkeys(vim.keycode("<localleader>o"), "xt", false)
    local full = vim.api.nvim_get_current_buf()
    assert_true(full ~= v.buf and buf_text(full):find("OUT", 1, true) ~= nil, "full tool output opens")
    vim.api.nvim_feedkeys("q", "xt", false)
    assert_true(vim.api.nvim_get_current_buf() == v.buf, "q closes the tool output")
    local before = v:get_prompt_text()
    answer = nil
    vim.api.nvim_feedkeys(vim.keycode("V<localleader>q"), "xt", false)
    v:focus_prompt(false)
    answer = "x"
    vim.api.nvim_feedkeys(vim.keycode("V<localleader>q"), "xt", false)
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
    vim.cmd("Huddle next")
    assert_true(vim.api.nvim_get_current_buf() == v.buf and not v._unseen, "should open the finished chat")
  end)
  vim.ui.input, vim.notify = orig_input, orig_notify
  s:stop()
  vim.api.nvim_buf_delete(v.buf, { force = true })
  if other then pcall(vim.api.nvim_buf_delete, other, { force = true }) end
  assert_true(ok, tostring(err))
end)
