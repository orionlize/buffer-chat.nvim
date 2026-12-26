local t = require("helpers")
local bc = require("buffer-chat")

local assert_true = t.assert_true
local wait_for = t.wait_for
local run_test = t.run_test
local with_group = t.with_group
local with_stubs = t.with_stubs

run_test("channel: /recall takes messages out of the chat, the log, and the agents' context", function()
  with_group(function(h)
    local g = h.g
    local function refused(text, why)
      h.notes = {}
      h.say(text)
      vim.wait(200, function() return #h.notes > 0 end, 5)
      assert_true((h.notes[1] or ""):find(why, 1, true) ~= nil, text .. ": " .. vim.inspect(h.notes))
    end
    local function log() return table.concat(vim.fn.readfile(h.group.log_path(h.cwd)), "\n") end
    h.say("/add mock_agy:dev KEEP_TASK")
    h.wait_prompt("dev", 1)
    h.done("dev", "KEEP_ANSWER")
    h.say("@dev BAD_TASK")
    h.wait_prompt("dev", 2)
    h.done("dev", "BAD_ANSWER")
    h.say("/add mock_agy:reader,mock_agy:other look")
    h.wait_prompt("reader", 1)
    h.wait_prompt("other", 1)
    h.done("reader", "READER_ONE")
    h.done("other", "OTHER_ONE")
    h.say("@reader see #r2")
    assert_true(h.wait_prompt("reader", 2):find("BAD_ANSWER", 1, true) ~= nil, "read")
    h.done("reader", "READER_TWO")

    refused("/recall #r99", "there is no answer #r99")
    refused("/recall dev", "takes only ids")
    local dev, reader, other = g.members["dev"], g.members["reader"], g.members["other"]
    h.say("/recall #r2")
    h.lacks("BAD_ANSWER")
    h.has("Recalled")
    h.has("New sessions without the recalled messages: dev, reader")
    assert_true(dev.state == "stopped" and reader.state == "stopped" and other.state ~= "stopped", "only readers")
    assert_true(not log():find("BAD_ANSWER", 1, true), log())
    local kept = h.group.log_path(h.cwd):gsub("%.jsonl$", "") .. "/archive/main-recalled.jsonl"
    assert_true(vim.fn.readfile(kept)[1]:find("BAD_ANSWER", 1, true) ~= nil, "kept")
    refused("/recall #r2", "was recalled already")
    refused("@other see #r2", "the answer #r2 was recalled")

    -- A message of the user goes with its answers, from the cursor.
    h.v:clear_prompt()
    h.v:render_now()
    vim.api.nvim_set_current_buf(h.v.buf)
    assert_true(vim.fn.search("KEEP_TASK", "w") > 0, "found")
    vim.fn.search("BAD_TASK", "w")
    h.v:recall_at_cursor()
    h.lacks("BAD_TASK")
    h.has("## You (recalled)")
    h.say("@dev next")
    local p = h.wait_prompt("dev", 3)
    assert_true(p:find("You are", 1, true) and p:find("KEEP_TASK", 1, true) and p:find("KEEP_ANSWER", 1, true), p)
    assert_true(not p:find("BAD_", 1, true) and not p:find("/recall", 1, true), p)
    h.done("dev", "NEXT_ANSWER")
    assert_true(g.members["dev"] ~= dev, "new session")

    -- The same after a restart, also for what is recalled then.
    vim.api.nvim_buf_delete(h.v.buf, { force = true })
    h.open()
    g = h.g
    h.lacks("BAD_")
    h.has("## You (recalled)")
    assert_true(g._session_ids["dev"] and not g._session_ids["reader"] and g._session_ids["other"], vim.inspect(g._session_ids))
    h.say("/recall #r6")
    assert_true(not g._session_ids["dev"] and g._session_ids["other"] ~= nil, vim.inspect(g._session_ids))
    local next_msg = vim.iter(g.messages):find(function(m) return m.text == "@dev next" end)
    assert_true(next_msg ~= nil, "the question stays")
    local look = vim.iter(g.messages):find(function(m) return m.text:find("look", 1, true) end)
    assert_true(g:recall({ look }), "recalled")
    h.lacks("READER_ONE")
    h.lacks("OTHER_ONE")
    h.has("READER_TWO")
    assert_true(not g._session_ids["other"], "read it")

    -- /recall alone offers what is left.
    local orig, items = vim.ui.select, nil
    vim.ui.select = function(list, _, cb) items = list cb(list[1]) end
    h.say("/recall")
    vim.wait(500, function() return items ~= nil end, 5)
    vim.ui.select = orig
    assert_true(items and items[1].msg.text == "" and items[1].msg.recalled, vim.inspect(items))
    assert_true(#g:recallable() == #items - 1, "one less")
  end)
end)

run_test("channel: /recall while agents are working", function()
  with_group(function(h)
    local g = h.g
    h.say("BAD_NOTE")
    h.say("/add mock_agy:dev BAD_TASK")
    h.wait_prompt("dev", 1)
    g.members["dev"].driver.cancel = function() h.finish["dev"](nil, { stop_reason = "cancelled" }) end
    h.say("/add mock_codex:next after:dev waits")
    h.say("@dev queued")
    -- The note was read by a running agent: it goes on, and then gets a new session.
    local dev = g.members["dev"]
    assert_true(g:recall({ g.messages[1] }), "note")
    h.has("Still working with a recalled message until the turn ends: @dev")
    assert_true(dev.state ~= "stopped" and g._running["dev"] ~= nil, "goes on")
    -- Its own message: the turn is cancelled, and its output is not posted.
    dev:_on_event({ type = "assistant_delta", text = "BAD_OUTPUT" })
    assert_true(g:recall({ g.messages[2] }), "task")
    local p = h.wait_prompt("dev", 2)
    assert_true(p:find("queued", 1, true) and p:find("You are", 1, true) and not p:find("BAD_", 1, true), p)
    assert_true(dev.state == "stopped" and g.members["dev"] ~= dev, "new session")
    h.has("Not run: dev did not finish")
    h.lacks("BAD_")
    assert_true(not h.prompts["next"], "not run")
    -- The turn of another task ends after the recall: its answer is posted, but the session is not resumed.
    h.say("NOTE_TWO")
    h.done("dev", "GOOD")
    h.say("@dev again")
    h.wait_prompt("dev", 3)
    dev = g.members["dev"]
    assert_true(g:recall({ vim.iter(g.messages):find(function(m) return m.text == "NOTE_TWO" end) }), "note two")
    h.done("dev", "FINISHED")
    h.has("FINISHED")
    assert_true(dev.state == "stopped" and not g:is_busy(), "replaced")
    vim.api.nvim_buf_delete(h.v.buf, { force = true })
    h.open()
    assert_true(not h.g._session_ids["dev"], "not resumed after a restart")
    h.say("@dev last")
    p = h.wait_prompt("dev", 4)
    assert_true(p:find("FINISHED", 1, true) and not p:find("NOTE_TWO", 1, true), p)
  end)
end)

run_test("channel: channels are separate chats of one directory", function()
  with_group(function(h)
    local view_mod, group = require("buffer-chat.view"), h.group
    local function names()
      return vim.tbl_map(function(c) return c.name end, view_mod.channels(h.cwd))
    end
    local function switch(text, title)
      h.say(text)
      wait_for(function()
        local v = view_mod.get(vim.api.nvim_get_current_buf())
        return v and v.session.title == title
      end, 1000, text)
      return view_mod.get(vim.api.nvim_get_current_buf())
    end
    assert_true(group.channel_name(" #Review ") == "review" and group.channel_name("") == "main" and group.channel_name("需求") == "需求", "names")
    for _, bad in ipairs({ "a b", "../x", "a/b", "a%b", ("x"):rep(61) }) do
      assert_true(group.channel_name(bad) == nil, "should be refused: " .. bad)
    end

    h.say("MAIN_NOTE")
    h.say("/add mock_claude main job")
    h.wait_prompt("mock_claude#01", 1)
    local main, main_g = h.v, h.g
    local main_finish = h.finish["mock_claude#01"]

    -- A wrong name stays in the prompt.
    h.say("/channel a/b")
    assert_true(h.v:get_prompt_text() == "/channel a/b", "should be kept")

    local v = switch("/channel 需求", "project #需求")
    table.insert(h.views, v)
    assert_true(main:get_prompt_text() == "", "the command is gone from the prompt")
    assert_true(v ~= main and #v.session.messages == 0, "a new channel is empty")
    assert_true(bc.open_channel({ cwd = h.cwd, channel = "#需求" }) == v, "one chat per channel")
    assert_true(vim.wo.winbar:find("# 需求", 1, true) ~= nil, vim.wo.winbar)

    -- Same names, other topics. Only the work going on elsewhere is told.
    main:append_prompt_text("main draft")
    h.v, h.g, h.prompts, h.finish = v, v.session, {}, {}
    h.g._new_member = function(self, name, provider)
      local m, e = group._Group._new_member(self, name, provider)
      m.driver.send_prompt = function(_, p, cb)
        h.prompts[name] = h.prompts[name] or {}
        table.insert(h.prompts[name], p)
        h.finish[name] = cb
      end
      return m, e
    end
    h.say("/add mock_claude write it down")
    local p = h.wait_prompt("mock_claude#01", 1)
    assert_true(p:find('the channel "需求"', 1, true) and p:find(group.log_path(h.cwd, "需求"), 1, true), p)
    assert_true(p:find("- mock_claude#01 of the channel main (in progress): /add mock_claude main job", 1, true) ~= nil, p)
    assert_true(not p:find("MAIN_NOTE", 1, true) and not p:find("WAIT_FOR", 1, true), p)

    -- A channel goes on in the background.
    h.notes = {}
    main_g.members["mock_claude#01"]:_on_event({ type = "assistant_delta", text = "MAIN_DONE" })
    main_finish(nil, { stop_reason = "end_turn" })
    wait_for(function() return main._unseen end, 1000, "unseen")
    local list = view_mod.channels(h.cwd)
    assert_true(vim.deep_equal(list, { { name = "main", status = "new answers" }, { name = "需求", status = "1 running" } }), vim.inspect(list))
    h.lacks("MAIN_DONE")
    h.done("mock_claude#01", "SPEC")
    h.has("## mock_claude#01 · #r1")

    local items
    require("buffer-chat.completion").get_completions(h.g, "/channel m", 0, 10, function(res) items = res.items end)
    assert_true(items and #items == 2 and items[1].label == "main" and items[2].labelDetails.description == "this channel", vim.inspect(items))
    assert_true(items[1].textEdit.range.start.character == 9, vim.inspect(items[1].textEdit))

    -- The picker, also for a new channel.
    local orig_select, orig_input = vim.ui.select, vim.ui.input
    vim.ui.select = function(all, opts, cb)
      assert_true(opts.format_item(all[1]) == "#main — new answers", opts.format_item(all[1]))
      cb(all[#all])
    end
    vim.ui.input = function(_, cb) cb("Review") end
    local ok, err = pcall(function()
      table.insert(h.views, switch("/channel", "project #review"))
    end)
    vim.ui.select, vim.ui.input = orig_select, orig_input
    assert_true(ok, tostring(err))
    assert_true(vim.deep_equal(names(), { "main", "review", "需求" }), vim.inspect(names()))

    assert_true(switch("/channel main", "project #main") == main and main:get_prompt_text() == "main draft", "the draft is kept")

    -- After closing: only channels with messages are left. /clear affects one channel.
    for _, view in ipairs(h.views) do
      if view ~= main then vim.api.nvim_buf_delete(view.buf, { force = true }) end
    end
    assert_true(vim.deep_equal(names(), { "main", "需求" }), vim.inspect(names()))
    main:clear()
    v = bc.open_channel({ cwd = h.cwd, channel = "需求" })
    table.insert(h.views, v)
    assert_true(#v.session.messages == 2 and not v.session.messages[1].kept, "only main is cleared")
    v.session:remove_named("all")
    v:clear()
    assert_true(v.session.channel == "需求" and #v.session.messages == 0, "still the same channel")
    vim.api.nvim_buf_delete(v.buf, { force = true })
    assert_true(vim.deep_equal(names(), { "main" }), "archives are not channels: " .. vim.inspect(names()))
  end)
end)

run_test("channel: /handoff has an agent draft the first message of a new channel", function()
  with_group(function(h)
    local view_mod = require("buffer-chat.view")
    local main = h.v
    local function refused(text, why)
      h.notes = {}
      h.say(text)
      assert_true(h.v:get_prompt_text() == text, "should be kept: " .. text)
      vim.wait(200, function() return #h.notes > 0 end, 5)
      assert_true(#h.notes == 1 and h.notes[1]:find(why, 1, true) ~= nil, text .. ": " .. vim.inspect(h.notes))
    end
    local function arrive(name)
      wait_for(function()
        local v = view_mod.get(vim.api.nvim_get_current_buf())
        return v and v._channel == name
      end, 1000, "channel " .. name)
      local v = view_mod.get(vim.api.nvim_get_current_buf())
      table.insert(h.views, v)
      return v
    end
    refused("/handoff review go on", "no answer to work from")
    h.say("/add mock_claude one")
    h.wait_prompt("mock_claude#01", 1)
    h.done("mock_claude#01", "ONE")
    h.say("/add mock_codex two")
    h.wait_prompt("mock_codex#01", 1)
    h.done("mock_codex#01", "TWO")

    refused("/handoff", "name the new channel")
    refused("/handoff review", "name the new channel")
    refused("/handoff review @mock_claude#01", "name the new channel")
    refused("/handoff a/b go on", "channel name")
    refused("/handoff main go on", "already")
    refused("/handoff review @mock_claude#07 go on", "no topic mock_claude#07")
    refused("/handoff review check #r9", "no answer #r9")
    assert_true(#main.session.messages == 4, "refused commands are not posted")

    -- The last agent writes it, and the draft is for the same provider.
    h.say("/handoff review check 100% of it")
    local p = h.wait_prompt("mock_codex#01", 2)
    assert_true(p:find("> check 100% of it", 1, true) and p:find('channel "review"', 1, true) and p:find(main.session:path(), 1, true), p)
    local review = arrive("review")
    assert_true(main:get_prompt_text() == "" and review._cwd == main._cwd, "opened in the same directory")
    review:append_prompt_text("mine")
    h.done("mock_codex#01", "Here:\n<handoff>\nDRAFT\n</handoff>")
    wait_for(function() return review:get_prompt_text() == "mine\n\n/add mock_codex\nDRAFT" end, 1000, "draft: " .. review:get_prompt_text())
    assert_true(#review.session.messages == 0, "nothing is sent")

    -- A topic in the goal writes, a provider in it only gets the message. The goal starts nobody.
    vim.api.nvim_set_current_buf(main.buf)
    h.say("/handoff dev @mock_claude#01 build #r2, @mock_codex tests it")
    p = h.wait_prompt("mock_claude#01", 2)
    assert_true(p:find("TWO", 1, true) ~= nil, "the answer is given: " .. p)
    assert_true(#main.session._tasks == 1 and main.session.topics["mock_codex#02"] == nil, "one task only")
    local dev = arrive("dev")
    h.done("mock_claude#01", "<handoff>BUILD</handoff>")
    wait_for(function() return dev:get_prompt_text() == "/add mock_codex\nBUILD" end, 1000, "draft for the other: " .. dev:get_prompt_text())

    -- Cancelled, and the channel cleared meanwhile: no draft, and the user is told.
    for i, stop in ipairs({ function() main.session:cancel() end, function() main:clear() end }) do
      vim.api.nvim_set_current_buf(main.buf)
      h.say("/handoff ops" .. i .. " @mock_claude#01 ship it")
      h.wait_prompt("mock_claude#01", 2 + i)
      local ops = arrive("ops" .. i)
      h.notes = {}
      main.session.members["mock_claude#01"].driver.cancel = function() h.finish["mock_claude#01"](nil, { stop_reason = "cancelled" }) end
      stop()
      wait_for(function() return table.concat(h.notes, "\n"):find("handoff to #ops" .. i .. " failed", 1, true) end, 1000, "told")
      assert_true(ops:get_prompt_text() == "", "no draft")
    end
  end)
end)

run_test("channel: handoff from a title, a log, the keymap, and into an edited message", function()
  with_group(function(h)
    local view_mod, relay = require("buffer-chat.view"), require("buffer-chat.relay")
    local main = h.v
    h.say("/add mock_claude one")
    h.wait_prompt("mock_claude#01", 1)
    h.done("mock_claude#01", "ONE")
    h.say("/add mock_codex two")
    h.wait_prompt("mock_codex#01", 1)
    h.done("mock_codex#01", "TWO")
    h.text()

    -- On the title, that topic writes it. Without arguments, the name and the goal are asked for.
    local row = vim.fn.search("^## mock_claude#01", "bw")
    assert_true(row > 0, "title")
    local orig_input, answers = vim.ui.input, { "next", "go on" }
    vim.ui.input = function(_, cb) cb(table.remove(answers, 1)) end
    local ok, err = pcall(relay.handoff)
    vim.ui.input = orig_input
    assert_true(ok, tostring(err))
    h.wait_prompt("mock_claude#01", 2)
    wait_for(function() return vim.api.nvim_get_current_buf() ~= main.buf end, 1000, "opened")
    local target = view_mod.get(vim.api.nvim_get_current_buf())
    table.insert(h.views, target)
    assert_true(target._channel == "next", tostring(target._channel))

    -- A message being edited there is not mixed with the draft.
    target._edit = { msg = {}, draft = "" }
    target.session.is_editable = function() return true end
    target:_set_prompt("edited text")
    h.done("mock_claude#01", "<handoff>D</handoff>")
    wait_for(function() return target._edit.draft == "/add mock_claude\nD" end, 1000, "draft kept")
    assert_true(target:get_prompt_text() == "edited text", target:get_prompt_text())
    target._edit = nil

    -- In a log, its own topic writes it, not the last one.
    h.say("@mock_codex#01 again")
    h.wait_prompt("mock_codex#01", 2)
    h.done("mock_codex#01", "THREE")
    local log = main._logs[main.session.members["mock_claude#01"]]
    vim.api.nvim_set_current_buf(log.buf)
    vim.cmd("BufferChatHandoff more go on")
    h.wait_prompt("mock_claude#01", 3)
    wait_for(function() return vim.api.nvim_get_current_buf() ~= log.buf end, 1000, "opened from the log")
    table.insert(h.views, view_mod.get(vim.api.nvim_get_current_buf()))
  end)
end)

run_test("channel: multiple directories are completely isolated", function()
  with_group(function(h)
    local cwd_b = vim.fn.fnamemodify(h.cwd, ":h") .. "/project_b"
    vim.fn.mkdir(cwd_b, "p")
    local v_b = bc.open_channel({ cwd = cwd_b })
    table.insert(h.views, v_b)
    local g_b = v_b.session
    local prompts_b, finish_b = {}, {}
    g_b._new_member = function(self, name, provider)
      local m, e = h.group._Group._new_member(self, name, provider)
      m.driver.send_prompt = function(_, p, cb)
        prompts_b[name] = prompts_b[name] or {}
        table.insert(prompts_b[name], p)
        finish_b[name] = cb
      end
      return m, e
    end

    assert_true(v_b ~= h.v and g_b ~= h.g, "different directories must have separate groups")
    assert_true(h.group.log_path(h.cwd) ~= h.group.log_path(cwd_b), "log paths must differ")

    local config = require("buffer-chat.config")
    local orig_auto = config.options.auto_prompt_permissions
    config.options.auto_prompt_permissions = false
    local ok, err = pcall(function()
      h.say("/add mock_claude secret_a")
      h.wait_prompt("mock_claude#01", 1)
      h.g.members["mock_claude#01"]:_on_event({
        type = "permission",
        tool_call = { title = "Perm A" },
        options = { { optionId = "y", kind = "allow_once", name = "Yes" } },
        respond = function() end,
      })

      assert_true(#g_b.messages == 0 and not g_b:is_busy() and #g_b.pending_permissions == 0, "group B must be unaffected")
      assert_true(next(g_b.members) == nil, "group B must have no members")

      v_b:clear_prompt()
      v_b:append_prompt_text("/add mock_claude task_b")
      v_b:submit()
      wait_for(function() return prompts_b["mock_claude#01"] and #prompts_b["mock_claude#01"] == 1 end, 5000, "group B prompt")
      assert_true(not prompts_b["mock_claude#01"][1]:find("secret_a", 1, true), "prompt B leaked from A")
      g_b.members["mock_claude#01"]:_on_event({ type = "assistant_delta", text = "ANS_B" })
      finish_b["mock_claude#01"](nil, { stop_reason = "end_turn" })
      vim.wait(30)
      assert_true(not h.text():find("task_b", 1, true) and not h.text():find("ANS_B", 1, true), "group B leaked into A")

      h.say("/clear")
      assert_true(#h.v.session.messages == 1 and #vim.fn.readfile(h.group.log_path(h.cwd)) == 1, "group A cleared")
      assert_true(#g_b.messages == 2 and vim.fn.filereadable(h.group.log_path(cwd_b)) == 1, "group B must remain intact")
    end)
    config.options.auto_prompt_permissions = orig_auto
    assert_true(ok, tostring(err))
  end)
end)

run_test("channel: recovers valid messages from corrupt log and warns once on write failure", function()
  with_group(function(h)
    local path = h.group.log_path(h.cwd)
    vim.api.nvim_buf_delete(h.v.buf, { force = true })
    vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
    vim.fn.writefile({
      vim.json.encode({ from = "user", text = "VALID_1" }),
      "{corrupt json",
      "",
      vim.json.encode({ from = "user" }),
      vim.json.encode({ from = "mock_claude", text = "VALID_2" }),
    }, path)

    h.open()
    assert_true(#h.g.messages == 2, "expected 2 valid messages, got " .. #h.g.messages)
    h.has("VALID_1")
    h.has("VALID_2")

    local orig_writefile = vim.fn.writefile
    vim.fn.writefile = function(...) return -1 end
    local ok, err = pcall(function()
      h.say("note one")
      h.say("note two")
    end)
    vim.fn.writefile = orig_writefile
    assert_true(ok, tostring(err))

    local warns = vim.tbl_filter(function(b)
      return b.kind == "notice" and b.level == "warn" and (b.text or ""):find("Messages are not being saved", 1, true)
    end, h.g.blocks)
    assert_true(#warns == 1, "expected exactly 1 save-failure warning, got " .. #warns)
  end)
end)

run_test("channel: a failed recall archive leaves the running task and log intact", function()
  with_group(function(h)
    h.say("/add mock_agy:dev KEEP_TASK")
    h.wait_prompt("dev", 1)
    local g = h.g
    local member, before = g.members.dev, vim.fn.readfile(g:path())
    local write = vim.fn.writefile
    with_stubs(vim.fn, { writefile = function(lines, path, ...)
      if path:match("/archive/main%-recalled%.jsonl$") then return -1 end
      return write(lines, path, ...)
    end }, function()
      local ok, err = g:recall({ g.messages[1] })
      assert_true(not ok and err:find("could not be kept", 1, true), tostring(err))
    end)
    assert_true(vim.deep_equal(before, vim.fn.readfile(g:path())), "main log untouched")
    assert_true(g.members.dev == member and member:is_busy(), "session still working")
    h.has("KEEP_TASK")
    h.done("dev", "KEEP_ANSWER")
    h.has("KEEP_ANSWER")
  end)
end)

run_test("channel: a failed recall rewrite warns about the text left on disk", function()
  with_group(function(h)
    h.say("/add mock_agy:dev test")
    h.wait_prompt("dev", 1)
    h.done("dev", "UNSAVED_RECALL")
    local rename = vim.fn.rename
    with_stubs(vim.fn, { rename = function(src, dst)
      if dst == h.g:path() then return -1 end
      return rename(src, dst)
    end }, function()
      h.say("/recall #r1")
    end)
    h.lacks("UNSAVED_RECALL")
    h.has("Recalled messages are still in " .. h.g:path())
    h.has("come back after a restart")
    vim.api.nvim_buf_delete(h.v.buf, { force = true })
    h.open()
    h.has("UNSAVED_RECALL")
  end)
end)

run_test("channel: a failed recall rewrite is made up for with the next message", function()
  with_group(function(h)
    h.say("/add mock_agy:dev test")
    h.wait_prompt("dev", 1)
    h.done("dev", "RETRIED_RECALL")
    local path = h.g:path()
    local function on_disk()
      return table.concat(vim.fn.readfile(path), "\n"):find("RETRIED_RECALL", 1, true) ~= nil
    end
    local rename = vim.fn.rename
    with_stubs(vim.fn, { rename = function(src, dst)
      if dst == path then return -1 end
      return rename(src, dst)
    end }, function()
      h.say("/recall #r1")
      h.say("a note while it still fails")
    end)
    assert_true(on_disk(), "still in the log")
    h.lacks("Recalled messages are now removed")
    h.say("another note")
    assert_true(not on_disk(), "removed from the log")
    h.has("Recalled messages are now removed from " .. path)
    vim.api.nvim_buf_delete(h.v.buf, { force = true })
    h.open()
    h.lacks("RETRIED_RECALL")
    h.has("a note while it still fails")
    h.has("another note")
  end)
end)

run_test("channel: /clear reloads history and agents if moving the log fails", function()
  with_group(function(h)
    h.say("/add mock_claude:dev original")
    h.wait_prompt("dev", 1)
    h.done("dev", "PRESERVED")
    local path, roster = h.g:path(), h.g:roster()
    local before, rename = vim.fn.readfile(path), vim.uv.fs_rename
    with_stubs(vim.uv, { fs_rename = function(src, dst)
      if src == path then return nil, "archive unavailable" end
      return rename(src, dst)
    end }, function()
      h.say("/clear")
    end)
    wait_for(function()
      return table.concat(h.notes, "\n"):find("archive unavailable", 1, true)
    end, 1000, "archive failure notification")
    assert_true(vim.deep_equal(before, vim.fn.readfile(path)), "history untouched")
    assert_true(vim.deep_equal(roster, h.v.session:roster()), "same agents")
    h.has("PRESERVED")
  end)
end)

run_test("channel: recall removes queued tasks, waiting tasks and pending references", function()
  with_group(function(h)
    h.say("/add mock_claude:author publish")
    h.wait_prompt("author", 1)
    h.done("author", "WITHDRAWN_ANSWER")
    h.say("/add mock_codex:dev busy")
    h.wait_prompt("dev", 1)
    h.say("@dev DROP_QUEUED")
    local queued = h.g.messages[#h.g.messages]
    h.say("/add mock_agy:reader after:dev DROP_WAITING")
    local waiting = h.g.messages[#h.g.messages]
    h.say("@dev KEEP_NEXT #r1")
    assert_true(h.g:recall({ queued, waiting }), "recall unsent messages")
    h.say("/recall #r1")
    h.done("dev", "FIRST_DONE")
    local p = h.wait_prompt("dev", 2)
    assert_true(p:find("KEEP_NEXT", 1, true) and not p:find("DROP_", 1, true), p)
    assert_true(not p:find("WITHDRAWN_ANSWER", 1, true), p)
    h.done("dev", "SECOND_DONE")
    assert_true(not h.prompts.reader and not h.g:is_busy(), "nothing else should run")
  end)
end)

run_test("commands: open, complete and select channels in the current directory", function()
  with_group(function(h)
    with_stubs(vim.fn, { getcwd = function() return h.cwd end }, function()
      vim.cmd("BufferChatChannel Review")
      local review = require("buffer-chat.view").get(vim.api.nvim_get_current_buf())
      table.insert(h.views, review)
      assert_true(review.session.channel == "review" and review.session.cwd == h.cwd, "named channel")
      local names = vim.fn.getcompletion("BufferChatChannel re", "cmdline")
      assert_true(vim.deep_equal(names, { "review" }), vim.inspect(names))
      with_stubs(vim.ui, { select = function(items, _, cb)
        assert_true(vim.api.nvim_get_current_buf() == review.buf, "nothing opens before the choice")
        assert_true(items[1].name == "main" and items[2].name == "review" and not items[3].name, vim.inspect(items))
        cb(items[1])
      end }, function() vim.cmd("BufferChatChannel") end)
      assert_true(vim.api.nvim_get_current_buf() == h.v.buf, "reuses main")
      with_stubs(vim.ui, { select = function(items, _, cb)
        assert_true(items[2].name == "review", vim.inspect(items))
        cb(items[2])
      end }, function() vim.cmd("BufferChatChannels") end)
      assert_true(vim.api.nvim_get_current_buf() == review.buf, "picker reused the named channel")
    end)
  end)
end)
