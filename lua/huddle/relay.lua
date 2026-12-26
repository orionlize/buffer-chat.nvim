local config = require("huddle.config")
local group_mod = require("huddle.group")
local providers = require("huddle.providers")
local util = require("huddle.util")
local view_mod = require("huddle.view")

local M = {}

-- Provider settings that keep a reviewer from editing files without the user's approval.
local REVIEW_OVERRIDES = {
  agy = { mode = "default", dangerously_skip_permissions = false },
  claude = { permission_mode = "manual" },
  codex = { initial_mode = "read-only", sandbox = "read-only", approval_policy = "on-request" },
}

local HANDOFF_PROMPT = [[
We are handing this work off to a new session that cannot see this conversation. Its goal:

%s

Write the first prompt for that session. Do not start on the goal and do not use any tools.

Include only what matters for the goal: relevant decisions and their reasons, constraints, the current state, approaches already ruled out, and open problems. List the relevant files one per line as @relative/path. State anything unverified as unverified. End with the goal as a clear instruction.

Reply with the prompt between <handoff> and </handoff> tags and nothing else.]]

local CHANNEL_HANDOFF_PROMPT = [[
@%s We are handing work off to the new channel "%s". The agents there start without context: they do not see this chat. The goal there:

%s

Write the first message for that channel. Do not start on the goal, and do not change any files. All messages of this channel are in %s, one JSON object per line; read it if the goal needs something from other topics.

Include only what matters for the goal: relevant decisions and their reasons, constraints, the current state, approaches already ruled out, and open problems. List the relevant files one per line as @relative/path. State anything unverified as unverified. End with the goal as a clear instruction.

Topics and answer ids of this channel mean nothing there, so give the content instead of an id. Do not write an agent's name with an @ before it; that would call the agent.

Reply with the message between <handoff> and </handoff> tags and nothing else.]]

local REVIEW_PROMPT = [[
Give an independent second opinion on another agent's work in this directory. This is a read-only review: do not modify any files and do not write a plan file. Report your findings in the chat.

Check the claims below against the code. If they concern code changes, inspect them yourself with `git status` and `git diff HEAD`, and read untracked files. The working tree may also contain unrelated changes.

List concrete problems first, most severe first, each with file:line and why it is wrong. Then say what you could not verify. If you find no real problems, say so plainly.]]

---@param blocks huddle.Block[]
---@param first integer
---@return string
local function assistant_text(blocks, first)
  local parts = {}
  for i = first, #blocks do
    local blk = blocks[i]
    if blk.kind == "assistant" and not blk.parent_id and vim.trim(blk.text or "") ~= "" then
      parts[#parts + 1] = vim.trim(blk.text)
    end
  end
  return table.concat(parts, "\n\n")
end

---@param text string
---@return string
function M._extract_draft(text)
  return vim.trim(text:match("<handoff>(.*)</handoff>") or text)
end

---Last user request and the answer that followed it.
---@param blocks huddle.Block[]
---@return string? request, string? answer
local function last_exchange(blocks)
  local steers = {}
  for i = #blocks, 1, -1 do
    local blk = blocks[i]
    if blk.kind == "user" and blk.steer then
      if blk.steer == "applied" then
        table.insert(steers, 1, blk.text)
      end
    elseif blk.kind == "user" then
      local answer = assistant_text(blocks, i + 1)
      if answer ~= "" then
        return table.concat(vim.list_extend({ vim.trim(blk.text or "") }, steers), "\n\n"), answer
      end
      steers = {}
    end
  end
  return nil, nil
end

---@param text string
---@return string
local function quote(text)
  return "> " .. text:gsub("\n", "\n> ")
end

---Split "[provider] rest": the first word counts as a provider only if one has that name.
---@param args? string
---@return string? provider, string rest
function M._parse_args(args)
  local trimmed = vim.trim(args or "")
  local first, rest = trimmed:match("^(%S+)%s*(.*)$")
  if first and config.options.providers[first] then
    return first, rest
  end
  return nil, trimmed
end

---@param source huddle.View a chat that is not a channel
---@return string? err why there is nothing to hand off or review now
local function not_ready(source)
  if source.session:is_busy() then
    return "wait for the current turn to finish first"
  elseif not last_exchange(source.session.blocks) then
    return "this chat has no answer to work from yet"
  end
end

---@param source huddle.View
---@param provider string
---@param goal string
local function start_handoff(source, provider, goal)
  local session = source.session
  local first = #session.blocks + 1
  local target
  local ok, err = session:send_prompt(HANDOFF_PROMPT:format(goal), function(turn_err, res)
    local reason = type(res) == "table" and res.stop_reason or nil
    local draft = M._extract_draft(assistant_text(session.blocks, first))
    if turn_err or reason == "cancelled" or reason == "interrupted" or draft == "" then
      util.notify("handoff failed: no draft was written, see the source chat", vim.log.levels.ERROR)
      return
    end
    if not target or target._closed then
      util.notify("handoff chat was closed; the draft is in the source chat", vim.log.levels.WARN)
      return
    end
    target:append_prompt_text(draft)
    if vim.api.nvim_get_current_buf() == target.buf and vim.api.nvim_get_mode().mode == "n" then
      target:focus_prompt(false)
    end
    util.notify("handoff draft ready: edit it, then send", vim.log.levels.INFO)
  end)
  if not ok then
    util.notify(err or "failed to request handoff", vim.log.levels.WARN)
    return
  end
  source:render_now()
  -- Open now, while the user is still here, so that finishing later never takes over a window.
  target = view_mod.open({ provider = provider, cwd = session.cwd })
  if target then
    target.session:add_notice("info", "Handoff draft is being written in " .. vim.api.nvim_buf_get_name(source.buf))
  end
end

---Have an agent of a channel draft the first message of another channel, and open that one.
---A topic that the goal mentions (`@a#01`) writes the draft, or else the one of the log or title the cursor is in, or
---else the one that answered last. The draft adds the providers that it mentions (`@b`), or else the one of the writer.
---@param source huddle.View a channel, or the log of one of its agents
---@param args string "<channel> <goal>"
---@return boolean, string? err
function M.channel_handoff(source, args)
  local home = source._log_of or source
  local group = home.session
  local name, goal = vim.trim(args):match("^(%S+)%s+(.+)$")
  if not name or vim.trim((goal:gsub("@%S+", ""))) == "" then
    return false, "name the new channel and say what to do there: /handoff review check the new parser"
  end
  local channel, name_err = group_mod.channel_name(name)
  if not channel then
    return false, name_err
  elseif channel == group.channel then
    return false, "this is the channel " .. channel .. " already; name another one"
  end

  local writer, readers = nil, {}
  local mentioned, _, _, _, _, broadcast = group_mod.parse_mentions(goal, group:topic_names(), true)
  for _, mention in ipairs(mentioned) do
    if group.topics[mention] then
      writer = writer or mention
    elseif vim.tbl_contains(config.provider_names(), mention) then
      if not broadcast[mention] then
        readers[#readers + 1] = mention
      end
    else
      return false, "there is no topic " .. mention
    end
  end
  if next(broadcast) then
    readers[#readers + 1] = "all"
  end
  writer = writer or source.session.group_name or source:topic_at_cursor()
  if not writer then
    for _, answer in ipairs(group:answers(math.huge)) do
      writer = writer or (group.topics[answer.from] and answer.from)
    end
  end
  if not writer then
    return false, "this channel has no answer to work from yet"
  end
  if not group.topics[writer] then
    return false, writer .. " was removed from this channel. Mention another topic"
  end
  local provider = group.topics[writer].provider
  if not vim.tbl_contains(config.provider_names(), provider) then
    return false, writer .. " cannot write the draft: its provider is not configured. Mention another topic"
  end
  if #readers == 0 then
    readers[1] = provider
  end

  local text = CHANNEL_HANDOFF_PROMPT:format(writer, channel, quote(vim.trim(goal)), group:path())
  local refs = vim.tbl_map(function(id)
    return "#r" .. id
  end, group_mod.parse_refs(goal))
  if #refs > 0 then
    -- References in quoted lines do not count.
    text = text .. "\n\nThe goal refers to " .. table.concat(refs, " ")
  end
  local target
  local task, err = group:ask(text, function(task)
    local draft = M._extract_draft(task.output or "")
    if task.outcome ~= "done" or draft == "" then
      util.notify(string.format("handoff to #%s failed: %s wrote no draft", channel, writer), vim.log.levels.ERROR)
      return
    end
    if not target or target._closed then
      util.notify(string.format("#%s was closed; the draft is in #%s", channel, group.channel), vim.log.levels.WARN)
      return
    end
    target:add_draft("/add " .. table.concat(readers, ",") .. "\n" .. draft)
    if vim.api.nvim_get_current_buf() == target.buf and vim.api.nvim_get_mode().mode == "n" then
      target:focus_prompt(false)
    end
    util.notify(string.format("handoff draft ready in #%s: edit it, then send", channel), vim.log.levels.INFO)
  end)
  if not task then
    return false, err
  end
  -- After submit() is done with the source, but while the user is still here: finishing later must not take over a window.
  vim.schedule(function()
    target = view_mod.open_channel({ cwd = home._cwd, channel = channel })
    if target then
      target.session:add_notice("info", string.format("Handoff draft is being written by %s in #%s", writer, group.channel))
    end
  end)
  return true
end

---@param source huddle.View
local function handoff_from_channel(source)
  vim.ui.input({ prompt = "Hand off to channel: " }, function(name)
    name = vim.trim(name or "")
    if name == "" or source._closed then
      return
    elseif name:find("%s") then
      util.notify("a channel name has no spaces in it", vim.log.levels.WARN)
      return
    end
    vim.ui.input({ prompt = "Goal (#" .. name:gsub("^#", "") .. "): " }, function(goal)
      if vim.trim(goal or "") == "" or source._closed then
        return
      end
      local ok, err = M.channel_handoff(source, name .. " " .. goal)
      if not ok then
        util.notify(err or "failed to request handoff", vim.log.levels.WARN)
      end
    end)
  end)
end

---Have the agent of a chat draft the first prompt of a new chat, and open that one.
---@param source huddle.View a chat that is not a channel
---@param args string "[provider] [goal]"; asks for the goal if there is none
---@return boolean, string? err
function M.chat_handoff(source, args)
  local err = not_ready(source)
  if err then
    return false, err
  end
  local provider, goal = M._parse_args(args)
  provider = provider or source.session.provider_name
  local resolved, resolve_err = providers.resolve(provider, config.options.providers[provider])
  if not resolved then
    return false, resolve_err or ("cannot start provider: " .. provider)
  end
  -- After submit() is done with the source.
  vim.schedule(function()
    if source._closed then
      return
    elseif goal ~= "" then
      start_handoff(source, provider, goal)
      return
    end
    vim.ui.input({ prompt = "Handoff goal (" .. provider .. "): " }, function(input)
      input = vim.trim(input or "")
      if input ~= "" and not source._closed then
        start_handoff(source, provider, input)
      end
    end)
  end)
  return true
end

---Hand off from the current chat or channel, and ask for the goal.
function M.handoff()
  local source = view_mod.get(vim.api.nvim_get_current_buf())
  if not source then
    return
  elseif source._group or source._log_of then
    handoff_from_channel(source)
    return
  end
  local ok, err = M.chat_handoff(source, "")
  if not ok then
    util.notify(err or "failed to request handoff", vim.log.levels.WARN)
  end
end

---@param source huddle.View
---@param provider string
local function start_review(source, provider)
  local request, answer = last_exchange(source.session.blocks)
  if not request or not answer then
    return
  end
  local parts = { REVIEW_PROMPT }
  parts[#parts + 1] = "The user's request was:\n\n" .. quote(request)
  parts[#parts + 1] = "The other agent answered:\n\n" .. quote(answer)
  local cfg = config.options.providers[provider]
  view_mod.open({
    provider = provider,
    cwd = source.session.cwd,
    overrides = REVIEW_OVERRIDES[cfg.adapter or provider],
    initial_prompt = table.concat(parts, "\n\n"),
  })
end

---Have another provider review the last answer of the current chat.
function M.review()
  local source = view_mod.get(vim.api.nvim_get_current_buf())
  if not source or source._group or source._log_of then
    return
  end
  local err = not_ready(source)
  if err then
    util.notify(err, vim.log.levels.WARN)
    return
  end
  local provider = config.options.review_provider
  if provider then
    if not config.options.providers[provider] then
      util.notify("unknown provider: " .. tostring(provider), vim.log.levels.ERROR)
      return
    end
    start_review(source, provider)
    return
  end
  local names = vim.tbl_filter(function(name)
    return name ~= source.session.provider_name
      and providers.resolve(name, config.options.providers[name]) ~= nil
  end, config.provider_names())
  if #names == 0 then
    util.notify("no other provider is available; set review_provider in setup()", vim.log.levels.WARN)
    return
  end
  if #names == 1 then
    start_review(source, names[1])
    return
  end
  vim.ui.select(names, { prompt = "Review with" }, function(choice)
    if choice and not source._closed then
      start_review(source, choice)
    end
  end)
end

return M
