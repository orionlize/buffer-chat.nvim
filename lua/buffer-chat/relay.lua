local config = require("buffer-chat.config")
local providers = require("buffer-chat.providers")
local util = require("buffer-chat.util")
local view_mod = require("buffer-chat.view")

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

local REVIEW_PROMPT = [[
Give an independent second opinion on another agent's work in this directory. This is a read-only review: do not modify any files and do not write a plan file. Report your findings in the chat.

Check the claims below against the code. If they concern code changes, inspect them yourself with `git status` and `git diff HEAD`, and read untracked files. The working tree may also contain unrelated changes.

List concrete problems first, most severe first, each with file:line and why it is wrong. Then say what you could not verify. If you find no real problems, say so plainly.]]

---@param blocks buffer_chat.Block[]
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
---@param blocks buffer_chat.Block[]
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

---@return buffer_chat.View?
local function idle_source()
  local source = view_mod.get(vim.api.nvim_get_current_buf())
  if not source then
    util.notify("not in a buffer-chat buffer", vim.log.levels.WARN)
    return nil
  end
  if source.session.is_group or source.session.group then
    util.notify("not available in a group chat; mention a provider with @ instead", vim.log.levels.WARN)
    return nil
  end
  if source.session:is_busy() then
    util.notify("wait for the current turn to finish first", vim.log.levels.WARN)
    return nil
  end
  if not last_exchange(source.session.blocks) then
    util.notify("this chat has no answer to work from yet", vim.log.levels.WARN)
    return nil
  end
  return source
end

---@param source buffer_chat.View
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

---@param args? string "[provider] <goal>"
function M.handoff(args)
  local source = idle_source()
  if not source then
    return
  end
  local provider, goal = M._parse_args(args)
  provider = provider or source.session.provider_name
  local resolved, err = providers.resolve(provider, config.options.providers[provider])
  if not resolved then
    util.notify(err or ("cannot start provider: " .. provider), vim.log.levels.ERROR)
    return
  end
  if goal ~= "" then
    start_handoff(source, provider, goal)
    return
  end
  vim.ui.input({ prompt = "Handoff goal (" .. provider .. "): " }, function(input)
    input = vim.trim(input or "")
    if input ~= "" and not source._closed then
      start_handoff(source, provider, input)
    end
  end)
end

---@param source buffer_chat.View
---@param provider string
---@param focus string
local function start_review(source, provider, focus)
  local request, answer = last_exchange(source.session.blocks)
  if not request or not answer then
    return
  end
  local parts = { REVIEW_PROMPT }
  if focus ~= "" then
    parts[#parts + 1] = "Focus on: " .. focus
  end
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

---@param args? string "[provider] [focus]"
function M.review(args)
  local source = idle_source()
  if not source then
    return
  end
  local provider, focus = M._parse_args(args)
  provider = provider or config.options.review_provider
  if provider then
    if not config.options.providers[provider] then
      util.notify("unknown provider: " .. tostring(provider), vim.log.levels.ERROR)
      return
    end
    start_review(source, provider, focus)
    return
  end
  local names = vim.tbl_filter(function(name)
    return name ~= source.session.provider_name
      and providers.resolve(name, config.options.providers[name]) ~= nil
  end, config.provider_names())
  if #names == 0 then
    util.notify("no other provider is available; name one with :BufferChatReview <provider>", vim.log.levels.WARN)
    return
  end
  if #names == 1 then
    start_review(source, names[1], focus)
    return
  end
  vim.ui.select(names, { prompt = "Review with" }, function(choice)
    if choice and not source._closed then
      start_review(source, choice, focus)
    end
  end)
end

return M
