local t = require("helpers")
local bc = require("buffer-chat")
local drivers = require("buffer-chat.drivers")
local permission = require("buffer-chat.permission")
local util = require("buffer-chat.util")

local root = t.root
local assert_true = t.assert_true
local wait_for = t.wait_for
local buf_text = t.buf_text
local run_test = t.run_test
local with_stubs = t.with_stubs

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
    vim.api.nvim_feedkeys(vim.keycode("<localleader>p"), "xt", false)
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
  for _, want in ipairs({ "```diff", "+THREE", "+new line", "/extra", "Action: <localleader>p select" }) do
    assert_true(card:find(want, 1, true) ~= nil, "card misses " .. want .. "\n" .. card)
  end
  for _, key in ipairs({ "a", "A", "r", "R" }) do
    assert_true(vim.fn.maparg(vim.keycode("<localleader>" .. key), "n") == "", "unexpected permission map " .. key)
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

run_test("questions: enforce selection limits, keep custom values and retry invalid integers", function()
  local blk = { is_question = true, questions = {
    { id = "tools", is_multi_select = true, is_other = true, min_items = 2, max_items = 2,
      options = { { label = "First", value = "one" }, { label = "Second" } } },
    { id = "count", value_type = "integer", minimum = 1, maximum = 3 },
  } }
  local result, warnings = nil, {}
  local session = { pending_permissions = { blk }, resolve_permission = function(_, _, choice) result = choice end }
  -- Done with none, then three, then deselect Second.
  local choices, inputs = { 4, 1, 2, 3, 4, 2, 4 }, { "custom", "1.5", "4", "2" }
  with_stubs(util, { notify = function(msg) table.insert(warnings, msg) end }, function()
    with_stubs(vim.ui, {
      select = function(items, _, cb) cb(items[table.remove(choices, 1)]) end,
      input = function(_, cb) cb(table.remove(inputs, 1)) end,
    }, function() permission.respond(session, "select") end)
  end)
  assert_true(#warnings == 4 and warnings[1]:find("at least") and warnings[2]:find("at most"), vim.inspect(warnings))
  assert_true(result and vim.deep_equal(result.answers, { tools = { "one", "custom" }, count = 2 }), vim.inspect(result))
  assert_true(not blk._prompting, "finished prompting")
end)

run_test("permissions: cancellation clears the prompt and an expired rejection is not sent", function()
  local blk = { is_question = true, questions = { { id = "text" } } }
  local calls, answer, input = 0, nil, nil
  local session = {
    pending_permissions = { blk },
    resolve_permission = function(_, _, value) calls, answer = calls + 1, value end,
    reject_permission = function() calls = calls + 1 end,
  }
  with_stubs(vim.ui, { input = function(_, cb) input = cb end }, function()
    permission.respond(session, "select")
    input(nil)
    assert_true(calls == 1 and answer == nil and not blk._prompting, "question cancelled")
    blk = { perm_state = "pending" }
    session.pending_permissions = { blk }
    permission.respond(session, "reject_reason")
    blk.perm_state = "resolved"
    local warning
    with_stubs(util, { notify = function(msg) warning = msg end }, function() input("too late") end)
    assert_true(warning and warning:find("already ended") and calls == 1 and not blk._prompting, "expired request")
  end)
end)
