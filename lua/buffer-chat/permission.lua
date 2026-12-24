local util = require("buffer-chat.util")

local M = {}

---@param options table[]
---@param target_kind string
---@return table?
local function find_option_by_kind(options, target_kind)
  for _, opt in ipairs(options or {}) do
    if opt.kind == target_kind then
      return opt
    end
  end
  return nil
end

---@param session buffer_chat.Session
---@param blk buffer_chat.Block
local function prompt_questions(session, blk)
  if blk._prompting then
    return
  end
  blk._prompting = true

  local function finish(option)
    blk._prompting = false
    session:resolve_permission(blk, option)
  end

  local questions = blk.questions or {}
  if #questions == 0 then
    if blk.is_elicitation then
      local tc = blk.tool_call or {}
      local prompt = tostring(tc.title or "Confirm request?")
      vim.ui.select({
        { label = "Accept", action = "accept" },
        { label = "Decline", action = "decline" },
      }, {
        prompt = prompt,
        format_item = function(item)
          return item.label
        end,
      }, function(choice)
        if not choice then
          finish(nil)
          return
        end
        if choice.action == "decline" then
          finish({
            optionId = "decline",
            action = "decline",
            name = "Declined",
          })
          return
        end
        finish({
          optionId = "answer",
          action = "accept",
          name = "Accepted",
          answers = vim.empty_dict(),
        })
      end)
      return
    end
    finish(nil)
    return
  end

  local answers = {}
  local labels = {}

  local function format_option_label(item)
    local lbl = tostring(item.label or item.name or (item.value ~= nil and item.value or ""))
    if type(item.description) == "string" and item.description ~= "" then
      lbl = lbl .. " — " .. item.description
    end
    return lbl
  end

  local function ask(idx)
    if idx > #questions then
      finish({
        optionId = "answer",
        name = #labels > 0 and table.concat(labels, "; ") or "Answered",
        answers = answers,
      })
      return
    end

    local q = questions[idx]
    local qid = tostring(q.id or q.question or ("q" .. tostring(idx)))
    local prefix = #questions > 1 and string.format("[%d/%d] ", idx, #questions) or ""
    local prompt = prefix .. tostring(q.question or q.header or ("Question " .. tostring(idx)))
    local opts = type(q.options) == "table" and q.options or {}

    if q.is_multi_select and #opts > 0 then
      local selected_idx = {}
      local custom_vals = {}

      local function selected_count()
        local n = #custom_vals
        for _, v in pairs(selected_idx) do
          if v then
            n = n + 1
          end
        end
        return n
      end

      local function pick_multi()
        local count = selected_count()
        local items = {}
        for oi, o in ipairs(opts) do
          items[#items + 1] = { _kind = "opt", _idx = oi, opt = o }
        end
        if q.is_other then
          items[#items + 1] = { _kind = "other", label = "Other (custom input)" }
        end
        items[#items + 1] = { _kind = "done", _count = count }

        vim.ui.select(items, {
          prompt = string.format("%s (selected: %d)", prompt, count),
          format_item = function(item)
            if item._kind == "opt" then
              local mark = selected_idx[item._idx] and "[x] " or "[ ] "
              return mark .. format_option_label(item.opt)
            elseif item._kind == "other" then
              return "+ " .. item.label
            else
              return string.format("✓ Done (%d selected)", item._count or 0)
            end
          end,
        }, function(choice)
          if not choice then
            finish(nil)
            return
          end
          if choice._kind == "opt" then
            selected_idx[choice._idx] = not selected_idx[choice._idx]
            pick_multi()
            return
          end
          if choice._kind == "other" then
            vim.ui.input({ prompt = prompt .. " (other): " }, function(text)
              if text ~= nil and vim.trim(text) ~= "" then
                custom_vals[#custom_vals + 1] = text
              end
              pick_multi()
            end)
            return
          end
          -- Done
          local vals = {}
          local disp = {}
          for oi, o in ipairs(opts) do
            if selected_idx[oi] then
              local v = o.value
              if v == nil then
                v = o.label or o.name or ""
              end
              vals[#vals + 1] = v
              disp[#disp + 1] = tostring(o.label or o.name or v)
            end
          end
          for _, cv in ipairs(custom_vals) do
            vals[#vals + 1] = cv
            disp[#disp + 1] = cv
          end

          local min_req = q.min_items or (q.required and 1 or 0)
          if #vals < min_req then
            util.notify(string.format("please select at least %d option(s)", min_req), vim.log.levels.WARN)
            pick_multi()
            return
          end
          if q.max_items and #vals > q.max_items then
            util.notify(string.format("please select at most %d option(s)", q.max_items), vim.log.levels.WARN)
            pick_multi()
            return
          end

          answers[qid] = vals
          labels[#labels + 1] = #disp > 0 and table.concat(disp, ", ") or "(none)"
          ask(idx + 1)
        end)
      end

      pick_multi()
      return
    end

    if #opts > 0 then
      local items = {}
      for _, o in ipairs(opts) do
        items[#items + 1] = o
      end
      if q.is_other then
        items[#items + 1] = { label = "Other (custom input)", _other = true }
      end
      vim.ui.select(items, {
        prompt = prompt,
        format_item = format_option_label,
      }, function(choice)
        if not choice then
          finish(nil)
          return
        end
        if choice._other then
          vim.ui.input({ prompt = prompt .. ": " }, function(text)
            if text == nil then
              finish(nil)
              return
            end
            answers[qid] = text
            labels[#labels + 1] = text
            ask(idx + 1)
          end)
          return
        end
        local val = choice.value
        if val == nil then
          val = choice.label or choice.name or ""
        end
        answers[qid] = val
        labels[#labels + 1] = tostring(choice.label or choice.name or val)
        ask(idx + 1)
      end)
      return
    end

    local default_str = q.default ~= nil and tostring(q.default) or nil
    local function ask_input()
      vim.ui.input({ prompt = prompt .. ": ", default = default_str }, function(text)
        if text == nil then
          finish(nil)
          return
        end
        if q.value_type == "integer" or q.value_type == "number" then
          local trimmed = vim.trim(text)
          if trimmed == "" and q.required == false then
            ask(idx + 1)
            return
          end
          local n = tonumber(trimmed)
          local bad = (n == nil)
            or (q.value_type == "integer" and math.floor(n) ~= n)
            or (q.minimum ~= nil and n < q.minimum)
            or (q.maximum ~= nil and n > q.maximum)
          if bad then
            util.notify("invalid " .. q.value_type .. " value: " .. text, vim.log.levels.WARN)
            ask_input()
            return
          end
          answers[qid] = n
          labels[#labels + 1] = tostring(n)
          ask(idx + 1)
          return
        end
        if q.value_type == "array" then
          local vals = {}
          for part in text:gmatch("[^,]+") do
            local trimmed = vim.trim(part)
            if trimmed ~= "" then
              vals[#vals + 1] = trimmed
            end
          end
          if #vals > 0 or q.required ~= false then
            answers[qid] = vals
            labels[#labels + 1] = table.concat(vals, ", ")
          end
          ask(idx + 1)
          return
        end
        if text == "" and q.required == false then
          ask(idx + 1)
          return
        end
        answers[qid] = text
        labels[#labels + 1] = text
        ask(idx + 1)
      end)
    end

    ask_input()
  end

  ask(1)
end

---@param blk buffer_chat.Block
---@return string
local function format_permission_prompt(blk)
  local tc = blk.tool_call or {}
  local title = tostring(tc.title or tc.name or "Tool action")
  local raw = tc.rawInput
  if type(raw) == "table" then
    local detail = raw.CommandLine or raw.command or raw.Path or raw.path or raw.file_path or raw.TargetFile or raw.Url or raw.url
    if type(detail) == "string" and detail ~= "" then
      local one_line_detail = vim.trim(detail:gsub("[\r\n]+", " "))
      if one_line_detail ~= "" and not title:find(one_line_detail, 1, true) then
        local trimmed_title = vim.trim(title)
        if not trimmed_title:find(":", 1, true) and not trimmed_title:find(" ", 1, true) then
          title = trimmed_title .. ": " .. one_line_detail
        end
      end
    end
  end
  title = vim.trim(title:gsub("[\r\n]+", " "):gsub("%s+", " "))
  local cut, was_cut = util.truncate_chars(title, 120)
  if was_cut then
    title = cut .. "..."
  end
  return "Permission: " .. title
end

---@param session buffer_chat.Session
---@param blk buffer_chat.Block
local function reject_with_reason(session, blk)
  if blk._prompting then
    return
  end
  blk._prompting = true
  local ok, err = pcall(vim.ui.input, { prompt = "Reject because (empty: no reason): " }, function(text)
    blk._prompting = false
    if text == nil then
      return
    end
    if blk.perm_state ~= "pending" then
      util.notify("the request already ended; your reason was not sent", vim.log.levels.WARN)
      return
    end
    local reason = vim.trim(text)
    if reason == "" then
      local opts = blk.options or {}
      session:resolve_permission(blk, find_option_by_kind(opts, "reject_once") or find_option_by_kind(opts, "reject_always"))
    else
      session:reject_permission(blk, reason)
    end
  end)
  if not ok then
    blk._prompting = false
    util.notify("failed to open input: " .. tostring(err), vim.log.levels.ERROR)
  end
end

---@param session buffer_chat.Session
---@param action "allow_once"|"allow_always"|"reject"|"reject_reason"|"select"
function M.respond(session, action)
  local blk = session.pending_permissions[1]
  if not blk then
    util.notify("no pending permission request", vim.log.levels.INFO)
    return
  end

  if blk.is_question then
    if action == "reject_reason" then
      util.notify("the agent is asking a question; answer or cancel it", vim.log.levels.INFO)
    elseif action == "reject" then
      session:resolve_permission(blk, nil)
    else
      prompt_questions(session, blk)
    end
    return
  end

  local opts = blk.options or {}
  if action == "reject_reason" then
    reject_with_reason(session, blk)
    return
  elseif action == "allow_once" then
    local opt = find_option_by_kind(opts, "allow_once")
    if opt then
      session:resolve_permission(blk, opt)
      return
    end
  elseif action == "allow_always" then
    local opt = find_option_by_kind(opts, "allow_always")
    if opt then
      session:resolve_permission(blk, opt)
      return
    end
  elseif action == "reject" then
    local opt = find_option_by_kind(opts, "reject_once") or find_option_by_kind(opts, "reject_always")
    session:resolve_permission(blk, opt)
    return
  end

  -- Fallback / explicit picker using native vim.ui.select
  if #opts == 0 then
    session:resolve_permission(blk, nil)
    return
  end
  if blk._prompting then
    return
  end
  blk._prompting = true
  local prompt = format_permission_prompt(blk)
  local choices = vim.list_extend({}, opts)
  choices[#choices + 1] = { name = "Reject with reason...", _action = "reject_reason" }
  local ok_sel, sel_err = pcall(vim.ui.select, choices, {
    prompt = prompt,
    kind = "buffer_chat_permission",
    format_item = function(item)
      local kind = item.kind and (" (" .. item.kind .. ")") or ""
      return tostring(item.name or item.optionId) .. kind
    end,
  }, function(choice)
    blk._prompting = false
    if choice and choice._action == "reject_reason" then
      reject_with_reason(session, blk)
    elseif choice then
      session:resolve_permission(blk, choice)
    end
  end)
  if not ok_sel then
    blk._prompting = false
    util.notify("failed to open permission picker: " .. tostring(sel_err), vim.log.levels.ERROR)
  end
end

return M
