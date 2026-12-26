local t = require("helpers")
local bc = require("huddle")

local mock_cli = t.mock_cli
local assert_true = t.assert_true
local wait_for = t.wait_for
local buf_text = t.buf_text
local run_test = t.run_test

local function submit(view, text)
  view:clear_prompt()
  view:append_prompt_text(text)
  view:submit()
end

---Send a `/handoff` and wait for the new chat.
local function handoff(src, args)
  submit(src, "/handoff " .. args)
  assert_true(src:get_prompt_text() == "", "the command leaves the prompt")
  wait_for(function() return vim.api.nvim_get_current_buf() ~= src.buf end, 5000, "new chat")
  return require("huddle.view").get(vim.api.nvim_get_current_buf())
end

run_test("handoff drafts in the source chat and fills the new chat without sending", function()
  local relay = require("huddle.relay")
  local p, rest = relay._parse_args("mock_codex run phase 100%")
  assert_true(p == "mock_codex" and rest == "run phase 100%", "provider should be split from goal")
  p, rest = relay._parse_args("run phase one")
  assert_true(p == nil and rest == "run phase one", "goal without provider should stay whole")
  assert_true(relay._extract_draft("Sure:\n<handoff>\nDo X\n</handoff>\nok") == "Do X", "draft tags should be stripped")
  assert_true(relay._extract_draft("Do X") == "Do X", "untagged draft should be kept")

  local src = bc.open({ provider = "mock_claude" })
  wait_for(function() return src.session.state == "idle" end, 5000, "source ready")
  submit(src, "/handoff mock_codex too early")
  vim.wait(50)
  assert_true(vim.api.nvim_get_current_buf() == src.buf, "handoff needs an answer first")
  assert_true(src:get_prompt_text() == "/handoff mock_codex too early", "a refused command stays in the prompt")
  src:clear_prompt()
  src.session:send_prompt("hello")
  wait_for(function() return not src.session:is_busy() end, 5000, "source answered")

  local dst = handoff(src, "mock_codex run phase 100%")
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
  local same = handoff(src, "keep going")
  assert_true(same ~= src and same.session.provider_name == "mock_claude", "handoff should default to the source provider")
  wait_for(function() return same:get_prompt_text() == "Claude reply done!" end, 5000, "same-provider draft")
  vim.api.nvim_buf_delete(same.buf, { force = true })

  -- Failed turn: nothing is inserted.
  vim.api.nvim_set_current_buf(src.buf)
  local orig = src.session.driver.send_prompt
  src.session.driver.send_prompt = function(_, _, cb) cb({ message = "boom" }, nil) end
  local failed_dst = handoff(src, "mock_codex go")
  src.session.driver.send_prompt = orig
  assert_true(failed_dst:get_prompt_text() == "", "failed handoff must not insert text")
  vim.api.nvim_buf_delete(failed_dst.buf, { force = true })

  -- The key asks for the goal.
  vim.api.nvim_set_current_buf(src.buf)
  local orig_input = vim.ui.input
  vim.ui.input = function(_, cb) cb("by key") end
  vim.api.nvim_feedkeys(vim.keycode("<localleader>h"), "xt", false)
  wait_for(function() return vim.api.nvim_get_current_buf() ~= src.buf end, 5000, "chat from the key")
  vim.ui.input = orig_input
  vim.api.nvim_buf_delete(0, { force = true })
  vim.api.nvim_buf_delete(src.buf, { force = true })
end)

run_test("review sends the last exchange to a restricted reviewer", function()
  local config = require("huddle.config")
  local views = require("huddle.view")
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
    vim.api.nvim_feedkeys(vim.keycode("<localleader>v"), "xt", false)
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
    for _, want in ipairs({ "> original request", "> Claude reply done!" }) do
      assert_true(sent:find(want, 1, true) ~= nil, "review prompt should contain " .. want)
    end
    assert_true(dst:get_prompt_text() == "", "prompt should be cleared after sending")
    assert_true(config.options.providers[provider].initial_mode == nil, "user config must not change")
    vim.api.nvim_buf_delete(dst.buf, { force = true })

    -- false asks.
    vim.api.nvim_set_current_buf(src.buf)
    local orig_select, asked = vim.ui.select, nil
    vim.ui.select = function(items) asked = items end
    config.options.review_provider = false
    vim.api.nvim_feedkeys(vim.keycode("<localleader>v"), "xt", false)
    vim.ui.select = orig_select
    config.options.review_provider = default_reviewer
    assert_true(asked and not vim.tbl_contains(asked, "mock_claude"), "false should ask among other providers")
    vim.api.nvim_buf_delete(src.buf, { force = true })
  end
end)

run_test("messages sent mid-turn reach the agent and the turn ends once", function()
  local config = require("huddle.config")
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
