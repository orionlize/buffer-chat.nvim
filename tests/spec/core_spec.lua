local t = require("helpers")
local bc = require("huddle")
local util = require("huddle.util")

local root = t.root
local log_file = t.log_file
local assert_true = t.assert_true
local wait_for = t.wait_for
local run_test = t.run_test
local with_stubs = t.with_stubs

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

run_test("commands and plugin entrypoint load cleanly", function()
  dofile(root .. "/plugin/huddle.lua")
  local function plugin_commands(cmds)
    return vim.tbl_filter(function(name) return name:find("^Huddle") ~= nil end, vim.tbl_keys(cmds))
  end
  assert_true(vim.deep_equal(plugin_commands(vim.api.nvim_get_commands({})), { "Huddle" }), "one global command")

  local v = bc.open({ provider = "mock_codex", cwd = root })
  assert_true(#plugin_commands(vim.api.nvim_buf_get_commands(v.buf, {})) == 0, "no commands of its own in a chat")
  vim.api.nvim_buf_delete(v.buf, { force = true })
end)

run_test(":Huddle runs subcommands and completes them", function()
  local function complete(line) return vim.fn.getcompletion(line, "cmdline") end
  assert_true(vim.deep_equal(complete("Huddle re"), { "ref", "resume" }), vim.inspect(complete("Huddle re")))
  assert_true(vim.deep_equal(complete("Huddle chat mock_c"), { "mock_claude", "mock_codex" }), "providers")
  assert_true(vim.deep_equal(complete("1,2Huddle resume mock_a"), { "mock_agy" }), "providers after a range")
  assert_true(#complete("Huddle next ") == 0 and #complete("Huddle resume mock_agy ") == 0, "nothing to complete")

  vim.cmd("Huddle chat mock_claude")
  local v = require("huddle.view").get(vim.api.nvim_get_current_buf())
  assert_true(v and v.session.provider_name == "mock_claude", "chat opens with the provider")

  vim.cmd("Huddle ref")
  assert_true(v:get_prompt_text() == "", "a chat is not a file to refer to")
  local file = vim.fn.tempname() .. ".txt"
  vim.fn.writefile({ "a", "b", "c" }, file)
  vim.cmd.edit(file)
  local file_buf = vim.api.nvim_get_current_buf()
  vim.cmd("2,3Huddle ref")
  local ref = "@" .. vim.fn.fnamemodify(file, ":.")
  assert_true(v:get_prompt_text():find(ref .. ":L2-L3", 1, true) ~= nil, v:get_prompt_text())
  v:clear_prompt()
  vim.cmd("Huddle ref")
  assert_true(vim.trim(v:get_prompt_text()) == ref, v:get_prompt_text())

  vim.cmd("Huddle log")
  assert_true(vim.api.nvim_buf_get_name(0) == vim.uv.fs_realpath(log_file) or vim.api.nvim_buf_get_name(0) == log_file, "log opens")
  vim.api.nvim_buf_delete(0, { force = true })
  vim.api.nvim_buf_delete(file_buf, { force = true })
  vim.api.nvim_buf_delete(v.buf, { force = true })
  os.remove(file)
end)

run_test("chats saved as buffer-chat are used until there is a huddle directory", function()
  local state = vim.fn.tempname()
  with_stubs(vim.fn, { stdpath = function() return state end }, function()
    assert_true(util.state_dir() == state .. "/huddle", "new installation")
    vim.fn.mkdir(state .. "/buffer-chat", "p")
    assert_true(util.state_dir() == state .. "/buffer-chat", "old chats")
    vim.fn.mkdir(state .. "/huddle", "p")
    assert_true(util.state_dir() == state .. "/huddle", "moved")
  end)
  vim.fn.delete(state, "rf")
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

run_test("jsonrpc: late, invalid and duplicate responses cannot complete another request", function()
  local rpc = require("huddle.jsonrpc").new({ cmd = {} })
  local sent, results = {}, {}
  rpc._transport.send = function(_, line)
    table.insert(sent, vim.json.decode(line))
    return true
  end
  local function reply(err, result)
    table.insert(results, err and err.code or result)
  end
  rpc:request("slow", {}, reply, 10)
  rpc:request("next", {}, reply)
  wait_for(function() return #results > 0 end, 1000, "request timeout")
  rpc:_on_line("not JSON")
  rpc:_on_line(vim.json.encode({ id = sent[1].id, result = "late" }))
  local line = vim.json.encode({ id = sent[2].id, result = "ok" })
  rpc:_on_line(line)
  rpc:_on_line(line)
  rpc:stop()
  assert_true(vim.deep_equal(results, { -32001, "ok" }), vim.inspect(results))
end)

run_test("jsonrpc: send failure releases its timer and reports the error only once", function()
  local rpc = require("huddle.jsonrpc").new({ cmd = {}, request_timeout_ms = 1000 })
  local timer, calls, failure = nil, 0, nil
  rpc._transport.send = function(_, line)
    timer = rpc._pending[vim.json.decode(line).id].timer
    return false, "pipe closed"
  end
  rpc:request("status", {}, function(err)
    calls, failure = calls + 1, err
  end)
  assert_true(timer:is_closing() and not next(rpc._pending), "timer and pending entry released")
  rpc:stop()
  assert_true(calls == 1 and failure.code == -32000 and failure.message == "pipe closed", vim.inspect(failure))
end)

run_test("transport: missing executable fails without leaving a writable process", function()
  local transport = require("huddle.transport")
  for _, cmd in ipairs({ {}, { vim.fn.tempname() } }) do
    local t = transport.new({ cmd = cmd, on_line = function() end })
    local ok, err = t:start()
    assert_true(not ok and type(err) == "string" and err ~= "", tostring(err))
    assert_true(not t:is_running() and not t:send("test") and not t:signal(15), "no process")
    t:stop()
  end
end)

run_test("transport: flushes stdout and stderr without final newlines before exit", function()
  local out, errors, exit = {}, {}, nil
  local t = require("huddle.transport").new({
    cmd = { "python3", "-c", [[import sys
sys.stdout.write("one\r\n\ntwo\r")
sys.stderr.write("warning\r\ndetail")
sys.exit(7)]] },
    on_line = function(line) table.insert(out, line) end,
    on_stderr = function(line) table.insert(errors, line) end,
    on_exit = function(code) exit = { code, #out, #errors } end,
  })
  local ok, err = t:start()
  assert_true(ok, tostring(err))
  wait_for(function() return exit ~= nil end, 3000, "python exit")
  assert_true(vim.deep_equal(exit, { 7, 2, 2 }), vim.inspect(exit))
  assert_true(vim.deep_equal(out, { "one", "two" }), vim.inspect(out))
  assert_true(vim.deep_equal(errors, { "warning", "detail" }), vim.inspect(errors))
  assert_true(not t:is_running() and not t:send("late"), "closed on exit")
end)

run_test("transport: stop escalates once when the process ignores SIGTERM", function()
  local signals, exited = {}, false
  local t = require("huddle.transport").new({
    cmd = { "stub" }, on_line = function() end, on_exit = function() exited = true end,
  })
  with_stubs(vim, { system = function(_, _, on_exit)
    return {
      write = function() end,
      kill = function(_, sig)
        table.insert(signals, sig)
        if sig == 9 then on_exit({ signal = sig }) end
      end,
    }
  end }, function()
    assert_true(t:start(), "stub started")
  end)
  t:stop()
  local timer = t._kill_timer
  t:stop()
  wait_for(function() return exited end, 3500, "forced exit")
  assert_true(vim.deep_equal(signals, { 15, 9 }), vim.inspect(signals))
  assert_true(timer:is_closing() and not t._kill_timer, "kill timer released")
end)

run_test("health: reports configured executables, missing CLIs and unknown adapters", function()
  local cfg = require("huddle.config").options
  local ok, warnings = {}, {}
  with_stubs(cfg, { providers = {
    found = { adapter = "codex", cmd = { "python3" } },
    missing = { adapter = "claude", cmd = { vim.fn.tempname() } },
    unknown = { adapter = "unknown" },
  } }, function()
    with_stubs(vim.health, {
      start = function() end, info = function() end,
      ok = function(msg) table.insert(ok, msg) end,
      warn = function(msg) table.insert(warnings, msg) end,
    }, require("huddle.health").check)
  end)
  assert_true(table.concat(ok):find("provider 'found': 'python3' found", 1, true), vim.inspect(ok))
  local text = table.concat(warnings, "\n")
  assert_true(text:find("provider 'missing': [^\n]+not found") and text:find("provider 'unknown': unknown CLI adapter"), text)
end)
