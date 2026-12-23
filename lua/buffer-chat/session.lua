local config = require("buffer-chat.config")
local drivers = require("buffer-chat.drivers")
local state = require("buffer-chat.state")
local util = require("buffer-chat.util")

local M = {}

---@class buffer_chat.Block
---@field id string
---@field kind "user"|"assistant"|"thought"|"tool_call"|"plan"|"permission"|"notice"
---@field text? string
---@field replayed? boolean
---@field expanded? boolean
---@field tool_call_id? string
---@field title? string
---@field tool_kind? string
---@field status? string
---@field raw_input? any
---@field raw_output? any
---@field content? table[]
---@field locations? table[]
---@field entries? table[]
---@field tool_call? table
---@field options? table[]
---@field perm_state? "pending"|"resolved"|"cancelled"
---@field chosen_label? string
---@field respond? fun(option?: table)
---@field level? "info"|"warn"|"error"

---@class buffer_chat.Session
---@field provider_name string
---@field adapter string
---@field cwd string
---@field driver? table
---@field session_id? string
---@field title? string
---@field state "starting"|"idle"|"thinking"|"streaming"|"permission"|"cancelling"|"stopped"|"error"
---@field blocks buffer_chat.Block[]
---@field modes? table
---@field models? table
---@field config_options table[]
---@field commands table[]
---@field skills table[]
---@field skills_loaded boolean
---@field usage? table
---@field pending_permissions buffer_chat.Block[]
---@field stderr_tail string[]
---@field input_history string[]
---@field private _block_seq integer
---@field private _tool_blocks table<string, buffer_chat.Block>
---@field private _turn_plan_block? buffer_chat.Block
---@field private _turn_active boolean
---@field private _started boolean
---@field private _pre_perm_state? string
---@field private _on_change? fun(reason: string)
---@field private _on_permission? fun(block: buffer_chat.Block)
---@field private _auth_hint? string
---@field private _closing_on_error boolean
local Session = {}
Session.__index = Session

---@param err any
---@return string
local function format_error(err)
  if type(err) ~= "table" then
    return tostring(err)
  end
  local msg = tostring(err.message or err)
  if err.code ~= nil and not msg:find(tostring(err.code), 1, true) then
    msg = string.format("%s (code=%s)", msg, tostring(err.code))
  end
  return msg
end

---@param provider_name string
---@param provider_cfg buffer_chat.ResolvedProvider|table
---@param opts? { cwd?: string, auth_hint?: string, on_change?: fun(reason: string), on_permission?: fun(block: buffer_chat.Block) }
---@return buffer_chat.Session
function M.new(provider_name, provider_cfg, opts)
  opts = opts or {}
  local cwd = opts.cwd or provider_cfg.cwd or vim.fn.getcwd()
  local adapter_name = provider_cfg.adapter or provider_name
  local self = setmetatable({
    provider_name = provider_name,
    adapter = adapter_name,
    cwd = cwd,
    driver = nil,
    session_id = nil,
    title = nil,
    state = "starting",
    blocks = {},
    modes = nil,
    models = nil,
    config_options = {},
    commands = {},
    skills = {},
    skills_loaded = false,
    usage = nil,
    pending_permissions = {},
    stderr_tail = {},
    input_history = {},
    _block_seq = 0,
    _tool_blocks = {},
    _turn_plan_block = nil,
    _turn_active = false,
    _started = false,
    _pre_perm_state = nil,
    _on_change = opts.on_change,
    _on_permission = opts.on_permission,
    _auth_hint = opts.auth_hint or provider_cfg.auth_hint,
    _closing_on_error = false,
  }, Session)

  local driver_mod = drivers.get(adapter_name)
  if not driver_mod then
    self.state = "error"
    self:add_notice("error", "Unknown CLI driver adapter: " .. tostring(adapter_name))
    return self
  end

  local raw_cfg = provider_cfg.provider_cfg or provider_cfg
  if type(raw_cfg) == "table" and (type(raw_cfg.model) ~= "string" or raw_cfg.model == "") then
    local last_model = state.get_last_model(provider_name)
    if last_model then
      raw_cfg = vim.tbl_extend("force", {}, raw_cfg, { model = last_model })
    end
  end
  self.driver = driver_mod.new({
    cmd = provider_cfg.cmd,
    cwd = cwd,
    env = provider_cfg.env,
    provider_cfg = raw_cfg,
    request_timeout_ms = config.options.request_timeout_ms,
    on_event = function(event)
      self:_on_event(event)
    end,
    on_stderr = function(line)
      self:_push_stderr(line)
    end,
    on_exit = function(code, signal, expected_cancel)
      if self.state ~= "stopped" then
        self:_resolve_all_permissions_cancelled()
        self._turn_active = false
        self._started = false
        if self._closing_on_error then
          self._closing_on_error = false
          return
        end
        self.state = "stopped"
        if expected_cancel then
          self:add_notice("info", "CLI process stopped after cancel")
        elseif code ~= 0 or signal ~= 0 then
          local detail = string.format("CLI process exited (code=%d, signal=%d)", code, signal)
          if #self.stderr_tail > 0 then
            detail = detail .. "\n" .. table.concat(self.stderr_tail, "\n")
          end
          self:add_notice("error", detail)
        end
        self:_emit("exit")
      end
    end,
  })

  return self
end

---@param reason string
function Session:_emit(reason)
  if self._on_change then
    self._on_change(reason)
  end
end

---@param line string
function Session:_push_stderr(line)
  self.stderr_tail[#self.stderr_tail + 1] = line
  if #self.stderr_tail > 10 then
    table.remove(self.stderr_tail, 1)
  end
end

---@return string
function Session:_next_block_id()
  self._block_seq = self._block_seq + 1
  return "blk_" .. tostring(self._block_seq)
end

---@param level "info"|"warn"|"error"
---@param text string
function Session:add_notice(level, text)
  self.blocks[#self.blocks + 1] = {
    id = self:_next_block_id(),
    kind = "notice",
    level = level,
    text = text,
  }
  self:_emit("notice")
end

---@param block_id string
---@return boolean
function Session:toggle_block(block_id)
  for _, blk in ipairs(self.blocks) do
    if blk.id == block_id and (blk.kind == "thought" or blk.kind == "tool_call") then
      blk.expanded = not blk.expanded
      self:_emit("toggle")
      return true
    end
  end
  return false
end

---@param msg string
function Session:_fail_start(msg)
  if self.driver and not self.driver:is_running() and #self.stderr_tail > 0 then
    msg = msg .. "\n" .. table.concat(self.stderr_tail, "\n")
  end
  self.state = "error"
  self._turn_active = false
  self._started = false
  self._closing_on_error = true
  self:add_notice("error", msg)
  if self.driver then
    self.driver:stop()
  end
end

---@param load_session_id? string
function Session:start(load_session_id)
  if not self.driver then
    return
  end
  self.state = "starting"
  self._closing_on_error = false
  self._started = false
  self:_emit("state")

  self.driver:start(load_session_id, function(err, info)
    if err then
      local msg = format_error(err)
      if msg:lower():find("auth", 1, true) or msg:lower():find("login", 1, true) then
        local hint = self._auth_hint or "sign in to this provider first."
        msg = msg .. "\nHint: " .. hint
      end
      self:_fail_start("Failed to start session: " .. msg)
      return
    end
    if type(info) == "table" then
      if info.session_id then
        self.session_id = info.session_id
      end
      if info.title then
        self.title = info.title
      end
      if info.modes then
        self.modes = info.modes
      end
      if info.models then
        self.models = info.models
      end
      if type(info.config_options) == "table" then
        self.config_options = info.config_options
        self:_sync_modes_from_config()
      end
      if type(info.commands) == "table" then
        self.commands = info.commands
      end
      if type(info.skills) == "table" then
        self.skills = info.skills
        if info.skills_loaded == true then
          self.skills_loaded = true
        end
      end
    end
    self._started = true
    self.state = "idle"
    self:_emit("ready")
  end)
end

---@param text string
---@return boolean, string?
function Session:send_prompt(text)
  local trimmed = vim.trim(text or "")
  if trimmed == "" then
    return false, "prompt is empty"
  end
  if not self._started or not self.driver then
    return false, "session is not ready"
  end
  if self._turn_active then
    return false, "turn already in progress (press cancel first)"
  end
  if not self.driver:is_running() then
    return false, "CLI process is not running"
  end

  self.input_history[#self.input_history + 1] = trimmed
  self.blocks[#self.blocks + 1] = {
    id = self:_next_block_id(),
    kind = "user",
    text = trimmed,
    replayed = false,
  }
  self._turn_active = true
  self._turn_plan_block = nil
  self.state = "thinking"
  self:_emit("prompt")

  local turn_start_idx = #self.blocks
  self.driver:send_prompt(trimmed, function(err, res)
    self._turn_active = false
    self._turn_plan_block = nil
    self:_resolve_all_permissions_cancelled()
    if self.state ~= "stopped" and self.state ~= "error" then
      self.state = "idle"
    end
    if err then
      local err_msg = type(err) == "table" and tostring(err.message or err) or tostring(err)
      local last = self.blocks[#self.blocks]
      local dup_streamed = #self.blocks > turn_start_idx
        and last
        and last.kind == "assistant"
        and vim.trim(last.text or "") == vim.trim(err_msg)
      if dup_streamed then
        if type(err) == "table" and err.code ~= nil then
          self:add_notice("error", string.format("Prompt failed (code=%s)", tostring(err.code)))
        else
          self:add_notice("error", "Prompt failed")
        end
      else
        self:add_notice("error", "Prompt failed: " .. format_error(err))
      end
    elseif type(res) == "table" and res.stop_reason and res.stop_reason ~= "end_turn" then
      self:add_notice("info", "Turn stopped: " .. tostring(res.stop_reason))
    end
    self:_emit("turn_end")
  end)

  return true
end

function Session:cancel()
  if not self.driver or not self._turn_active then
    return
  end
  self.state = "cancelling"
  self.driver:cancel()
  self:_emit("state")
end

function Session:stop()
  if self.state == "stopped" then
    return
  end
  self:_resolve_all_permissions_cancelled()
  self._turn_active = false
  self._started = false
  self.state = "stopped"
  if self.driver then
    self.driver:stop()
  end
  self:_emit("stop")
end

---@param event table
function Session:_on_event(event)
  if type(event) ~= "table" then
    return
  end
  local etype = event.type

  if etype == "session" then
    local changed = false
    if event.session_id and event.session_id ~= self.session_id then
      self.session_id = event.session_id
      changed = true
    end
    if event.title and event.title ~= self.title then
      self.title = event.title
      changed = true
    end
    if changed then
      self:_emit("info")
    end
  elseif etype == "assistant_delta" then
    local text = event.text or ""
    if text ~= "" then
      local last = self.blocks[#self.blocks]
      if last and last.kind == "assistant" then
        last.text = (last.text or "") .. text
      else
        self.blocks[#self.blocks + 1] = {
          id = self:_next_block_id(),
          kind = "assistant",
          text = text,
        }
      end
      if #self.pending_permissions == 0 and self._turn_active then
        self.state = "streaming"
      end
      self:_emit("stream")
    end
  elseif etype == "thought_delta" then
    local text = event.text or ""
    if text ~= "" then
      local last = self.blocks[#self.blocks]
      if last and last.kind == "thought" then
        last.text = (last.text or "") .. text
      else
        self.blocks[#self.blocks + 1] = {
          id = self:_next_block_id(),
          kind = "thought",
          text = text,
          expanded = config.options.expand_thoughts,
        }
      end
      if #self.pending_permissions == 0 and self._turn_active and self.state == "idle" then
        self.state = "thinking"
      end
      self:_emit("stream")
    end
  elseif etype == "user" then
    local text = event.text or ""
    if text ~= "" then
      self.blocks[#self.blocks + 1] = {
        id = self:_next_block_id(),
        kind = "user",
        text = text,
        replayed = event.replayed == true,
      }
      self:_emit("stream")
    end
  elseif etype == "tool_call" then
    self:_upsert_tool_call(event)
  elseif etype == "plan" then
    local entries = type(event.entries) == "table" and event.entries or {}
    if self._turn_plan_block then
      self._turn_plan_block.entries = entries
    else
      local blk = {
        id = self:_next_block_id(),
        kind = "plan",
        entries = entries,
      }
      self._turn_plan_block = blk
      self.blocks[#self.blocks + 1] = blk
    end
    self:_emit("plan")
  elseif etype == "permission" then
    local blk = {
      id = self:_next_block_id(),
      kind = "permission",
      tool_call = event.tool_call or {},
      options = type(event.options) == "table" and event.options or {},
      perm_state = "pending",
      chosen_label = nil,
      respond = event.respond,
    }
    if #self.pending_permissions == 0 then
      self._pre_perm_state = self.state
    end
    self.pending_permissions[#self.pending_permissions + 1] = blk
    self.blocks[#self.blocks + 1] = blk
    self.state = "permission"
    self:_emit("permission")
    if self._on_permission then
      self._on_permission(blk)
    end
  elseif etype == "config" then
    if event.modes then
      self.modes = event.modes
    end
    if event.models then
      self.models = event.models
    end
    if type(event.config_options) == "table" then
      self.config_options = event.config_options
      self:_sync_modes_from_config()
    end
    self:_emit("config")
  elseif etype == "commands" then
    if type(event.commands) == "table" then
      self.commands = event.commands
      self:_emit("commands")
    end
  elseif etype == "skills" then
    if type(event.skills) == "table" then
      self.skills = event.skills
      if event.loaded == true then
        self.skills_loaded = true
      end
      self:_emit("skills")
    end
  elseif etype == "usage" then
    self.usage = {
      used = event.used,
      size = event.size,
      cost = event.cost,
    }
    self:_emit("usage")
  elseif etype == "notice" then
    self:add_notice(event.level or "info", tostring(event.text or ""))
  end
end

---@param update table
function Session:_upsert_tool_call(update)
  local tc_id = update.id or ("tool_" .. tostring(self._block_seq + 1))
  local blk = self._tool_blocks[tc_id]
  if not blk then
    blk = {
      id = self:_next_block_id(),
      kind = "tool_call",
      tool_call_id = tc_id,
      title = update.title or tc_id,
      tool_kind = update.tool_kind,
      status = update.status or "pending",
      raw_input = update.raw_input,
      raw_output = update.raw_output,
      content = update.content,
      locations = update.locations,
      expanded = config.options.expand_tools,
    }
    self._tool_blocks[tc_id] = blk
    self.blocks[#self.blocks + 1] = blk
  else
    if update.title ~= nil then
      blk.title = update.title
    end
    if update.tool_kind ~= nil then
      blk.tool_kind = update.tool_kind
    end
    if update.status ~= nil then
      blk.status = update.status
    end
    if update.raw_input ~= nil then
      blk.raw_input = update.raw_input
    end
    if update.raw_output ~= nil then
      blk.raw_output = update.raw_output
    end
    if update.content ~= nil then
      blk.content = update.content
    end
    if update.locations ~= nil then
      blk.locations = update.locations
    end
  end
  if type(update.append_output) == "string" and update.append_output ~= "" then
    local prev = type(blk.raw_output) == "string" and blk.raw_output or ""
    blk.raw_output = prev .. update.append_output
  end
  self:_emit("tool")
end

---@param block buffer_chat.Block
---@param option? table
function Session:resolve_permission(block, option)
  if not block or block.perm_state ~= "pending" then
    return
  end
  for i, p in ipairs(self.pending_permissions) do
    if p == block then
      table.remove(self.pending_permissions, i)
      break
    end
  end

  if option and option.optionId then
    block.perm_state = "resolved"
    block.chosen_label = option.name or option.optionId
    if block.respond then
      block.respond(option)
    end
  else
    block.perm_state = "cancelled"
    block.chosen_label = "Cancelled"
    if block.respond then
      block.respond(nil)
    end
  end
  block.respond = nil

  if #self.pending_permissions == 0 then
    if self._turn_active then
      self.state = (self._pre_perm_state == "streaming") and "streaming" or "thinking"
    elseif self.state == "permission" then
      self.state = "idle"
    end
    self._pre_perm_state = nil
  end
  self:_emit("permission")
end

function Session:_resolve_all_permissions_cancelled()
  while #self.pending_permissions > 0 do
    local blk = self.pending_permissions[1]
    self:resolve_permission(blk, nil)
  end
end

function Session:_sync_modes_from_config()
  for _, opt in ipairs(self.config_options) do
    if (opt.category == "mode" or opt.id == "mode") and opt.currentValue then
      self.modes = self.modes or {}
      self.modes.currentModeId = opt.currentValue
    end
  end
end

---@param category string
---@return table?
function Session:find_config_option(category)
  for _, opt in ipairs(self.config_options) do
    if opt.category == category or opt.id == category then
      return opt
    end
  end
  return nil
end

---@param config_id string
---@param value any
---@param cb? fun(err?: table)
function Session:apply_config_option(config_id, value, cb)
  if not self._started or not self.driver then
    if cb then
      cb({ message = "session not ready" })
    end
    return
  end
  self.driver:set_config_option(config_id, value, function(err)
    if err then
      self:add_notice("error", string.format("Failed to set %s: %s", config_id, format_error(err)))
    elseif config_id == "model" and value ~= nil and tostring(value) ~= "" then
      state.set_last_model(self.provider_name, tostring(value))
    end
    if cb then
      cb(err)
    end
  end)
end

---@param mode_id string
---@param cb? fun(err?: table)
function Session:apply_mode(mode_id, cb)
  if not self._started or not self.driver then
    if cb then
      cb({ message = "session not ready" })
    end
    return
  end
  self.driver:set_mode(mode_id, function(err)
    if err then
      self:add_notice("error", "Failed to set mode: " .. format_error(err))
    end
    if cb then
      cb(err)
    end
  end)
end

---@param model_id string
---@param cb? fun(err?: table)
function Session:apply_model(model_id, cb)
  if not self._started or not self.driver then
    if cb then
      cb({ message = "session not ready" })
    end
    return
  end
  self.driver:set_model(model_id, function(err)
    if err then
      self:add_notice("error", "Failed to set model: " .. format_error(err))
    else
      state.set_last_model(self.provider_name, model_id)
    end
    if cb then
      cb(err)
    end
  end)
end

---@return string
function Session:model_label()
  local model_opt = self:find_config_option("model")
  local label = ""
  if model_opt and model_opt.currentValue ~= nil then
    label = tostring(model_opt.currentValue)
    for _, o in ipairs(util.flatten_select_options(model_opt.options)) do
      if o.value == model_opt.currentValue and o.name then
        label = o.name
        break
      end
    end
  elseif self.models and self.models.currentModelId then
    label = tostring(self.models.currentModelId)
    for _, m in ipairs(self.models.availableModels or {}) do
      if m.modelId == self.models.currentModelId and m.name then
        label = m.name
        break
      end
    end
  end
  return label
end

---@return string
function Session:mode_label()
  local mode_opt = self:find_config_option("mode")
  if mode_opt and mode_opt.currentValue then
    return tostring(mode_opt.currentValue)
  end
  if self.modes and self.modes.currentModeId then
    return tostring(self.modes.currentModeId)
  end
  return ""
end

---@return boolean
function Session:is_busy()
  return self._turn_active
end

return M
