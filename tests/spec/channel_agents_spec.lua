local t = require("helpers")

local assert_true = t.assert_true
local wait_for = t.wait_for
local buf_text = t.buf_text
local run_test = t.run_test
local with_group = t.with_group

run_test("channel: each mention opens a topic, and its number continues it", function()
  with_group(function(h)
    local g = h.g
    local names, after = h.group.parse_mentions("@mock_claude#2 a @mock_claude#12345 b @mock_claude#2x c after:mock_claude#1")
    assert_true(vim.deep_equal(names, { "mock_claude#02" }), vim.inspect(names))
    assert_true(vim.deep_equal(after["mock_claude#02"], { "mock_claude#01" }), vim.inspect(after))

    h.say("use tabs")
    h.say("/add mock_claude first")
    h.wait_prompt("mock_claude#01", 1)
    h.say("/add mock_claude second")
    local p = h.wait_prompt("mock_claude#02", 1)
    assert_true(p:find('You are "mock_claude#02"', 1, true) and p:find("- mock_claude#01 (in progress): /add mock_claude first", 1, true), p)
    assert_true(p:find('needs_reply="true">\n/add mock_claude second', 1, true) and p:find(">\nuse tabs\n", 1, true), p)
    assert_true(not p:find(">\n/add mock_claude first", 1, true), "messages of other topics are not included: " .. p)
    h.has("## mock_claude#02 · [log](buffer-chat://mock_claude-02/")

    -- after: a provider waits for all its topics.
    h.say("@mock_claude#1 after:mock_claude#1 third")
    h.say("/add mock_codex after:mock_claude check")
    h.has("Waiting for mock_claude#01, mock_claude#02")
    assert_true(not g.members["mock_claude#03"], "a numbered mention opens nothing")

    -- A prompt in the log of a topic continues it.
    local log = h.v._logs[g.members["mock_claude#02"]]
    log:append_prompt_text("more")
    log:submit()
    assert_true(g.messages[#g.messages].text == "@mock_claude#02 more", g.messages[#g.messages].text)
    h.has("## mock_claude#02\nQueued")

    h.done("mock_claude#02", "SECOND")
    p = h.wait_prompt("mock_claude#02", 2)
    assert_true(p:find("@mock_claude#02 more", 1, true) and not p:find("SECOND", 1, true) and not p:find("use tabs", 1, true), p)
    h.done("mock_claude#01", "FIRST")
    p = h.wait_prompt("mock_claude#01", 2)
    assert_true(p:find("after:mock_claude#1 third", 1, true) and not p:find("SECOND", 1, true) and not p:find("FIRST", 1, true), p)
    assert_true(not h.prompts["mock_codex#01"], "check waits for every topic")
    h.done("mock_claude#02", "MORE")
    h.done("mock_claude#01", "THIRD")
    p = h.wait_prompt("mock_codex#01", 1)
    assert_true(p:find("FIRST", 1, true) and p:find("SECOND", 1, true) and p:find("THIRD", 1, true), p)
    assert_true(not p:find("MORE", 1, true), "only the tasks there were at the time: " .. p)
    h.done("mock_codex#01", "ok")

    -- Idle topics are not reused without their number, and unknown ones are refused.
    h.say("/add mock_claude other")
    p = h.wait_prompt("mock_claude#03", 1)
    assert_true(not p:find("FIRST", 1, true) and not p:find("MORE", 1, true), p)
    h.done("mock_claude#03", "ok")
    for text, why in pairs({
      ["@mock_claude#7 x"] = "there is no topic mock_claude#07",
      ["/add mock_agy after:mock_codex#9 x"] = "there is no topic mock_codex#09",
      ["/add mock_agy see #r99"] = "there is no answer #r99",
    }) do
      local count = #g.messages
      h.notes = {}
      h.say(text)
      wait_for(function() return #h.notes > 0 end, 1000, "a reason")
      assert_true(h.notes[1]:find(why, 1, true) ~= nil, vim.inspect(h.notes))
      assert_true(#g.messages == count and not g:is_busy() and h.v:get_prompt_text() == text, "nothing should be sent: " .. text)
    end
    h.say("/add mock_agy x")
    h.wait_prompt("mock_agy#01", 1)
    h.done("mock_agy#01", "ok")

    local items
    require("buffer-chat.completion").get_completions(g, "@mock_c", 0, 7, function(res) items = res.items end)
    wait_for(function() return items end, 5000, "completion")
    local topic = vim.iter(items):find(function(i) return i.label == "@mock_claude#02" end)
    assert_true(topic and topic.labelDetails.description == "second", vim.inspect(topic))
  end)
end)

run_test("channel: /add opens agents, and @ only calls those that are there", function()
  with_group(function(h)
    local g, parse = h.g, h.group.parse_mentions
    local function refused(text, why)
      local count = #g.messages
      h.notes = {}
      h.say(text)
      wait_for(function() return #h.notes > 0 end, 1000, "a reason: " .. text)
      assert_true(h.notes[1]:find(why, 1, true) ~= nil, text .. ": " .. vim.inspect(h.notes))
      assert_true(#g.messages == count and h.v:get_prompt_text() == text, "nothing should be sent: " .. text)
    end
    refused("@mock_claude x", "there is no mock_claude in this channel yet; /add mock_claude")
    refused("@all x", "there is no agent in this channel yet")
    refused("/add", "say which provider")
    refused("/add typo x", "no such provider: typo")
    refused("/add mock_claude, please fix", "no such provider: please")
    refused("/add mock_claude#02 x", "no such provider")
    refused("/add mock_claude,mock_claude x", "twice")

    -- Without a task, no CLI is started, and the topic is still there after a restart.
    h.say("/add mock_claude @mock_codex")
    assert_true(g.topics["mock_claude#01"] and g.topics["mock_codex#01"] and not g:is_busy() and next(g.members) == nil, "idle")
    h.has("Added mock_claude#01, mock_codex#01")
    assert_true(h.v:get_prompt_text() == "", "sent")
    vim.api.nvim_buf_delete(h.v.buf, { force = true })
    h.open()
    g = h.g
    h.has("Added mock_claude#01, mock_codex#01")

    refused("@mock_claude x", "@mock_claude does not say which one: @mock_claude#01; /add mock_claude")
    local function labels(line)
      local res
      require("buffer-chat.completion").get_completions(g, line, 0, #line, function(got) res = got end)
      wait_for(function() return res end, 5000, "completion")
      return vim.tbl_map(function(i) return i.label end, res.items)
    end
    local at = labels("@mock_c")
    assert_true(vim.tbl_contains(at, "@mock_claude#01") and vim.tbl_contains(at, "@all") and not vim.tbl_contains(at, "@mock_claude"), vim.inspect(at))
    assert_true(vim.tbl_contains(labels("/add "), "mock_claude") and vim.tbl_contains(labels("/add "), "all"), "providers")
    assert_true(not vim.tbl_contains(labels("/add mock_claude,"), "mock_claude"), "not twice")

    -- @all is every agent of the channel, not every provider.
    h.say("@all hi")
    assert_true(vim.deep_equal(g.messages[#g.messages].to, { "mock_claude#01", "mock_codex#01" }), vim.inspect(g.messages))
    local p = h.wait_prompt("mock_claude#01", 1)
    h.wait_prompt("mock_codex#01", 1)
    assert_true(p:find("independent answers", 1, true) and p:find('You are "mock_claude#01"', 1, true) and not p:find("/add", 1, true), p)
    assert_true(g.topics["mock_claude#01"].title == "@all hi", g.topics["mock_claude#01"].title)

    -- With a task, next to an agent that is there. Several lines each have their own after:.
    h.say("/add mock_agy look at it, @mock_claude#01 too\n/add mock_claude after:mock_agy sum up")
    assert_true(vim.deep_equal(g.messages[#g.messages].to, { "mock_agy#01", "mock_claude#01", "mock_claude#02" }), vim.inspect(g.messages[#g.messages].to))
    h.has("## mock_claude#02\nWaiting for mock_agy#01\n")

    -- In a log, it goes to the channel.
    local log = h.v._logs[g.members["mock_codex#01"]]
    log:append_prompt_text("/add mock_codex")
    log:submit()
    assert_true(g.topics["mock_codex#02"] and log:get_prompt_text() == "", "added from a log")

    -- Not in code or quotes, nor in the middle of a line.
    assert_true(#parse("> /add mock_claude\n```\n/add mock_claude\n```\nuse /add mock_claude") == 0, "no command")
  end)
end)

run_test("channel: /add gives an agent a name of its own", function()
  with_group(function(h)
    local function refused(text, why)
      local count = #h.g.messages
      h.notes = {}
      h.say(text)
      wait_for(function() return #h.notes > 0 end, 1000, "a reason: " .. text)
      assert_true(h.notes[1]:find(why, 1, true) ~= nil, text .. ": " .. vim.inspect(h.notes))
      assert_true(#h.g.messages == count and h.v:get_prompt_text() == text, "nothing should be sent: " .. text)
    end
    for name, why in pairs({ mock_codex = "choose another", all = "choose another", user = "choose another", ["a/b"] = "cannot be a name", ["a#1"] = "cannot be a name", ["评审。"] = "cannot be a name" }) do
      refused("/add mock_claude:" .. name .. " x", why)
    end
    refused("/add all:x y", "one by one")
    refused("/add mock_claude:a,mock_codex:a x", "twice")

    -- With a task; the name can be used in the same message.
    h.say("/add mock_claude:reviewer look\n/add mock_codex：评审 after:reviewer check it")
    assert_true(vim.deep_equal(h.g.messages[1].to, { "reviewer", "评审" }), vim.inspect(h.g.messages[1]))
    local p = h.wait_prompt("reviewer", 1)
    assert_true(p:find('You are "reviewer"', 1, true) and p:find('You run on "mock_claude"', 1, true), p)
    h.has("## 评审\nWaiting for reviewer\n")
    h.g.members["reviewer"]:_on_event({ type = "session", session_id = "s-1" })
    h.done("reviewer", "LOOKED")
    assert_true(h.wait_prompt("评审", 1):find("LOOKED", 1, true) ~= nil, "output of the dependency")
    h.has("## 评审 · [log](buffer-chat://评审/")

    -- Numbers are not used up, names are.
    h.say("/add mock_claude plain")
    h.wait_prompt("mock_claude#01", 1)
    refused("/add mock_codex:reviewer x", "there is a reviewer in this channel already")
    refused("/add mock_codex:reviewer", "there is a reviewer in this channel already")

    -- WAIT_FOR, /cancel, after: with the provider, and a mention right before other text.
    h.say("@reviewer again")
    h.wait_prompt("reviewer", 2)
    h.done("reviewer", "WAIT_FOR: 评审")
    h.has("Waiting for 评审")
    h.say("/cancel @reviewer")
    h.has("Cancelled before it started")
    h.say("请@评审看看")
    assert_true(vim.deep_equal(h.g.messages[#h.g.messages].to, { "评审" }), vim.inspect(h.g.messages[#h.g.messages]))
    h.say("/add mock_agy after:mock_codex sum up")
    h.has("## mock_agy#01\nWaiting for 评审\n")
    h.done("评审", "C1")
    h.wait_prompt("评审", 2)
    h.done("评审", "C2")
    h.wait_prompt("mock_agy#01", 1)
    h.done("mock_agy#01", "ok")
    h.done("mock_claude#01", "ok")

    -- An edit keeps the task of the name, but cannot give the name to another provider.
    h.say("/add mock_claude busy")
    h.wait_prompt("mock_claude#02", 1)
    h.say("/add mock_codex:later after:mock_claude#02 a")
    local msg = h.g.messages[#h.g.messages]
    assert_true(h.g:begin_edit(msg), "editable")
    local ok, err = h.g:edit_message(msg, "/add mock_agy:later after:mock_claude#02 a")
    assert_true(not ok and err:find("there is a later", 1, true) ~= nil, tostring(err))
    assert_true(h.g:edit_message(msg, "/add mock_codex:later after:mock_claude#02 b"), "edited")
    assert_true(vim.deep_equal(msg.to, { "later" }) and #h.g:_tasks_of(msg) == 1, vim.inspect(msg.to))
    h.done("mock_claude#02", "ok")
    h.wait_prompt("later", 1)
    h.done("later", "ok")

    -- All of it is still there after a restart, also a name that has no answer yet.
    h.say("/add mock_agy:idle mock_codex:idle2")
    h.has("Added idle, idle2")
    vim.api.nvim_buf_delete(h.v.buf, { force = true })
    h.open()
    local topics = h.g.topics
    assert_true(topics.reviewer.provider == "mock_claude" and topics["评审"].provider == "mock_codex", vim.inspect(topics))
    assert_true(topics.idle.provider == "mock_agy" and topics.idle2.provider == "mock_codex", vim.inspect(topics))
    h.say("@idle @reviewer hello")
    h.wait_prompt("idle", 1)
    h.wait_prompt("reviewer", 3)

    local function labels(line)
      local res
      require("buffer-chat.completion").get_completions(h.g, line, 0, #line, function(got) res = got end)
      wait_for(function() return res end, 5000, "completion")
      return vim.tbl_map(function(i) return i.label end, res.items)
    end
    assert_true(vim.tbl_contains(labels("@rev"), "@reviewer") and vim.tbl_contains(labels("@"), "@评审"), "names are completed")
    assert_true(vim.tbl_contains(labels("/add mock_claude:a,"), "mock_codex"), "more after a name")
    assert_true(#labels("/add mock_claude:a") == 0, "nothing to complete in a new name")
    local after = labels("@idle2 after:reviewer,")
    assert_true(vim.deep_equal(after, { "all", "idle" }), vim.inspect(after))
    assert_true(vim.deep_equal(labels("@later after:"), { "all", "idle", "reviewer" }), "own names, not providers")
    assert_true(vim.deep_equal(labels("@idle after:"), { "reviewer" }), "not itself")
    h.say("/add mock_claude extra")
    h.wait_prompt("mock_claude#03", 1)
    assert_true(
      vim.deep_equal(labels("@later after:"), { "all", "idle", "reviewer", "mock_claude", "mock_claude#03" }),
      vim.inspect(labels("@later after:"))
    )
    h.done("mock_claude#03", "ok")

    -- The quick reply knows the name.
    h.done("reviewer", "HELLO")
    vim.api.nvim_set_current_buf(h.v.buf)
    h.v:render_now()
    vim.fn.search("^## reviewer", "w")
    h.v:reply_at_cursor()
    assert_true(vim.api.nvim_win_get_config(0).relative ~= "", "reply window")
    vim.api.nvim_win_close(0, true)
  end)
end)

run_test("channel: /bots lists the agents, and choosing one mentions it", function()
  with_group(function(h)
    h.say("/bots")
    wait_for(function() return (h.notes[1] or ""):find("no agent in this channel yet", 1, true) end, 1000, "a reason")
    h.say("/add mock_agy")
    h.say("/add mock_codex one")
    h.wait_prompt("mock_codex#01", 1)
    h.done("mock_codex#01", "ONE")
    h.say("/add mock_claude work")
    h.wait_prompt("mock_claude#01", 1)
    h.say("/add mock_claude after:mock_claude#01 check")

    local orig_select, shown, choose = vim.ui.select, nil, nil
    vim.ui.select = function(items, opts, cb)
      shown = vim.tbl_map(opts.format_item, items)
      choose = function(i) cb(items[i]) end
    end
    local ok, err = pcall(function()
      local count = #h.g.messages
      h.say("/bots")
      wait_for(function() return shown end, 1000, "list")
      assert_true(vim.deep_equal(shown, {
        "mock_agy#01 — idle, no answer yet",
        "mock_claude#02 — Waiting for mock_claude#01 — after:mock_claude#01 check",
        "mock_claude#01 — Thinking... — work",
        "mock_codex#01 — idle, last answer #r1 — one",
      }), vim.inspect(shown))
      assert_true(#h.g.messages == count, "not posted")
      choose(4)
      assert_true(h.v:get_prompt_text() == "@mock_codex#01 ", h.v:get_prompt_text())

      -- From a log, it goes back to the channel.
      h.v:clear_prompt()
      local log = h.v._logs[h.g.members["mock_codex#01"]]
      vim.api.nvim_set_current_buf(log.buf)
      shown = nil
      log:append_prompt_text("/bots")
      log:submit()
      wait_for(function() return shown end, 1000, "list from a log")
      choose(1)
      assert_true(vim.api.nvim_get_current_buf() == h.v.buf and h.v:get_prompt_text() == "@mock_agy#01 ", h.v:get_prompt_text())
    end)
    vim.ui.select = orig_select
    assert_true(ok, tostring(err))
  end)
end)

run_test("channel: /add all asks every provider independently", function()
  with_group(function(h)
    local g, parse = h.g, h.group.parse_mentions
    local everyone = { "mock_agy", "mock_claude", "mock_codex" }
    -- Only these, without the default ones: the real CLIs must not be started.
    local options = require("buffer-chat.config").options
    local all_providers = options.providers
    options.providers = {}
    for _, name in ipairs(everyone) do
      options.providers[name] = all_providers[name]
    end
    local passed_ok, failure = pcall(function()
    local names, after, last = parse("请@all看看 @all")
    assert_true(vim.deep_equal(names, everyone) and last == "all" and after.all == nil, vim.inspect({ names, after, last }))
    for _, text in ipairs({ "@all/x.lua", "@allow", "me@all", "`@all`", "> @all", "@all#1", "@all-in" }) do
      assert_true(#parse(text) == 0, text)
    end
    -- A provider mentioned by name has its own after:.
    names, after = parse("@mock_claude fix, @all after:mock_claude review")
    assert_true(vim.deep_equal(names, { "mock_claude", "mock_agy", "mock_codex" }), vim.inspect(names))
    assert_true(vim.deep_equal(after, { mock_claude = {}, mock_agy = { "mock_claude" }, mock_codex = { "mock_claude" } }), vim.inspect(after))

    h.say("/add all first")
    local p
    for _, name in ipairs(everyone) do
      p = h.wait_prompt(name .. "#01", 1)
      assert_true(p:find("to get independent answers", 1, true) and not p:find("Do not redo them", 1, true) and not p:find("WAIT_FOR", 1, true), p)
    end
    assert_true(p:find("(also mock_agy#01, mock_claude#01)", 1, true) ~= nil, p)
    assert_true(vim.deep_equal(g.messages[1].to, { "mock_agy#01", "mock_claude#01", "mock_codex#01" }), vim.inspect(g.messages[1]))

    -- after:all waits for the unfinished ones and takes the answers of the others.
    h.done("mock_agy#01", "AGY1")
    h.say("/add mock_claude after:all sum up")
    h.has("## mock_claude#02\nWaiting for mock_claude#01, mock_codex#01\n")
    h.done("mock_claude#01", "CLAUDE1")
    h.done("mock_codex#01", "CODEX1")
    p = h.wait_prompt("mock_claude#02", 1)
    assert_true(p:find("AGY1", 1, true) and p:find("CLAUDE1", 1, true) and p:find("CODEX1", 1, true), p)
    assert_true(not p:find("independent answers", 1, true), p)
    h.done("mock_claude#02", "SUM")

    -- A second round about the answers: nobody waits for the others of the same @all.
    h.say("/add all after:all comment")
    for name, topic in pairs({ mock_agy = "mock_agy#02", mock_claude = "mock_claude#03", mock_codex = "mock_codex#02" }) do
      p = h.wait_prompt(topic, 1)
      assert_true(p:find("AGY1", 1, true) and p:find("SUM", 1, true) and p:find("CODEX1", 1, true), name .. ": " .. p)
      h.done(topic, "COMMENT")
    end

    -- Everything in one message. Earlier answers have nothing to do with it.
    h.say("/add all review\n/add mock_claude after:all sum up")
    h.wait_prompt("mock_agy#03", 1)
    h.wait_prompt("mock_codex#03", 1)
    h.has("## mock_claude#04\nWaiting for mock_agy#03, mock_codex#03\n")
    h.done("mock_agy#03", "AGY3")
    h.done("mock_codex#03", "CODEX3")
    p = h.wait_prompt("mock_claude#04", 1)
    assert_true(p:find("AGY3", 1, true) and p:find("CODEX3", 1, true) and not p:find("SUM", 1, true) and not p:find("COMMENT", 1, true), p)
    h.done("mock_claude#04", "ok")

    -- Providers that are not installed are left out, and reported once.
    local opts = require("buffer-chat.config").options.providers
    local cmds = {}
    local ok, err = pcall(function()
      cmds.mock_codex, opts.mock_codex.cmd = opts.mock_codex.cmd, { "/nonexistent/cli" }
      h.notes = {}
      h.say("/add all x")
      h.wait_prompt("mock_agy#04", 1)
      h.wait_prompt("mock_claude#05", 1)
      assert_true(not g.topics["mock_codex#04"], "codex is not installed")
      assert_true(table.concat(h.notes, "\n"):find("cannot be started: mock_codex", 1, true) ~= nil, vim.inspect(h.notes))
      h.done("mock_agy#04", "ok")
      h.done("mock_claude#05", "ok")
      for _, name in ipairs({ "mock_agy", "mock_claude" }) do
        cmds[name], opts[name].cmd = opts[name].cmd, { "/nonexistent/cli" }
      end
      local count = #g.messages
      h.say("/add all y")
      assert_true(#g.messages == count and not g:is_busy() and h.v:get_prompt_text() == "/add all y", "nobody to ask")
    end)
    for name, cmd in pairs(cmds) do
      opts[name].cmd = cmd
    end
    assert_true(ok, tostring(err))

    local function labels(line)
      local res
      require("buffer-chat.completion").get_completions(g, line, 0, #line, function(r) res = r end)
      wait_for(function() return res end, 5000, "completion")
      return vim.tbl_map(function(i) return i.label end, res.items)
    end
    assert_true(vim.tbl_contains(labels("@al"), "@all"), "@all is offered")
    assert_true(vim.deep_equal(labels("/add all x, @mock_claude after:"), { "all", "mock_agy", "mock_codex" }), "agents of the @all")
    assert_true(vim.deep_equal(labels("/add all after:"), {}), "not each other")
    end)
    options.providers = all_providers
    assert_true(passed_ok, tostring(failure))
  end)
end)

run_test("channel: /remove takes agents out", function()
  with_group(function(h)
    local g = h.g
    local function refused(text, why)
      h.notes = {}
      h.say(text)
      vim.wait(200, function() return #h.notes > 0 end, 5)
      assert_true(h.v:get_prompt_text() == text and (h.notes[1] or ""):find(why, 1, true) ~= nil, text .. ": " .. vim.inspect(h.notes))
    end
    refused("/remove all", "no agent in this channel")
    h.say("note")
    h.say("/add mock_claude:dev,mock_codex OLD_TASK")
    h.wait_prompt("dev", 1)
    h.wait_prompt("mock_codex#01", 1)
    h.done("dev", "OLD_ANSWER")
    refused("/remove", "/remove @dev, @mock_codex#01, or all")
    refused("/remove @mock_codex#07", "mock_codex#07 is not in this channel")
    refused("/remove @dev please", "takes only names")
    local items
    require("buffer-chat.completion").get_completions(g, "/remove @", 0, 9, function(res) items = res.items end)
    wait_for(function() return items end, 5000, "completion")
    assert_true(#items == 3 and items[1].label == "@dev", vim.inspect(items))

    -- Its running and waiting tasks end, and what waits for them does not hang.
    h.say("@dev again")
    h.wait_prompt("dev", 2)
    h.say("@dev later")
    h.say("@mock_codex#01 after:dev then")
    local dev = g.members["dev"]
    local log = h.v._logs[dev]
    h.say("/remove @dev")
    vim.wait(50)
    assert_true(dev.state == "stopped" and not g.topics["dev"] and not g.members["dev"], "gone")
    h.has("Cancelled: dev was removed")
    h.has("Not run: dev did not finish")
    h.has("Removed dev.")
    h.has("OLD_ANSWER")
    assert_true(g._running["mock_codex#01"] ~= nil and #g._tasks == 1, "others go on")

    -- Nothing turns into a note by mistake.
    local count = #g.messages
    h.notes = {}
    log:append_prompt_text("hello")
    log:submit()
    vim.api.nvim_set_current_buf(h.v.buf)
    h.v:render_now()
    vim.fn.search("^## dev", "w")
    h.v:reply_at_cursor()
    vim.wait(200, function() return #h.notes == 2 end, 5)
    assert_true(#g.messages == count and #h.notes == 2 and h.notes[2]:find("dev was removed", 1, true) ~= nil, vim.inspect(h.notes))

    -- The answer can still be referred to. The name can be used again, for an agent that knows nothing of the old one.
    local function add_again(n)
      h.say("/add mock_agy:dev NEW_TASK")
      local p = h.wait_prompt("dev", n)
      assert_true(p:find("NEW_TASK", 1, true) and p:find("\nnote\n", 1, true) and not p:find("OLD_ANSWER", 1, true) and not p:find("@dev again", 1, true) and not p:find("/remove", 1, true), p)
      h.done("dev", "NEW_ANSWER")
    end
    add_again(3)
    h.say("@dev see #r1")
    assert_true(h.wait_prompt("dev", 4):find("OLD_ANSWER", 1, true) ~= nil, "referred to")
    h.done("dev", "ok")
    h.done("mock_codex#01", "CODEX")
    h.say("/remove @dev, mock_codex")
    assert_true(next(g.topics) == nil, vim.inspect(g.topics))

    -- The same after a restart; numbers are not used again.
    vim.api.nvim_buf_delete(h.v.buf, { force = true })
    h.open()
    g = h.g
    assert_true(next(g.topics) == nil and next(g._session_ids) == nil, vim.inspect(g.topics))
    add_again(5)
    h.say("/add mock_codex x")
    h.wait_prompt("mock_codex#02", 1)
    h.say("/remove all")
    h.say("/clear")
    assert_true(#h.v.session.messages == 0 and vim.fn.filereadable(h.group.log_path(h.cwd)) == 0, "nothing is left")
  end)
end)

run_test("channel: a topic resumes its session after a restart or when its process was stopped", function()
  with_group(function(h)
    local session_mod = require("buffer-chat.session")
    local orig_new, started, fail = session_mod.new, {}, false
    session_mod.new = function(...)
      local s = orig_new(...)
      s.driver.is_running = function() return true end
      s.driver.start = function(_, id, cb)
        started[#started + 1] = id or "new"
        local seq = #started
        vim.schedule(function()
          if id and fail then
            cb({ message = "no such session" })
            return
          elseif id then
            s:_on_event({ type = "user", text = "replayed question", replayed = true })
            s:_on_event({ type = "assistant_delta", text = "REPLAYED" })
          end
          cb(nil, { session_id = id or ("s" .. seq) })
        end)
      end
      return s
    end
    local orig_idle = h.group.MAX_IDLE
    local ok, err = pcall(function()
      h.say("/add mock_claude one")
      h.wait_prompt("mock_claude#01", 1)
      h.done("mock_claude#01", "ONE")
      h.say("note")

      vim.api.nvim_buf_delete(h.v.buf, { force = true })
      h.open()
      h.say("@mock_claude#01 two")
      local p = h.wait_prompt("mock_claude#01", 2)
      assert_true(vim.deep_equal(started, { "new", "s1" }), vim.inspect(started))
      assert_true(p:find(">\nnote\n", 1, true) and not p:find("ONE", 1, true) and not p:find("You are", 1, true), "only what is new: " .. p)
      h.done("mock_claude#01", "TWO")
      assert_true(h.g.messages[#h.g.messages].text == "TWO", "replayed text is not the answer: " .. h.g.messages[#h.g.messages].text)

      -- Too many idle processes: the oldest is stopped, and its log goes on in the same buffer.
      h.group.MAX_IDLE = 1
      local old = h.g.members["mock_claude#01"]
      local log = h.v._logs[old]
      h.say("/add mock_codex x")
      h.wait_prompt("mock_codex#01", 1)
      h.done("mock_codex#01", "X")
      assert_true(old.state == "stopped" and h.g.members["mock_codex#01"].state == "idle", old.state)
      log:append_prompt_text("three")
      log:submit()
      h.wait_prompt("mock_claude#01", 3)
      assert_true(started[#started] == "s1", vim.inspect(started))
      assert_true(log.session == h.g.members["mock_claude#01"] and log.session ~= old, "same log, new process")
      -- The title of an earlier task opens it too.
      vim.api.nvim_set_current_buf(h.v.buf)
      h.v:render_now()
      vim.fn.search("^## mock_claude#01 · #r2", "w")
      assert_true(h.v:open_log_at_cursor() and vim.api.nvim_get_current_buf() == log.buf, "should open the same log")
      assert_true(buf_text(log.buf):find("REPLAYED", 1, true) and buf_text(log.buf):find("three", 1, true), buf_text(log.buf))
      h.done("mock_claude#01", "THREE")

      -- The session is gone: a new one gets the messages of the topic.
      h.g:stop()
      fail = true
      h.say("@mock_claude#01 four")
      p = h.wait_prompt("mock_claude#01", 4)
      assert_true(started[#started] == "new", vim.inspect(started))
      for _, part in ipairs({ "You are", "ONE", "TWO", "THREE", "@mock_claude#01 two", "note" }) do
        assert_true(p:find(part, 1, true) ~= nil, "missing " .. part .. ": " .. p)
      end
      assert_true(not p:find(">\nX\n", 1, true), "not of other topics: " .. p)
      h.done("mock_claude#01", "FOUR")
      assert_true(not h.g:is_busy() and h.g.messages[#h.g.messages].text == "FOUR", "done")

      -- The same if the CLI finds out only when it has the prompt, but not if the user stops it.
      fail = false
      h.g:stop()
      h.say("@mock_claude#01 five")
      h.wait_prompt("mock_claude#01", 5)
      local count = #started
      h.g.members["mock_claude#01"].driver._opts.on_exit(1, 0, false)
      p = h.wait_prompt("mock_claude#01", 6)
      assert_true(#started == count + 1 and started[#started] == "new" and p:find("FOUR", 1, true) ~= nil, p)
      h.done("mock_claude#01", "FIVE")
      h.g:stop()
      h.say("@mock_claude#01 six")
      h.wait_prompt("mock_claude#01", 7)
      count = #started
      h.g:stop()
      vim.wait(50)
      assert_true(not h.g:is_busy() and #started == count, "a stopped task is not started again")
    end)
    session_mod.new, h.group.MAX_IDLE = orig_new, orig_idle
    assert_true(ok, tostring(err))
  end)
end)
