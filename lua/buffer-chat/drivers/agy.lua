local transport_mod = require("buffer-chat.transport")
local util = require("buffer-chat.util")

local M = {}

local DEFAULT_MODES = {
  { value = "auto", name = "Auto", description = "Automatically execute actions when allowed." },
  { value = "accept-edits", name = "Accept Edits", description = "Auto-accept file edits." },
  { value = "plan", name = "Plan", description = "Plan before making edits." },
}

---@param cfg table
---@param state { mode?: string, model?: string, effort?: string, conversation_id?: string }
---@return string[]
local function build_cmd(cfg, state)
  local base_cmd = (type(cfg.cmd) == "table" and #cfg.cmd > 0) and vim.deepcopy(cfg.cmd)
    or { "agy", "--input-format", "stream-json", "--output-format", "stream-json" }
  local cmd = vim.deepcopy(base_cmd)
  local is_custom = type(cfg.cmd) == "table" and #cfg.cmd > 0

  if not is_custom then
    if cfg.sandbox == true then
      cmd[#cmd + 1] = "--sandbox"
    end
    if cfg.dangerously_skip_permissions == true then
      cmd[#cmd + 1] = "--dangerously-skip-permissions"
    end
    if type(cfg.agent) == "string" and cfg.agent ~= "" then
      cmd[#cmd + 1] = "--agent"
      cmd[#cmd + 1] = cfg.agent
    end
    if type(state.mode) == "string" and state.mode ~= "" then
      cmd[#cmd + 1] = "--mode"
      cmd[#cmd + 1] = state.mode
    end
    if type(state.model) == "string" and state.model ~= "" then
      cmd[#cmd + 1] = "--model"
      cmd[#cmd + 1] = state.model
    end
    if type(state.effort) == "string" and state.effort ~= "" then
      cmd[#cmd + 1] = "--effort"
      cmd[#cmd + 1] = state.effort
    end
    if type(cfg.add_dirs) == "table" then
      for _, dir in ipairs(cfg.add_dirs) do
        if type(dir) == "string" and dir ~= "" then
          cmd[#cmd + 1] = "--add-dir"
          cmd[#cmd + 1] = dir
        end
      end
    end
    if type(state.conversation_id) == "string" and state.conversation_id ~= "" then
      cmd[#cmd + 1] = "--conversation"
      cmd[#cmd + 1] = state.conversation_id
    end
  end

  if type(cfg.args) == "table" then
    for _, arg in ipairs(cfg.args) do
      cmd[#cmd + 1] = tostring(arg)
    end
  end
  return cmd
end

---@param state { mode?: string, model?: string, effort?: string }
---@return table[]
local function build_config_options(state)
  return {
    {
      id = "mode",
      name = "Mode",
      category = "mode",
      type = "select",
      currentValue = state.mode or "auto",
      options = DEFAULT_MODES,
    },
  }
end

---@param path string
---@param cwd? string
---@return string
local function shorten_path(path, cwd)
  if type(cwd) == "string" and cwd ~= "" then
    local norm_cwd = cwd:gsub("/+$", "")
    local prefix = norm_cwd .. "/"
    if path:sub(1, #prefix) == prefix then
      return path:sub(#prefix + 1)
    end
  end
  return path
end

---@param name? string
---@return string
local function infer_tool_kind(name)
  if name == "read_file" or name == "grep_search" or name == "find_by_name" or name == "list_dir" then
    return "read"
  elseif name == "write_file" or name == "edit_file" or name == "multi_replace_file_content" then
    return "edit"
  elseif name == "run_command" or name == "command_status" then
    return "execute"
  end
  return "other"
end

---@param name? string
---@param input? any
---@param cwd? string
---@return string
local function format_tool_title(name, input, cwd)
  local tool = tostring(name or "tool")
  if type(input) ~= "table" then
    return tool
  end
  local path = input.Path or input.path or input.file_path
  if type(path) == "string" and path ~= "" then
    local display = shorten_path(path, cwd)
    local sl = tonumber(input.StartLine or input.start_line)
    local el = tonumber(input.EndLine or input.end_line)
    if sl and el then
      display = string.format("%s:L%d-L%d", display, sl, el)
    elseif sl then
      display = string.format("%s:L%d", display, sl)
    end
    return tool .. " " .. display
  end
  local cmd = input.CommandLine or input.command
  if type(cmd) == "string" and cmd ~= "" then
    local c = cmd:gsub("[\r\n]+", " ")
    if #c > 60 then
      c = c:sub(1, 57) .. "..."
    end
    return tool .. ": " .. c
  end
  if type(input.toolSummary) == "string" and input.toolSummary ~= "" then
    return tool .. ": " .. input.toolSummary
  end
  local query = input.query or input.Query or input.pattern or input.Pattern
  if type(query) == "string" and query ~= "" then
    local q = query:gsub("[\r\n]+", " ")
    if #q > 60 then
      q = q:sub(1, 57) .. "..."
    end
    return tool .. " " .. q
  end
  return tool
end

---@param name? string
---@param input? any
---@param cwd? string
---@return table[]?
local function extract_tool_content(name, input, cwd)
  if type(input) ~= "table" then
    return nil
  end
  local raw_path = input.Path or input.path or input.file_path
  local path = (type(raw_path) == "string" and raw_path ~= "") and shorten_path(raw_path, cwd) or "file"
  local items = {}

  if name == "write_file" or (input.Content ~= nil or input.content ~= nil) then
    local content = input.Content
    if content == nil then
      content = input.content
    end
    if type(content) == "string" and content ~= "" then
      items[#items + 1] = {
        type = "diff",
        path = path,
        oldText = "",
        newText = content,
      }
      return items
    end
  end

  if type(input.Edits) == "table" and #input.Edits > 0 then
    for _, e in ipairs(input.Edits) do
      if type(e) == "table" then
        items[#items + 1] = {
          type = "diff",
          path = path,
          oldText = tostring(e.Target or e.target or e.old_text or e.old_string or ""),
          newText = tostring(e.Replacement or e.replacement or e.new_text or e.new_string or ""),
        }
      end
    end
    if #items > 0 then
      return items
    end
  end

  local old_text = input.Target or input.target or input.old_text or input.old_string
  local new_text = input.Replacement or input.replacement or input.new_text or input.new_string
  if old_text ~= nil or new_text ~= nil then
    items[#items + 1] = {
      type = "diff",
      path = path,
      oldText = old_text ~= nil and tostring(old_text) or "",
      newText = new_text ~= nil and tostring(new_text) or "",
    }
    return items
  end

  return nil
end

---@param input? any
---@param cwd? string
---@return table[]?
local function extract_tool_locations(input, cwd)
  if type(input) ~= "table" then
    return nil
  end
  local path = input.Path or input.path or input.file_path
  if type(path) ~= "string" or path == "" then
    return nil
  end
  return {
    {
      path = shorten_path(path, cwd),
      line = tonumber(input.StartLine or input.start_line),
    },
  }
end

---@param v any
---@return boolean
local function has_error_value(v)
  return v ~= nil and v ~= vim.NIL and v ~= false and v ~= ""
end

---@param state_str? string
---@return string
local function map_step_status(state_str)
  local s = type(state_str) == "string" and state_str:upper() or ""
  if s == "DONE" or s == "COMPLETED" then
    return "completed"
  elseif s == "ERROR" or s == "FAILED" or s == "CANCELLED" or s == "CANCELED" then
    return "failed"
  elseif s == "ACTIVE" or s == "RUNNING" or s == "IN_PROGRESS" then
    return "in_progress"
  end
  return "pending"
end

---@param step_type? string
---@return boolean
local function is_thought_step(step_type)
  local s = type(step_type) == "string" and step_type:lower() or ""
  return s == "thought" or s == "thinking" or s == "reasoning"
end

---@param items any
---@param default_skill boolean
---@return table[]
local function normalize_command_list(items, default_skill)
  local out = {}
  if type(items) ~= "table" then
    return out
  end
  for _, item in ipairs(items) do
    if type(item) == "string" and item ~= "" then
      out[#out + 1] = {
        name = item,
        source = default_skill and "skill" or "cli",
        is_skill = default_skill,
      }
    elseif type(item) == "table" and type(item.name) == "string" and item.name ~= "" then
      local hint = item.argumentHint
      if type(hint) ~= "string" or hint == "" then
        hint = item.argument_hint
      end
      out[#out + 1] = {
        name = item.name,
        description = (type(item.description) == "string" and item.description ~= "") and item.description or nil,
        argument_hint = (type(hint) == "string" and hint ~= "") and hint or nil,
        path = (type(item.path) == "string" and item.path ~= "") and item.path or nil,
        scope = (type(item.scope) == "string" and item.scope ~= "") and item.scope or nil,
        source = default_skill and "skill" or "cli",
        is_skill = default_skill or item.is_skill == true,
      }
    end
  end
  return out
end

local cached_models = {}

---@param stdout string
---@return table[]
local function parse_models_list(stdout)
  local models = {}
  local seen = {}
  for raw_line in (stdout or ""):gmatch("[^\r\n]+") do
    local line = vim.trim(raw_line:gsub("\27%[[%d;]*m", ""))
    if line ~= "" and not line:find("Fetching available models", 1, true) then
      local id, name = line:match("^(%S+)\t+(.+)$")
      if not id then
        id, name = line:match("^(%S+)%s%s+(.+)$")
      end
      if not id then
        id = line:match("^(%S+)$")
        name = id
      end
      if id and id ~= "" and not seen[id] then
        seen[id] = true
        models[#models + 1] = {
          modelId = id,
          name = vim.trim(name or id),
        }
      end
    end
  end
  return models
end

---@param resolved table
---@param cwd string
---@param cb fun(err?: table, models?: table[])
function M.list_models(resolved, cwd, cb)
  local bin = (type(resolved) == "table" and type(resolved.cmd) == "table" and resolved.cmd[1]) or "agy"
  local cmd = { bin, "models" }
  local ok, err = pcall(vim.system, cmd, {
    cwd = cwd,
    env = type(resolved) == "table" and resolved.env or nil,
    text = true,
    timeout = 15000,
  }, function(res)
    vim.schedule(function()
      if res.code ~= 0 then
        local detail = vim.trim((res.stderr and res.stderr ~= "" and res.stderr) or (res.stdout or ""))
        local msg = string.format("agy models failed (code=%d)", res.code or -1)
        if detail ~= "" then
          msg = msg .. ": " .. detail
        end
        cb({ message = msg }, nil)
        return
      end
      local models = parse_models_list(res.stdout or "")
      if #models > 0 then
        cached_models[bin] = models
      end
      cb(nil, models)
    end)
  end)
  if not ok then
    cb({ message = "Failed to run agy models: " .. tostring(err) }, nil)
  end
end

---@class buffer_chat.AgyDriver
local AgyDriver = {}
AgyDriver.__index = AgyDriver

---@param opts table
---@return buffer_chat.AgyDriver
function M.new(opts)
  local pcfg = opts.provider_cfg or {}
  local state = {
    mode = pcfg.mode or pcfg.initial_mode,
    model = pcfg.model,
    effort = pcfg.effort,
    conversation_id = nil,
  }
  local bin = (type(opts.cmd) == "table" and opts.cmd[1]) or "agy"
  return setmetatable({
    _opts = opts,
    _pcfg = pcfg,
    _state = state,
    _available_models = vim.deepcopy(cached_models[bin] or {}),
    _transport = nil,
    _active_turn_cb = nil,
    _turn_streamed_text = false,
    _streamed_thought_steps = {},
    _seen_tool_steps = {},
    _cancelling = false,
    _restarting = false,
  }, AgyDriver)
end

---@return table?
function AgyDriver:_build_models()
  local avail = {}
  local seen = {}
  for _, m in ipairs(self._available_models or {}) do
    if type(m) == "table" and m.modelId then
      avail[#avail + 1] = m
      seen[m.modelId] = true
    end
  end
  if type(self._state.model) == "string" and self._state.model ~= "" and not seen[self._state.model] then
    table.insert(avail, 1, {
      modelId = self._state.model,
      name = self._state.model,
    })
  end
  if #avail == 0 and not self._state.model then
    return nil
  end
  local current = self._state.model
  if (type(current) ~= "string" or current == "") and #avail > 0 then
    current = avail[1].modelId
  end
  return {
    currentModelId = current,
    availableModels = avail,
  }
end

---@param event table
function AgyDriver:_emit(event)
  if self._opts.on_event then
    self._opts.on_event(event)
  end
end

---@return boolean, string?
function AgyDriver:_spawn()
  local cmd = build_cmd(self._pcfg, self._state)
  util.log("spawn", cmd)

  local transport
  transport = transport_mod.new({
    cmd = cmd,
    cwd = self._opts.cwd,
    env = self._opts.env,
    on_line = function(line)
      if self._transport ~= transport then
        return
      end
      self:_on_line(line)
    end,
    on_stderr = function(line)
      util.log("stderr", line)
      if self._transport == transport and self._opts.on_stderr then
        self._opts.on_stderr(line)
      end
    end,
    on_exit = function(code, signal)
      if self._transport ~= transport then
        return
      end
      self._transport = nil
      if self._restarting then
        self._restarting = false
        return
      end
      local cb = self._active_turn_cb
      self._active_turn_cb = nil
      local was_cancelling = self._cancelling
      self._cancelling = false
      if was_cancelling then
        local ok, err = self:_spawn()
        if ok then
          if cb then
            cb(nil, { stop_reason = "cancelled" })
          end
          return
        end
        if cb then
          cb(nil, { stop_reason = "cancelled" })
        end
        self:_emit({
          type = "notice",
          level = "error",
          text = "Failed to restart agy after cancel: " .. tostring(err),
        })
        if self._opts.on_exit then
          self._opts.on_exit(code, signal, true)
        end
        return
      end
      if cb then
        cb({ message = string.format("agy exited (code=%d, signal=%d)", code, signal) }, nil)
      end
      if self._opts.on_exit then
        self._opts.on_exit(code, signal, false)
      end
    end,
  })

  local ok, err = transport:start()
  if not ok then
    return false, err
  end
  self._transport = transport
  return true
end

---@param content string
---@return string
local function extract_user_request(content)
  local inner = content:match("<USER_REQUEST>\r?\n?(.-)\r?\n?</USER_REQUEST>")
  if inner then
    return vim.trim(inner)
  end
  return vim.trim(content)
end

---@param args any
---@return any
local function decode_tool_args(args)
  if type(args) ~= "table" then
    return args
  end
  local out = {}
  for k, v in pairs(args) do
    if type(v) == "string" then
      local ok, decoded = pcall(vim.json.decode, v, { luanil = { object = true, array = true } })
      if ok and decoded ~= nil then
        out[k] = decoded
      else
        out[k] = v
      end
    else
      out[k] = v
    end
  end
  return out
end

---@param conversation_id string
---@return string?
local function find_transcript_path(conversation_id)
  if type(conversation_id) ~= "string" or conversation_id == "" then
    return nil
  end
  if conversation_id:find("[/\\]") or conversation_id:find("..", 1, true) then
    return nil
  end
  local home = vim.env.HOME or ""
  if home == "" then
    return nil
  end
  local logs_dir = home .. "/.gemini/antigravity-cli/brain/" .. conversation_id .. "/.system_generated/logs/"
  for _, name in ipairs({ "transcript_full.jsonl", "transcript.jsonl" }) do
    local path = logs_dir .. name
    if vim.fn.filereadable(path) == 1 then
      return path
    end
  end
  return nil
end

---@param conversation_id string
function AgyDriver:_replay_transcript(conversation_id)
  local path = find_transcript_path(conversation_id)
  if not path then
    self:_emit({
      type = "notice",
      level = "info",
      text = "No local transcript found to replay for this conversation.",
    })
    return
  end

  local f = io.open(path, "r")
  if not f then
    return
  end

  local pending_tools = {}
  for line in f:lines() do
    if line ~= "" then
      local ok, obj = pcall(vim.json.decode, line, { luanil = { object = true, array = true } })
      if ok and type(obj) == "table" then
        local step_type = obj.type
        if step_type == "USER_INPUT" then
          pending_tools = {}
          if type(obj.content) == "string" and obj.content ~= "" then
            local text = extract_user_request(obj.content)
            if text ~= "" then
              self:_emit({ type = "user", text = text, replayed = true })
            end
          end
        elseif step_type == "PLANNER_RESPONSE" then
          if type(obj.thinking) == "string" and obj.thinking ~= "" then
            local thinking = obj.thinking:gsub("%s+$", "")
            if thinking ~= "" then
              self:_emit({ type = "thought_delta", text = thinking })
            end
          end
          if type(obj.tool_calls) == "table" then
            for i, tc in ipairs(obj.tool_calls) do
              if type(tc) == "table" then
                local step_id = string.format("replay_%s_%d", tostring(obj.step_index or 0), i)
                local name = tostring(tc.name or "tool")
                local args = decode_tool_args(tc.args)
                pending_tools[#pending_tools + 1] = step_id
                self:_emit({
                  type = "tool_call",
                  id = step_id,
                  title = format_tool_title(name, args, self._opts.cwd),
                  tool_kind = infer_tool_kind(name),
                  status = map_step_status(obj.status),
                  raw_input = args,
                  content = extract_tool_content(name, args, self._opts.cwd),
                  locations = extract_tool_locations(args, self._opts.cwd),
                })
              end
            end
          end
          if type(obj.content) == "string" and obj.content ~= "" then
            self:_emit({ type = "assistant_delta", text = obj.content })
          end
        elseif step_type == "GENERIC" then
          if #pending_tools > 0 then
            local tool_id = table.remove(pending_tools, 1)
            local failed = (type(obj.exit_code) == "number" and obj.exit_code ~= 0)
              or obj.status == "ERROR"
              or obj.status == "FAILED"
            self:_emit({
              type = "tool_call",
              id = tool_id,
              status = failed and "failed" or "completed",
              raw_output = type(obj.content) == "string" and obj.content or nil,
            })
          end
        end
      end
    end
  end
  f:close()
end

---@param resume_session_id? string
---@param cb fun(err?: table, info?: table)
function AgyDriver:start(resume_session_id, cb)
  local is_resume = type(resume_session_id) == "string" and resume_session_id ~= ""
  if is_resume then
    self._state.conversation_id = resume_session_id
  end
  local ok, err = self:_spawn()
  if not ok then
    cb({ message = "Failed to start agy CLI: " .. tostring(err) }, nil)
    return
  end

  if is_resume then
    self:_replay_transcript(resume_session_id)
  end

  cb(nil, {
    session_id = self._state.conversation_id,
    models = self:_build_models(),
    config_options = build_config_options(self._state),
  })

  local is_custom = type(self._pcfg.cmd) == "table" and #self._pcfg.cmd > 0
  if not is_custom then
    M.list_models({ cmd = self._opts.cmd, env = self._opts.env }, self._opts.cwd, function(list_err, list_models)
      if not list_err and type(list_models) == "table" and #list_models > 0 then
        self._available_models = list_models
        self:_emit({
          type = "config",
          models = self:_build_models(),
        })
      end
    end)
  end
end

---@return boolean
function AgyDriver:is_running()
  return self._transport ~= nil and self._transport:is_running()
end

---@return boolean
function AgyDriver:supports_resume()
  return true
end

---@return boolean
function AgyDriver:supports_list_sessions()
  return true
end

---@param payload table
---@return boolean, string?
function AgyDriver:_send_json(payload)
  if not self._transport then
    return false, "agy process is not running"
  end
  util.log(">>>", payload)
  local ok, encoded = pcall(vim.json.encode, payload)
  if not ok then
    return false, "JSON encode failed: " .. tostring(encoded)
  end
  return self._transport:send(encoded)
end

---@param cb? fun(err?: table, res?: table)
function AgyDriver:_respawn_after_cancel(cb)
  local old = self._transport
  self._transport = nil
  if old then
    old:stop()
  end
  local ok, err = self:_spawn()
  if cb then
    cb(nil, { stop_reason = "cancelled" })
  end
  if not ok then
    self:_emit({
      type = "notice",
      level = "error",
      text = "Failed to restart agy after cancel: " .. tostring(err),
    })
    if self._opts.on_exit then
      self._opts.on_exit(0, 0, true)
    end
  end
end

---@param line string
function AgyDriver:_on_line(line)
  local ok, msg = pcall(vim.json.decode, line, { luanil = { object = true, array = true } })
  if not ok or type(msg) ~= "table" then
    util.log("parse_err", line)
    return
  end
  util.log("<<<", msg)

  local ev_type = msg.event or msg.type
  local payload = type(ev_type) == "string" and type(msg[ev_type]) == "table" and msg[ev_type] or msg

  local cid = payload.conversation_id or payload.session_id or msg.conversation_id or msg.session_id
  if type(cid) == "string" and cid ~= "" and cid ~= self._state.conversation_id then
    self._state.conversation_id = cid
    self:_emit({ type = "session", session_id = cid })
  end

  if ev_type == "init" then
    local model = payload.model or msg.model
    if type(model) == "string" and model ~= "" then
      self._state.model = model
      self:_emit({
        type = "config",
        models = self:_build_models(),
      })
    end
    local cmds = normalize_command_list(payload.commands or payload.slash_commands or msg.commands or msg.slash_commands, false)
    if #cmds > 0 then
      self:_emit({ type = "commands", commands = cmds })
    end
    local skills = normalize_command_list(payload.skills or msg.skills, true)
    if #skills > 0 then
      self:_emit({ type = "skills", skills = skills, loaded = true })
    end
    return
  end

  if ev_type == "step_update" then
    local idx = payload.step_index
    if idx == nil then
      idx = payload.step
    end
    local step_id = tostring(payload.step_id or payload.tool_call_id or payload.id or ("step_" .. tostring(idx or 0)))
    local step_is_thought = is_thought_step(payload.step_type)

    local thought_delta = payload.thinking_delta or payload.thought_delta
    if type(thought_delta) ~= "string" and step_is_thought then
      if type(payload.text_delta) == "string" then
        thought_delta = payload.text_delta
      elseif type(payload.delta) == "string" then
        thought_delta = payload.delta
      end
    end
    if type(thought_delta) == "string" and thought_delta ~= "" then
      self._streamed_thought_steps[step_id] = true
      self:_emit({ type = "thought_delta", text = thought_delta })
    elseif not self._streamed_thought_steps[step_id] then
      local full_thought = nil
      if type(payload.thinking) == "string" and payload.thinking ~= "" then
        full_thought = payload.thinking
      elseif type(payload.thought) == "string" and payload.thought ~= "" then
        full_thought = payload.thought
      elseif step_is_thought then
        if type(payload.text) == "string" and payload.text ~= "" then
          full_thought = payload.text
        elseif type(payload.content) == "string" and payload.content ~= "" then
          full_thought = payload.content
        end
      end
      if full_thought then
        local trimmed = full_thought:gsub("%s+$", "")
        if trimmed ~= "" then
          self._streamed_thought_steps[step_id] = true
          self:_emit({ type = "thought_delta", text = trimmed })
        end
      end
    end

    if not step_is_thought then
      local text_delta = payload.text_delta
      if type(text_delta) ~= "string" and type(payload.delta) == "string" then
        text_delta = payload.delta
      end
      if type(text_delta) == "string" and text_delta ~= "" then
        self._turn_streamed_text = true
        self:_emit({ type = "assistant_delta", text = text_delta })
      end
    end

    local tool_info = type(payload.tool_info) == "table" and payload.tool_info or nil
    local tool_name = (tool_info and tool_info.name) or payload.tool_name or payload.tool
    local state_raw = payload.state or payload.status
    local state_upper = type(state_raw) == "string" and state_raw:upper() or ""
    local exit_code = (tool_info and tonumber(tool_info.exit_code)) or tonumber(payload.exit_code)
    local err_val = nil
    if tool_info and has_error_value(tool_info.error) then
      err_val = tool_info.error
    elseif has_error_value(payload.error) then
      err_val = payload.error
    end
    local is_error = state_upper == "ERROR"
      or state_upper == "FAILED"
      or state_upper == "CANCELLED"
      or state_upper == "CANCELED"
      or payload.is_error == true
      or (tool_info and tool_info.is_error == true)
      or (exit_code ~= nil and exit_code ~= 0)
      or err_val ~= nil

    if tool_info or tool_name or is_error then
      local raw_input = (tool_info and tool_info.parameters) or payload.input or payload.args
      local raw_output = err_val
      if raw_output == nil then
        raw_output = (tool_info and tool_info.output) or payload.output or payload.result
      end
      local title = nil
      if tool_name then
        title = format_tool_title(tool_name, raw_input, self._opts.cwd)
      elseif not self._seen_tool_steps[step_id] then
        title = payload.step_type or payload.message or ("Step " .. tostring(idx or ""))
      end
      local tool_kind = nil
      if tool_name then
        tool_kind = infer_tool_kind(tool_name)
      elseif not self._seen_tool_steps[step_id] then
        tool_kind = tool_info and "execute" or "other"
      end
      self._seen_tool_steps[step_id] = true
      self:_emit({
        type = "tool_call",
        id = step_id,
        title = title and tostring(title) or nil,
        tool_kind = tool_kind,
        status = map_step_status(is_error and "ERROR" or state_raw),
        raw_input = raw_input,
        raw_output = raw_output,
        content = tool_name and extract_tool_content(tool_name, raw_input, self._opts.cwd) or nil,
        locations = extract_tool_locations(raw_input, self._opts.cwd),
      })
    end
    return
  end

  if ev_type == "result" then
    local usage = payload.usage or msg.usage
    if type(usage) == "table" then
      local total = usage.total_tokens
      if type(total) ~= "number" then
        total = (usage.input_tokens or usage.prompt_tokens or 0) + (usage.output_tokens or usage.completion_tokens or 0)
      end
      self:_emit({ type = "usage", used = total })
    end

    local cb = self._active_turn_cb
    self._active_turn_cb = nil
    local was_cancelling = self._cancelling
    self._cancelling = false

    local raw_status = payload.status or msg.status
    local status = type(raw_status) == "string" and raw_status:upper() or ""
    local err_val = payload.error or msg.error
    local is_err = payload.is_error == true or msg.is_error == true
    if was_cancelling then
      self:_respawn_after_cancel(cb)
      return
    end
    if status == "ERROR" or status == "FAILED" or is_err or err_val ~= nil then
      local err_msg = type(err_val) == "table" and (err_val.message or util.pretty_json(err_val))
        or (err_val or payload.message or payload.response or msg.message or ("agy result status: " .. tostring(raw_status)))
      if cb then
        cb({ message = tostring(err_msg) }, nil)
      else
        self:_emit({ type = "notice", level = "error", text = tostring(err_msg) })
      end
      return
    end

    local resp = payload.response
    if resp == nil then
      resp = msg.response
    end
    if not self._turn_streamed_text and type(resp) == "string" and resp ~= "" then
      self:_emit({ type = "assistant_delta", text = resp })
    end
    if cb then
      cb(nil, { stop_reason = (status == "CANCELLED" or status == "CANCELED") and "cancelled" or "end_turn" })
    end
    return
  end

  if ev_type == "error" then
    local err_val = payload.error or msg.error or payload
    local err_msg = type(err_val) == "table" and (err_val.message or util.pretty_json(err_val))
      or tostring(err_val or msg.message or "Unknown agy error")
    local cb = self._active_turn_cb
    if self._cancelling then
      self._active_turn_cb = nil
      self._cancelling = false
      self:_respawn_after_cancel(cb)
      return
    end
    if cb then
      self._active_turn_cb = nil
      self._cancelling = false
      cb({ message = err_msg }, nil)
    else
      self:_emit({ type = "notice", level = "error", text = err_msg })
    end
  end
end

---@param text string
---@param cb fun(err?: table, res?: table)
function AgyDriver:send_prompt(text, cb)
  if not self:is_running() then
    cb({ message = "agy CLI is not running" }, nil)
    return
  end
  self._active_turn_cb = cb
  self._turn_streamed_text = false
  self._streamed_thought_steps = {}
  self._seen_tool_steps = {}
  self._cancelling = false

  local payload = {
    event = "user",
    message = {
      content = text,
    },
  }
  local ok, err = self:_send_json(payload)
  if not ok then
    self._active_turn_cb = nil
    cb({ message = err or "Failed to send prompt to agy" }, nil)
  end
end

function AgyDriver:cancel()
  if not self._active_turn_cb or not self._transport then
    return
  end
  self._cancelling = true
  self._transport:signal(2)
end

function AgyDriver:stop()
  local cb = self._active_turn_cb
  self._active_turn_cb = nil
  self._restarting = false
  self._cancelling = false
  if self._transport then
    local t = self._transport
    self._transport = nil
    t:stop()
  end
  if cb then
    cb(nil, { stop_reason = "cancelled" })
  end
end

---@param cb? fun(err?: table)
function AgyDriver:_restart_with_state(cb)
  if self._active_turn_cb then
    if cb then
      cb({ message = "cannot change CLI flags while a turn is running" })
    end
    return
  end
  if type(self._pcfg.cmd) == "table" and #self._pcfg.cmd > 0 then
    self:_emit({ type = "config", config_options = build_config_options(self._state) })
    if cb then
      cb(nil)
    end
    return
  end
  self._restarting = true
  if self._transport then
    self._transport:stop()
    self._transport = nil
  end
  local ok, err = self:_spawn()
  if not ok then
    self._restarting = false
    if cb then
      cb({ message = "Failed to restart agy: " .. tostring(err) })
    end
    return
  end
  self._restarting = false
  self:_emit({
    type = "config",
    config_options = build_config_options(self._state),
    models = self:_build_models(),
  })
  if cb then
    cb(nil)
  end
end

---@param mode_id string
---@param cb? fun(err?: table)
function AgyDriver:set_mode(mode_id, cb)
  self._state.mode = mode_id
  self:_restart_with_state(cb)
end

---@param model_id string
---@param cb? fun(err?: table)
function AgyDriver:set_model(model_id, cb)
  self._state.model = model_id
  self:_restart_with_state(cb)
end

---@param config_id string
---@param value any
---@param cb? fun(err?: table)
function AgyDriver:set_config_option(config_id, value, cb)
  if config_id == "mode" then
    self:set_mode(tostring(value), cb)
  elseif config_id == "model" then
    self:set_model(tostring(value), cb)
  elseif config_id == "thought_level" or config_id == "effort" then
    self._state.effort = tostring(value)
    self:_restart_with_state(cb)
  else
    if cb then
      cb({ message = "unsupported config option for agy: " .. tostring(config_id) })
    end
  end
end

---@param stdout string
---@param cwd string
---@return table[]
local function parse_conversations_list(stdout, cwd)
  local sessions = {}
  local col_mod = nil
  local col_title = nil
  local in_table = false

  for raw_line in (stdout or ""):gmatch("[^\r\n]+") do
    local line = raw_line:gsub("\27%[[%d;]*m", "")
    if line:match("^ID%s+SIZE%s+MODIFIED%s+STATUS%s+TITLE") then
      in_table = true
      col_mod = line:find("MODIFIED", 1, true)
      col_title = line:find("TITLE", 1, true)
    elseif in_table then
      local id = line:match("^(%S+)%s")
      if id and id ~= "Showing" then
        local updated_at = nil
        local title = nil
        if col_mod and #line >= col_mod then
          updated_at = line:sub(col_mod):match("^(%d%d%d%d%-%d%d%-%d%d%s+%d%d:%d%d)")
        end
        if not updated_at then
          updated_at = line:match("(%d%d%d%d%-%d%d%-%d%d%s+%d%d:%d%d)")
        end
        if updated_at then
          if col_title and #line >= col_title then
            title = vim.trim(line:sub(col_title))
          end
          if not title or title == "" then
            local after = line:match("%d%d%d%d%-%d%d%-%d%d%s+%d%d:%d%d%s+%S+%s+(.+)$")
            if after then
              title = vim.trim(after)
            end
          end
          if not title or title == "" then
            title = id
          end
          sessions[#sessions + 1] = {
            session_id = id,
            title = title,
            cwd = cwd,
            updated_at = updated_at,
          }
        end
      end
    end
  end

  table.sort(sessions, function(a, b)
    local ta = a.updated_at or ""
    local tb = b.updated_at or ""
    if ta ~= tb then
      return ta > tb
    end
    return a.session_id < b.session_id
  end)
  return sessions
end

---@param resolved table
---@param cwd string
---@param cb fun(err?: table, sessions?: table[])
function M.list_sessions(resolved, cwd, cb)
  local bin = (type(resolved) == "table" and type(resolved.cmd) == "table" and resolved.cmd[1]) or "agy"
  local cmd = { bin, "conversations", "list", "--sort", "age", "--limit", "0" }
  local ok, err = pcall(vim.system, cmd, {
    cwd = cwd,
    env = type(resolved) == "table" and resolved.env or nil,
    text = true,
    timeout = 15000,
  }, function(res)
    vim.schedule(function()
      if res.code ~= 0 then
        local detail = vim.trim((res.stderr and res.stderr ~= "" and res.stderr) or (res.stdout or ""))
        local msg = string.format("agy conversations list failed (code=%d)", res.code or -1)
        if detail ~= "" then
          msg = msg .. ": " .. detail
        end
        cb({ message = msg }, nil)
        return
      end
      cb(nil, parse_conversations_list(res.stdout or "", cwd))
    end)
  end)
  if not ok then
    cb({ message = "Failed to run agy conversations list: " .. tostring(err) }, nil)
  end
end

return M
