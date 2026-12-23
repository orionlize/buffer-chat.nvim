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
---@param action "allow_once"|"allow_always"|"reject"|"select"
function M.respond(session, action)
  local blk = session.pending_permissions[1]
  if not blk then
    util.notify("no pending permission request", vim.log.levels.INFO)
    return
  end

  local opts = blk.options or {}
  if action == "allow_once" then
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
  local tc = blk.tool_call or {}
  local prompt = "Permission: " .. tostring(tc.title or tc.name or "Tool action")
  vim.ui.select(opts, {
    prompt = prompt,
    format_item = function(item)
      local kind = item.kind and (" (" .. item.kind .. ")") or ""
      return tostring(item.name or item.optionId) .. kind
    end,
  }, function(choice)
    if choice then
      session:resolve_permission(blk, choice)
    end
  end)
end

return M
