local t = require("helpers")
local bc = require("buffer-chat")

local root = t.root
local assert_true = t.assert_true
local wait_for = t.wait_for
local buf_text = t.buf_text
local run_test = t.run_test

run_test("completion trigger parsing handles /, @, $, CJK offsets, and negatives", function()
  local completion = require("buffer-chat.completion")

  local t1 = completion.parse_trigger("/", 1, "claude")
  assert_true(t1 and t1.kind == "command" and t1.trigger == "/" and t1.query == "" and t1.start_col0 == 0, "bare slash trigger")

  local t2 = completion.parse_trigger("  /rev", 6, "agy")
  assert_true(t2 and t2.kind == "command" and t2.query == "rev" and t2.start_col0 == 2, "indented slash trigger")

  assert_true(completion.parse_trigger("/usr/bin", 8, "claude") == nil, "nested slash path should not trigger command")
  assert_true(completion.parse_trigger("see /etc", 8, "claude") == nil, "mid-line slash should not trigger command")
  assert_true(completion.parse_trigger("https://foo", 11, "claude") == nil, "URL should not trigger command")

  local t3 = completion.parse_trigger("check @lua/buf", 14, "agy")
  assert_true(t3 and t3.kind == "file" and t3.trigger == "@" and t3.query == "lua/buf" and t3.start_col0 == 6, "file trigger")

  local t4 = completion.parse_trigger("@lua/", 5, "claude")
  assert_true(t4 and t4.kind == "file" and t4.query == "lua/" and t4.start_col0 == 0, "@lua/ must stay in file mode")

  local cjk = "请看 @lua/view"
  local t5 = completion.parse_trigger(cjk, #cjk, "codex")
  assert_true(t5 and t5.kind == "file" and t5.query == "lua/view" and t5.start_col0 == #"请看 ", "CJK space @ offset mismatch")

  local cjk_tight = "看下@README"
  local t6 = completion.parse_trigger(cjk_tight, #cjk_tight, "agy")
  assert_true(t6 and t6.kind == "file" and t6.query == "README" and t6.start_col0 == #"看下", "CJK tight @ offset mismatch")

  assert_true(completion.parse_trigger("user@example.com", 16, "agy") == nil, "email should not trigger file completion")
  assert_true(completion.parse_trigger("@@foo", 5, "agy") == nil, "double @ should not trigger")

  local t7 = completion.parse_trigger("use $repo-ch", 12, "codex")
  assert_true(t7 and t7.kind == "skill" and t7.trigger == "$" and t7.query == "repo-ch" and t7.start_col0 == 4, "codex $ trigger")

  local cjk_dollar = "使用$pdf"
  local t8 = completion.parse_trigger(cjk_dollar, #cjk_dollar, "codex")
  assert_true(t8 and t8.kind == "skill" and t8.query == "pdf" and t8.start_col0 == #"使用", "CJK tight $ offset mismatch")

  assert_true(completion.parse_trigger("echo $HOME", 10, "claude") == nil, "$ must not trigger skill in claude")
  assert_true(completion.parse_trigger("echo $HOME", 10, "agy") == nil, "$ must not trigger skill in agy")
end)

run_test("completion discovers frontmatter, skills, commands, and respects precedence", function()
  local completion = require("buffer-chat.completion")
  local tmp = vim.fn.tempname()
  local orig_home = vim.env.HOME
  local fake_home = tmp .. "/home"
  local repo = tmp .. "/repo"
  local sub = repo .. "/sub"

  local function write_file(path, text)
    vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
    vim.fn.writefile(vim.split(text, "\n", { plain = true }), path)
  end

  write_file(repo .. "/.git/HEAD", "ref: refs/heads/main")
  write_file(sub .. "/.agents/skills/deploy/SKILL.md", table.concat({
    "---",
    "name: deploy",
    "description: >-",
    "  Workspace deploy",
    "  procedure.",
    "argument-hint: <env>",
    "---",
    "# Deploy",
  }, "\n"))
  write_file(fake_home .. "/.gemini/config/skills/deploy/SKILL.md", "---\nname: deploy\ndescription: Global shadowed\n---\n")
  write_file(fake_home .. "/.gemini/config/skills/helper/SKILL.md", '---\nname: helper\ndescription: "Global helper"\n---\n')
  write_file(repo .. "/.claude/commands/git/commit.md", "---\ndescription: Commit staged changes\nargument-hint: [msg]\n---\n")
  write_file(repo .. "/.claude/skills/lint/SKILL.md", "---\nname: lint\ndescription: Run linter\n---\n")
  write_file(fake_home .. "/.codex/prompts/explain.md", "---\ndescription: Explain code\n---\n")

  vim.env.HOME = fake_home
  completion.invalidate_cache()

  local ok, err = pcall(function()
    local agy_cmds = completion.get_command_entries({ adapter = "agy", cwd = sub, commands = {}, skills = {} })
    local by_name = {}
    for _, e in ipairs(agy_cmds) do
      by_name[e.name] = e
    end
    assert_true(by_name.deploy and by_name.deploy.description == "Workspace deploy procedure.", "agy workspace skill should override global")
    assert_true(by_name.deploy.argument_hint == "<env>", "frontmatter argument-hint parsed")
    assert_true(by_name.helper and by_name.helper.description == "Global helper", "agy global quoted skill parsed")

    local claude_cmds = completion.get_command_entries({
      adapter = "claude",
      cwd = repo,
      commands = {
        { name = "git:commit", description = "Dynamic CLI desc", source = "cli" },
      },
      skills = {},
    })
    local c_map = {}
    for _, e in ipairs(claude_cmds) do
      c_map[e.name] = e
    end
    assert_true(c_map["git:commit"] and c_map["git:commit"].description == "Dynamic CLI desc", "dynamic claude command must take precedence")
    assert_true(c_map.lint and c_map.lint.is_skill == true, "claude local skill discovered")

    local codex_cmds = completion.get_command_entries({ adapter = "codex", cwd = repo, commands = {}, skills = {} })
    local x_map = {}
    for _, e in ipairs(codex_cmds) do
      x_map[e.name] = e
    end
    assert_true(x_map["prompts:explain"] and x_map["prompts:explain"].description == "Explain code", "codex prompt discovered")
  end)

  vim.env.HOME = orig_home
  completion.invalidate_cache()
  vim.fn.delete(tmp, "rf")
  if not ok then
    error(err, 0)
  end
end)

run_test("codex skills/list, skills/changed, structured $skill turn/start, and blink source", function()
  local blink_src = require("buffer-chat.completion.blink")
  local completion = require("buffer-chat.completion")

  -- Mock blink.cmp registration
  local registered = { provider = nil, ft = nil }
  local orig_blink = package.loaded["blink.cmp"]
  package.loaded["blink.cmp"] = {
    add_source_provider = function(id, cfg)
      registered.provider = { id = id, cfg = cfg }
    end,
    add_filetype_source = function(ft, id)
      registered.ft = { ft = ft, id = id }
    end,
  }
  local reg_ok = blink_src.register()
  package.loaded["blink.cmp"] = orig_blink
  assert_true(reg_ok, "blink source registration should succeed when blink.cmp is loaded")
  assert_true(registered.provider and registered.provider.id == "buffer_chat" and registered.provider.cfg.min_keyword_length == 0, "provider config mismatch")
  assert_true(registered.ft and registered.ft.ft == "markdown" and registered.ft.id == "buffer_chat", "filetype registration mismatch")

  -- Regular markdown buffer must stay disabled
  local md_buf = vim.api.nvim_create_buf(true, true)
  vim.bo[md_buf].filetype = "markdown"
  vim.api.nvim_set_current_buf(md_buf)
  local src = blink_src.new()
  assert_true(src:enabled() == false, "blink source must be disabled outside buffer-chat")
  assert_true(vim.deep_equal(src:get_trigger_characters(), { "/", "@", "$" }), "unexpected trigger characters")

  -- Open codex session
  local v = bc.open({ provider = "mock_codex", cwd = root })
  wait_for(function()
    return v.session.state == "idle" and v.session.skills_loaded == true
  end, 5000, "codex skills/list loaded")

  -- Transcript area must keep source disabled
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  assert_true(src:enabled() == false, "blink source must be disabled in transcript area")

  -- Prompt area enables source and completes $skills
  v:focus_prompt(false)
  assert_true(src:enabled() == true, "blink source must be enabled in prompt area")
  local prompt_row = vim.api.nvim_win_get_cursor(0)[1]
  local skill_resp = nil
  src:get_completions({
    bufnr = v.buf,
    cursor = { prompt_row, 8 },
    line = "run $rep",
  }, function(r)
    skill_resp = r
  end)
  assert_true(skill_resp ~= nil, "skill completion should invoke callback synchronously")
  local labels = vim.tbl_map(function(i)
    return i.label
  end, skill_resp.items)
  assert_true(vim.tbl_contains(labels, "$repo-check"), "missing $repo-check completion")
  assert_true(not vim.tbl_contains(labels, "$disabled-skill"), "disabled skill must be filtered out")
  local rc_item = nil
  for _, i in ipairs(skill_resp.items) do
    if i.label == "$repo-check" then
      rc_item = i
    end
  end
  assert_true(rc_item.textEdit.newText == "$repo-check ", "skill insert text should include trailing space")
  assert_true(rc_item.textEdit.range.start.character == 4 and rc_item.textEdit.range["end"].character == 8, "skill textEdit range mismatch")
  assert_true(rc_item.documentation and rc_item.documentation.value:find("Verify repository tests", 1, true) ~= nil, "skill doc should use interface.shortDescription")

  -- Trigger skills/changed notification and confirm refresh
  v:clear_prompt()
  v:append_prompt_text("TRIGGER_SKILLS_CHANGED")
  v:submit()
  wait_for(function()
    for _, s in ipairs(v.session.skills) do
      if s.name == "reloaded-skill" then
        return true
      end
    end
    return false
  end, 5000, "codex skills/changed reload")

  -- Submit prompt with $repo-check and verify structured UserInput { type = "skill" } is sent
  v:clear_prompt()
  v:append_prompt_text("please use $repo-check now")
  v:submit()
  wait_for(function()
    return v.session.state == "idle" and buf_text(v.buf):find("Skills=repo-check:/tmp/skills/repo-check/SKILL.md", 1, true) ~= nil
  end, 5000, "codex structured skill input sent")

  -- Stale row inside transcript area must return empty completions
  local stale_resp = nil
  src:get_completions({
    bufnr = v.buf,
    cursor = { 1, 5 },
    line = "@READ",
  }, function(r)
    stale_resp = r
  end)
  assert_true(stale_resp ~= nil and #stale_resp.items == 0, "transcript row must return no completions")

  -- File @ completion with CJK prefix and open buffer boost
  local open_file = root .. "/README.md"
  local readme_buf = vim.fn.bufadd(open_file)
  vim.fn.bufload(readme_buf)
  vim.bo[readme_buf].buflisted = true
  completion.invalidate_cache(root)

  v:focus_prompt(false)
  prompt_row = vim.api.nvim_win_get_cursor(0)[1]
  local file_line = "请看 @READ"
  local file_resp = nil
  src:get_completions({
    bufnr = v.buf,
    cursor = { prompt_row, #file_line },
    line = file_line,
  }, function(r)
    file_resp = r
  end)
  wait_for(function()
    return file_resp ~= nil
  end, 5000, "async file completion")

  local readme_item = nil
  local lua_dir_item = nil
  for _, i in ipairs(file_resp.items) do
    if i.label == "@README.md" then
      readme_item = i
    elseif i.label == "@lua/" then
      lua_dir_item = i
    end
  end
  assert_true(readme_item ~= nil, "expected @README.md in file completions")
  assert_true(readme_item.detail == "buffer", "open buffer should be marked as buffer")
  assert_true(readme_item.sortText:sub(1, 2) == "0_", "open buffer should sort first")
  assert_true(readme_item.textEdit.range.start.character == #"请看 ", "file textEdit CJK start mismatch")
  assert_true(readme_item.textEdit.range["end"].character == #file_line, "file textEdit CJK end mismatch")
  assert_true(lua_dir_item ~= nil and lua_dir_item.detail == "dir", "expected @lua/ directory entry")

  vim.api.nvim_buf_delete(readme_buf, { force = true })
  vim.api.nvim_buf_delete(md_buf, { force = true })
  vim.api.nvim_buf_delete(v.buf, { force = true })
end)

run_test("claude dynamic commands and skills merge without losing metadata", function()
  local completion = require("buffer-chat.completion")
  local v = bc.open({ provider = "mock_claude", cwd = root })
  wait_for(function()
    return v.session.state == "idle" and #v.session.commands >= 2
  end, 5000, "claude initialize commands loaded")

  -- Trigger system.init containing slash_commands & skills
  v:append_prompt_text("Hello claude")
  v:submit()
  wait_for(function()
    return v.session.state == "idle" and #v.session.skills >= 1
  end, 5000, "claude system.init commands and skills loaded")

  local entries = completion.get_command_entries(v.session)
  local map = {}
  for _, e in ipairs(entries) do
    map[e.name] = e
  end
  assert_true(map.compact and map.compact.description == "Compact conversation history", "initialize description must be preserved")
  assert_true(map.compact.argument_hint == "[instructions]", "initialize argument_hint must be preserved")
  assert_true(map.review ~= nil, "missing review command")
  assert_true(map["extra-cmd"] ~= nil, "missing system.init slash command")
  assert_true(map["my-skill"] and map["my-skill"].is_skill == true, "missing system.init skill")

  local blink_src = require("buffer-chat.completion.blink")
  local src = blink_src.new()
  v:focus_prompt(false)
  local row = vim.api.nvim_win_get_cursor(0)[1]
  local resp = nil
  src:get_completions({ bufnr = v.buf, cursor = { row, 3 }, line = "/co" }, function(r)
    resp = r
  end)
  assert_true(resp ~= nil, "claude slash completion returned nil")
  local compact_item = nil
  for _, i in ipairs(resp.items) do
    if i.label == "/compact" then
      compact_item = i
    end
  end
  assert_true(compact_item ~= nil and compact_item.textEdit.newText == "/compact ", "compact item with arg hint should append space")
  assert_true(compact_item.labelDetails and compact_item.labelDetails.detail == " [instructions]", "labelDetails should include argument hint")
  for _, i in ipairs(resp.items) do
    assert_true(i.kind ~= 2 and i.kind ~= 3, "blink.cmp adds brackets after functions: " .. i.label)
  end

  vim.api.nvim_buf_delete(v.buf, { force = true })
end)

run_test("builtin CLI commands are completed and /model /effort trigger BufferChatConfig list", function()
  local completion = require("buffer-chat.completion")

  -- Completion includes built-in commands for agy, claude, codex without overriding dynamic ones
  for _, adapter in ipairs({ "agy", "claude", "codex" }) do
    local entries = completion.get_command_entries({
      adapter = adapter,
      cwd = root,
      commands = { { name = "model", description = "Dynamic model cmd", source = "cli" } },
      skills = {},
    })
    local by_name = {}
    for _, e in ipairs(entries) do
      assert_true(by_name[e.name] == nil, adapter .. " duplicate command entry: " .. tostring(e.name))
      by_name[e.name] = e
    end
    assert_true(by_name.model and by_name.model.description == "Dynamic model cmd", adapter .. " dynamic /model should override builtin")
    assert_true(by_name.effort ~= nil and by_name.effort.scope == "builtin", adapter .. " should include builtin /effort")
    assert_true(by_name.mode ~= nil and by_name.mode.scope == "builtin", adapter .. " should include builtin /mode")
    assert_true(by_name.help ~= nil and by_name.help.scope == "builtin", adapter .. " should include builtin /help")
  end

  local orig_select = vim.ui.select
  local orig_stdpath = vim.fn.stdpath
  local state_mod = require("buffer-chat.state")
  local tmp_state = vim.fn.tempname()
  vim.fn.mkdir(tmp_state, "p")
  vim.fn.stdpath = function(what)
    if what == "state" then
      return tmp_state
    end
    return orig_stdpath(what)
  end
  state_mod._reset_cache()

  local views = {}
  local ok_run, err_run = pcall(function()
    -- On agy (no separate effort option), both /model and /effort open the Model list directly
    local v_agy = bc.open({ provider = "mock_agy", cwd = root })
    views[#views + 1] = v_agy
    wait_for(function()
      return v_agy.session.state == "idle"
    end, 5000, "mock_agy ready for slash commands")
    v_agy.session.models = {
      currentModelId = "gemini-4-neon-high",
      availableModels = {
        { modelId = "gemini-4-neon-high", name = "Gemini Neon (High)" },
        { modelId = "gemini-helium-medium", name = "Gemini Helium (Medium)" },
      },
    }

    local calls = {}
    vim.ui.select = function(items, opts, on_choice)
      calls[#calls + 1] = { prompt = opts.prompt, items = items }
      on_choice(nil)
    end

    local block_count_before = #v_agy.session.blocks
    v_agy:clear_prompt()
    v_agy:append_prompt_text("/model")
    v_agy:submit()
    assert_true(#calls == 1, "expected /model to open vim.ui.select once, got " .. tostring(#calls))
    assert_true(calls[1].prompt:find("^Model ") ~= nil, "expected Model picker, got: " .. tostring(calls[1].prompt))
    assert_true(#calls[1].items == 2, "expected 2 model choices")
    assert_true(v_agy:get_prompt_text() == "", "/model should clear prompt")
    assert_true(#v_agy.session.blocks == block_count_before, "/model must not send a prompt block")

    v_agy:append_prompt_text("/effort")
    v_agy:submit()
    assert_true(#calls == 2, "expected /effort on agy to open vim.ui.select")
    assert_true(calls[2].prompt:find("^Thinking Level ") ~= nil or calls[2].prompt:find("^Effort ") ~= nil, "expected Thinking Level / Effort picker on agy ACP, got: " .. tostring(calls[2].prompt))
    assert_true(#v_agy.session.blocks == block_count_before, "/effort must not send a prompt block")

    -- On agy, /model <exact-value> applies directly without opening picker
    local applied_model = nil
    local orig_apply_model = v_agy.session.apply_model
    local orig_apply_opt = v_agy.session.apply_config_option
    v_agy.session.apply_model = function(_, model_id)
      applied_model = model_id
    end
    v_agy.session.apply_config_option = function(_, cid, val)
      if cid == "model" then
        applied_model = val
      end
    end
    v_agy:append_prompt_text("/model gemini-helium-medium")
    v_agy:submit()
    v_agy.session.apply_model = orig_apply_model
    v_agy.session.apply_config_option = orig_apply_opt
    assert_true(#calls == 2, "/model <exact-value> should apply directly without picker")
    assert_true(applied_model == "gemini-helium-medium", "expected direct apply of gemini-helium-medium, got " .. tostring(applied_model))

    -- On claude (has separate thought_level option), /effort opens Effort list directly
    local v_claude = bc.open({ provider = "mock_claude", cwd = root })
    views[#views + 1] = v_claude
    wait_for(function()
      return v_claude.session.state == "idle"
    end, 5000, "mock_claude ready for slash commands")
    v_claude:append_prompt_text("/effort")
    v_claude:submit()
    assert_true(#calls == 3, "expected /effort on claude to open vim.ui.select")
    assert_true(calls[3].prompt:find("^Effort ") ~= nil, "expected Effort picker on claude, got: " .. tostring(calls[3].prompt))
  end)

  vim.ui.select = orig_select
  vim.fn.stdpath = orig_stdpath
  state_mod._reset_cache()
  for _, v in ipairs(views) do
    if v and vim.api.nvim_buf_is_valid(v.buf) then
      vim.api.nvim_buf_delete(v.buf, { force = true })
    end
  end
  vim.fn.delete(tmp_state, "rf")
  if not ok_run then
    error(err_run, 0)
  end
end)
