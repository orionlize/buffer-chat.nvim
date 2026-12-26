local commands = require("buffer-chat.commands")
local completion_blink = require("buffer-chat.completion.blink")
local config = require("buffer-chat.config")
local permission = require("buffer-chat.permission")
local view = require("buffer-chat.view")

local M = {}

---@param opts? table
---@return buffer_chat.Config
function M.setup(opts)
  local cfg = config.setup(opts)
  commands.register()
  completion_blink.register()
  local group = vim.api.nvim_create_augroup("BufferChatCompletion", { clear = true })
  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = "LazyLoad",
    callback = function(ev)
      if ev.data == "blink.cmp" then
        completion_blink.register()
      end
    end,
  })
  return cfg
end

---@param opts? { provider?: string, cwd?: string, load_session_id?: string, buf?: integer }
---@return buffer_chat.View?
function M.open(opts)
  return view.open(opts)
end

---@param opts? { cwd?: string, channel?: string }
---@return buffer_chat.View?
function M.open_channel(opts)
  return view.open_channel(opts)
end

---@param provider_name? string
---@param session_id? string
function M.resume(provider_name, session_id)
  commands.resume(provider_name, session_id)
end

function M.cancel()
  local v = view.current_or_last()
  if v then
    v.session:cancel()
  end
end

function M.stop()
  local v = view.current_or_last()
  if v then
    v.session:stop()
  end
end

---@param action "allow_once"|"allow_always"|"reject"|"reject_reason"|"select"
function M.approve(action)
  local v = view.current_or_last()
  if v then
    permission.respond(v.session, action or "select")
  end
end

return M
