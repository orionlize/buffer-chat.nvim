local jsonrpc_mod = require("buffer-chat.jsonrpc")
local util = require("buffer-chat.util")

local M = {}

local MODE_PRESETS = {
  ["read-only"] = {
    sandbox = "read-only",
    sandbox_policy = { type = "readOnly" },
    approval_policy = "on-request",
  },
  ["workspace-write"] = {
    sandbox = "workspace-write",
    sandbox_policy = { type = "workspaceWrite" },
    approval_policy = "on-request",
  },
  ["full-auto"] = {
    sandbox = "workspace-write",
    sandbox_policy = { type = "workspaceWrite" },
    approval_policy = "never",
  },
  ["auto"] = {
    sandbox = "workspace-write",
    sandbox_policy = { type = "workspaceWrite" },
    approval_policy = "never",
  },
  ["danger-full-access"] = {
    sandbox = "danger-full-access",
    sandbox_policy = { type = "dangerFullAccess" },
    approval_policy = "never",
  },
}

local MODE_OPTIONS = {
  { value = "read-only", name = "Read Only", description = "Read files only; ask before escalated commands." },
  { value = "workspace-write", name = "Workspace Write", description = "Edit workspace; ask for approvals on request." },
  { value = "full-auto", name = "Full Auto", description = "Workspace write without approval prompts." },
  { value = "danger-full-access", name = "Full Access", description = "No sandbox or approval prompts." },
}

local DEFAULT_EFFORTS = {
  { value = "low", name = "Low" },
  { value = "medium", name = "Medium" },
  { value = "high", name = "High" },
  { value = "xhigh", name = "Extra High" },
}

---@param cfg table
---@return string[]
local function build_cmd(cfg)
  local base_cmd = (type(cfg.cmd) == "table" and #cfg.cmd > 0) and vim.deepcopy(cfg.cmd)
    or { "codex", "app-server", "--stdio" }
  if type(cfg.args) == "table" then
    for _, arg in ipairs(cfg.args) do
      base_cmd[#base_cmd + 1] = tostring(arg)
    end
  end
  return base_cmd
end

---@param status? string
---@return string
local function normalize_status(status)
  if status == "completed" then
    return "completed"
  elseif status == "failed" or status == "declined" then
    return "failed"
  elseif status == "inProgress" or status == "in_progress" or status == "running" then
    return "in_progress"
  end
  return "pending"
end

---@param parts any
---@return string
local function join_text_parts(parts)
  if type(parts) == "string" then
    return parts
  end
  if type(parts) ~= "table" then
    return ""
  end
  local out = {}
  for _, p in ipairs(parts) do
    if type(p) == "string" then
      out[#out + 1] = p
    elseif type(p) == "table" and type(p.text) == "string" then
      out[#out + 1] = p.text
    end
  end
  return table.concat(out, "\n")
end

---@param changes? table[]
---@param cwd? string
---@return table[]
local function file_changes_to_content(changes, cwd)
  local items = {}
  if type(changes) ~= "table" then
    return items
  end
  for _, ch in ipairs(changes) do
    if type(ch) == "table" then
      local item = {
        type = "diff",
        path = util.shorten_path(ch.path or "file", cwd),
        file = ch.path,
      }
      local kind = type(ch.kind) == "table" and ch.kind.type or ch.kind
      local body = ch.diff or ""
      -- Added and deleted files carry the file content instead of a unified diff.
      if (kind == "add" or kind == "delete") and not body:match("^@@ ") and not body:match("^%-%-%- ") and not body:match("^diff ") then
        item.whole = true
        item.deleted = kind == "delete"
        item.oldText = kind == "delete" and body or ""
        item.newText = kind == "add" and body or ""
      else
        item.diff = body
      end
      items[#items + 1] = item
    end
  end
  return items
end

---@param changes? table[]
---@param cwd? string
---@return table[]?
local function file_changes_to_locations(changes, cwd)
  if type(changes) ~= "table" then
    return nil
  end
  local locs = {}
  for _, ch in ipairs(changes) do
    if type(ch) == "table" and type(ch.path) == "string" and ch.path ~= "" then
      locs[#locs + 1] = { path = util.shorten_path(ch.path, cwd) }
    end
  end
  return #locs > 0 and locs or nil
end

---@param models? table[]
---@param current_model? string
---@return table[]
local function efforts_for_model(models, current_model)
  if type(models) == "table" then
    for _, m in ipairs(models) do
      if type(m) == "table" and (m.model == current_model or m.id == current_model) then
        if type(m.supportedReasoningEfforts) == "table" and #m.supportedReasoningEfforts > 0 then
          local opts = {}
          for _, e in ipairs(m.supportedReasoningEfforts) do
            local val = type(e) == "table" and e.reasoningEffort or e
            if val then
              opts[#opts + 1] = {
                value = tostring(val),
                name = tostring(val),
                description = type(e) == "table" and e.description or nil,
              }
            end
          end
          if #opts > 0 then
            return opts
          end
        end
      end
    end
  end
  return DEFAULT_EFFORTS
end

---@param text string
---@param skills table[]
---@return table[]
local function extract_skill_inputs(text, skills)
  if type(skills) ~= "table" or #skills == 0 or type(text) ~= "string" or not text:find("$", 1, true) then
    return {}
  end
  local by_name = {}
  for _, s in ipairs(skills) do
    if type(s) == "table" and s.enabled ~= false and type(s.name) == "string" and s.name ~= "" and type(s.path) == "string" and s.path ~= "" then
      by_name[s.name] = s
    end
  end
  local out = {}
  local seen = {}
  local pos = 1
  while true do
    local ds = text:find("$", pos, true)
    if not ds then
      break
    end
    local prev = ds == 1 and "" or text:sub(ds - 1, ds - 1)
    if prev == "" or prev:byte(1) >= 0x80 or prev:match("^[%s%(%[{`\"',;]$") then
      local name = text:match("^([%w_%-.:]+)", ds + 1)
      if name then
        local matched = by_name[name]
        if not matched then
          local trimmed = name:gsub("[.:]+$", "")
          matched = by_name[trimmed]
        end
        if matched and not seen[matched.path] then
          seen[matched.path] = true
          out[#out + 1] = {
            type = "skill",
            name = matched.name,
            path = matched.path,
          }
        end
      end
    end
    pos = ds + 1
  end
  return out
end

---@class buffer_chat.CodexDriver
local CodexDriver = {}
CodexDriver.__index = CodexDriver

---@param opts table
---@return buffer_chat.CodexDriver
function M.new(opts)
  local pcfg = opts.provider_cfg or {}
  local initial_mode = pcfg.initial_mode or pcfg.sandbox or "workspace-write"
  local preset = MODE_PRESETS[initial_mode] or MODE_PRESETS["workspace-write"]
  return setmetatable({
    _opts = opts,
    _pcfg = pcfg,
    _rpc = nil,
    _thread_id = nil,
    _active_turn_id = nil,
    _active_turn_cb = nil,
    _mode = MODE_PRESETS[initial_mode] and initial_mode or "workspace-write",
    _sandbox = pcfg.sandbox or preset.sandbox,
    _sandbox_policy = preset.sandbox_policy,
    _approval_policy = pcfg.approval_policy or preset.approval_policy,
    _model = pcfg.model,
    _effort = pcfg.effort,
    _raw_models = {},
    _skills = {},
    _streamed_items = {},
    _last_error_msg = nil,
  }, CodexDriver)
end

---@param event table
function CodexDriver:_emit(event)
  if self._opts.on_event then
    self._opts.on_event(event)
  end
end

---@return table
function CodexDriver:_build_config_payload()
  local avail = {}
  local default_model = nil
  for _, m in ipairs(self._raw_models or {}) do
    if type(m) == "table" and not m.hidden and (m.model or m.id) then
      local id = tostring(m.model or m.id)
      avail[#avail + 1] = {
        modelId = id,
        name = tostring(m.displayName or m.model or m.id),
      }
      if m.isDefault and not default_model then
        default_model = id
      end
    end
  end
  local models = nil
  if #avail > 0 or self._model then
    local current = self._model
    if (type(current) ~= "string" or current == "") and #avail > 0 then
      current = default_model or avail[1].modelId
    end
    models = {
      currentModelId = current,
      availableModels = avail,
    }
  end
  local config_options = {
    {
      id = "mode",
      name = "Mode",
      category = "mode",
      type = "select",
      currentValue = self._mode,
      options = MODE_OPTIONS,
    },
    {
      id = "thought_level",
      name = "Reasoning Effort",
      category = "thought_level",
      type = "select",
      currentValue = self._effort or "medium",
      options = efforts_for_model(self._raw_models, self._model),
    },
  }
  return {
    type = "config",
    models = models,
    config_options = config_options,
  }
end

---@param resume_session_id? string
---@param cb fun(err?: table, info?: table)
function CodexDriver:start(resume_session_id, cb)
  local cmd = build_cmd(self._pcfg)
  util.log("spawn", cmd)

  self._rpc = jsonrpc_mod.new({
    cmd = cmd,
    cwd = self._opts.cwd,
    env = self._opts.env,
    request_timeout_ms = self._opts.request_timeout_ms,
    on_notification = function(method, params)
      self:_on_notification(method, params)
    end,
    on_request = function(method, params, respond)
      self:_on_server_request(method, params, respond)
    end,
    on_stderr = function(line)
      if self._opts.on_stderr then
        self._opts.on_stderr(line)
      end
    end,
    on_exit = function(code, signal)
      local turn_cb = self._active_turn_cb
      self._active_turn_cb = nil
      self._active_turn_id = nil
      if turn_cb then
        turn_cb({ message = string.format("codex exited (code=%d, signal=%d)", code, signal) }, nil)
      end
      if self._opts.on_exit then
        self._opts.on_exit(code, signal, false)
      end
    end,
  })

  local ok, err = self._rpc:start()
  if not ok then
    cb({ message = "Failed to start codex CLI: " .. tostring(err) }, nil)
    return
  end

  self._rpc:request("initialize", {
    clientInfo = {
      name = "buffer-chat",
      title = "buffer-chat.nvim",
      version = "0.2.0",
    },
    capabilities = {
      experimentalApi = true,
    },
  }, function(init_err)
    if init_err then
      cb(init_err, nil)
      return
    end
    self._rpc:notify("initialized", vim.empty_dict())

    local open_thread = function()
      local params = {
        cwd = self._opts.cwd,
        model = self._model,
        sandbox = self._sandbox,
        approvalPolicy = self._approval_policy,
      }
      local method = "thread/start"
      if type(resume_session_id) == "string" and resume_session_id ~= "" then
        method = "thread/resume"
        params.threadId = resume_session_id
      end
      self._rpc:request(method, params, function(thread_err, res)
        if thread_err then
          cb(thread_err, nil)
          return
        end
        local thread = type(res) == "table" and res.thread or nil
        if type(thread) == "table" and thread.id then
          self._thread_id = thread.id
        elseif resume_session_id then
          self._thread_id = resume_session_id
        end
        if type(res) == "table" then
          if res.model then
            self._model = res.model
          end
          if res.reasoningEffort then
            self._effort = res.reasoningEffort
          end
        end
        if method == "thread/resume" and type(thread) == "table" and type(thread.turns) == "table" then
          self:_replay_turns(thread.turns)
        end
        local cfg = self:_build_config_payload()
        cb(nil, {
          session_id = self._thread_id,
          title = type(thread) == "table" and thread.name or nil,
          models = cfg.models,
          config_options = cfg.config_options,
        })
        self:_refresh_skills(false)
      end)
    end

    -- Fetch available models best-effort before starting the thread.
    self._rpc:request("model/list", { includeHidden = false }, function(merr, mres)
      if not merr and type(mres) == "table" and type(mres.data) == "table" then
        self._raw_models = mres.data
      end
      open_thread()
    end)
  end)
end

---@param force_reload boolean
function CodexDriver:_refresh_skills(force_reload)
  if not self._rpc or not self._rpc:is_running() then
    return
  end
  local cwds = (self._opts.cwd and self._opts.cwd ~= "") and { self._opts.cwd } or nil
  self._rpc:request("skills/list", {
    cwds = cwds,
    forceReload = force_reload == true,
  }, function(err, res)
    if err or type(res) ~= "table" or type(res.data) ~= "table" then
      return
    end
    local skills = {}
    local seen = {}
    for _, entry in ipairs(res.data) do
      if type(entry) == "table" and type(entry.skills) == "table" then
        for _, s in ipairs(entry.skills) do
          if type(s) == "table" and s.enabled ~= false and type(s.name) == "string" and s.name ~= "" and not seen[s.name] then
            seen[s.name] = true
            local iface = type(s.interface) == "table" and s.interface or {}
            local desc = iface.shortDescription or s.shortDescription or s.description
            skills[#skills + 1] = {
              name = s.name,
              display_name = (type(iface.displayName) == "string" and iface.displayName ~= "") and iface.displayName or nil,
              description = (type(desc) == "string" and desc ~= "") and desc or nil,
              path = (type(s.path) == "string" and s.path ~= "") and s.path or nil,
              scope = (type(s.scope) == "string" and s.scope ~= "") and s.scope or nil,
              enabled = true,
            }
          end
        end
      end
    end
    self._skills = skills
    self:_emit({ type = "skills", skills = skills, loaded = true })
  end, 10000)
end

---@param turns table[]
function CodexDriver:_replay_turns(turns)
  for _, turn in ipairs(turns) do
    if type(turn) == "table" and type(turn.items) == "table" then
      for _, item in ipairs(turn.items) do
        self:_handle_item(item, true, true)
      end
    end
  end
end

---@return boolean
function CodexDriver:is_running()
  return self._rpc ~= nil and self._rpc:is_running()
end

---@return boolean
function CodexDriver:supports_resume()
  return true
end

---@param res any
---@param cwd string
---@return table[]
local function normalize_threads_list(res, cwd)
  local sessions = {}
  local data = type(res) == "table" and res.data or {}
  for _, t in ipairs(data or {}) do
    if type(t) == "table" and t.id then
      local ts = t.recencyAt or t.updatedAt or t.createdAt
      sessions[#sessions + 1] = {
        session_id = t.id,
        title = (t.name and t.name ~= "") and t.name or (t.preview and t.preview ~= "" and t.preview:gsub("[\r\n]+", " "):sub(1, 80) or t.id),
        cwd = t.cwd or cwd,
        updated_at = type(ts) == "number" and os.date("%Y-%m-%d %H:%M", ts) or nil,
      }
    end
  end
  return sessions
end

---@return boolean
function CodexDriver:supports_list_sessions()
  return true
end

---@param cwd string
---@param cb fun(err?: table, sessions?: table[])
function CodexDriver:list_sessions(cwd, cb)
  if not self:is_running() then
    cb({ message = "codex session is not running" }, nil)
    return
  end
  self._rpc:request("thread/list", { cwd = cwd, limit = 50 }, function(list_err, res)
    if list_err then
      cb(list_err, nil)
      return
    end
    cb(nil, normalize_threads_list(res, cwd))
  end, 15000)
end

---@param method string
---@param params table
function CodexDriver:_on_notification(method, params)
  if self._thread_id and params.threadId and params.threadId ~= self._thread_id then
    return
  end

  if method == "thread/started" and type(params.thread) == "table" then
    self._thread_id = params.thread.id or self._thread_id
    self:_emit({ type = "session", session_id = self._thread_id, title = params.thread.name })
  elseif method == "thread/name/updated" and params.threadName then
    self:_emit({ type = "session", title = params.threadName })
  elseif method == "item/agentMessage/delta" and type(params.delta) == "string" and params.delta ~= "" then
    if params.itemId then
      self._streamed_items[params.itemId] = true
    end
    self:_emit({ type = "assistant_delta", text = params.delta })
  elseif (method == "item/reasoning/summaryTextDelta" or method == "item/reasoning/textDelta")
    and type(params.delta) == "string" and params.delta ~= "" then
    if params.itemId then
      self._streamed_items[params.itemId] = true
    end
    self:_emit({ type = "thought_delta", text = params.delta })
  elseif (method == "item/commandExecution/outputDelta" or method == "item/fileChange/outputDelta")
    and params.itemId and type(params.delta) == "string" then
    self:_emit({
      type = "tool_call",
      id = params.itemId,
      append_output = params.delta,
    })
  elseif method == "item/mcpToolCall/progress" and params.itemId and params.message then
    self:_emit({
      type = "tool_call",
      id = params.itemId,
      append_output = tostring(params.message) .. "\n",
    })
  elseif method == "turn/diff/updated" and type(params.diff) == "string" and params.diff ~= "" then
    local tid = "turn_diff_" .. tostring(params.turnId or "current")
    self:_emit({
      type = "tool_call",
      id = tid,
      title = "Turn diff",
      tool_kind = "edit",
      status = "completed",
      content = {
        {
          type = "diff",
          path = "turn diff",
          diff = params.diff,
        },
      },
    })
  elseif method == "thread/compacted" then
    self:_emit({
      type = "notice",
      level = "info",
      tag = "compaction",
      text = "Context compacted",
    })
  elseif method == "item/started" and type(params.item) == "table" then
    self:_handle_item(params.item, false, false)
  elseif method == "item/completed" and type(params.item) == "table" then
    self:_handle_item(params.item, true, false)
  elseif method == "turn/plan/updated" and type(params.plan) == "table" then
    local entries = {}
    for _, step in ipairs(params.plan) do
      if type(step) == "table" and step.step then
        entries[#entries + 1] = {
          content = tostring(step.step),
          status = step.status == "inProgress" and "in_progress" or tostring(step.status or "pending"),
        }
      end
    end
    self:_emit({ type = "plan", entries = entries })
  elseif method == "skills/changed" then
    self:_refresh_skills(true)
  elseif method == "thread/tokenUsage/updated" and type(params.tokenUsage) == "table" then
    local tu = params.tokenUsage
    local used = type(tu.total) == "table" and tu.total.totalTokens or (type(tu.last) == "table" and tu.last.totalTokens or nil)
    self:_emit({
      type = "usage",
      used = used,
      size = tu.modelContextWindow,
    })
  elseif method == "error" and type(params.error) == "table" then
    local msg = tostring(params.error.message or "codex error")
    if params.willRetry then
      self:_emit({ type = "notice", level = "warn", text = "Retrying: " .. msg })
    else
      self._last_error_msg = msg
    end
  elseif method == "turn/completed" and type(params.turn) == "table" then
    local turn = params.turn
    if self._active_turn_id and turn.id and turn.id ~= self._active_turn_id then
      return
    end
    local cb = self._active_turn_cb
    self._active_turn_cb = nil
    self._active_turn_id = nil
    self._streamed_items = {}
    local last_err = self._last_error_msg
    self._last_error_msg = nil

    if not cb then
      return
    end
    if turn.status == "failed" then
      local msg = last_err
      if type(turn.error) == "table" and turn.error.message then
        msg = tostring(turn.error.message)
      end
      cb({ message = msg or "Turn failed" }, nil)
    elseif turn.status == "interrupted" then
      cb(nil, { stop_reason = "cancelled" })
    else
      cb(nil, { stop_reason = "end_turn" })
    end
  end
end

---@param item table
---@param completed boolean
---@param replayed boolean
function CodexDriver:_handle_item(item, completed, replayed)
  local itype = item.type
  if itype == "userMessage" then
    if replayed then
      local text = join_text_parts(item.content)
      if text ~= "" then
        self:_emit({ type = "user", text = text, replayed = true })
      end
    end
  elseif itype == "agentMessage" then
    if completed and not self._streamed_items[item.id] and type(item.text) == "string" and item.text ~= "" then
      self:_emit({ type = "assistant_delta", text = item.text })
    end
  elseif itype == "reasoning" then
    if completed and not self._streamed_items[item.id] then
      local text = join_text_parts(item.summary)
      if text == "" then
        text = join_text_parts(item.content)
      end
      if text ~= "" then
        self:_emit({ type = "thought_delta", text = text })
      end
    end
  elseif itype == "commandExecution" then
    self:_emit({
      type = "tool_call",
      id = item.id,
      title = tostring(item.command or "command"),
      tool_kind = "execute",
      status = normalize_status(item.status),
      exit_code = type(item.exitCode) == "number" and item.exitCode or nil,
      raw_input = { command = item.command, cwd = item.cwd },
      raw_output = item.aggregatedOutput,
      parent_id = item.parentItemId or item.parent_id,
    })
  elseif itype == "fileChange" then
    self:_emit({
      type = "tool_call",
      id = item.id,
      title = "File changes",
      tool_kind = "edit",
      status = normalize_status(item.status),
      content = file_changes_to_content(item.changes, self._opts.cwd),
      locations = file_changes_to_locations(item.changes, self._opts.cwd),
      parent_id = item.parentItemId or item.parent_id,
    })
  elseif itype == "mcpToolCall" then
    local title = tostring(item.server or "mcp") .. "." .. tostring(item.tool or "tool")
    self:_emit({
      type = "tool_call",
      id = item.id,
      title = title,
      tool_kind = "other",
      status = normalize_status(item.status),
      raw_input = item.arguments,
      raw_output = item.result or item.error,
      parent_id = item.parentItemId or item.parent_id,
    })
  elseif itype == "webSearch" then
    self:_emit({
      type = "tool_call",
      id = item.id,
      title = "web_search: " .. tostring(item.query or ""),
      tool_kind = "read",
      status = completed and "completed" or "in_progress",
      raw_input = item.action,
      raw_output = item.results,
      parent_id = item.parentItemId or item.parent_id,
    })
  elseif itype == "collabAgentToolCall" or itype == "subAgent" then
    local label = tostring(item.tool or item.name or "collab")
    if type(item.prompt) == "string" and item.prompt ~= "" then
      local p = item.prompt:gsub("[\r\n]+", " ")
      local cut, was_cut = util.truncate_chars(p, 50)
      label = label .. ": " .. (was_cut and (cut .. "...") or cut)
    end
    self:_emit({
      type = "tool_call",
      id = item.id,
      title = "agent " .. label,
      tool_kind = "other",
      status = normalize_status(item.status),
      raw_input = {
        tool = item.tool,
        prompt = item.prompt,
        senderThreadId = item.senderThreadId,
        receiverThreadIds = item.receiverThreadIds,
      },
      raw_output = item.agentsStates or item.result,
      parent_id = item.parentItemId or item.parent_id,
    })
  elseif itype == "contextCompaction" then
    if completed or replayed then
      self:_emit({
        type = "notice",
        level = "info",
        tag = "compaction",
        text = "Context compacted",
      })
    end
  elseif itype == "imageGeneration" or itype == "imageView" then
    self:_emit({
      type = "tool_call",
      id = item.id,
      title = itype == "imageView"
        and ("image_view " .. tostring(item.path and util.shorten_path(item.path, self._opts.cwd) or ""))
        or ("image_generation: " .. tostring(item.prompt or "")),
      tool_kind = "other",
      status = normalize_status(item.status),
      raw_input = item.prompt or item.path,
      raw_output = item.result,
      parent_id = item.parentItemId or item.parent_id,
    })
  elseif itype == "plan" and type(item.text) == "string" and item.text ~= "" then
    if completed or replayed then
      self:_emit({ type = "assistant_delta", text = item.text })
    end
  end
end

---@param method string
---@param params table
---@param respond fun(result: any, err?: table)
function CodexDriver:_on_server_request(method, params, respond)
  if method == "item/commandExecution/requestApproval" or method == "item/fileChange/requestApproval" then
    local is_cmd = method == "item/commandExecution/requestApproval"
    local title = is_cmd and ("Command: " .. tostring(params.command or params.itemId))
      or ("File change: " .. tostring(params.reason or params.itemId))
    local options = {
      { optionId = "accept", name = "Allow once", kind = "allow_once" },
    }
    if is_cmd and type(params.proposedExecpolicyAmendment) == "table" and #params.proposedExecpolicyAmendment > 0 then
      local parts = {}
      for _, tok in ipairs(params.proposedExecpolicyAmendment) do
        parts[#parts + 1] = tostring(tok)
      end
      options[#options + 1] = {
        optionId = "acceptWithExecpolicyAmendment",
        name = "Always allow: " .. table.concat(parts, " "),
        kind = "allow_always",
        _decision = {
          acceptWithExecpolicyAmendment = {
            execpolicy_amendment = params.proposedExecpolicyAmendment,
          },
        },
      }
    end
    if is_cmd and type(params.proposedNetworkPolicyAmendments) == "table" then
      for _, amendment in ipairs(params.proposedNetworkPolicyAmendments) do
        if type(amendment) == "table" and amendment.action == "allow" and type(amendment.host) == "string" and amendment.host ~= "" then
          options[#options + 1] = {
            optionId = "applyNetworkPolicyAmendment",
            name = "Always allow host: " .. amendment.host,
            kind = "allow_always",
            _decision = {
              applyNetworkPolicyAmendment = {
                network_policy_amendment = amendment,
              },
            },
          }
        end
      end
    end
    options[#options + 1] = { optionId = "acceptForSession", name = "Allow for session", kind = "allow_always" }
    options[#options + 1] = { optionId = "decline", name = "Decline", kind = "reject_once" }
    options[#options + 1] = { optionId = "cancel", name = "Cancel turn", kind = "reject_always" }
    self:_emit({
      type = "permission",
      tool_call = {
        toolCallId = params.itemId,
        title = title,
        rawInput = is_cmd and { command = params.command, cwd = params.cwd, reason = params.reason } or params,
      },
      options = options,
      respond = function(option)
        local decision = (option and (option._decision or option.optionId)) or "decline"
        respond({ decision = decision })
      end,
    })
    return
  end

  if method == "item/permissions/requestApproval" then
    local options = {
      { optionId = "turn", name = "Allow for turn", kind = "allow_once" },
      { optionId = "session", name = "Allow for session", kind = "allow_always" },
      { optionId = "decline", name = "Decline", kind = "reject_once" },
    }
    self:_emit({
      type = "permission",
      tool_call = {
        toolCallId = params.itemId,
        title = "Additional permissions: " .. tostring(params.reason or params.cwd or ""),
        rawInput = params.permissions,
      },
      options = options,
      respond = function(option)
        if option and (option.optionId == "turn" or option.optionId == "session") then
          respond({
            permissions = params.permissions or vim.empty_dict(),
            scope = option.optionId,
          })
        else
          respond({ permissions = vim.empty_dict() })
        end
      end,
    })
    return
  end

  if method == "item/tool/requestUserInput" and type(params.questions) == "table" then
    local questions = {}
    for i, q in ipairs(params.questions) do
      if type(q) == "table" then
        local opts = {}
        if type(q.options) == "table" then
          for _, o in ipairs(q.options) do
            if type(o) == "table" then
              opts[#opts + 1] = {
                label = tostring(o.label or o.value or ""),
                description = type(o.description) == "string" and o.description or nil,
                value = tostring(o.label or o.value or ""),
              }
            elseif type(o) == "string" then
              opts[#opts + 1] = { label = o, value = o }
            end
          end
        end
        questions[#questions + 1] = {
          id = tostring(q.id or ("q" .. tostring(i))),
          header = type(q.header) == "string" and q.header or nil,
          question = tostring(q.question or q.header or "Input requested"),
          options = opts,
          is_other = q.isOther == true,
        }
      end
    end
    self:_emit({
      type = "question",
      title = questions[1] and questions[1].question or "User input requested",
      questions = questions,
      respond = function(option)
        if not option or type(option.answers) ~= "table" then
          respond({ answers = vim.empty_dict() })
          return
        end
        local formatted = {}
        for qid, val in pairs(option.answers) do
          if type(val) == "table" then
            local list = {}
            for _, item in ipairs(val) do
              list[#list + 1] = tostring(item)
            end
            formatted[tostring(qid)] = { answers = list }
          else
            formatted[tostring(qid)] = { answers = { tostring(val) } }
          end
        end
        respond({ answers = formatted })
      end,
    })
    return
  end

  if method == "mcpServer/elicitation/request" then
    local options = {
      { optionId = "accept", name = "Accept", kind = "allow_once" },
      { optionId = "decline", name = "Decline", kind = "reject_once" },
      { optionId = "cancel", name = "Cancel", kind = "reject_always" },
    }
    self:_emit({
      type = "permission",
      tool_call = {
        toolCallId = params.requestId or params.serverName,
        title = "MCP elicitation (" .. tostring(params.serverName or "mcp") .. "): " .. tostring(params.message or ""),
        rawInput = params.requestedSchema,
      },
      options = options,
      respond = function(option)
        local action = (option and option.optionId) or "decline"
        respond({ action = action })
      end,
    })
    return
  end

  respond(nil, {
    code = -32601,
    message = "Client capability not supported by buffer-chat: " .. tostring(method),
  })
end

---@param text string
---@param cb fun(err?: table, res?: table)
function CodexDriver:send_prompt(text, cb)
  if not self._rpc or not self._thread_id then
    cb({ message = "codex thread is not ready" }, nil)
    return
  end
  self._active_turn_cb = cb
  self._streamed_items = {}
  self._last_error_msg = nil

  local input = { { type = "text", text = text } }
  for _, skill_input in ipairs(extract_skill_inputs(text, self._skills)) do
    input[#input + 1] = skill_input
  end

  local params = {
    threadId = self._thread_id,
    input = input,
    model = self._model,
    effort = self._effort,
    sandboxPolicy = self._sandbox_policy,
    approvalPolicy = self._approval_policy,
  }
  self._rpc:request("turn/start", params, function(err, res)
    if err then
      if self._active_turn_cb == cb then
        self._active_turn_cb = nil
        self._active_turn_id = nil
      end
      cb(err, nil)
      return
    end
    if type(res) == "table" and type(res.turn) == "table" and res.turn.id then
      self._active_turn_id = res.turn.id
    end
  end, 0)
end

function CodexDriver:cancel()
  if not self._rpc or not self._thread_id or not self._active_turn_id then
    return
  end
  self._rpc:request("turn/interrupt", {
    threadId = self._thread_id,
    turnId = self._active_turn_id,
  }, function() end, 5000)
end

function CodexDriver:stop()
  local cb = self._active_turn_cb
  self._active_turn_cb = nil
  self._active_turn_id = nil
  if self._rpc then
    local rpc = self._rpc
    self._rpc = nil
    rpc:stop()
  end
  if cb then
    cb(nil, { stop_reason = "cancelled" })
  end
end

---@param mode_id string
---@param cb? fun(err?: table)
function CodexDriver:set_mode(mode_id, cb)
  local preset = MODE_PRESETS[mode_id]
  if not preset then
    if cb then
      cb({ message = "unknown codex mode: " .. tostring(mode_id) })
    end
    return
  end
  self._mode = mode_id
  self._sandbox = preset.sandbox
  self._sandbox_policy = preset.sandbox_policy
  self._approval_policy = preset.approval_policy
  self:_emit(self:_build_config_payload())
  if cb then
    cb(nil)
  end
end

---@param model_id string
---@param cb? fun(err?: table)
function CodexDriver:set_model(model_id, cb)
  self._model = model_id
  self:_emit(self:_build_config_payload())
  if cb then
    cb(nil)
  end
end

---@param config_id string
---@param value any
---@param cb? fun(err?: table)
function CodexDriver:set_config_option(config_id, value, cb)
  if config_id == "mode" then
    self:set_mode(tostring(value), cb)
  elseif config_id == "model" then
    self:set_model(tostring(value), cb)
  elseif config_id == "thought_level" or config_id == "effort" then
    self._effort = tostring(value)
    self:_emit(self:_build_config_payload())
    if cb then
      cb(nil)
    end
  else
    if cb then
      cb({ message = "unsupported config option for codex: " .. tostring(config_id) })
    end
  end
end

---@param resolved table
---@param cwd string
---@param cb fun(err?: table, sessions?: table[])
function M.list_sessions(resolved, cwd, cb)
  local cmd = (type(resolved.cmd) == "table" and #resolved.cmd > 0) and resolved.cmd
    or build_cmd(resolved.provider_cfg or resolved)
  local rpc
  rpc = jsonrpc_mod.new({
    cmd = cmd,
    cwd = cwd,
    env = resolved.env,
    request_timeout_ms = 15000,
  })
  local ok, err = rpc:start()
  if not ok then
    cb({ message = "Failed to start codex CLI: " .. tostring(err) }, nil)
    return
  end
  rpc:request("initialize", {
    clientInfo = {
      name = "buffer-chat",
      title = "buffer-chat.nvim",
      version = "0.2.0",
    },
    capabilities = { experimentalApi = true },
  }, function(init_err)
    if init_err then
      rpc:stop()
      cb(init_err, nil)
      return
    end
    rpc:notify("initialized", vim.empty_dict())
    rpc:request("thread/list", { cwd = cwd, limit = 50 }, function(list_err, res)
      rpc:stop()
      if list_err then
        cb(list_err, nil)
        return
      end
      cb(nil, normalize_threads_list(res, cwd))
    end)
  end)
end

return M
