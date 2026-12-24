local jsonrpc_mod = require("buffer-chat.jsonrpc")
local util = require("buffer-chat.util")

local M = {}

local PROTOCOL_VERSION = 1

local DEFAULT_MODE = "auto"

local STEER_RETRY_MS = 100
local STEER_MAX_TRIES = 100

local DEFAULT_MODES = {
  { id = "default", name = "Default", description = "Ask before edits and commands, per your permission settings." },
  { id = "accept-edits", name = "Accept edits", description = "Approve file edits in the workspace without asking." },
  { id = "auto", name = "Auto", description = "Approve edits and safe commands; ask before irreversible actions." },
  { id = "plan", name = "Plan", description = "Plan carefully before executing a task." },
}

---@param cfg table
---@param override_cmd? string[]
---@return string[]
local function build_cmd(cfg, override_cmd)
  if type(override_cmd) == "table" and #override_cmd > 0 then
    return vim.deepcopy(override_cmd)
  end
  local is_custom = type(cfg.cmd) == "table" and #cfg.cmd > 0
  local cmd = is_custom and vim.deepcopy(cfg.cmd) or { "agy", "acp", "--stdio" }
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
    if type(cfg.add_dirs) == "table" then
      for _, dir in ipairs(cfg.add_dirs) do
        if type(dir) == "string" and dir ~= "" then
          cmd[#cmd + 1] = "--add-dir"
          cmd[#cmd + 1] = dir
        end
      end
    end
  end
  if type(cfg.args) == "table" then
    for _, arg in ipairs(cfg.args) do
      cmd[#cmd + 1] = tostring(arg)
    end
  end
  return cmd
end

---@param status? string
---@return string
local function normalize_status(status)
  local s = type(status) == "string" and status:lower() or ""
  if s == "completed" or s == "done" then
    return "completed"
  elseif s == "failed" or s == "error" or s == "cancelled" or s == "canceled" or s == "declined" then
    return "failed"
  elseif s == "in_progress" or s == "inprogress" or s == "running" or s == "active" then
    return "in_progress"
  end
  return "pending"
end

---@param content any
---@return string
local function extract_text_content(content)
  if type(content) == "string" then
    return content
  end
  if type(content) ~= "table" then
    return ""
  end
  if type(content.text) == "string" then
    return content.text
  end
  local parts = {}
  for _, item in ipairs(content) do
    if type(item) == "string" then
      parts[#parts + 1] = item
    elseif type(item) == "table" and type(item.text) == "string" then
      parts[#parts + 1] = item.text
    end
  end
  return table.concat(parts, "")
end

---@param locations any
---@param cwd? string
---@return table[]?
local function normalize_locations(locations, cwd)
  if type(locations) ~= "table" or #locations == 0 then
    return nil
  end
  local out = {}
  for _, loc in ipairs(locations) do
    if type(loc) == "table" and type(loc.path) == "string" and loc.path ~= "" then
      out[#out + 1] = {
        path = util.shorten_path(loc.path, cwd),
        line = tonumber(loc.line),
      }
    end
  end
  return #out > 0 and out or nil
end

---@param content any
---@param cwd? string
---@return table[]?
local function normalize_tool_content(content, cwd)
  if type(content) ~= "table" or #content == 0 then
    return nil
  end
  local out = {}
  for _, item in ipairs(content) do
    if type(item) == "table" then
      if item.type == "diff" then
        out[#out + 1] = {
          type = "diff",
          path = util.shorten_path(tostring(item.path or "file"), cwd),
          file = type(item.path) == "string" and item.path or nil,
          -- Without an old text, the new text is the whole file.
          whole = not util.has_cap(item.oldText),
          oldText = util.has_cap(item.oldText) and tostring(item.oldText) or "",
          newText = util.has_cap(item.newText) and tostring(item.newText) or "",
        }
      elseif item.type == "content" and type(item.content) == "table" and type(item.content.text) == "string" then
        out[#out + 1] = {
          type = "content",
          content = { type = "text", text = item.content.text },
        }
      elseif item.type == "terminal" then
        out[#out + 1] = item
      else
        out[#out + 1] = item
      end
    end
  end
  return #out > 0 and out or nil
end

---Build a diff from the input of agy's edit_file and write_file tools.
---@param input any
---@param cwd? string
---@return table[]?
local function edit_input_to_content(input, cwd)
  if type(input) ~= "table" or type(input.Path) ~= "string" then
    return nil
  end
  local item = { type = "diff", path = util.shorten_path(input.Path, cwd), file = input.Path }
  if type(input.Target) == "string" and type(input.Replacement) == "string" then
    item.oldText, item.newText = input.Target, input.Replacement
  elseif type(input.Content) == "string" then
    item.whole, item.oldText, item.newText = true, "", input.Content
  else
    return nil
  end
  return { item }
end

---@param cmds any
---@return table[]
local function normalize_commands(cmds)
  local out = {}
  if type(cmds) ~= "table" then
    return out
  end
  for _, c in ipairs(cmds) do
    if type(c) == "table" and type(c.name) == "string" and c.name ~= "" then
      local hint = nil
      if type(c.input) == "table" and type(c.input.hint) == "string" and c.input.hint ~= "" then
        hint = c.input.hint
      elseif type(c.argument_hint) == "string" and c.argument_hint ~= "" then
        hint = c.argument_hint
      elseif type(c.argumentHint) == "string" and c.argumentHint ~= "" then
        hint = c.argumentHint
      end
      out[#out + 1] = {
        name = c.name,
        description = (type(c.description) == "string" and c.description ~= "") and c.description or nil,
        argument_hint = hint,
        source = "acp",
        is_skill = c.is_skill == true,
      }
    elseif type(c) == "string" and c ~= "" then
      out[#out + 1] = {
        name = c,
        source = "acp",
        is_skill = false,
      }
    end
  end
  return out
end

---@param config_options table[]?
---@param modes table?
---@return table?
local function normalize_modes(modes, config_options)
  if type(modes) == "table" and type(modes.availableModes) == "table" and #modes.availableModes > 0 then
    return modes
  end
  for _, opt in ipairs(config_options or {}) do
    if type(opt) == "table" and (opt.category == "mode" or opt.id == "mode") and type(opt.options) == "table" then
      local avail = {}
      for _, o in ipairs(opt.options) do
        if type(o) == "table" and (o.value or o.id) then
          avail[#avail + 1] = {
            id = tostring(o.value or o.id),
            name = tostring(o.name or o.label or o.value or o.id),
            description = o.description,
          }
        end
      end
      if #avail > 0 then
        return {
          currentModeId = opt.currentValue or avail[1].id,
          availableModes = avail,
        }
      end
    end
  end
  return {
    currentModeId = DEFAULT_MODE,
    availableModes = vim.deepcopy(DEFAULT_MODES),
  }
end

---@param config_options table[]?
---@param id_or_cat string
---@return table?
local function find_config_option(config_options, id_or_cat)
  for _, opt in ipairs(config_options or {}) do
    if type(opt) == "table" and (opt.id == id_or_cat or opt.category == id_or_cat) then
      return opt
    end
  end
  return nil
end

---@param usage any
---@param extra? table
---@return table?
local function normalize_usage(usage, extra)
  if type(usage) ~= "table" then
    return nil
  end
  extra = type(extra) == "table" and extra or {}
  local input_tokens = tonumber(usage.inputTokens or usage.input_tokens or usage.promptTokens or usage.prompt_tokens)
  local output_tokens = tonumber(usage.outputTokens or usage.output_tokens or usage.completionTokens or usage.completion_tokens)
  local total = tonumber(usage.used or usage.totalTokens or usage.total_tokens)
  if not total and (input_tokens or output_tokens) then
    total = (input_tokens or 0) + (output_tokens or 0)
  end
  local size = tonumber(usage.size or usage.contextWindow or usage.context_window or usage.modelContextWindow or usage.model_context_window)
  local cost = nil
  if type(usage.cost) == "number" then
    cost = usage.cost
  elseif type(usage.cost) == "table" and type(usage.cost.amount) == "number" then
    cost = usage.cost.amount
  elseif type(usage.total_cost_usd) == "number" then
    cost = usage.total_cost_usd
  end
  local duration_ms = tonumber(extra.duration_ms or extra.durationMs or usage.duration_ms or usage.durationMs)
  return {
    type = "usage",
    used = total,
    size = size,
    cost = cost,
    duration_ms = duration_ms,
    input_tokens = input_tokens,
    output_tokens = output_tokens,
    cache_read_tokens = tonumber(usage.cachedReadTokens or usage.cache_read_tokens or usage.cacheReadInputTokens),
    cache_creation_tokens = tonumber(usage.cachedWriteTokens or usage.cache_creation_tokens or usage.cacheCreationInputTokens),
  }
end

---@param a string
---@param b string
---@return boolean
local function natural_less(a, b)
  local ia, ib = 1, 1
  local la, lb = #a, #b
  while ia <= la and ib <= lb do
    local da_s, da_e = a:find("^%d+", ia)
    local db_s, db_e = b:find("^%d+", ib)
    if da_s and db_s then
      local na = tonumber(a:sub(da_s, da_e)) or 0
      local nb = tonumber(b:sub(db_s, db_e)) or 0
      if na ~= nb then
        return na < nb
      end
      if (da_e - da_s) ~= (db_e - db_s) then
        return (da_e - da_s) < (db_e - db_s)
      end
      ia = da_e + 1
      ib = db_e + 1
    else
      local ca = a:byte(ia)
      local cb = b:byte(ib)
      if ca ~= cb then
        return ca < cb
      end
      ia = ia + 1
      ib = ib + 1
    end
  end
  return la < lb
end

---@param schema table
---@param message? string
---@return table[]
local function normalize_elicitation_schema(schema, message)
  local out = {}
  if type(schema) ~= "table" or type(schema.properties) ~= "table" then
    return out
  end

  local required_order = {}
  local required_set = {}
  if type(schema.required) == "table" then
    for idx, key in ipairs(schema.required) do
      if type(key) == "string" and key ~= "" then
        required_order[key] = idx
        required_set[key] = true
      end
    end
  end

  local keys = {}
  for k, v in pairs(schema.properties) do
    if type(k) == "string" and type(v) == "table" then
      keys[#keys + 1] = k
    end
  end

  local function sort_rank(k)
    local prop = schema.properties[k]
    if type(prop) == "table" then
      local explicit = tonumber(prop.propertyOrder or prop.order)
      if explicit then
        return 0, explicit, k
      end
    end
    if required_order[k] then
      return 1, required_order[k], k
    end
    for req_key, idx in pairs(required_order) do
      if k:sub(1, #req_key + 1) == (req_key .. "_") or k:sub(1, #req_key + 1) == (req_key .. "-") then
        return 1, idx + 0.5, k
      end
    end
    return 2, 0, k
  end

  table.sort(keys, function(a, b)
    local ga, ra = sort_rank(a)
    local gb, rb = sort_rank(b)
    if ga ~= gb then
      return ga < gb
    end
    if ra ~= rb then
      return ra < rb
    end
    return natural_less(a, b)
  end)

  ---@param list table
  ---@param opts table[]
  ---@return boolean is_other
  local function append_choice_branches(list, opts)
    local is_other = false
    for _, branch in ipairs(list) do
      if type(branch) == "table" then
        if branch.const ~= nil then
          opts[#opts + 1] = {
            label = tostring(branch.title or branch.label or branch.const),
            value = branch.const,
            description = (type(branch.description) == "string" and branch.description ~= "") and branch.description or nil,
          }
        elseif type(branch.enum) == "table" and #branch.enum == 1 then
          local v = branch.enum[1]
          opts[#opts + 1] = {
            label = tostring(branch.title or branch.label or v),
            value = v,
            description = (type(branch.description) == "string" and branch.description ~= "") and branch.description or nil,
          }
        elseif branch.type == "string" then
          is_other = true
        end
      end
    end
    return is_other
  end

  ---@param enum_list table
  ---@param enum_names? table
  ---@param opts table[]
  local function append_enum_options(enum_list, enum_names, opts)
    for i, v in ipairs(enum_list) do
      local lbl = (type(enum_names) == "table" and enum_names[i] ~= nil) and tostring(enum_names[i]) or tostring(v)
      opts[#opts + 1] = {
        label = lbl,
        value = v,
      }
    end
  end

  local only_one = (#keys == 1)
  for _, key in ipairs(keys) do
    local prop = schema.properties[key]
    local ftype = type(prop.type) == "string" and prop.type or nil
    local opts = {}
    local is_multi = false
    local is_other = false

    if ftype == "array" then
      is_multi = true
      local items = type(prop.items) == "table" and prop.items or {}
      if type(items.anyOf) == "table" then
        is_other = append_choice_branches(items.anyOf, opts) or is_other
      elseif type(items.oneOf) == "table" then
        is_other = append_choice_branches(items.oneOf, opts) or is_other
      elseif type(items.enum) == "table" then
        append_enum_options(items.enum, items.enumNames, opts)
      end
    elseif ftype == "boolean" then
      opts = {
        { label = "Yes (true)", value = true },
        { label = "No (false)", value = false },
      }
      if prop.default == false then
        opts = {
          { label = "No (false) (default)", value = false },
          { label = "Yes (true)", value = true },
        }
      elseif prop.default == true then
        opts[1].label = "Yes (true) (default)"
      end
    else
      if type(prop.oneOf) == "table" then
        is_other = append_choice_branches(prop.oneOf, opts) or is_other
      elseif type(prop.anyOf) == "table" then
        is_other = append_choice_branches(prop.anyOf, opts) or is_other
      elseif type(prop.enum) == "table" then
        append_enum_options(prop.enum, prop.enumNames, opts)
      end
    end

    local q_text = nil
    if type(prop.title) == "string" and prop.title ~= "" then
      q_text = prop.title
    elseif type(prop.description) == "string" and prop.description ~= "" then
      q_text = prop.description
    elseif only_one and type(message) == "string" and message ~= "" then
      q_text = message
    else
      q_text = key
    end

    local desc = (type(prop.description) == "string" and prop.description ~= "" and prop.description ~= q_text)
      and prop.description or nil

    out[#out + 1] = {
      id = key,
      header = (type(prop.title) == "string" and prop.title ~= "") and prop.title or nil,
      question = q_text,
      description = desc,
      options = opts,
      is_other = is_other,
      is_multi_select = is_multi,
      value_type = ftype,
      required = required_set[key] == true,
      default = prop.default,
      min_items = tonumber(prop.minItems),
      max_items = tonumber(prop.maxItems),
      minimum = tonumber(prop.minimum),
      maximum = tonumber(prop.maximum),
    }
  end

  return out
end

---@param raw any
---@return table[]
local function normalize_questions(raw)
  local out = {}
  if type(raw) ~= "table" then
    return out
  end
  for i, q in ipairs(raw) do
    if type(q) == "table" then
      local opts = {}
      if type(q.options) == "table" then
        for _, o in ipairs(q.options) do
          if type(o) == "table" then
            opts[#opts + 1] = {
              label = tostring(o.label or o.name or o.value or ""),
              value = o.value ~= nil and tostring(o.value) or nil,
              description = (type(o.description) == "string" and o.description ~= "") and o.description or nil,
            }
          elseif type(o) == "string" then
            opts[#opts + 1] = { label = o, value = o }
          end
        end
      end
      out[#out + 1] = {
        id = tostring(q.id or q.question or ("q" .. tostring(i))),
        header = (type(q.header) == "string" and q.header ~= "") and q.header or nil,
        question = tostring(q.question or q.header or ("Question " .. tostring(i))),
        options = opts,
        is_other = q.isOther == true or q.is_other == true,
        is_multi_select = q.isMultiSelect == true or q.is_multi_select == true or q.multiSelect == true,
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

---@return table
local function build_initialize_params()
  return {
    protocolVersion = PROTOCOL_VERSION,
    clientCapabilities = {
      elicitation = {
        form = vim.empty_dict(),
      },
    },
    clientInfo = { name = "buffer-chat", version = "0.1.0" },
  }
end

---@param list_res any
---@param cwd string
---@return table[]
local function normalize_sessions_list(list_res, cwd)
  local sessions = {}
  local raw_sessions = (type(list_res) == "table" and type(list_res.sessions) == "table") and list_res.sessions or {}
  for _, s in ipairs(raw_sessions) do
    if type(s) == "table" and type(s.sessionId) == "string" and s.sessionId ~= "" then
      local updated = s.updatedAt or s.updated_at or ""
      if type(updated) == "string" then
        updated = updated:gsub("T", " "):gsub("Z$", ""):sub(1, 16)
      else
        updated = ""
      end
      sessions[#sessions + 1] = {
        session_id = s.sessionId,
        title = (type(s.title) == "string" and s.title ~= "") and s.title or s.sessionId,
        cwd = s.cwd or cwd,
        updated_at = updated,
      }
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

---@param client buffer_chat.JsonRpcClient
---@param capabilities table
---@param cwd string
---@param ttl_ms? integer
---@return table
local function create_warm_client(client, capabilities, cwd, ttl_ms)
  local closed = false
  local adopted = false
  local timer = nil

  local function clear_timer()
    if timer then
      local t = timer
      timer = nil
      pcall(function()
        t:stop()
        t:close()
      end)
    end
  end

  local handle
  handle = {
    adapter = "agy",
    cwd = cwd,
    is_running = function()
      return not closed and not adopted and client:is_running()
    end,
    adopt = function()
      if closed or adopted then
        return nil
      end
      clear_timer()
      adopted = true
      if not client:is_running() then
        closed = true
        return nil
      end
      return {
        client = client,
        capabilities = capabilities,
      }
    end,
    discard = function()
      if closed or adopted then
        return
      end
      closed = true
      clear_timer()
      client:set_handlers({
        on_notification = false,
        on_request = false,
        on_stderr = false,
        on_exit = false,
      })
      client:stop()
    end,
  }

  client:set_handlers({
    on_exit = function()
      if not adopted then
        closed = true
        clear_timer()
      end
    end,
  })

  if ttl_ms and ttl_ms > 0 then
    timer = vim.uv.new_timer()
    if timer then
      timer:start(ttl_ms, 0, function()
        vim.schedule(function()
          handle:discard()
        end)
      end)
    end
  end

  return handle
end

---@param pcfg table
---@param cmd? string[]
---@return string?
local function resolve_agy_settings_path(pcfg, cmd)
  if type(pcfg) == "table" and type(pcfg.settings_path) == "string" and pcfg.settings_path ~= "" then
    return vim.fn.expand(pcfg.settings_path)
  end
  local gemini_dir = ".gemini"
  local app_data_dir = "antigravity-cli"
  local cli_dir_name = nil

  local function scan_args(list)
    if type(list) ~= "table" then
      return
    end
    local i = 1
    while i <= #list do
      local a = tostring(list[i] or "")
      local k, v = a:match("^(%-%-[%w_%-]+)=(.+)$")
      if not k then
        k = a
        v = list[i + 1] and tostring(list[i + 1]) or nil
      end
      if k == "--gemini-dir" or k == "--gemini_dir" then
        if v and v ~= "" then
          gemini_dir = v
        end
        if not a:find("=", 1, true) then
          i = i + 1
        end
      elseif k == "--app-data-dir" or k == "--app_data_dir" then
        if v and v ~= "" then
          app_data_dir = v
        end
        if not a:find("=", 1, true) then
          i = i + 1
        end
      elseif k == "--cli_dir_name" or k == "--cli-dir-name" then
        if v and v ~= "" then
          cli_dir_name = v
        end
        if not a:find("=", 1, true) then
          i = i + 1
        end
      end
      i = i + 1
    end
  end

  scan_args(cmd)
  scan_args(type(pcfg) == "table" and pcfg.args or nil)

  local home = (vim.uv and vim.uv.os_homedir and vim.uv.os_homedir()) or vim.env.HOME
  if type(home) ~= "string" or home == "" then
    return nil
  end
  local base = gemini_dir:sub(1, 1) == "/" and gemini_dir or (home:gsub("/+$", "") .. "/" .. gemini_dir)
  local app_base = app_data_dir:sub(1, 1) == "/" and app_data_dir or (base:gsub("/+$", "") .. "/" .. app_data_dir)
  if cli_dir_name and cli_dir_name ~= "" then
    app_base = app_base:gsub("/+$", "") .. "/" .. cli_dir_name
  end
  return app_base:gsub("/+$", "") .. "/settings.json"
end

---@param path? string
---@param cwd? string
---@return string?
local function resolve_abs_path(path, cwd)
  if type(path) ~= "string" then
    return nil
  end
  local p = vim.trim(path)
  if p == "" or p:find("[\r\n%(%)]") then
    return nil
  end
  if p:sub(1, 2) == "~/" or p == "~" then
    p = vim.fn.expand(p)
  elseif p:sub(1, 1) ~= "/" and type(cwd) == "string" and cwd ~= "" then
    p = cwd:gsub("/+$", "") .. "/" .. p:gsub("^%./", "")
  end
  if #p > 1 then
    p = p:gsub("/+$", "")
  end
  return p
end

---@param raw_url? string
---@param keep_localhost_port boolean
---@return string?
local function extract_url_host(raw_url, keep_localhost_port)
  if type(raw_url) ~= "string" then
    return nil
  end
  local u = vim.trim(raw_url)
  if u == "" or u:find("[\r\n%(%)%s]") then
    return nil
  end
  local authority = u:match("^[%a][%w+.-]*://([^/%?#]+)") or u:match("^([^/%?#]+)")
  if not authority or authority == "" then
    return nil
  end
  authority = authority:gsub("^.-@", "")
  local host_only = authority:gsub(":%d+$", "")
  if host_only == "" then
    return nil
  end
  if keep_localhost_port and (host_only == "localhost" or host_only == "127.0.0.1") then
    return authority
  end
  return host_only
end

---@param tc table
---@param cwd? string
---@return string? rule
---@return string? session_key
local function derive_agy_permission_rule(tc, cwd)
  if type(tc) ~= "table" then
    return nil, nil
  end
  local raw_in = type(tc.rawInput) == "table" and tc.rawInput or (type(tc.args) == "table" and tc.args or {})
  local tname = type(tc.name) == "string" and tc.name or ""
  local tkind = type(tc.kind) == "string" and tc.kind or ""
  local loc_path = type(tc.locations) == "table" and type(tc.locations[1]) == "table" and tc.locations[1].path or nil

  local rule = nil

  -- 1. MCP tool
  if tkind == "mcp" or tname:match("^mcp__") or tname:match("^mcp_") or type(raw_in.ServerName) == "string" then
    local target = nil
    if type(raw_in.ServerName) == "string" and raw_in.ServerName ~= "" and type(raw_in.ToolName) == "string" and raw_in.ToolName ~= "" then
      target = raw_in.ServerName .. "/" .. raw_in.ToolName
    else
      local srv, tl = tname:match("^mcp__([^_]+)__(.+)$")
      if not srv then
        srv, tl = tname:match("^mcp_([^_]+)_(.+)$")
      end
      if srv and tl then
        target = srv .. "/" .. tl
      elseif tkind == "mcp" and tname ~= "" then
        target = tname:find("/", 1, true) and tname or tname:gsub("%.", "/", 1)
      end
    end
    if target and not target:find("[\r\n%(%)%s]") then
      rule = "mcp(" .. target .. ")"
    end
  end

  -- 2. Shell command
  if not rule and (tkind == "execute" or tname == "run_command" or type(raw_in.CommandLine) == "string" or type(raw_in.command) == "string") then
    local cmd_str = raw_in.CommandLine or raw_in.command
    if type(cmd_str) ~= "string" and type(tc.title) == "string" then
      cmd_str = tc.title:gsub("^run_command:%s*", ""):gsub("^Command:%s*", ""):gsub("^Bash:%s*", "")
    end
    local prefix = util.extract_command_prefix(cmd_str)
    if prefix then
      rule = "command(" .. prefix .. ")"
    end
  end

  -- 3. Web / Browser URL
  if not rule and (
    tname == "read_url_content"
    or tname == "read_url"
    or tname == "fetch_url"
    or tname == "open_browser_url"
    or tname == "execute_url"
    or type(raw_in.Url) == "string"
    or type(raw_in.url) == "string"
  ) then
    local url_str = raw_in.Url or raw_in.url
    local is_exec = (tname == "open_browser_url" or tname == "execute_url")
    local host = extract_url_host(url_str, is_exec)
    if host then
      rule = (is_exec and "execute_url(" or "read_url(") .. host .. ")"
    end
  end

  -- 4. File write / edit
  if not rule and (
    tkind == "edit"
    or tname == "write_file"
    or tname == "edit_file"
    or tname == "write_to_file"
    or tname == "replace_file_content"
    or tname == "multi_replace_file_content"
  ) then
    local p = raw_in.Path or raw_in.path or raw_in.file_path or raw_in.TargetFile or loc_path
    local abs = resolve_abs_path(p, cwd)
    if abs then
      rule = "write_file(" .. abs .. ")"
    end
  end

  -- 5. File read
  if not rule and (
    tkind == "read"
    or tname == "read_file"
    or tname == "view_file"
    or tname == "view_file_outline"
    or tname == "view_code_item"
    or tname == "list_dir"
    or tname == "find_by_name"
    or tname == "grep_search"
  ) then
    local p = raw_in.Path or raw_in.path or raw_in.file_path or raw_in.AbsolutePath or raw_in.DirectoryPath or raw_in.SearchPath or loc_path
    local abs = resolve_abs_path(p, cwd)
    if abs then
      rule = "read_file(" .. abs .. ")"
    end
  end

  local session_key = rule
  if not session_key then
    if tname ~= "" then
      session_key = "tool:" .. tname
    elseif type(tc.title) == "string" and tc.title ~= "" then
      session_key = "title:" .. tc.title
    end
  end
  return rule, session_key
end

---@param settings_path? string
---@param rule string
---@return boolean ok
---@return string? err
local function persist_agy_allow_rule(settings_path, rule)
  if type(settings_path) ~= "string" or settings_path == "" then
    return false, "could not resolve agy settings.json path"
  end

  local data = vim.empty_dict()
  if vim.fn.filereadable(settings_path) == 1 then
    local ok_read, lines = pcall(vim.fn.readfile, settings_path)
    if not ok_read or type(lines) ~= "table" then
      return false, "failed to read " .. settings_path
    end
    local raw = vim.trim(table.concat(lines, "\n"))
    if raw ~= "" then
      local ok_dec, decoded = pcall(vim.json.decode, raw)
      if not ok_dec or type(decoded) ~= "table" or (next(decoded) ~= nil and vim.islist(decoded)) then
        return false, "invalid JSON object in " .. settings_path
      end
      data = decoded
    end
  end

  if data.permissions == nil then
    data.permissions = vim.empty_dict()
  elseif type(data.permissions) ~= "table" or (next(data.permissions) ~= nil and vim.islist(data.permissions)) then
    return false, "permissions field in " .. settings_path .. " is not an object"
  end

  if data.permissions.allow == nil then
    data.permissions.allow = {}
  elseif type(data.permissions.allow) ~= "table" then
    return false, "permissions.allow in " .. settings_path .. " is not an array"
  end

  for _, existing in ipairs(data.permissions.allow) do
    if existing == rule then
      return true, nil
    end
  end
  data.permissions.allow[#data.permissions.allow + 1] = rule

  local encoded = util.pretty_json(data) .. "\n"
  local dir = vim.fn.fnamemodify(settings_path, ":h")
  if dir and dir ~= "" and vim.fn.isdirectory(dir) == 0 then
    local ok_mk, mk_err = pcall(vim.fn.mkdir, dir, "p")
    if not ok_mk then
      return false, "failed to create directory " .. dir .. ": " .. tostring(mk_err)
    end
  end

  local tmp_path = string.format("%s.tmp.%d.%d", settings_path, vim.fn.getpid(), vim.uv.hrtime())
  local f, open_err = io.open(tmp_path, "wb")
  if not f then
    return false, "failed to open temp file: " .. tostring(open_err)
  end
  local ok_write, write_err = f:write(encoded)
  f:close()
  if not ok_write then
    pcall(vim.uv.fs_unlink, tmp_path)
    return false, "failed to write temp file: " .. tostring(write_err)
  end
  pcall(vim.uv.fs_chmod, tmp_path, tonumber("600", 8))
  local ok_ren, ren_err = vim.uv.fs_rename(tmp_path, settings_path)
  if not ok_ren then
    pcall(vim.uv.fs_unlink, tmp_path)
    return false, "failed to replace " .. settings_path .. ": " .. tostring(ren_err)
  end
  return true, nil
end

---@class buffer_chat.AgyDriver
local AgyDriver = {}
AgyDriver.__index = AgyDriver

---@param opts table
---@return buffer_chat.AgyDriver
function M.new(opts)
  local pcfg = opts.provider_cfg or {}
  local bin = (type(opts.cmd) == "table" and opts.cmd[1]) or "agy"
  return setmetatable({
    _opts = opts,
    _pcfg = pcfg,
    _client = nil,
    _warm_client = opts.warm_client,
    _session_id = nil,
    _capabilities = {},
    _modes = nil,
    _models = nil,
    _config_options = {},
    _available_models = vim.deepcopy(cached_models[bin] or {}),
    _state = {
      mode = pcfg.mode or pcfg.initial_mode,
      model = pcfg.model,
      effort = pcfg.effort,
    },
    _always_allowed_rules = {},
    _loading_session = false,
    _stopping = false,
    _turn_cb = nil,
    _open_prompts = 0,
    _steer_ids = {},
    _refused_steers = {},
    _open_requests = 0,
    _cancelling = false,
    _last_chunk = nil,
  }, AgyDriver)
end

---@return table?
function AgyDriver:_build_models()
  if type(self._models) == "table" and type(self._models.availableModels) == "table" and #self._models.availableModels > 0 then
    return self._models
  end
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

---@return boolean
function AgyDriver:is_running()
  return self._client ~= nil and self._client:is_running()
end

---@return boolean
function AgyDriver:supports_resume()
  return true
end

---@return boolean
function AgyDriver:supports_list_sessions()
  return true
end

---@param cwd string
---@param cb fun(err?: table, sessions?: table[])
function AgyDriver:list_sessions(cwd, cb)
  if not self:is_running() then
    cb({ message = "agy ACP session is not running" }, nil)
    return
  end
  self._client:request("session/list", { cwd = cwd }, function(list_err, list_res)
    if list_err then
      cb(list_err, nil)
      return
    end
    cb(nil, normalize_sessions_list(list_res, cwd))
  end, 15000)
end

---@param result table
function AgyDriver:_apply_session_state(result)
  if type(result) ~= "table" then
    return
  end
  if type(result.sessionId) == "string" and result.sessionId ~= "" then
    self._session_id = result.sessionId
  end
  if type(result.configOptions) == "table" then
    self._config_options = result.configOptions
  end
  if type(result.models) == "table" then
    self._models = result.models
    if type(result.models.currentModelId) == "string" and result.models.currentModelId ~= "" then
      self._state.model = result.models.currentModelId
    end
  end
  if type(result.modes) == "table" then
    self._modes = normalize_modes(result.modes, self._config_options)
    if type(self._modes.currentModeId) == "string" and self._modes.currentModeId ~= "" then
      self._state.mode = self._modes.currentModeId
    end
  elseif #self._config_options > 0 then
    self._modes = normalize_modes(nil, self._config_options)
  end
end

---The CLI does not say when it picks up a mid-turn message; the start of the next step is the closest sign.
---@param kind? string
---@param update table
function AgyDriver:_track_steers(kind, update)
  local chunk
  if kind == "agent_message_chunk" then
    chunk = "message:" .. tostring(update.messageId)
  elseif kind == "agent_thought_chunk" then
    chunk = "thought"
  elseif kind == "tool_call" then
    chunk = "tool:" .. tostring(update.toolCallId or update.id)
  else
    return
  end
  if chunk ~= self._last_chunk and #self._steer_ids > 0 then
    local ids = self._steer_ids
    self._steer_ids = {}
    for _, id in ipairs(ids) do
      self:_emit({ type = "steer_applied", id = id })
    end
  end
  self._last_chunk = chunk
end

---@param method string
---@param params table
function AgyDriver:_on_notification(method, params)
  if method ~= "session/update" then
    util.log("acp_notif_ignored", method)
    return
  end
  local update = type(params.update) == "table" and params.update or params
  local kind = update.sessionUpdate or update.type
  self:_track_steers(kind, update)

  if kind == "agent_message_chunk" then
    local text = extract_text_content(update.content)
    if text ~= "" then
      self:_emit({ type = "assistant_delta", text = text })
    end
  elseif kind == "agent_thought_chunk" then
    local text = extract_text_content(update.content)
    if text ~= "" then
      self:_emit({ type = "thought_delta", text = text })
    end
  elseif kind == "user_message_chunk" then
    local text = extract_text_content(update.content)
    if text ~= "" then
      self:_emit({ type = "user", text = text, replayed = self._loading_session })
    end
  elseif kind == "tool_call" or kind == "tool_call_update" then
    local id = update.toolCallId or update.id
    if id ~= nil then
      local meta = type(update._meta) == "table" and update._meta or {}
      local parent_id = update.parentToolCallId or update.parentId or meta.parentToolCallId
      self:_emit({
        type = "tool_call",
        id = tostring(id),
        title = update.title and tostring(update.title) or nil,
        tool_kind = type(update.kind) == "string" and update.kind or nil,
        status = update.status and normalize_status(update.status) or nil,
        raw_input = update.rawInput,
        raw_output = update.rawOutput,
        content = normalize_tool_content(update.content, self._opts.cwd),
        locations = normalize_locations(update.locations, self._opts.cwd),
        parent_id = type(parent_id) == "string" and parent_id ~= "" and parent_id or nil,
      })
    end
  elseif kind == "plan" and type(update.entries) == "table" then
    local entries = {}
    for _, entry in ipairs(update.entries) do
      if type(entry) == "table" and (entry.content or entry.title) then
        entries[#entries + 1] = {
          content = tostring(entry.content or entry.title),
          status = normalize_status(entry.status),
        }
      end
    end
    self:_emit({ type = "plan", entries = entries })
  elseif kind == "available_commands_update" then
    local cmds = normalize_commands(update.availableCommands or update.commands)
    self:_emit({ type = "commands", commands = cmds })
  elseif kind == "config_option_update" then
    if type(update.configOptions) == "table" then
      self._config_options = update.configOptions
      self._modes = normalize_modes(self._modes, self._config_options)
      self:_emit({
        type = "config",
        modes = self._modes,
        config_options = self._config_options,
      })
    end
  elseif kind == "current_mode_update" then
    local mode_id = update.currentModeId or update.modeId
    if type(mode_id) == "string" and mode_id ~= "" then
      self._state.mode = mode_id
      self._modes = normalize_modes(self._modes, self._config_options)
      self._modes.currentModeId = mode_id
      local opt = find_config_option(self._config_options, "mode")
      if opt then
        opt.currentValue = mode_id
      end
      self:_emit({
        type = "config",
        modes = self._modes,
        config_options = self._config_options,
      })
    end
  elseif kind == "usage_update" then
    local ev = normalize_usage(update.usage or update, update)
    if ev then
      self:_emit(ev)
    end
  elseif kind == "session_info_update" then
    if type(update.title) == "string" and update.title ~= "" then
      self:_emit({ type = "session", session_id = self._session_id, title = update.title })
    end
  end
end

---@param method string
---@param params table
---@param respond fun(result: any, err?: table)
function AgyDriver:_on_request(method, params, respond)
  if method == "session/request_permission" then
    local tc = type(params.toolCall) == "table" and params.toolCall or {}
    local options = type(params.options) == "table" and params.options or {}
    local raw_questions = params.questions
    if type(raw_questions) ~= "table" and type(tc.rawInput) == "table" then
      raw_questions = tc.rawInput.questions
    end
    local is_question = type(raw_questions) == "table" and #raw_questions > 0
      and (tc.kind == "question" or tc.name == "ask_question" or tc.title == "ask_question" or params.questions ~= nil)

    if is_question then
      self:_emit({
        type = "question",
        title = tc.title or "User input requested",
        questions = normalize_questions(raw_questions),
        options = options,
        respond = function(choice)
          if not choice then
            respond({ outcome = { outcome = "cancelled" } })
            return
          end
          if type(choice.optionId) == "string" and choice.optionId ~= "answer" then
            respond({
              outcome = {
                outcome = "selected",
                optionId = choice.optionId,
              },
            })
            return
          end
          respond({
            outcome = {
              outcome = "selected",
              optionId = options[1] and options[1].optionId or "answer",
              answers = choice.answers,
            },
          })
        end,
      })
      return
    end

    local out_options = {}
    local allow_once_idx = nil
    local allow_once_opt = nil
    local has_allow_always = false
    for idx, opt in ipairs(options) do
      out_options[idx] = opt
      if type(opt) == "table" then
        if opt.kind == "allow_always" then
          has_allow_always = true
        elseif not allow_once_opt and (opt.kind == "allow_once" or opt.optionId == "allow" or opt.optionId == "allow_once") then
          allow_once_idx = idx
          allow_once_opt = opt
        end
      end
    end

    local rule, session_key = derive_agy_permission_rule(tc, self._opts.cwd)
    if allow_once_opt and session_key and self._always_allowed_rules[session_key] then
      respond({
        outcome = {
          outcome = "selected",
          optionId = allow_once_opt.optionId,
        },
      })
      return
    end

    if not has_allow_always and allow_once_opt then
      local synthetic = {
        optionId = "allow_always",
        name = rule and ("Always allow: " .. rule) or "Always allow (session)",
        kind = "allow_always",
        _agy_allow_once_id = allow_once_opt.optionId,
        _agy_rule = rule,
        _agy_session_key = session_key,
      }
      table.insert(out_options, (allow_once_idx or 1) + 1, synthetic)
    end

    self:_emit({
      type = "permission",
      tool_call = vim.tbl_extend("force", tc, {
        content = normalize_tool_content(tc.content, self._opts.cwd) or edit_input_to_content(tc.rawInput, self._opts.cwd),
      }),
      options = out_options,
      respond = function(option)
        if not option then
          respond({ outcome = { outcome = "cancelled" } })
          return
        end
        if option._agy_allow_once_id then
          if option._agy_session_key then
            self._always_allowed_rules[option._agy_session_key] = true
          end
          if option._agy_rule then
            local settings_path = resolve_agy_settings_path(self._pcfg, self._opts.cmd)
            local ok_save, save_err = persist_agy_allow_rule(settings_path, option._agy_rule)
            if ok_save then
              util.log("agy_permission_saved", { path = settings_path, rule = option._agy_rule })
            else
              self:_emit({
                type = "notice",
                level = "warn",
                text = "Allowed for this session, but failed to sync rule to agy settings: " .. tostring(save_err),
              })
            end
          end
          respond({
            outcome = {
              outcome = "selected",
              optionId = option._agy_allow_once_id,
            },
          })
          return
        end
        respond({
          outcome = {
            outcome = "selected",
            optionId = option.optionId,
          },
        })
      end,
    })
    return
  end

  if method == "elicitation/create" or method == "session/elicitation" then
    local mode = type(params.mode) == "string" and params.mode or "form"
    if mode ~= "form" then
      respond(nil, { code = -32602, message = "Unsupported elicitation mode: " .. tostring(mode) })
      return
    end
    local schema = type(params.requestedSchema) == "table" and params.requestedSchema
      or (type(params.requested_schema) == "table" and params.requested_schema or nil)
    local questions = schema and normalize_elicitation_schema(schema, params.message) or normalize_questions(params.questions or {})
    local title = (type(params.message) == "string" and params.message ~= "") and params.message
      or (type(params.title) == "string" and params.title ~= "") and params.title
      or "User input requested"
    self:_emit({
      type = "question",
      title = title,
      questions = questions,
      is_elicitation = true,
      respond = function(choice)
        if not choice then
          respond({ action = "cancel" })
          return
        end
        if choice.action == "decline" or choice.optionId == "decline" or choice.optionId == "reject" then
          respond({ action = "decline" })
          return
        end
        local content = type(choice.answers) == "table" and choice.answers or vim.empty_dict()
        if next(content) == nil then
          content = vim.empty_dict()
        end
        respond({
          action = "accept",
          content = content,
        })
      end,
    })
    return
  end

  if method == "session/request_user_input" or method == "user/ask_question" or method == "ask_question" then
    local questions = normalize_questions(params.questions or {})
    self:_emit({
      type = "question",
      title = params.title or "User input requested",
      questions = questions,
      respond = function(choice)
        if not choice then
          respond({ cancelled = true, answers = vim.empty_dict() })
          return
        end
        respond({ answers = choice.answers or vim.empty_dict() })
      end,
    })
    return
  end

  respond(nil, { code = -32601, message = "Unsupported client method: " .. tostring(method) })
end

---@param desired table
---@param done fun()
function AgyDriver:_apply_initial_overrides(desired, done)
  local steps = {}
  if type(desired.mode) == "string" and desired.mode ~= "" then
    local cur_mode = self._modes and self._modes.currentModeId
    if desired.mode ~= cur_mode then
      steps[#steps + 1] = function(next_step)
        self:set_mode(desired.mode, function()
          next_step()
        end)
      end
    end
  end
  if type(desired.model) == "string" and desired.model ~= "" then
    local cur_model = self._models and self._models.currentModelId
    if desired.model ~= cur_model then
      steps[#steps + 1] = function(next_step)
        self:set_model(desired.model, function()
          next_step()
        end)
      end
    end
  end
  if type(desired.effort) == "string" and desired.effort ~= "" then
    local opt = find_config_option(self._config_options, "thought_level")
    if opt and desired.effort ~= opt.currentValue then
      steps[#steps + 1] = function(next_step)
        self:set_config_option("thought_level", desired.effort, function()
          next_step()
        end)
      end
    end
  end

  local function run(idx)
    if idx > #steps then
      done()
      return
    end
    steps[idx](function()
      run(idx + 1)
    end)
  end
  run(1)
end

---@return table
function AgyDriver:_client_handlers()
  return {
    request_timeout_ms = self._opts.request_timeout_ms,
    on_notification = function(method, params)
      self:_on_notification(method, params)
    end,
    on_request = function(method, params, respond)
      self._open_requests = self._open_requests + 1
      local answered = false
      self:_on_request(method, params, function(result, err)
        if not answered then
          answered = true
          self._open_requests = math.max(0, self._open_requests - 1)
        end
        respond(result, err)
      end)
    end,
    on_stderr = function(line)
      if self._opts.on_stderr then
        self._opts.on_stderr(line)
      end
    end,
    on_exit = function(code, signal)
      local was_stopping = self._stopping
      self._client = nil
      self._stopping = false
      if not was_stopping and self._opts.on_exit then
        self._opts.on_exit(code, signal, false)
      end
    end,
  }
end

---@param resume_session_id? string
---@param cb fun(err?: table, info?: table)
function AgyDriver:_open_session(resume_session_id, cb)
  local client = self._client
  if not client or not client:is_running() then
    cb({ message = "agy ACP session is not running" }, nil)
    return
  end

  local desired = {
    mode = self._state.mode,
    model = self._state.model,
    effort = self._state.effort,
  }

  local is_resume = type(resume_session_id) == "string" and resume_session_id ~= ""
  if not is_resume and (type(desired.mode) ~= "string" or desired.mode == "") then
    desired.mode = DEFAULT_MODE
  end
  local method = "session/new"
  local params = {
    cwd = self._opts.cwd,
    mcpServers = {},
  }
  if is_resume then
    self._session_id = resume_session_id
    local sc = self._capabilities.sessionCapabilities or self._capabilities.session_capabilities or {}
    if self._capabilities.loadSession or self._capabilities.load_session or sc.load then
      method = "session/load"
      params = {
        sessionId = resume_session_id,
        cwd = self._opts.cwd,
        mcpServers = {},
      }
      self._loading_session = true
    else
      method = "session/resume"
      params = {
        sessionId = resume_session_id,
        cwd = self._opts.cwd,
        mcpServers = {},
      }
    end
  end

  client:request(method, params, function(sess_err, sess_res)
    self._loading_session = false
    if sess_err then
      cb(sess_err, nil)
      return
    end
    self:_apply_session_state(sess_res or {})
    self:_apply_initial_overrides(desired, function()
      cb(nil, {
        session_id = self._session_id,
        modes = self._modes,
        models = self:_build_models(),
        config_options = self._config_options,
      })
    end)
  end)
end

---@param resume_session_id? string
---@param cb fun(err?: table, info?: table)
function AgyDriver:start(resume_session_id, cb)
  if self._warm_client then
    local warm = self._warm_client
    self._warm_client = nil
    local adopted = warm:adopt()
    if adopted and adopted.client and adopted.client:is_running() then
      util.log("acp_reuse_warm_client", { cwd = self._opts.cwd, resume = resume_session_id })
      self._client = adopted.client
      self._capabilities = type(adopted.capabilities) == "table" and adopted.capabilities or {}
      self._stopping = false
      self._client:set_handlers(self:_client_handlers())
      self:_open_session(resume_session_id, cb)
      return
    end
  end

  local cmd = build_cmd(self._pcfg, self._opts.cmd)
  util.log("spawn", cmd)

  local handlers = self:_client_handlers()
  local client = jsonrpc_mod.new({
    cmd = cmd,
    cwd = self._opts.cwd,
    env = self._opts.env,
    jsonrpc_version = "2.0",
    request_timeout_ms = handlers.request_timeout_ms,
    on_notification = handlers.on_notification,
    on_request = handlers.on_request,
    on_stderr = handlers.on_stderr,
    on_exit = handlers.on_exit,
  })
  self._client = client
  self._stopping = false

  local ok, err = client:start()
  if not ok then
    self._client = nil
    cb({ message = "Failed to start agy ACP: " .. tostring(err) }, nil)
    return
  end

  client:request("initialize", build_initialize_params(), function(init_err, init_res)
    if init_err then
      cb(init_err, nil)
      return
    end
    if type(init_res) == "table" and type(init_res.agentCapabilities) == "table" then
      self._capabilities = init_res.agentCapabilities
    end
    self:_open_session(resume_session_id, cb)
  end)
end

---@param text string
---@param cb fun(err?: table, res?: table)
function AgyDriver:send_prompt(text, cb)
  if not self:is_running() or not self._session_id then
    cb({ message = "agy ACP session is not running" }, nil)
    return
  end
  self._turn_cb = cb
  self._open_prompts = 0
  self._steer_ids = {}
  self._refused_steers = {}
  self._open_requests = 0
  self._cancelling = false
  self._last_chunk = nil
  self:_request_prompt(text)
end

---@param err any
---@return boolean
local function is_waiting_for_answer(err)
  local msg = type(err) == "table" and err.message or err
  return type(msg) == "string" and msg:find("waiting for a permission or question answer", 1, true) ~= nil
end

---The CLI needs a moment to take in an answer and refuses messages until then.
---The refused message still counts as open, so it also goes out if the turn has ended meanwhile.
---@param steer { id: string, text: string, tries: integer }
function AgyDriver:_retry_steer(steer)
  local turn_cb = self._turn_cb
  self._refused_steers[steer.id] = steer
  local function resend()
    if self._turn_cb ~= turn_cb or self._refused_steers[steer.id] ~= steer or not self:is_running() then
      return
    end
    if self._open_requests > 0 then
      vim.defer_fn(resend, STEER_RETRY_MS)
      return
    end
    self._refused_steers[steer.id] = nil
    self._open_prompts = self._open_prompts - 1
    self._steer_ids[#self._steer_ids + 1] = steer.id
    self:_request_prompt(steer.text, steer)
  end
  vim.defer_fn(resend, STEER_RETRY_MS)
end

---A mid-turn prompt makes the CLI answer the earlier request at once while work goes on,
---so the turn ends only when no request is left open.
---@param text string
---@param steer? { id: string, text: string, tries: integer }
function AgyDriver:_request_prompt(text, steer)
  local turn_cb = self._turn_cb
  self._open_prompts = self._open_prompts + 1
  self._client:request("session/prompt", {
    sessionId = self._session_id,
    prompt = {
      { type = "text", text = text },
    },
  }, function(err, res)
    if self._turn_cb ~= turn_cb or not turn_cb then
      return
    end
    if err and steer then
      self._steer_ids = vim.tbl_filter(function(id)
        return id ~= steer.id
      end, self._steer_ids)
      steer.tries = steer.tries + 1
      if is_waiting_for_answer(err) and not self._cancelling and steer.tries < STEER_MAX_TRIES then
        self:_retry_steer(steer)
        return
      end
      self:_emit({ type = "steer_dropped", id = steer.id })
    end
    self._open_prompts = self._open_prompts - 1
    if not err and type(res) == "table" then
      local usage_ev = normalize_usage(res.usage, res)
      if usage_ev then
        self:_emit(usage_ev)
      end
    end
    if self._open_prompts > 0 then
      if err and not self._stopping and not self._cancelling then
        self:_emit({ type = "notice", level = "error", text = "Prompt failed: " .. tostring(err.message or err) })
      end
      return
    end
    self._turn_cb = nil
    self._steer_ids = {}
    if err and self._cancelling and is_waiting_for_answer(err) then
      turn_cb(nil, { stop_reason = "cancelled" })
      return
    end
    if err then
      turn_cb(err, nil)
      return
    end
    local reason = type(res) == "table" and (res.stopReason or res.stop_reason) or nil
    turn_cb(nil, { stop_reason = reason or "end_turn" })
  end, 0)
end

---@return boolean
function AgyDriver:steer_needs_answers()
  return true
end

---@return boolean
function AgyDriver:can_steer()
  return self._turn_cb ~= nil and self:is_running()
end

---@param text string
---@param id string
---@return boolean, string?
function AgyDriver:steer(text, id)
  self._steer_ids[#self._steer_ids + 1] = id
  self:_request_prompt(text, { id = id, text = text, tries = 0 })
  return true
end

function AgyDriver:cancel()
  if not self._client or not self._session_id then
    return
  end
  self._cancelling = true
  local refused = self._refused_steers
  self._refused_steers = {}
  for id in pairs(refused) do
    self._open_prompts = self._open_prompts - 1
    self:_emit({ type = "steer_dropped", id = id })
  end
  -- Only refused messages were left, so the CLI has nothing to cancel and will not report back.
  local turn_cb = self._turn_cb
  if next(refused) and self._open_prompts <= 0 and turn_cb then
    self._turn_cb = nil
    turn_cb(nil, { stop_reason = "cancelled" })
    return
  end
  self._client:notify("session/cancel", {
    sessionId = self._session_id,
  })
end

function AgyDriver:stop()
  if self._warm_client then
    local warm = self._warm_client
    self._warm_client = nil
    warm:discard()
  end
  if not self._client then
    return
  end
  self._stopping = true
  local c = self._client
  self._client = nil
  c:stop()
end

---@param mode_id string
---@param cb? fun(err?: table)
function AgyDriver:set_mode(mode_id, cb)
  if not self:is_running() or not self._session_id then
    if cb then
      cb({ message = "agy ACP session is not running" })
    end
    return
  end
  self._client:request("session/set_mode", {
    sessionId = self._session_id,
    modeId = mode_id,
  }, function(err, res)
    if err then
      self._client:request("session/set_config_option", {
        sessionId = self._session_id,
        configId = "mode",
        value = mode_id,
      }, function(err2, res2)
        if err2 then
          if cb then
            cb(err2)
          end
          return
        end
        self:_apply_session_state(res2 or {})
        self._state.mode = mode_id
        self:_emit({
          type = "config",
          modes = self._modes,
          config_options = self._config_options,
        })
        if cb then
          cb(nil)
        end
      end)
      return
    end
    self:_apply_session_state(res or {})
    self._state.mode = mode_id
    if not self._modes then
      self._modes = normalize_modes(nil, self._config_options)
    end
    self._modes.currentModeId = mode_id
    local opt = find_config_option(self._config_options, "mode")
    if opt then
      opt.currentValue = mode_id
    end
    self:_emit({
      type = "config",
      modes = self._modes,
      config_options = self._config_options,
    })
    if cb then
      cb(nil)
    end
  end)
end

---@param model_id string
---@param cb? fun(err?: table)
function AgyDriver:set_model(model_id, cb)
  if not self:is_running() or not self._session_id then
    if cb then
      cb({ message = "agy ACP session is not running" })
    end
    return
  end
  self._client:request("session/set_model", {
    sessionId = self._session_id,
    modelId = model_id,
  }, function(err, res)
    if err then
      self._client:request("session/set_config_option", {
        sessionId = self._session_id,
        configId = "model",
        value = model_id,
      }, function(err2, res2)
        if err2 then
          if cb then
            cb(err2)
          end
          return
        end
        self:_apply_session_state(res2 or {})
        self._state.model = model_id
        self:_emit({
          type = "config",
          models = self:_build_models(),
          config_options = self._config_options,
        })
        if cb then
          cb(nil)
        end
      end)
      return
    end
    self:_apply_session_state(res or {})
    self._state.model = model_id
    if self._models then
      self._models.currentModelId = model_id
    end
    self:_emit({
      type = "config",
      models = self:_build_models(),
      config_options = self._config_options,
    })
    if cb then
      cb(nil)
    end
  end)
end

---@param config_id string
---@param value any
---@param cb? fun(err?: table)
function AgyDriver:set_config_option(config_id, value, cb)
  if not self:is_running() or not self._session_id then
    if cb then
      cb({ message = "agy ACP session is not running" })
    end
    return
  end
  local target_id = config_id == "effort" and "thought_level" or config_id
  self._client:request("session/set_config_option", {
    sessionId = self._session_id,
    configId = target_id,
    value = value,
  }, function(err, res)
    if err then
      if cb then
        cb(err)
      end
      return
    end
    self:_apply_session_state(res or {})
    if target_id == "mode" then
      self._state.mode = tostring(value)
    elseif target_id == "model" then
      self._state.model = tostring(value)
    elseif target_id == "thought_level" then
      self._state.effort = tostring(value)
    end
    self:_emit({
      type = "config",
      modes = self._modes,
      models = self:_build_models(),
      config_options = self._config_options,
    })
    if cb then
      cb(nil)
    end
  end)
end

---@param resolved table
---@param cwd string
---@param cb fun(err?: table, sessions?: table[], meta?: table)
---@param opts? { keep_client?: boolean, warm_ttl_ms?: integer, timeout_ms?: integer }
---@return fun() cancel
function M.list_sessions(resolved, cwd, cb, opts)
  opts = type(opts) == "table" and opts or {}
  local keep_client = opts.keep_client == true
  local warm_ttl_ms = tonumber(opts.warm_ttl_ms) or 60000
  local timeout_ms = tonumber(opts.timeout_ms) or 30000
  local cmd = build_cmd(type(resolved) == "table" and resolved.provider_cfg or {}, type(resolved) == "table" and resolved.cmd or nil)
  local finished = false
  local cancelled = false
  local capabilities = {}
  local client

  local function finish(err, items, meta)
    if finished then
      return
    end
    finished = true
    if not (meta and meta.warm_client) and client then
      client:stop()
    end
    if not cancelled then
      cb(err, items, meta)
    end
  end

  local function cancel()
    if finished then
      return
    end
    cancelled = true
    finished = true
    if client then
      client:set_handlers({
        on_notification = false,
        on_request = false,
        on_stderr = false,
        on_exit = false,
      })
      client:stop()
    end
  end

  client = jsonrpc_mod.new({
    cmd = cmd,
    cwd = cwd,
    env = type(resolved) == "table" and resolved.env or nil,
    jsonrpc_version = "2.0",
    request_timeout_ms = timeout_ms,
    on_exit = function(code, signal)
      if not finished then
        finish({ message = string.format("agy ACP exited before listing sessions (code=%d, signal=%d)", code, signal) }, nil)
      end
    end,
  })

  local ok, err = client:start()
  if not ok then
    finish({ message = "Failed to start agy ACP: " .. tostring(err) }, nil)
    return cancel
  end

  client:request("initialize", build_initialize_params(), function(init_err, init_res)
    if init_err then
      finish(init_err, nil)
      return
    end
    if type(init_res) == "table" and type(init_res.agentCapabilities) == "table" then
      capabilities = init_res.agentCapabilities
    end
    client:request("session/list", { cwd = cwd }, function(list_err, list_res)
      if list_err then
        finish(list_err, nil)
        return
      end
      local sessions = normalize_sessions_list(list_res, cwd)
      if keep_client and not cancelled and client and client:is_running() then
        local warm = create_warm_client(client, capabilities, cwd, warm_ttl_ms)
        finish(nil, sessions, { warm_client = warm })
      else
        finish(nil, sessions)
      end
    end)
  end)

  return cancel
end

return M
