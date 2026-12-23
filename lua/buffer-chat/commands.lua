local config = require("buffer-chat.config")
local drivers = require("buffer-chat.drivers")
local permission = require("buffer-chat.permission")
local providers = require("buffer-chat.providers")
local util = require("buffer-chat.util")
local view_mod = require("buffer-chat.view")

local M = {}

local function complete_providers(lead)
  local matches = {}
  for _, name in ipairs(config.provider_names()) do
    if name:sub(1, #lead) == lead then
      matches[#matches + 1] = name
    end
  end
  return matches
end

---@param provider_name string
---@param cwd string
---@param session_id string
---@param target_buf? integer
local function open_resumed(provider_name, cwd, session_id, target_buf)
  local opts = {
    provider = provider_name,
    cwd = cwd,
    load_session_id = session_id,
  }
  if target_buf and vim.api.nvim_buf_is_valid(target_buf) then
    opts.buf = target_buf
  end
  view_mod.open(opts)
end

---@param provider_name? string
---@param session_id? string
---@param target_buf? integer
local function resume_with_provider(provider_name, session_id, target_buf)
  local name, provider_cfg = config.get_provider(provider_name)
  if not provider_cfg then
    util.notify("unknown provider: " .. tostring(name), vim.log.levels.ERROR)
    return
  end

  local resolved, resolve_err = providers.resolve(name, provider_cfg)
  if not resolved then
    util.notify(resolve_err or ("failed to resolve provider: " .. tostring(name)), vim.log.levels.ERROR)
    return
  end

  local cwd = resolved.cwd or vim.fn.getcwd()
  if session_id and session_id ~= "" then
    open_resumed(name, cwd, session_id, target_buf)
    return
  end

  local driver_mod = drivers.get(resolved.adapter)
  if not driver_mod or type(driver_mod.list_sessions) ~= "function" then
    util.notify("provider '" .. name .. "' does not support session listing", vim.log.levels.WARN)
    return
  end

  util.notify("loading sessions from " .. name .. "...", vim.log.levels.INFO)
  driver_mod.list_sessions(resolved, cwd, function(list_err, sessions)
    if list_err then
      util.notify(tostring(list_err.message or list_err), vim.log.levels.WARN)
      return
    end
    if type(sessions) ~= "table" or #sessions == 0 then
      util.notify("no saved sessions found for " .. cwd, vim.log.levels.INFO)
      return
    end
    vim.ui.select(sessions, {
      prompt = "Resume " .. name .. " session",
      format_item = function(item)
        local title = item.title or item.session_id or "session"
        local updated = item.updated_at and (" (" .. tostring(item.updated_at) .. ")") or ""
        return tostring(title) .. updated
      end,
    }, function(choice)
      if choice and choice.session_id then
        open_resumed(name, choice.cwd or cwd, choice.session_id, target_buf)
      end
    end)
  end)
end

---@param provider_name? string
---@param session_id? string
local function resume_session(provider_name, session_id)
  local target_buf = vim.api.nvim_get_current_buf()
  local cur_view = view_mod.get(target_buf)

  if provider_name and provider_name ~= "" then
    resume_with_provider(provider_name, session_id, target_buf)
    return
  end

  if cur_view then
    resume_with_provider(cur_view.session.provider_name, session_id, target_buf)
    return
  end

  local names = config.provider_names()
  if #names == 0 then
    util.notify("no providers configured", vim.log.levels.ERROR)
    return
  end

  vim.ui.select(names, {
    prompt = "Select provider to resume",
  }, function(choice)
    if choice and choice ~= "" then
      resume_with_provider(choice, session_id, target_buf)
    end
  end)
end

---@param opts table
local function insert_ref(opts)
  local view = view_mod.current_or_last()
  if not view then
    util.notify("no active buffer-chat buffer", vim.log.levels.WARN)
    return
  end
  local path = vim.api.nvim_buf_get_name(0)
  if path == "" then
    util.notify("current buffer has no file path", vim.log.levels.WARN)
    return
  end
  local rel = vim.fn.fnamemodify(path, ":.")
  local ref = "@" .. rel
  if opts.range and opts.range > 0 then
    ref = string.format("@%s:L%d-L%d", rel, opts.line1, opts.line2)
  end
  view:append_prompt_text(ref)
  util.notify("inserted reference " .. ref, vim.log.levels.INFO)
end

---@param buf integer
function M.register_buffer(buf)
  vim.api.nvim_buf_create_user_command(buf, "BufferChatSend", function()
    local view = view_mod.get(vim.api.nvim_get_current_buf())
    if not view then
      util.notify("not in a buffer-chat buffer", vim.log.levels.WARN)
      return
    end
    view:submit()
  end, { desc = "Send prompt in current buffer-chat buffer" })

  vim.api.nvim_buf_create_user_command(buf, "BufferChatCancel", function()
    local view = view_mod.current_or_last()
    if view then
      view.session:cancel()
    end
  end, { desc = "Cancel the active CLI turn" })

  vim.api.nvim_buf_create_user_command(buf, "BufferChatStop", function()
    local view = view_mod.current_or_last()
    if view then
      view.session:stop()
    end
  end, { desc = "Stop the CLI subprocess for the current/last chat buffer" })

  vim.api.nvim_buf_create_user_command(buf, "BufferChatConfig", function(opts)
    local view = view_mod.current_or_last()
    if view then
      local target = opts.args ~= "" and opts.args or nil
      view:select_config(target)
    end
  end, {
    nargs = "?",
    complete = function(lead)
      local choices = { "mode", "model", "effort" }
      local matches = {}
      for _, c in ipairs(choices) do
        if c:sub(1, #lead) == lead then
          matches[#matches + 1] = c
        end
      end
      return matches
    end,
    desc = "Switch CLI config options (mode, model, effort, etc.) for the current/last chat buffer",
  })

  vim.api.nvim_buf_create_user_command(buf, "BufferChatApprove", function()
    local view = view_mod.current_or_last()
    if view then
      permission.respond(view.session, "select")
    end
  end, { desc = "Respond to a pending permission request" })

  vim.api.nvim_buf_create_user_command(buf, "BufferChatRef", insert_ref, {
    range = true,
    desc = "Insert @path or @path:L1-L2 reference into the active buffer-chat prompt",
  })
end

function M.register()
  vim.api.nvim_create_user_command("BufferChat", function(opts)
    local provider = opts.args ~= "" and opts.args or nil
    view_mod.open({ provider = provider })
  end, {
    nargs = "?",
    complete = complete_providers,
    desc = "Open a new buffer-chat CLI session in the current window",
  })

  vim.api.nvim_create_user_command("BufferChatResume", function(opts)
    local parts = opts.fargs or {}
    local provider = parts[1] ~= "" and parts[1] or nil
    local session_id = parts[2] ~= "" and parts[2] or nil
    resume_session(provider, session_id)
  end, {
    nargs = "*",
    complete = function(lead, cmdline)
      local args = vim.split(cmdline, "%s+", { trimempty = true })
      if #args <= 1 or (#args == 2 and cmdline:sub(-1) ~= " ") then
        return complete_providers(lead)
      end
      return {}
    end,
    desc = "Resume a saved CLI session (:BufferChatResume [provider] [session_id])",
  })

  vim.api.nvim_create_user_command("BufferChatLog", function()
    local path = config.options.log_file
    if not path or path == "" then
      util.notify("debug logging is disabled (set config.log_file in setup())", vim.log.levels.INFO)
      return
    end
    vim.cmd.edit(vim.fn.fnameescape(path))
  end, { desc = "Open buffer-chat CLI debug log" })
end

M.resume = resume_session

return M
