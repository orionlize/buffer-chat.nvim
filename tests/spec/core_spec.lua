local t = require("helpers")
local bc = require("buffer-chat")
local util = require("buffer-chat.util")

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
  local rpc = require("buffer-chat.jsonrpc").new({ cmd = {} })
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
  local rpc = require("buffer-chat.jsonrpc").new({ cmd = {}, request_timeout_ms = 1000 })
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
  local transport = require("buffer-chat.transport")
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
  local t = require("buffer-chat.transport").new({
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
  local t = require("buffer-chat.transport").new({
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
  local cfg = require("buffer-chat.config").options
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
    }, require("buffer-chat.health").check)
  end)
  assert_true(table.concat(ok):find("provider 'found': 'python3' found", 1, true), vim.inspect(ok))
  local text = table.concat(warnings, "\n")
  assert_true(text:find("provider 'missing': [^\n]+not found") and text:find("provider 'unknown': unknown CLI adapter"), text)
end)
