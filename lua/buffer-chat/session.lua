local changes = require("buffer-chat.changes")
local config = require("buffer-chat.config")
local drivers = require("buffer-chat.drivers")
local state = require("buffer-chat.state")
local util = require("buffer-chat.util")

local M = {}

---@class buffer_chat.Block
---@field id string
---@field kind "user"|"assistant"|"thought"|"tool_call"|"plan"|"permission"|"notice"|"changes"|"status"
---@field text? string
---@field replayed? boolean
---@field expanded? boolean
---@field tool_call_id? string
---@field title? string
---@field tool_kind? string
---@field status? string
---@field exit_code? integer
---@field started_ns? integer
---@field ended_ns? integer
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
---@field tag? string
---@field edited? boolean channel: the user changed the message after sending it
---@field recalled? boolean channel: the user withdrew the message
---@field steer? "waiting"|"applied"|"dropped" set on messages sent while a turn was running
---@field parent_id? string
---@field is_question? boolean
---@field is_elicitation? boolean
---@field questions? table[]
---@field files? buffer_chat.ChangedFile[] files edited during a turn
---@field changes? buffer_chat.Change[] proposed file changes of a permission request
---@field link? string buffer name of an agent's log (group status line)
---@field active? boolean the agent is working (group status line)
---@field started_ns? integer

---@class buffer_chat.Session
---@field group? buffer_chat.Group the channel this session works for
---@field group_name? string name of this session in the group, such as "claude#02"
---@field resume_id? string CLI session that a session of a group continues
---@field options_changed? boolean the user has set an option; it is lost when the CLI is restarted
---@field log_url? string name of the buffer that shows this session, if it works for a group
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
---@field private _thinking_started_ns? integer
---@field private _started boolean
---@field private _pre_perm_state? string
---@field private _on_change? fun(reason: string)
---@field private _on_permission? fun(block: buffer_chat.Block)
---@field private _auth_hint? string
---@field private _closing_on_error boolean
local Session = {}
Session.__index = Session

local function is_running_status(status)
  return status == "in_progress" or status == "running" or status == "pending"
end

---@param status? string
---@return boolean
local function is_terminal_status(status)
  return status == "completed" or status == "failed" or status == "cancelled"
end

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
---@param opts? { cwd?: string, auth_hint?: string, warm_client?: table, block_prefix?: string, on_change?: fun(reason: string), on_permission?: fun(block: buffer_chat.Block) }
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
    _block_prefix = opts.block_prefix or "",
    _tool_blocks = {},
    _turn_plan_block = nil,
    _reject_reasons = {},
    _held_steers = {},
    last_outcome = nil,
    _turn_active = false,
    _thinking_started_ns = nil,
    _started = false,
    _pre_perm_state = nil,
    _on_change = opts.on_change,
    _on_permission = opts.on_permission,
    _auth_hint = opts.auth_hint or provider_cfg.auth_hint,
    _closing_on_error = false,
  }, Session)

  local driver_mod = drivers.get(adapter_name)
  if not driver_mod then
    if opts.warm_client and type(opts.warm_client.discard) == "function" then
      opts.warm_client:discard()
    end
    self.state = "error"
    self:add_notice("error", "Unknown CLI driver adapter: " .. tostring(adapter_name))
    return self
  end

  local warm_client = nil
  if opts.warm_client then
    if opts.warm_client.adapter == adapter_name then
      warm_client = opts.warm_client
    elseif type(opts.warm_client.discard) == "function" then
      opts.warm_client:discard()
    end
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
    warm_client = warm_client,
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
        self:_finalize_open_tools("cancelled")
        self:_settle_steers("dropped")
        self._turn_active = false
        self._started = false
        if self._closing_on_error then
          self._closing_on_error = false
          return
        end
        self:_set_state("stopped")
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

---@param new_state string
function Session:_set_state(new_state)
  if new_state == "thinking" then
    if self.state ~= "thinking" or not self._thinking_started_ns then
      self._thinking_started_ns = vim.uv.hrtime()
    end
  else
    self._thinking_started_ns = nil
  end
  self.state = new_state
end

---@return boolean
function Session:_has_running_tool()
  for i = #self.blocks, 1, -1 do
    local blk = self.blocks[i]
    if blk.kind == "user" and not blk.steer then
      break
    end
    if blk.kind == "tool_call" and is_running_status(blk.status) then
      return true
    end
  end
  return false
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
  return self._block_prefix .. "blk_" .. tostring(self._block_seq)
end

---Index of the last block that is not a mid-turn message still waiting for the agent.
---@return integer
function Session:tail_index()
  local i = #self.blocks
  while i > 0 and self.blocks[i].steer == "waiting" do
    i = i - 1
  end
  return i
end

---@return buffer_chat.Block?
function Session:_tail_block()
  return self.blocks[self:tail_index()]
end

---Waiting messages stay below the output produced before the agent saw them.
---@param blk buffer_chat.Block
function Session:_append_block(blk)
  table.insert(self.blocks, self:tail_index() + 1, blk)
end

---@param id string
---@param outcome "applied"|"dropped"
function Session:_finish_steer(id, outcome)
  for i, blk in ipairs(self.blocks) do
    if blk.id == id and blk.steer == "waiting" then
      table.remove(self.blocks, i)
      blk.steer = outcome
      self:_append_block(blk)
      if outcome == "applied" and self._turn_active and #self.pending_permissions == 0 and self.state == "streaming" then
        self:_set_state("thinking")
      end
      self:_emit("prompt")
      return
    end
  end
end

---@param outcome "applied"|"dropped"
function Session:_settle_steers(outcome)
  for i = self:tail_index() + 1, #self.blocks do
    self.blocks[i].steer = outcome
  end
end

---@param level "info"|"warn"|"error"
---@param text string
---@param tag? string
function Session:add_notice(level, text, tag)
  self:_append_block({
    id = self:_next_block_id(),
    kind = "notice",
    level = level,
    text = text,
    tag = tag,
  })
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
  self:_set_state("error")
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
  self:_set_state("starting")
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
    self:_set_state("idle")
    self:_emit("ready")
  end)
end

---@param text string
---@param on_done? fun(err?: any, res?: table) called once when the turn ends
---@param opts? { shown?: string } shown: text for the transcript, if not the prompt itself
---@return boolean, string?
function Session:send_prompt(text, on_done, opts)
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
    text = opts and opts.shown or trimmed,
    replayed = false,
  }
  self._turn_active = true
  self._turn_plan_block = nil
  self:_set_state("thinking")
  self:_emit("prompt")

  local turn_start_idx = #self.blocks
  self.driver:send_prompt(trimmed, function(err, res)
    self._turn_active = false
    local reason = type(res) == "table" and res.stop_reason or nil
    self._held_steers = {}
    self:_settle_steers((err or reason == "cancelled" or reason == "interrupted") and "dropped" or "applied")
    self._turn_plan_block = nil
    self:_resolve_all_permissions_cancelled()
    if self.state ~= "stopped" and self.state ~= "error" then
      self:_set_state("idle")
    end
    if err then
      self:_finalize_open_tools("failed", turn_start_idx)
      local err_msg = type(err) == "table" and tostring(err.message or err) or tostring(err)
      local last = self:_tail_block()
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
      if res.stop_reason == "cancelled" or res.stop_reason == "interrupted" then
        self:_finalize_open_tools("cancelled", turn_start_idx)
      end
      self:add_notice("info", "Turn stopped: " .. tostring(res.stop_reason))
    end
    self:_add_changed_files(turn_start_idx + 1)
    self.last_outcome = err and "failed" or ((reason == "cancelled" or reason == "interrupted") and "cancelled" or "done")
    self:_emit("turn_end")
    if on_done then
      on_done(err, res)
    end
    self:_send_reject_reasons(not err and reason ~= "cancelled" and reason ~= "interrupted")
  end)

  return true
end

---Send a message to the turn that is already running. The agent sees it at its next step.
---@param text string
---@return boolean, string?
function Session:steer(text)
  local trimmed = vim.trim(text or "")
  if trimmed == "" then
    return false, "prompt is empty"
  end
  if not self._turn_active then
    return false, "no turn is running"
  end
  if self.state == "cancelling" then
    return false, "turn is being cancelled"
  end
  local driver = self.driver
  if not driver or type(driver.can_steer) ~= "function" or not driver:can_steer() then
    return false, "turn already in progress (press cancel first)"
  end
  if trimmed:match("^/[%w_:%-]+$") or trimmed:match("^/[%w_:%-]+%s") then
    return false, "slash commands cannot be sent while a turn is running"
  end

  local blk = {
    id = self:_next_block_id(),
    kind = "user",
    text = trimmed,
    replayed = false,
    steer = "waiting",
  }
  if #self.pending_permissions > 0 and type(driver.steer_needs_answers) == "function" and driver:steer_needs_answers() then
    self._held_steers[#self._held_steers + 1] = blk
  else
    local ok, err = driver:steer(trimmed, blk.id)
    if not ok then
      return false, err or "failed to send message"
    end
  end
  self.input_history[#self.input_history + 1] = trimmed
  self.blocks[#self.blocks + 1] = blk
  self:_emit("prompt")
  return true
end

function Session:cancel()
  if not self.driver or not self._turn_active then
    return
  end
  self:_set_state("cancelling")
  self.driver:cancel()
  self:_emit("state")
end

function Session:stop()
  if self.state == "stopped" then
    return
  end
  self._reject_reasons = {}
  self._held_steers = {}
  self:_resolve_all_permissions_cancelled()
  self:_finalize_open_tools("cancelled")
  self:_settle_steers("dropped")
  self._turn_active = false
  self._started = false
  self:_set_state("stopped")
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
      local last = self:_tail_block()
      if last and last.kind == "assistant" and last.parent_id == event.parent_id then
        last.text = (last.text or "") .. text
      else
        self:_append_block({
          id = self:_next_block_id(),
          kind = "assistant",
          text = text,
          parent_id = event.parent_id,
        })
      end
      if #self.pending_permissions == 0 and self._turn_active then
        self:_set_state("streaming")
      end
      self:_emit("stream")
    end
  elseif etype == "thought_delta" then
    local text = event.text or ""
    if text ~= "" then
      local last = self:_tail_block()
      if last and last.kind == "thought" and last.parent_id == event.parent_id then
        last.text = (last.text or "") .. text
      else
        self:_append_block({
          id = self:_next_block_id(),
          kind = "thought",
          text = text,
          expanded = config.options.expand_thoughts,
          parent_id = event.parent_id,
        })
      end
      if #self.pending_permissions == 0 and self._turn_active and (self.state == "idle" or self.state == "streaming") then
        self:_set_state("thinking")
      end
      self:_emit("stream")
    end
  elseif etype == "user" then
    local text = event.text or ""
    if text ~= "" then
      self:_append_block({
        id = self:_next_block_id(),
        kind = "user",
        text = text,
        replayed = event.replayed == true,
      })
      self:_emit("stream")
    end
  elseif etype == "steer_applied" then
    self:_finish_steer(event.id, "applied")
  elseif etype == "steer_dropped" then
    self:_finish_steer(event.id, "dropped")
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
      self:_append_block(blk)
    end
    self:_emit("plan")
  elseif etype == "permission" then
    local tool_call = event.tool_call or {}
    local tool_blk = tool_call.toolCallId and self._tool_blocks[tool_call.toolCallId]
    local blk = {
      id = self:_next_block_id(),
      kind = "permission",
      tool_call = tool_call,
      changes = changes.build(tool_call.content or (tool_blk and tool_blk.content), self.cwd),
      options = type(event.options) == "table" and event.options or {},
      perm_state = "pending",
      chosen_label = nil,
      respond = event.respond,
    }
    if #self.pending_permissions == 0 then
      self._pre_perm_state = self.state
    end
    self.pending_permissions[#self.pending_permissions + 1] = blk
    self:_append_block(blk)
    self:_set_state("permission")
    self:_emit("permission")
    if self._on_permission then
      self._on_permission(blk)
    end
  elseif etype == "question" then
    local questions = type(event.questions) == "table" and event.questions or {}
    local title = event.title
    if (not title or title == "") and questions[1] then
      title = tostring(questions[1].question or questions[1].header or "User input requested")
    end
    local blk = {
      id = self:_next_block_id(),
      kind = "permission",
      is_question = true,
      is_elicitation = event.is_elicitation == true,
      questions = questions,
      tool_call = { title = title or "User input requested" },
      options = type(event.options) == "table" and event.options or {},
      perm_state = "pending",
      chosen_label = nil,
      respond = event.respond,
    }
    if #self.pending_permissions == 0 then
      self._pre_perm_state = self.state
    end
    self.pending_permissions[#self.pending_permissions + 1] = blk
    self:_append_block(blk)
    self:_set_state("permission")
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
      duration_ms = event.duration_ms,
      num_turns = event.num_turns,
      input_tokens = event.input_tokens,
      output_tokens = event.output_tokens,
      cache_read_tokens = event.cache_read_tokens,
      cache_creation_tokens = event.cache_creation_tokens,
    }
    self:_emit("usage")
  elseif etype == "notice" then
    self:add_notice(event.level or "info", tostring(event.text or ""), event.tag)
  end
end

---@param first integer index of the first block of the turn
function Session:_add_changed_files(first)
  local files = changes.edited_files(self.blocks, first, self.cwd)
  if #files == 0 then
    return
  end
  changes.sync_buffers(files)
  self:_append_block({ id = self:_next_block_id(), kind = "changes", files = files })
end

---@param status "cancelled"|"failed"
---@param start_idx? integer
function Session:_finalize_open_tools(status, start_idx)
  local from = start_idx and math.max(1, start_idx) or 1
  local now_ns = vim.uv.hrtime()
  for i = from, #self.blocks do
    local blk = self.blocks[i]
    if blk.kind == "tool_call" and is_running_status(blk.status) then
      blk.status = status
      if blk.started_ns and not blk.ended_ns then
        blk.ended_ns = now_ns
      end
    end
  end
end

---@param update table
function Session:_upsert_tool_call(update)
  local tc_id = update.id or ("tool_" .. tostring(self._block_seq + 1))
  local blk = self._tool_blocks[tc_id]
  local is_stream_only = false
  local now_ns = vim.uv.hrtime()
  if not blk then
    local st = update.status or "pending"
    blk = {
      id = self:_next_block_id(),
      kind = "tool_call",
      tool_call_id = tc_id,
      title = update.title or tc_id,
      tool_kind = update.tool_kind,
      status = st,
      exit_code = update.exit_code,
      started_ns = is_running_status(st) and now_ns or nil,
      ended_ns = nil,
      raw_input = update.raw_input,
      raw_output = update.raw_output,
      content = update.content,
      locations = update.locations,
      parent_id = update.parent_id,
      expanded = config.options.expand_tools,
    }
    self._tool_blocks[tc_id] = blk
    self:_append_block(blk)
  else
    local status_changed = (update.status ~= nil and update.status ~= blk.status)
    if update.title ~= nil then
      blk.title = update.title
    end
    if update.tool_kind ~= nil then
      blk.tool_kind = update.tool_kind
    end
    if update.status ~= nil then
      blk.status = update.status
    end
    if update.exit_code ~= nil then
      blk.exit_code = update.exit_code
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
    if update.parent_id ~= nil then
      blk.parent_id = update.parent_id
    end
    if not blk.started_ns and is_running_status(blk.status) then
      blk.started_ns = now_ns
    elseif blk.started_ns and not blk.ended_ns and is_terminal_status(blk.status) then
      blk.ended_ns = now_ns
    end
    is_stream_only = (not status_changed and type(update.append_output) == "string" and update.append_output ~= "")
  end
  if type(update.append_output) == "string" and update.append_output ~= "" then
    local prev = type(blk.raw_output) == "string" and blk.raw_output or ""
    blk.raw_output = prev .. update.append_output
  end
  if is_terminal_status(blk.status)
    and self._turn_active
    and #self.pending_permissions == 0
    and (self.state == "streaming" or self.state == "idle")
    and not self:_has_running_tool()
  then
    self:_set_state("thinking")
  end
  self:_emit(is_stream_only and "tool_stream" or "tool")
end

---@param block buffer_chat.Block
---@param option? table
function Session:resolve_permission(block, option)
  if not block or block.perm_state ~= "pending" then
    return
  end
  block._prompting = false
  for i, p in ipairs(self.pending_permissions) do
    if p == block then
      table.remove(self.pending_permissions, i)
      break
    end
  end

  if option and option.optionId then
    block.perm_state = "resolved"
    block.chosen_label = option.name or option.optionId
    if option.reason then
      block.chosen_label = block.chosen_label .. ": " .. option.reason:gsub("%s+", " ")
    end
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
      self:_set_state((self._pre_perm_state == "streaming") and "streaming" or "thinking")
    elseif self.state == "permission" then
      self:_set_state("idle")
    end
    self._pre_perm_state = nil
    if self._turn_active and self.state ~= "cancelling" and self.driver then
      local held = self._held_steers
      self._held_steers = {}
      for _, blk in ipairs(held) do
        self.driver:steer(blk.text, blk.id)
      end
    end
    -- agy refuses messages while a request is open, so reasons go out after the last answer.
    -- Agents that take no mid-turn messages get them when the turn ends.
    if #self._reject_reasons > 0 and self:steer(table.concat(self._reject_reasons, "\n\n")) then
      self._reject_reasons = {}
    end
  end
  self:_emit("permission")
end

---Reject a permission request and tell the agent why.
---@param block buffer_chat.Block
---@param reason string
function Session:reject_permission(block, reason)
  if not block or block.perm_state ~= "pending" then
    return
  end
  local reject = nil
  for _, opt in ipairs(block.options or {}) do
    if opt.kind == "reject_once" or (opt.kind == "reject_always" and not reject) then
      reject = opt
      if opt.kind == "reject_once" then
        break
      end
    end
  end

  local driver = self.driver
  local inline = reject and driver and type(driver.takes_reject_reason) == "function" and driver:takes_reject_reason()
  if not inline then
    local tc = block.tool_call or {}
    local title = tostring(tc.title or tc.name or "tool action"):gsub("%s+", " ")
    local text = string.format('I rejected "%s". Reason: %s', (util.truncate_chars(title, 120)), reason)
    self._reject_reasons[#self._reject_reasons + 1] = text
  end
  self:resolve_permission(block, reject and vim.tbl_extend("force", reject, { reason = reason }) or nil)
end

---Send the reasons an agent could not receive during its turn.
---@param turn_ok boolean
function Session:_send_reject_reasons(turn_ok)
  local reasons = self._reject_reasons
  if #reasons == 0 then
    return
  end
  self._reject_reasons = {}
  if not turn_ok or not self:send_prompt(table.concat(reasons, "\n\n")) then
    self:add_notice("warn", "The rejection reason was not sent to the agent")
  end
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
  self.options_changed = true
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
  self.options_changed = true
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
  self.options_changed = true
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

---@return boolean
function Session:is_started()
  return self._started == true
end

return M
