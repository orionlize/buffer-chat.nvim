---Setup and helpers shared by the specs.
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")

local bc = require("buffer-chat")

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

-- `TEST_SHARD=2/4` runs every fourth test, starting with the second, to run parts at the same time.
local shard, shards = (vim.env.TEST_SHARD or "1/1"):match("^(%d+)/(%d+)$")
local test_count = 0

local function run_test(name, fn)
  test_count = test_count + 1
  if (test_count - 1) % tonumber(shards) ~= tonumber(shard) - 1 then
    return
  end
  local ok, err = pcall(fn)
  if ok then
    passed = passed + 1
    print("PASS: " .. name)
  else
    failed = failed + 1
    print("FAIL: " .. name .. "\n  " .. tostring(err))
  end
end

---@return integer passed, integer failed
local function summary()
  return passed, failed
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

---Run fn with a channel whose providers are driven by the test.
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
    h.v = bc.open_channel({ cwd = cwd })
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

-- Restore even when a callback or assertion fails, so later tests still use the real API.
local function with_stubs(target, overrides, fn)
  local saved = {}
  for key, value in pairs(overrides) do
    saved[key] = target[key]
    target[key] = value
  end
  local ok, err = pcall(fn)
  for key in pairs(overrides) do
    target[key] = saved[key]
  end
  if not ok then error(err, 0) end
end

return {
  root = root,
  mock_cli = mock_cli,
  log_file = log_file,
  assert_true = assert_true,
  wait_for = wait_for,
  buf_text = buf_text,
  run_test = run_test,
  summary = summary,
  with_group = with_group,
  with_stubs = with_stubs,
}
