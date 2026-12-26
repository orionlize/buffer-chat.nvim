local t = require("helpers")
local bc = require("buffer-chat")
local permission = require("buffer-chat.permission")
local render = require("buffer-chat.render")

local assert_true = t.assert_true
local wait_for = t.wait_for
local buf_text = t.buf_text
local run_test = t.run_test
local with_group = t.with_group

run_test("channel: notes, mentions, shared history, queueing, restore, and clear", function()
  with_group(function(h)
    local group, g = h.group, h.g
    local mentions = group.parse_mentions("请@mock_claude看看, me@mock_agy @mock_agy/x.lua @mock_codex2 (@mock_codex). @mock_claude\n> @mock_agy")
    assert_true(vim.deep_equal(mentions, { "mock_claude", "mock_codex" }), vim.inspect(mentions))
    assert_true(bc.open_channel({ cwd = h.cwd }) == h.v, "one group per directory")

    h.say("note: use tabs")
    assert_true(h.v:get_prompt_text() == "", "prompt should be cleared")
    assert_true(next(g.members) == nil and not g:is_busy(), "a note starts nobody")
    h.say("/add mock_claude pick a name")
    local p = h.wait_prompt("mock_claude#01", 1)
    assert_true(p:find("note: use tabs", 1, true) and p:find('needs_reply="true">\n/add mock_claude pick', 1, true), p)
    h.has("## You\n/add mock_claude pick a name\n\n## mock_claude#01 · [log](buffer-chat://mock_claude-01/")
    h.has(")\nThinking...\n")

    -- A second provider works at the same time; more work for a busy one is a separate task.
    h.say("/add mock_codex and @mock_claude#01 more")
    p = h.wait_prompt("mock_codex#01", 1)
    assert_true(p:find("- mock_claude#01 (in progress): /add mock_claude pick a name", 1, true) ~= nil, p)
    h.has("## mock_claude#01\nQueued")
    h.done("mock_codex#01", "codex says hi")
    h.done("mock_claude#01", "call it Foo")
    p = h.wait_prompt("mock_claude#01", 2)
    assert_true(p:find('needs_reply="true">\n/add mock_codex and @mock_claude#01 more', 1, true) ~= nil, p)
    assert_true(not p:find("codex says hi", 1, true), "other topics are not in the context: " .. p)
    assert_true(not p:find("call it Foo", 1, true) and not p:find("use tabs", 1, true) and not p:find("You are", 1, true), "only unread messages: " .. p)
    h.lacks("Queued")

    -- Cancelling ends the turn and drops queued work.
    h.say("@mock_claude#01 later")
    g.members["mock_claude#01"].driver.cancel = function() h.finish["mock_claude#01"](nil, { stop_reason = "cancelled" }) end
    g:cancel()
    wait_for(function() return not g:is_busy() end, 5000, "cancelled")
    vim.wait(50)
    assert_true(#h.prompts["mock_claude#01"] == 2, "queued work should be dropped")
    h.has("Cancelled before it started")

    -- After a stop, the next mention starts a session that gets the whole chat.
    local claude = g.members["mock_claude#01"]
    g:stop()
    h.say("@mock_claude#01 again")
    p = h.wait_prompt("mock_claude#01", 3)
    assert_true(g.members["mock_claude#01"] ~= claude and p:find("use tabs", 1, true) and p:find("call it Foo", 1, true), p)
    group.MAX_UNREAD_BYTES = 10
    g._read["mock_codex#01"] = 0
    local short = g:_build_prompt({ name = "mock_codex#01", msg = g.messages[2], deps = {} })
    group.MAX_UNREAD_BYTES = 60000
    assert_true(short:find("older messages are left out", 1, true) and short:find(group.log_path(h.cwd), 1, true), short)

    local log_buf = h.v._logs[g.members["mock_claude#01"]].buf
    local function mapped(buf, key)
      return vim.api.nvim_buf_call(buf, function()
        return vim.fn.maparg(vim.keycode("<localleader>" .. key), "n", false, true).buffer == 1
      end)
    end
    assert_true(not mapped(h.v.buf, "c") and mapped(log_buf, "c"), "config belongs to the agent log")
    assert_true(not mapped(h.v.buf, "v") and not mapped(log_buf, "v"), "review requires a single chat")

    -- Messages survive closing the buffer; the agents' logs do not.
    vim.api.nvim_buf_delete(h.v.buf, { force = true })
    wait_for(function() return not vim.api.nvim_buf_is_valid(log_buf) end, 1000, "logs deleted with the group")
    h.open()
    h.has("note: use tabs")
    assert_true(h.text():find("## mock_claude#01 · #r2\ncall it Foo", 1, true) ~= nil, h.text())

    local items
    require("buffer-chat.completion").get_completions(h.g, "@mock_c", 0, 7, function(res) items = res.items end)
    wait_for(function() return items end, 5000, "completion")
    assert_true(vim.iter(items):any(function(i) return i.label == "@mock_claude#01" end), "topics should be completed")

    h.say("/clear")
    assert_true(#h.v.session.messages == 1 and h.v.session.messages[1].kept, "only the agents are left")
    h.lacks("use tabs")
    h.has("Still here, with new sessions: mock_claude#01, mock_codex#01")
    assert_true(#vim.fn.readfile(group.log_path(h.cwd)) == 1, "clear should move the log")
    local dir = group.log_path(h.cwd):gsub("%.jsonl$", "") .. "/archive"
    local function archives() return vim.fn.glob(dir .. "/main-*.jsonl", true, true) end
    assert_true(#archives() == 1, "clear should archive the log")
    assert_true(table.concat(vim.fn.readfile(archives()[1]), "\n"):find("use tabs", 1, true) ~= nil, "the archive has the messages")
    h.say("/clear")
    assert_true(#archives() == 1, "nothing to archive if there are only agents")
    assert_true(#vim.fn.readfile(group.log_path(h.cwd)) == 1 and #h.v.session:roster() == 2, "the agents are still there")
    h.say("another note")
    h.say("/clear")
    assert_true(#archives() == 2, "an archive is never overwritten")
  end)
end)

run_test("channel: agents show one status line, then their output; the rest is in their log", function()
  with_group(function(h)
    local g = h.g
    h.say("/add mock_claude fix it")
    h.wait_prompt("mock_claude#01", 1)
    local claude = g.members["mock_claude#01"]
    claude:_on_event({ type = "thought_delta", text = "SECRET" })
    claude:_on_event({ type = "assistant_delta", text = "Let me look." })
    h.has("## mock_claude#01 · [log](")
    h.has(")\nWriting...\n")
    claude:_on_event({ type = "tool_call", id = "t", title = "Read\na.lua", status = "in_progress" })
    h.has(")\nRead a.lua · 1 tool call\n")
    claude:_on_event({ type = "plan", entries = { { content = "one", status = "completed" }, { content = "two", status = "in_progress" } } })
    h.has(")\n[2/2] two · Read a.lua · 1 tool call\n")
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

    h.done("mock_claude#01", "All fixed.")
    assert_true(h.text():find("## mock_claude#01 · #r1 · %[log%]%b()\nAll fixed%.\n") ~= nil, h.text())
    h.lacks("Let me look")
    assert_true(g.messages[2].text == "All fixed.", "others get the final output only: " .. g.messages[2].text)

    -- The link names a real buffer, and <CR> and gf open it at the task.
    local url = h.text():match("%[log%]%((.-)%)")
    for _, key in ipairs({ "<CR>", "gf" }) do
      vim.api.nvim_set_current_buf(h.v.buf)
      vim.fn.search("^## mock_claude#01", "w")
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
    h.wait_prompt("mock_claude#01", 2)
    assert_true(g.messages[3].text == "@mock_claude#01 and now the tests", g.messages[3].text)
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
    h.finish["mock_claude#01"]({ message = "boom" }, nil)
    vim.wait(30)
    h.has("Failed: Prompt failed: boom")
  end)
end)

run_test("channel: logs of finished tasks open after a restart", function()
  with_group(function(h)
    h.say("/add mock_claude one")
    h.wait_prompt("mock_claude#01", 1)
    h.g.members["mock_claude#01"]:_on_event({ type = "session", session_id = "saved-1" })
    h.done("mock_claude#01", "First answer.")
    h.say("@mock_claude#01 two")
    h.wait_prompt("mock_claude#01", 2)
    h.done("mock_claude#01", "Second answer.")
    vim.api.nvim_buf_delete(h.v.buf, { force = true })
    -- An answer saved before sessions were.
    vim.fn.writefile({ vim.json.encode({ from = "mock_codex", text = "Old answer." }) }, h.group.log_path(h.cwd), "a")
    h.open()

    local session_mod = require("buffer-chat.session")
    local orig_new, loaded = session_mod.new, {}
    session_mod.new = function(...)
      local s = orig_new(...)
      s.driver.start = function(_, id, cb)
        loaded[#loaded + 1] = id
        vim.schedule(function()
          for _, n in ipairs({ "First", "Second" }) do
            s:_on_event({ type = "user", text = "do " .. n })
            s:_on_event({ type = "thought_delta", text = "thinking" })
            s:_on_event({ type = "assistant_delta", text = n .. " answer." })
          end
          cb(nil, { session_id = id })
        end)
      end
      return s
    end
    local ok, err = pcall(function()
      local url = h.text():match("## mock_claude#01 · #r1 · %[log%]%((.-)%)")
      assert_true(url ~= nil, h.text())
      local rows = {}
      for i, answer in ipairs({ "First", "Second" }) do
        vim.api.nvim_set_current_buf(h.v.buf)
        vim.fn.search("^" .. answer .. " answer", "w")
        vim.fn.search("^## mock_claude#01", "b")
        vim.api.nvim_feedkeys(vim.keycode(i == 1 and "<CR>" or "gf"), "x", false)
        assert_true(vim.api.nvim_buf_get_name(0) == url, vim.api.nvim_buf_get_name(0))
        local view = require("buffer-chat.view").get(vim.api.nvim_get_current_buf())
        if i == 1 then table.insert(h.views, view) end
        wait_for(function() return view.session:is_started() end, 1000, "resumed")
        assert_true(not view:is_cursor_in_prompt(), "should show the task")
        rows[i] = vim.api.nvim_win_get_cursor(0)[1]
      end
      assert_true(vim.deep_equal(loaded, { "saved-1" }), "resume once: " .. vim.inspect(loaded))
      assert_true(rows[1] < rows[2], "each task has its place: " .. vim.inspect(rows))

      -- Closed with :bdelete, it opens again, at once or later.
      for _, wait in ipairs({ 0, 50 }) do
        vim.cmd("bdelete")
        vim.wait(wait)
        vim.api.nvim_set_current_buf(h.v.buf)
        vim.fn.search("^Second answer", "w")
        vim.fn.search("^## mock_claude#01", "b")
        assert_true(h.v:open_log_at_cursor(), "should be on a task")
        assert_true(vim.api.nvim_buf_get_name(0) == url and vim.api.nvim_win_get_cursor(0)[1] == rows[2], "same place")
        assert_true(vim.bo.buftype == "nofile" and vim.bo.buflisted and vim.fn.maparg("<CR>", "n") ~= "", "set up again")
      end
      assert_true(#loaded == 1, "the session goes on")

      vim.api.nvim_set_current_buf(h.v.buf)
      vim.fn.search("^## mock_codex#01", "w")
      h.notes = {}
      assert_true(h.v:open_log_at_cursor(), "should be on a task")
      wait_for(function() return (h.notes[1] or ""):find("saved without its session", 1, true) end, 1000, "explanation")
    end)
    session_mod.new = orig_new
    assert_true(ok, tostring(err))
  end)
end)

run_test("channel: a channel and a log closed with :bdelete open again", function()
  with_group(function(h)
    local view_mod = require("buffer-chat.view")
    h.say("/add mock_claude one")
    h.wait_prompt("mock_claude#01", 1)
    local member = h.g.members["mock_claude#01"]
    local log = h.v._logs[member]
    local function open_log()
      vim.api.nvim_set_current_buf(h.v.buf)
      h.v:render_now()
      vim.fn.search("^## mock_claude#01", "w")
      vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)
      assert_true(vim.api.nvim_get_current_buf() == log.buf, "log should open")
    end
    open_log()
    log:append_prompt_text("log draft")
    vim.cmd("bdelete")
    vim.wait(30)
    member:_on_event({ type = "assistant_delta", text = "written while closed" })
    open_log()
    assert_true(buf_text(0):find("written while closed", 1, true) and log:get_prompt_text() == "log draft", buf_text(0))
    assert_true(vim.bo.buftype == "nofile" and not vim.bo.buflisted and vim.fn.maparg("<CR>", "n") ~= "", "log is set up")

    h.v:append_prompt_text("draft\nof two lines")
    vim.api.nvim_set_current_buf(h.v.buf)
    vim.cmd("bdelete")
    vim.wait(30)
    h.done("mock_claude#01", " and done")
    assert_true(bc.open_channel({ cwd = h.cwd }) == h.v and vim.api.nvim_get_current_buf() == h.v.buf, "same channel")
    h.has("and done")
    assert_true(h.v:get_prompt_text() == "draft\nof two lines", h.v:get_prompt_text())
    assert_true(vim.bo.buftype == "nofile" and vim.bo.buflisted and vim.fn.exists(":BufferChatFiles") == 2, "channel is set up")
    -- The text above the prompt is guarded again.
    vim.bo.modifiable = true
    vim.api.nvim_buf_set_lines(0, 0, 1, false, { "broken" })
    wait_for(function() return not buf_text(0):find("broken", 1, true) end, 1000, "guard")

    vim.cmd("bwipeout!")
    vim.wait(30)
    assert_true(h.v._closed and not view_mod.get(h.v.buf) and not vim.api.nvim_buf_is_valid(log.buf), "wiping out closes it")
  end)
end)

run_test("channel: # on a title refers to the answer", function()
  with_group(function(h)
    vim.api.nvim_set_current_buf(h.v.buf)
    local function press(pattern, keys)
      h.v:render_now()
      vim.fn.cursor(1, 1)
      assert_true(vim.fn.search(pattern, "cW") > 0, "missing: " .. pattern .. "\nin:\n" .. h.text())
      vim.api.nvim_feedkeys(vim.keycode(keys), "xt", false)
      return h.v:get_prompt_text()
    end
    h.say("/add mock_claude pick a name")
    h.wait_prompt("mock_claude#01", 1)
    h.notes = {}
    assert_true(press("^## mock_claude#01", "#") == "", "no answer yet")
    wait_for(function() return (h.notes[1] or ""):find("no answer", 1, true) end, 1000, "explanation")
    h.done("mock_claude#01", "call it Foo")

    -- A draft is continued.
    h.v:_set_prompt("/add mock_codex check")
    local text = press("^## mock_claude#01", "#please<Esc>")
    assert_true(text == "/add mock_codex check #r1 please", text)
    vim.api.nvim_feedkeys(vim.keycode("<C-o>"), "xt", false)
    assert_true(vim.api.nvim_get_current_line():find("^## mock_claude#01") ~= nil, "should go back: " .. vim.api.nvim_get_current_line())
    h.v:submit()
    assert_true(h.wait_prompt("mock_codex#01", 1):find("call it Foo", 1, true) ~= nil, "the answer should be in the prompt")
    h.done("mock_codex#01", "fine")

    -- Not in a quoted line, where it would not count.
    h.v:_set_prompt("> call it Foo")
    text = press("^## mock_claude#01", "#no<Esc>")
    assert_true(text == "> call it Foo\n\n#r1 no", text)

    -- Elsewhere the keys are the usual commands, with their count.
    h.v:clear_prompt()
    vim.fn.setreg("q", "j")
    press("^/add mock_claude pick", "2@q")
    assert_true(vim.api.nvim_get_current_line():find("^## mock_claude#01") ~= nil, vim.api.nvim_get_current_line())
    text = press("^call it Foo", "#")
    assert_true(text == "" and vim.fn.getreg("/"):find("call", 1, true) ~= nil, "should search")
  end)
end)

run_test("channel: @ on a title replies in a small window", function()
  with_group(function(h)
    local win = vim.api.nvim_get_current_win()
    vim.api.nvim_set_current_buf(h.v.buf)
    local function press(keys)
      vim.api.nvim_feedkeys(vim.keycode(keys), "xt", false)
    end
    local function on_title()
      h.v:render_now()
      vim.fn.cursor(1, 1)
      assert_true(vim.fn.search("^## mock_claude#01", "cW") > 0, h.text())
    end
    local function is_open()
      return vim.api.nvim_win_get_config(0).relative ~= ""
    end
    h.say("/add mock_claude pick a name")
    h.wait_prompt("mock_claude#01", 1)
    h.done("mock_claude#01", "call it Foo")
    h.v:_set_prompt("my draft")

    on_title()
    press("@why?<C-j>be brief<CR>")
    assert_true(not is_open() and vim.api.nvim_get_current_win() == win, "should close")
    assert_true(vim.api.nvim_get_mode().mode == "n", vim.api.nvim_get_mode().mode)
    assert_true(vim.api.nvim_get_current_line():find("^## mock_claude#01") ~= nil, "should be back on the title")
    local p = h.wait_prompt("mock_claude#01", 2)
    assert_true(p:find("@mock_claude#01 why?\nbe brief", 1, true) ~= nil, p)
    assert_true(h.v:get_prompt_text() == "my draft", "the prompt is not touched")

    -- An empty reply is not sent. Unsent text comes back, also after leaving the window.
    on_title()
    press("@<CR><Esc>")
    assert_true(is_open(), "should stay open")
    press("iand<Esc>")
    vim.api.nvim_set_current_win(win)
    wait_for(function() return #vim.api.nvim_list_wins() == 1 end, 1000, "closed when left")
    on_title()
    press("@ then<Esc><Esc>")
    assert_true(not is_open(), "Esc should close")
    on_title()
    -- It is queued, since the topic is busy.
    press("@?<CR>")
    h.has("@mock_claude#01 and then?")
    h.has("Queued")
    on_title()
    press("@<Esc>")
    assert_true(is_open() and vim.api.nvim_get_current_line() == "", "a sent text is gone")

    -- After /clear there is no such topic.
    press("ilate<Esc>")
    h.v:clear()
    press("<CR>")
    assert_true(is_open() and vim.api.nvim_get_current_line() == "late", "should not be sent")
    press("q")
    assert_true(not is_open(), "q should close")
  end)
end)

run_test("channel: #r1 refers to one answer", function()
  with_group(function(h)
    local g = h.g
    local refs = h.group.parse_refs("看#r2, #r2 (#r10) x#r3 #r4x `#r5` @a#r6 #7\n> #r8\n```\n#r9\n```")
    assert_true(vim.deep_equal(refs, { 2, 10 }), vim.inspect(refs))

    h.say("/add mock_claude one")
    h.wait_prompt("mock_claude#01", 1)
    h.done("mock_claude#01", "ANSWER_ONE")
    h.say("@mock_claude#01 two")
    h.wait_prompt("mock_claude#01", 2)
    h.done("mock_claude#01", "ANSWER_TWO")
    h.has("## mock_claude#01 · #r1 · [log](")
    h.has("## mock_claude#01 · #r2 · [log](")

    h.say("/add mock_codex check #r1")
    local p = h.wait_prompt("mock_codex#01", 1)
    assert_true(p:find('<message from="mock_claude#01" id="#r1"[^\n]* referenced="true">\nANSWER_ONE\n') ~= nil, p)
    assert_true(not p:find("ANSWER_TWO", 1, true), "only the answer referred to: " .. p)
    h.done("mock_codex#01", "CHECKED")

    -- A topic can be asked about its own answer, and answers read before can be referred to again.
    h.say("@mock_claude#01 compare #r1 and #r3")
    p = h.wait_prompt("mock_claude#01", 3)
    assert_true(p:find("ANSWER_ONE", 1, true) and p:find("CHECKED", 1, true) and not p:find("ANSWER_TWO", 1, true), p)
    h.done("mock_claude#01", "COMPARED")

    -- after: something that is done already gives its last answer at once.
    h.say("/add mock_agy after:mock_claude#01 go on")
    p = h.wait_prompt("mock_agy#01", 1)
    assert_true(p:find("COMPARED", 1, true) and not p:find("ANSWER_TWO", 1, true), p)
    h.done("mock_agy#01", "ok")

    local function complete(line)
      local items
      require("buffer-chat.completion").get_completions(g, line, 0, #line, function(res) items = res.items end)
      wait_for(function() return items end, 5000, "completion")
      return items
    end
    local items = complete("@mock_codex#01看#")
    assert_true(#items == 5 and items[1].label == "#r5" and items[5].labelDetails.description == "mock_claude#01: ANSWER_ONE", vim.inspect(items))
    assert_true(items[1].textEdit.range.start.character == #"@mock_codex#01看", vim.inspect(items[1].textEdit))
    assert_true(#complete("> #r") == 0, "not in a quote")

    -- Ids and topic numbers go on after a restart.
    vim.api.nvim_buf_delete(h.v.buf, { force = true })
    h.open()
    h.has("## mock_codex#01 · #r3")
    h.say("/add mock_codex again #r1")
    p = h.wait_prompt("mock_codex#02", 1)
    assert_true(p:find("ANSWER_ONE", 1, true) ~= nil, p)
    h.done("mock_codex#02", "ok")
    h.has("## mock_codex#02 · #r6")
  end)
end)

run_test("channel: gf on #r1 goes to the answer", function()
  with_group(function(h)
    h.say("/add mock_claude one")
    h.wait_prompt("mock_claude#01", 1)
    h.done("mock_claude#01", "ANSWER_ONE\nas in #r2, #r9, or x#r1")
    h.say("@mock_claude#01 see #r1")
    h.wait_prompt("mock_claude#01", 2)
    h.done("mock_claude#01", "ANSWER_TWO")
    h.v:append_prompt_text("and #r1 again")
    local function gf(pattern)
      assert_true(vim.fn.search(pattern, "w") > 0, "not found: " .. pattern)
      vim.api.nvim_feedkeys("gf", "x", false)
      return vim.api.nvim_get_current_line()
    end
    vim.api.nvim_set_current_buf(h.v.buf)
    h.v:render_now()
    assert_true(gf("see \\zs#r1"):find("^## mock_claude#01 · #r1 ") ~= nil, "from a message")
    vim.cmd("normal! " .. vim.keycode("<C-o>"))
    assert_true(vim.api.nvim_get_current_line() == "@mock_claude#01 see #r1", "<C-o> goes back")
    assert_true(gf("in #r\\zs2"):find("^## mock_claude#01 · #r2 ") ~= nil, "from an answer")
    assert_true(gf("and \\zs#r1 again"):find("^## mock_claude#01 · #r1 ") ~= nil, "from the prompt")
    assert_true(h.v:get_prompt_text() == "and #r1 again", "the prompt is kept")
    h.notes = {}
    gf("#r9")
    vim.wait(200, function() return #h.notes > 0 end, 5)
    assert_true((h.notes[1] or ""):find("there is no answer #r9", 1, true) ~= nil, vim.inspect(h.notes))
    vim.fn.search("x#r\\zs1", "w")
    assert_true(not h.v:goto_answer_at_cursor(), "not a reference")

    -- On a title gf still opens the log, and a reference there leads back to the channel.
    gf("^## mock_claude#01 · \\zs#r2")
    assert_true(vim.api.nvim_get_current_buf() ~= h.v.buf, "log")
    assert_true(gf("see \\zs#r1"):find("^## mock_claude#01 · #r1 ") ~= nil, "from a log")
    assert_true(vim.api.nvim_get_current_buf() == h.v.buf, "in the channel")
  end)
end)

run_test("channel: /clear keeps the agents, with new sessions", function()
  with_group(function(h)
    h.say("/add mock_claude,mock_codex:dev OLD_TASK")
    h.wait_prompt("mock_claude#01", 1)
    h.wait_prompt("dev", 1)
    h.done("mock_claude#01", "OLD_ANSWER")
    h.done("dev", "OLD_DEV")
    local log = h.v._logs[h.g.members["dev"]].buf
    h.say("/clear")
    wait_for(function() return not vim.api.nvim_buf_is_valid(log) end, 1000, "logs are closed")
    local function check()
      local g = h.v.session
      assert_true(vim.deep_equal(g:roster(), { { name = "mock_claude#01", provider = "mock_claude" }, { name = "dev", provider = "mock_codex" } }), vim.inspect(g:roster()))
      assert_true(next(g.members) == nil and next(g._session_ids) == nil and next(g._read) == nil, "no session is left")
      assert_true(g:bots()[1].status == "idle, no answer yet" and g:bots()[1].title == "", vim.inspect(g:bots()))
      h.lacks("OLD_")
    end
    check()
    vim.api.nvim_buf_delete(h.v.buf, { force = true })
    h.open()
    check()
    h.say("@dev NEW_TASK")
    local p = h.wait_prompt("dev", 2)
    assert_true(p:find("You are", 1, true) and p:find("NEW_TASK", 1, true) and not p:find("OLD_", 1, true) and not p:find("/add", 1, true), p)
    assert_true(h.g.members["dev"].resume_id == nil, "a new session")
    h.done("dev", "NEW")
    h.has("## dev · #r1 · [log](")
    h.say("/add mock_claude more")
    h.wait_prompt("mock_claude#02", 1)
  end)
end)

run_test("channel: the cursor stays on an agent's title while its progress changes", function()
  with_group(function(h)
    local g = h.g
    h.say("/add mock_claude,mock_codex @mock_claude a @mock_codex b")
    h.wait_prompt("mock_claude#01", 1)
    h.wait_prompt("mock_codex#01", 1)
    vim.api.nvim_set_current_buf(h.v.buf)
    local function tool(name, id)
      g.members[name]:_on_event({ type = "tool_call", id = id, title = "Step " .. id, status = "in_progress" })
      h.v:render_now()
    end
    for _, name in ipairs({ "mock_claude#01", "mock_codex#01" }) do
      vim.fn.search("^## " .. name, "w")
      for i = 1, 3 do
        tool("mock_claude#01", name .. i)
        tool("mock_codex#01", name .. i)
        assert_true(vim.startswith(vim.api.nvim_get_current_line(), "## " .. name), "on " .. vim.api.nvim_get_current_line())
      end
    end
    -- Also when lines are added above it.
    h.done("mock_claude#01", "one\ntwo\nthree")
    h.v:render_now()
    assert_true(vim.startswith(vim.api.nvim_get_current_line(), "## mock_codex#01"), "on " .. vim.api.nvim_get_current_line())
    -- On the way to a title, the cursor is left alone too; on the last line it follows.
    vim.fn.search("^two$", "w")
    tool("mock_codex#01", "x")
    assert_true(vim.api.nvim_get_current_line() == "two", "on " .. vim.api.nvim_get_current_line())
    vim.api.nvim_win_set_cursor(0, { h.v:_get_sep_row(), 0 })
    h.done("mock_codex#01", "end\nof\noutput")
    h.v:render_now()
    assert_true(vim.api.nvim_win_get_cursor(0)[1] == h.v:_get_sep_row(), "should follow the end")
    vim.fn.search("^## mock_codex#01", "w")
    vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)
    assert_true(vim.api.nvim_get_current_buf() == h.v._logs[g.members["mock_codex#01"]].buf, "title should open the log")
  end)
end)

run_test("channel: a quote sent from a log does not mention anyone", function()
  with_group(function(h)
    local g = h.g
    h.say("/add mock_codex hi")
    h.wait_prompt("mock_codex#01", 1)
    h.done("mock_codex#01", "hello")
    local log = h.v._logs[g.members["mock_codex#01"]]
    log:append_prompt_text("> @mock_claude did this\n\nwhy?")
    log:submit()
    h.wait_prompt("mock_codex#01", 2)
    local msg = g.messages[#g.messages]
    assert_true(vim.deep_equal(msg.to, { "mock_codex#01" }), vim.inspect(msg))
    assert_true(msg.text == "@mock_codex#01\n> @mock_claude did this\n\nwhy?", msg.text)
    assert_true(not g.members["mock_claude#01"], "claude should not start")
    h.done("mock_codex#01", "because")
  end)
end)

run_test("channel: progress before the last tool call is not the output", function()
  with_group(function(h)
    local g = h.g
    h.say("/add mock_claude fix it")
    h.wait_prompt("mock_claude#01", 1)
    local claude = g.members["mock_claude#01"]
    claude:_on_event({ type = "assistant_delta", text = "Let me look." })
    claude:_on_event({ type = "tool_call", id = "t", title = "Read", status = "completed" })
    h.done("mock_claude#01")
    h.has("no output")
    h.lacks("Let me look.")
    assert_true(#g.messages == 1, vim.inspect(#g.messages))

    -- The same after a permission request, and when the turn is cancelled or fails.
    for i, how in ipairs({ "permission", "cancelled", "failed" }) do
      local count = #g.messages
      h.say("@mock_claude#01 " .. how)
      h.wait_prompt("mock_claude#01", i + 1)
      claude = g.members["mock_claude#01"]
      claude:_on_event({ type = "assistant_delta", text = "PROGRESS " .. how })
      if how == "permission" then
        claude:_on_event({ type = "permission", tool_call = { title = "Run x" }, options = { { optionId = "y", kind = "allow_once", name = "Yes" } }, respond = function() end })
        permission.respond(g, "allow_once")
        h.done("mock_claude#01")
      else
        claude:_on_event({ type = "tool_call", id = "t" .. i, title = "Read", status = "completed" })
        if how == "failed" then
          h.finish["mock_claude#01"]({ message = "boom" }, nil)
        else
          h.finish["mock_claude#01"](nil, { stop_reason = "cancelled" })
        end
        vim.wait(30)
      end
      assert_true(not g:is_busy() and #g.messages == count + 1, how .. " should post nothing")
      h.lacks("PROGRESS")
      local kept = vim.iter(claude.blocks):any(function(b) return b.text == "PROGRESS " .. how end)
      assert_true(kept, "the session's log keeps the progress: " .. how)
    end
    claude = g.members["mock_claude#01"]

    -- Thinking after the answer does not hide it.
    h.say("@mock_claude#01 again")
    h.wait_prompt("mock_claude#01", 5)
    claude = g.members["mock_claude#01"]
    claude:_on_event({ type = "assistant_delta", text = "Answer." })
    claude:_on_event({ type = "thought_delta", text = "hm" })
    h.done("mock_claude#01")
    assert_true(g.messages[#g.messages].text == "Answer.", g.messages[#g.messages].text)
  end)
end)

run_test("channel: ignores mentions and after: inside code and invalid session suffixes", function()
  with_group(function(h)
    local parse = h.group.parse_mentions
    for _, text in ipairs({
      "示例 `@mock_claude`",
      "```lua\n@mock_codex\n```",
      "~~~\n@mock_agy\n~~~",
      "@mock_claude#0",
      "@mock_claude#02/file",
      "@mock_claude#02.lua",
    }) do
      local names = parse(text)
      assert_true(vim.deep_equal(names, {}), text .. ": " .. vim.inspect(names))
    end

    local names, after = parse("@mock_codex `after:mock_claude`")
    assert_true(vim.deep_equal(names, { "mock_codex" }), vim.inspect(names))
    assert_true(vim.deep_equal(after, { mock_codex = {} }), vim.inspect(after))

    -- End-to-end: none of these should start an unexpected agent.
    h.say("示例 `@mock_claude`\n```\n@mock_codex\n```\n@mock_agy#0 @mock_agy#02/file")
    assert_true(not h.g:is_busy() and next(h.g.members) == nil, "code and invalid suffixes must not start agents")
  end)
end)

run_test("channel: mentions around code still count", function()
  with_group(function(h)
    for text, want in pairs({
      ["`x` @mock_claude `@mock_codex`"] = { "mock_claude" },
      ["a stray ` @mock_claude"] = { "mock_claude" },
      ["``a ` @mock_codex`` @mock_claude"] = { "mock_claude" },
      ["```@mock_codex``` @mock_claude"] = { "mock_claude" },
      ["````\n```\n@mock_codex\n````\n@mock_claude"] = { "mock_claude" },
      ["~~~\n```\n~~~\n@mock_claude"] = { "mock_claude" },
      ["- ```lua\n  @mock_codex\n  ```\n@mock_claude"] = { "mock_claude" },
      ["@mock_claude 看下：```lua\n@mock_codex\n```\n@mock_agy"] = { "mock_claude", "mock_agy" },
      ["start it with ```\n@mock_claude"] = { "mock_claude" },
      ["> ```\n@mock_claude"] = { "mock_claude" },
      ["```\n@mock_codex"] = {},
      ["@mock_claude#02. @mock_codex#2提交"] = { "mock_claude#02", "mock_codex#02" },
    }) do
      local names = h.group.parse_mentions(text)
      assert_true(vim.deep_equal(names, want), text .. ": " .. vim.inspect(names))
    end

    -- A code block at the start of a prompt in a log stays a code block.
    h.say("/add mock_claude first")
    h.wait_prompt("mock_claude#01", 1)
    local log = h.v._logs[h.g.members["mock_claude#01"]]
    log:append_prompt_text("~~~ text\n@mock_codex\n~~~\nexplain")
    log:submit()
    assert_true(#h.g.messages == 2 and not h.g.members["mock_codex#01"], "code in a log prompt must not start agents")

    -- No agents are offered for an `after:` in code.
    local function offered(line, above)
      local res
      require("buffer-chat.completion").get_completions(h.g, line, 0, #line, function(r) res = r end, { above = above, below = { "```" } })
      return #res.items
    end
    assert_true(offered("/add mock_codex after:", {}) > 0, "outside code")
    assert_true(offered("/add mock_codex after:", { "```" }) == 0, "in code")
    h.done("mock_claude#01", "ok")
    h.wait_prompt("mock_claude#01", 2)
    h.done("mock_claude#01", "ok")
  end)
end)

run_test("channel: hidden group notifications and BufferChatNext priority", function()
  with_group(function(h)
    local config = require("buffer-chat.config")
    local orig_auto = config.options.auto_prompt_permissions
    config.options.auto_prompt_permissions = false
    local other
    local ok, err = pcall(function()
      local g = h.g
      h.say("/add mock_claude work")
      h.wait_prompt("mock_claude#01", 1)

      vim.cmd("enew")
      other = vim.api.nvim_get_current_buf()
      h.notes = {}
      h.done("mock_claude#01", "ALL_DONE")
      wait_for(function() return h.v._unseen and #h.notes > 0 end, 1000, "finish notification")
      assert_true(h.notes[1]:find("mock_claude", 1, true) and h.notes[1]:find("finished", 1, true) and h.notes[1]:find(":BufferChatNext", 1, true), vim.inspect(h.notes))
      vim.cmd("BufferChatNext")
      assert_true(vim.api.nvim_get_current_buf() == h.v.buf and not h.v._unseen, "BufferChatNext should open group and clear unseen")

      -- Failed task and permission request while hidden.
      h.say("@mock_claude#01 fail_task")
      h.wait_prompt("mock_claude#01", 2)
      vim.api.nvim_set_current_buf(other)
      h.notes = {}
      h.finish["mock_claude#01"]({ message = "nope" }, nil)
      wait_for(function() return #h.notes > 0 end, 1000, "failure notification")
      assert_true(h.notes[1]:find("failed", 1, true) ~= nil, vim.inspect(h.notes))
      vim.cmd("BufferChatNext")
      assert_true(vim.api.nvim_get_current_buf() == h.v.buf, "BufferChatNext should jump on failure")

      h.say("@mock_claude#01 ask_task")
      h.wait_prompt("mock_claude#01", 3)
      vim.api.nvim_set_current_buf(other)
      h.notes = {}
      g.members["mock_claude#01"]:_on_event({
        type = "permission",
        tool_call = { title = "Run secret" },
        options = { { optionId = "y", kind = "allow_once", name = "Yes" } },
        respond = function() end,
      })
      wait_for(function() return #h.notes > 0 end, 1000, "permission notification")
      assert_true(h.notes[1]:find("permission requested", 1, true) and h.notes[1]:find("Run secret", 1, true), vim.inspect(h.notes))
      vim.cmd("BufferChatNext")
      assert_true(vim.api.nvim_get_current_buf() == h.v.buf, "BufferChatNext should jump to pending permission")
      permission.respond(g, "allow_once")
      h.done("mock_claude#01", "OK")
    end)
    config.options.auto_prompt_permissions = orig_auto
    if other and vim.api.nvim_buf_is_valid(other) then
      pcall(vim.api.nvim_buf_delete, other, { force = true })
    end
    assert_true(ok, tostring(err))
  end)
end)

run_test("channel: prompt draft and cursor stay intact during live agent updates", function()
  with_group(function(h)
    local g = h.g
    h.say("/add mock_claude,mock_codex @mock_claude a @mock_codex b")
    h.wait_prompt("mock_claude#01", 1)
    h.wait_prompt("mock_codex#01", 1)
    vim.api.nvim_set_current_buf(h.v.buf)

    h.v:clear_prompt()
    h.v:append_prompt_text("line one\nline two")
    local start_row = h.v:_get_sep_row() + 3
    vim.api.nvim_win_set_cursor(0, { start_row, 4 })

    local function check_draft(step)
      local offset = vim.api.nvim_win_get_cursor(0)[1] - (h.v:_get_sep_row() + 3)
      local col = vim.api.nvim_win_get_cursor(0)[2]
      assert_true(h.v:get_prompt_text() == "line one\nline two", step .. ": draft changed to " .. vim.inspect(h.v:get_prompt_text()))
      assert_true(offset == 0 and col == 4, step .. ": cursor moved to offset=" .. offset .. " col=" .. col)
    end

    g.members["mock_claude#01"]:_on_event({ type = "tool_call", id = "t1", title = "Read x.lua", status = "in_progress" })
    h.v:render_now()
    check_draft("claude tool_call")

    g.members["mock_codex#01"]:_on_event({ type = "plan", entries = { { content = "step 1", status = "in_progress" } } })
    h.v:render_now()
    check_draft("codex plan")

    h.done("mock_claude#01", "line A\nline B\nline C")
    h.v:render_now()
    check_draft("claude done")

    h.done("mock_codex#01", "done")
    h.v:render_now()
    check_draft("codex done")
  end)
end)

run_test("channel: preserves unicode, emoji, markdown, long lines, and escapes </message>", function()
  with_group(function(h)
    local long_line = string.rep("长文本🚀a", 80)
    local user_msg = "/add mock_claude 中文测试 🎉\n```lua\nlocal x = '</message>'\n```\n" .. long_line
    h.say(user_msg)
    local p = h.wait_prompt("mock_claude#01", 1)
    assert_true(p:find("<\\/message>", 1, true) ~= nil, "closing </message> must be escaped: " .. p)
    assert_true(p:find("中文测试 🎉", 1, true) ~= nil, "unicode/emoji missing in prompt")
    assert_true(p:find(long_line, 1, true) ~= nil, "long line missing in prompt")

    local reply = "回复结果 ✅\n- 第一项\n- 第二项\n```sh\necho ok\n```"
    h.done("mock_claude#01", reply)
    h.has("中文测试 🎉")
    h.has("回复结果 ✅")
    h.has("echo ok")

    -- Round-trip through disk.
    vim.api.nvim_buf_delete(h.v.buf, { force = true })
    h.open()
    h.has("中文测试 🎉")
    h.has(long_line)
    h.has("回复结果 ✅")
  end)
end)

run_test("titles: the user and each agent have their own color above Markdown highlighting", function()
  with_group(function(h)
    h.say("/add mock_claude one\nsecond line")
    h.wait_prompt("mock_claude#01", 1)
    h.done("mock_claude#01", "Answer A")
    h.say("/add mock_codex two")
    h.wait_prompt("mock_codex#01", 1)
    h.done("mock_codex#01", "Answer B")
    h.say("@mock_claude#01 three")
    h.wait_prompt("mock_claude#01", 2)
    h.done("mock_claude#01", "Answer C")
    h.text()

    local ns = vim.api.nvim_get_namespaces()
    local function marks(row)
      local out = { text = {}, line = nil, icon = nil }
      for name, id in pairs(ns) do
        if name:find("buffer", 1, true) then
          for _, m in ipairs(vim.api.nvim_buf_get_extmarks(h.v.buf, id, { row, 0 }, { row, -1 }, { details = true })) do
            local d = m[4]
            if d.hl_eol then out.line = d.hl_group end
            if d.line_hl_group then out.line = d.line_hl_group end
            if d.virt_text_pos == "overlay" and m[3] == 0 then out.icon = d.virt_text[1][1] end
            if d.hl_group and m[3] == 0 and not d.hl_eol then
              out.text = d.hl_group
              assert_true(d.priority > vim.hl.priorities.treesitter, "title must be above treesitter")
            end
          end
        end
      end
      return out
    end
    local seen = { user = {}, claude = {}, codex = {} }
    for i, line in ipairs(vim.api.nvim_buf_get_lines(h.v.buf, 0, -1, false)) do
      local who = line:match("^## You") and "user" or line:match("^## mock_(%a+)#01")
      if who then
        table.insert(seen[who], marks(i - 1))
      elseif line == "second line" then
        assert_true(marks(i - 1).line == "BufferChatUserLine", "the whole user message has a background")
      elseif line == "Answer A" then
        assert_true(marks(i - 1).line == nil, "answers have no background")
      end
    end
    assert_true(#seen.user == 3 and #seen.claude == 2 and #seen.codex == 1, vim.inspect(seen))
    assert_true(seen.user[1].text == "BufferChatUser" and seen.claude[1].text == "BufferChatAgent1", vim.inspect(seen))
    assert_true(seen.codex[1].text == "BufferChatAgent2" and seen.claude[2].text == "BufferChatAgent1", vim.inspect(seen))
    local avatars = require("buffer-chat.config").options.avatars
    assert_true(seen.user[1].icon == " " .. avatars.user .. " ", "avatar of the user")
    assert_true(seen.claude[1].icon == " " .. avatars.claude .. " " and seen.codex[1].icon == " " .. avatars.codex .. " ", vim.inspect(seen))

    -- A chosen name does not say the provider, so the title shows it.
    h.say("/add mock_claude:reviewer four")
    h.wait_prompt("reviewer", 1)
    h.done("reviewer", "Answer D")
    h.text()
    local shown = {}
    for _, d in ipairs(select(5, render.build_transcript(h.g))) do
      if d.virt_text_pos == "inline" and d.virt_text[1][1]:find("^ %(") then
        table.insert(shown, d.virt_text[1][1])
      end
    end
    assert_true(vim.deep_equal(shown, { " (mock_claude)" }), vim.inspect(shown))
  end)
end)

run_test("channel: messages have bars, details at the right, and keys at the cursor", function()
  with_group(function(h)
    local function screen()
      h.v:render_now()
      vim.cmd("redraw!")
      local out = {}
      for row = 1, vim.o.lines do
        local cells = {}
        for col = 1, vim.o.columns do
          cells[col] = vim.fn.screenstring(row, col)
        end
        out[row] = table.concat(cells)
      end
      return table.concat(out, "\n")
    end
    local function shows(pattern)
      local text = screen()
      assert_true(text:find(pattern) ~= nil, "missing: " .. pattern .. "\nin:\n" .. text)
    end
    local columns, lines = vim.o.columns, vim.o.lines
    vim.o.columns, vim.o.lines = 120, 60
    local ok, err = pcall(function()
      vim.api.nvim_set_current_buf(h.v.buf)
      shows("╭─ #main ─[^\n]*╮ *\n│ /add %w+ add an agent")
      shows("│ On a title: ↵ log[^\n]*│ *\n╰─[^\n]*╯")

      h.say("remember the tabs")
      h.say("/add mock_claude:dev fix it")
      h.wait_prompt("dev", 1)
      local info = h.g:channel_info()
      assert_true(info.running == 1 and info.agents[1].status == "running", vim.inspect(info))
      vim.fn.search("^Thinking", "w")
      h.v:_update_hint()
      shows("<C%-c> cancel[^\n]*live · log ↗")
      h.done("dev", ("word "):rep(40) .. "\n\nend")
      -- The status line is gone, and the cursor is where it was.
      assert_true(vim.startswith(vim.api.nvim_get_current_line(), "## dev · #r1"), vim.api.nvim_get_current_line())
      shows("▎ [^\n]*dev %(mock_claude%) +↵ log · @ reply · # ref · [^\n]*recall   #r1 · %d+%.%ds · %d%d:%d%d · log ↗")
      -- Also in the second screen line, and in empty ones.
      shows("\n▎ word word[^\n]*\n▎ word word[^\n]*\n▎ +\n▎ end *\n")
      shows("You  → dev +%d%d:%d%d")
      shows("You +note · %d%d:%d%d")
      vim.fn.search("^end", "w")
      h.v:_update_hint()
      assert_true(not screen():find("↵ log", 1, true), "no keys elsewhere")
      -- In a narrow window the name stays, and details are left out.
      vim.o.columns = 45
      shows("dev %(mock_claude%) +#r1 · [^\n]*log ↗")
      assert_true(h.g:channel_info().agents[1].status == "idle", "idle")
    end)
    vim.o.columns, vim.o.lines = columns, lines
    assert_true(ok, tostring(err))
  end)
end)

run_test("channel: mentions and the like are highlighted, also in the prompt", function()
  local function tokens(text)
    local lines = vim.split(text, "\n")
    return vim.tbl_map(function(t)
      return t.kind .. " " .. lines[t.line]:sub(t.col_start + 1, t.col_end) .. (t.name and (" " .. t.name) or "")
    end, require("buffer-chat.group").tokens(lines, { "mock_claude#01", "dev" }))
  end
  local function check(text, want)
    assert_true(vim.deep_equal(tokens(text), want), text .. ": " .. vim.inspect(tokens(text)))
  end
  check("@mock_claude#1 看 #r12, @all after:dev,mock_claude#01 go", { "mention @mock_claude#1 mock_claude#01", "ref #r12", "mention @all all", "dep after:dev,mock_claude#01" })
  check("/add mock_agy:tester，mock_codex @tester", { "command /add", "mention mock_agy:tester tester", "mention mock_codex mock_codex", "mention @tester tester" })
  check("/cancel @dev\n/usr/bin /address", { "command /cancel", "mention @dev dev" })
  check("> @dev #r1\n`@dev` me@dev @dev/x x#r1 after:block\n```\n@dev\n```", {})

  with_group(function(h)
    h.say("/add mock_claude one")
    h.wait_prompt("mock_claude#01", 1)
    h.done("mock_claude#01", "A")
    h.v:_set_prompt("@mock_claude#01 see #r1")
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = h.v.buf })
    local ns, row, found = vim.api.nvim_get_namespaces()["buffer_chat_prompt"], h.v:_get_sep_row() + 2, {}
    for _, m in ipairs(vim.api.nvim_buf_get_extmarks(h.v.buf, ns, { row, 0 }, { row, -1 }, { details = true })) do
      if m[4].hl_group then found[m[4].hl_group] = m[3] end
    end
    assert_true(vim.deep_equal(found, { BufferChatAgent1Mention = 0, BufferChatRef = 20 }), vim.inspect(found))
  end)
end)

run_test("channel: is drawn again only when what it shows of an agent changes", function()
  with_group(function(h)
    h.say("/add mock_claude one")
    h.wait_prompt("mock_claude#01", 1)
    vim.wait(50)
    local member, emitted = h.g.members["mock_claude#01"], {}
    local on_change = h.g._on_change
    h.g._on_change = function(reason)
      emitted[#emitted + 1] = reason
      on_change(reason)
    end
    local renders, render_now = 0, h.v.render_now
    h.v.render_now = function(...)
      renders = renders + 1
      return render_now(...)
    end
    local function drawn(want_emitted, want_renders, what)
      vim.wait(50)
      assert_true(#emitted == want_emitted and renders == want_renders, string.format("%s: %s, %d renders", what, vim.inspect(emitted), renders))
      emitted, renders = {}, 0
    end
    local function shows(text)
      assert_true(buf_text(h.v.buf):find(text, 1, true) ~= nil, "missing: " .. text .. "\nin:\n" .. buf_text(h.v.buf))
    end

    member:_on_event({ type = "assistant_delta", text = "a" })
    drawn(1, 1, "starts to write")
    shows("Writing...")
    for _ = 1, 20 do
      member:_on_event({ type = "assistant_delta", text = "a" })
      member:_on_event({ type = "usage", used = 10, size = 100 })
    end
    drawn(0, 0, "keeps writing")

    member:_on_event({ type = "tool_call", id = "t1", title = "Bash: make", status = "in_progress" })
    member:_on_event({ type = "tool_call", id = "t2", title = "Bash: ls", status = "in_progress" })
    drawn(2, 1, "tools are drawn together")
    shows("Bash: ls · 2 tool calls")
    member:_on_event({ type = "tool_call", id = "t2", append_output = "x" })
    member:_on_event({ type = "tool_call", id = "t2", raw_output = "xy" })
    drawn(0, 0, "tool output")

    -- Requests are there at once.
    member:_on_event({ type = "permission", tool_call = { title = "Bash: rm x" }, options = {}, respond = function() end })
    shows("### Permission Required")
    h.g.pending_permissions[1]._auto_prompted = true
    h.g:resolve_permission(h.g.pending_permissions[1], nil)
    assert_true(not buf_text(h.v.buf):find("Permission Required", 1, true), "answered request should be gone")
    h.done("mock_claude#01", "all good")
    shows("all good")
    shows("## mock_claude#01 · #r1")
  end)
end)

run_test("usage changes the winbar without drawing the transcript", function()
  with_group(function(h)
    h.say("/add mock_claude one")
    h.wait_prompt("mock_claude#01", 1)
    vim.wait(50)
    local member = h.g.members["mock_claude#01"]
    local log = h.v._logs[member]
    vim.api.nvim_win_set_buf(0, log.buf)
    local renders, render_now = 0, log.render_now
    log.render_now = function(...)
      renders = renders + 1
      return render_now(...)
    end
    member:_on_event({ type = "usage", used = 4321, size = 100000 })
    assert_true(vim.wo.winbar:find("4.3k", 1, true) ~= nil, vim.wo.winbar)
    vim.wait(50)
    assert_true(renders == 0, "usage should not draw the transcript")
    vim.api.nvim_win_set_buf(0, h.v.buf)
  end)
end)
