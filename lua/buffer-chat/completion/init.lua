local config = require("buffer-chat.config")

local M = {}

local DEFAULT_IGNORE_DIRS = {
  [".git"] = true,
  node_modules = true,
  [".venv"] = true,
  __pycache__ = true,
  target = true,
  dist = true,
  build = true,
}

---@type table<string, buffer_chat.CompletionEntry[]>
local BUILTIN_COMMANDS = {
  agy = {
    { name = "model", description = "Switch model (opens BufferChatConfig model list)", scope = "builtin", source = "builtin" },
    { name = "effort", description = "Switch reasoning effort (opens BufferChatConfig model list)", scope = "builtin", source = "builtin" },
    { name = "mode", description = "Switch execution mode (opens BufferChatConfig mode list)", scope = "builtin", source = "builtin" },
    { name = "help", description = "Show available commands and help", scope = "builtin", source = "builtin" },
    { name = "clear", description = "Clear conversation context", scope = "builtin", source = "builtin" },
    { name = "compact", description = "Compact conversation history", scope = "builtin", source = "builtin" },
    { name = "plan", description = "Switch to or create a plan", scope = "builtin", source = "builtin" },
    { name = "usage", description = "Show usage statistics", scope = "builtin", source = "builtin" },
    { name = "status", description = "Show session status", scope = "builtin", source = "builtin" },
    { name = "mcp", description = "Manage MCP servers", scope = "builtin", source = "builtin" },
    { name = "agents", description = "List or switch agents", scope = "builtin", source = "builtin" },
  },
  claude = {
    { name = "model", description = "Switch model (opens BufferChatConfig model list)", scope = "builtin", source = "builtin" },
    { name = "effort", description = "Switch reasoning effort (opens BufferChatConfig effort list)", scope = "builtin", source = "builtin" },
    { name = "mode", description = "Switch permission mode (opens BufferChatConfig mode list)", scope = "builtin", source = "builtin" },
    { name = "help", description = "Show help and available commands", scope = "builtin", source = "builtin" },
    { name = "clear", description = "Clear conversation history", scope = "builtin", source = "builtin" },
    { name = "compact", description = "Compact conversation to save context", scope = "builtin", source = "builtin" },
    { name = "context", description = "Visualize current context usage", scope = "builtin", source = "builtin" },
    { name = "cost", description = "Show total cost and duration", scope = "builtin", source = "builtin" },
    { name = "doctor", description = "Check installation health", scope = "builtin", source = "builtin" },
    { name = "init", description = "Initialize CLAUDE.md guide", scope = "builtin", source = "builtin" },
    { name = "memory", description = "Edit memory files", scope = "builtin", source = "builtin" },
    { name = "permissions", description = "View or update permissions", scope = "builtin", source = "builtin" },
    { name = "plan", description = "Enter plan mode", scope = "builtin", source = "builtin" },
    { name = "review", description = "Review pull request or changes", scope = "builtin", source = "builtin" },
    { name = "status", description = "Show session status", scope = "builtin", source = "builtin" },
    { name = "todos", description = "List current todo items", scope = "builtin", source = "builtin" },
  },
  group = {
    { name = "add", description = "Add an agent in a new topic, with or without a task", argument_hint = "provider[:name] [task]", scope = "builtin", source = "builtin" },
    { name = "bots", description = "List the agents of this channel and what they are doing", scope = "builtin", source = "builtin" },
    { name = "cancel", description = "Cancel the task of a topic, or all tasks", argument_hint = "@topic", scope = "builtin", source = "builtin" },
    { name = "channel", description = "Open or create a channel, or list them", argument_hint = "[name]", scope = "builtin", source = "builtin" },
    { name = "handoff", description = "Have an agent draft the first message of a new channel", argument_hint = "name goal", scope = "builtin", source = "builtin" },
    { name = "recall", description = "Withdraw an answer or one of your messages, also from the agents' context", argument_hint = "[#r1]", scope = "builtin", source = "builtin" },
    { name = "remove", description = "End the session of an agent and take it out of the channel", argument_hint = "@topic", scope = "builtin", source = "builtin" },
    { name = "clear", description = "Archive the messages of this channel and give its agents new sessions", scope = "builtin", source = "builtin" },
  },
  codex = {
    { name = "model", description = "Switch model (opens BufferChatConfig model list)", scope = "builtin", source = "builtin" },
    { name = "effort", description = "Switch reasoning effort (opens BufferChatConfig effort list)", scope = "builtin", source = "builtin" },
    { name = "mode", description = "Switch sandbox/approval mode (opens BufferChatConfig mode list)", scope = "builtin", source = "builtin" },
    { name = "help", description = "Show available commands and help", scope = "builtin", source = "builtin" },
    { name = "clear", description = "Clear conversation context", scope = "builtin", source = "builtin" },
    { name = "compact", description = "Summarize conversation to save context", scope = "builtin", source = "builtin" },
    { name = "diff", description = "Show git diff", scope = "builtin", source = "builtin" },
    { name = "init", description = "Create AGENTS.md file", scope = "builtin", source = "builtin" },
    { name = "mcp", description = "List configured MCP tools", scope = "builtin", source = "builtin" },
    { name = "permissions", description = "Switch sandbox/approval mode", scope = "builtin", source = "builtin" },
    { name = "plan", description = "Switch to plan mode", scope = "builtin", source = "builtin" },
    { name = "review", description = "Review current changes", scope = "builtin", source = "builtin" },
    { name = "status", description = "Show session status and usage", scope = "builtin", source = "builtin" },
  },
}

---@param adapter? string
---@return buffer_chat.CompletionEntry[]
function M.get_builtin_commands(adapter)
  local list = adapter and BUILTIN_COMMANDS[adapter] or nil
  if not list then
    return {}
  end
  local out = {}
  for _, entry in ipairs(list) do
    out[#out + 1] = vim.deepcopy(entry)
  end
  return out
end

-- LSP CompletionItemKind fallbacks (overridden from blink.cmp.types when loaded).
local function get_kinds()
  local ok, types = pcall(function()
    return package.loaded["blink.cmp.types"]
  end)
  local cik = ok and types and types.CompletionItemKind or nil
  return {
    -- No Function or Method: blink.cmp would add brackets after the name.
    Keyword = (cik and cik.Keyword) or 14,
    Snippet = (cik and cik.Snippet) or 15,
    File = (cik and cik.File) or 17,
    Folder = (cik and cik.Folder) or 19,
    Reference = (cik and cik.Reference) or 18,
  }
end

---@class buffer_chat.CompletionTrigger
---@field kind "command"|"skill"|"file"
---@field trigger "/"|"$"|"@"
---@field query string
---@field start_col0 integer

---@class buffer_chat.CompletionEntry
---@field name string
---@field display_name? string
---@field description? string
---@field argument_hint? string
---@field path? string
---@field scope? string
---@field source? string
---@field is_skill? boolean

---@class buffer_chat.FileEntry
---@field path string
---@field is_dir boolean
---@field open_buf? boolean

---@type table<string, { files: buffer_chat.FileEntry[], truncated: boolean, fetched_at_ms: number }>
local file_cache = {}
---@type table<string, { entries: buffer_chat.CompletionEntry[], fetched_at_ms: number }>
local local_skill_cache = {}
---@type table<string, { entries: buffer_chat.CompletionEntry[], fetched_at_ms: number }>
local local_cmd_cache = {}

---@return number
local function now_ms()
  return vim.uv.hrtime() / 1e6
end

---@param path string
---@return string
local function normalize_path(path)
  local p = (path or ""):gsub("\\", "/")
  if #p > 1 then
    p = p:gsub("/+$", "")
  end
  return p
end

---@param ch string
---@return boolean
local function is_valid_at_prev(ch)
  if ch == "" or ch:byte(1) >= 0x80 then
    return true
  end
  return ch:match("^[%s%(%[{`\"',;=:]$") ~= nil
end

---@param ch string
---@return boolean
local function is_valid_dollar_prev(ch)
  if ch == "" or ch:byte(1) >= 0x80 then
    return true
  end
  return ch:match("^[%s%(%[{`\"',;]$") ~= nil
end

---@param line string
---@param col0 integer
---@param adapter? string
---@return buffer_chat.CompletionTrigger?
function M.parse_trigger(line, col0, adapter)
  if type(line) ~= "string" or type(col0) ~= "number" or col0 <= 0 then
    return nil
  end
  local before = line:sub(1, col0)

  -- Slash commands/skills: only at line start (optional leading whitespace), no nested '/'
  local cmd_prefix, cmd_query = before:match("^(%s*)/([^%s/]*)$")
  if cmd_prefix then
    return {
      kind = "command",
      trigger = "/",
      query = cmd_query,
      start_col0 = #cmd_prefix,
    }
  end

  -- Isolate the current non-whitespace segment ending at the cursor.
  local seg_start = before:match(".*%s()") or 1
  local seg = before:sub(seg_start)
  if seg == "" then
    return nil
  end

  -- Find the earliest valid '@' in this segment so '@lua/' stays in file mode instead of '/'.
  local pos = 1
  while true do
    local at = seg:find("@", pos, true)
    if not at then
      break
    end
    local prev = at == 1 and "" or seg:sub(at - 1, at - 1)
    if is_valid_at_prev(prev) then
      local query = seg:sub(at + 1)
      if not query:find("^@") then
        return {
          kind = "file",
          trigger = "@",
          query = query,
          start_col0 = seg_start + at - 2,
        }
      end
    end
    pos = at + 1
  end

  -- Codex native '$skill' trigger.
  if adapter == "codex" then
    local dpos = 1
    while true do
      local ds = seg:find("%$", dpos)
      if not ds then
        break
      end
      local prev = ds == 1 and "" or seg:sub(ds - 1, ds - 1)
      if is_valid_dollar_prev(prev) then
        local query = seg:sub(ds + 1)
        if query:match("^[%w_%-.:]*$") then
          return {
            kind = "skill",
            trigger = "$",
            query = query,
            start_col0 = seg_start + ds - 2,
          }
        end
      end
      dpos = ds + 1
    end
  end

  return nil
end

---@param value string
---@return string
local function unquote_yaml(value)
  local v = vim.trim(value or "")
  if (#v >= 2 and v:sub(1, 1) == '"' and v:sub(-1) == '"')
    or (#v >= 2 and v:sub(1, 1) == "'" and v:sub(-1) == "'")
  then
    return v:sub(2, -2)
  end
  return v
end

---@param path string
---@return { name?: string, description?: string, argument_hint?: string }
function M.parse_frontmatter(path)
  local f = io.open(path, "r")
  if not f then
    return {}
  end
  local first = f:read("*l")
  if not first or first:gsub("\r$", "") ~= "---" then
    f:close()
    return {}
  end

  local meta = {}
  local block_key = nil
  local block_lines = nil
  local count = 0

  local function flush_block()
    if block_key and block_lines and #block_lines > 0 then
      local joined = vim.trim(table.concat(block_lines, " "))
      if joined ~= "" then
        meta[block_key] = joined
      end
    end
    block_key = nil
    block_lines = nil
  end

  for raw in f:lines() do
    count = count + 1
    if count > 80 then
      break
    end
    local line = raw:gsub("\r$", "")
    if line == "---" then
      break
    end
    if block_key then
      if line:match("^%s+") then
        local t = vim.trim(line)
        if t ~= "" then
          block_lines[#block_lines + 1] = t
        end
      elseif vim.trim(line) == "" then
        -- keep block open across blank line
      else
        flush_block()
      end
    end
    if not block_key then
      local key, rest = line:match("^([%w_%-]+)%s*:%s*(.*)$")
      if key then
        local norm_key = nil
        if key == "name" then
          norm_key = "name"
        elseif key == "description" then
          norm_key = "description"
        elseif key == "argument-hint" or key == "argumentHint" then
          norm_key = "argument_hint"
        end
        if norm_key then
          local trimmed = vim.trim(rest)
          if trimmed == ">" or trimmed == ">-" or trimmed == "|" or trimmed == "|-" then
            block_key = norm_key
            block_lines = {}
          elseif trimmed ~= "" then
            meta[norm_key] = unquote_yaml(trimmed)
          end
        end
      end
    end
  end
  flush_block()
  f:close()
  return meta
end

---@param cwd string
---@return string[]
local function ancestor_dirs_to_repo_root(cwd)
  local dirs = {}
  local cur = normalize_path(vim.fn.fnamemodify(cwd or vim.fn.getcwd(), ":p"))
  if cur == "" then
    return dirs
  end
  for _ = 1, 20 do
    dirs[#dirs + 1] = cur
    local git_dir = cur .. "/.git"
    if vim.fn.isdirectory(git_dir) == 1 or vim.fn.filereadable(git_dir) == 1 then
      break
    end
    local parent = normalize_path(vim.fn.fnamemodify(cur, ":h"))
    if parent == cur or parent == "" then
      break
    end
    cur = parent
  end
  return dirs
end

---@param base_dir string
---@param scope string
---@param out buffer_chat.CompletionEntry[]
---@param seen table<string, boolean>
local function scan_skills_dir(base_dir, scope, out, seen)
  if vim.fn.isdirectory(base_dir) ~= 1 then
    return
  end
  local handle = vim.uv.fs_scandir(base_dir)
  if not handle then
    return
  end
  local subdirs = {}
  while true do
    local name, ftype = vim.uv.fs_scandir_next(handle)
    if not name then
      break
    end
    if name:sub(1, 1) ~= "." then
      local full = base_dir .. "/" .. name
      local is_dir = (ftype == "directory")
      if not ftype or ftype == "link" then
        is_dir = (vim.fn.isdirectory(full) == 1)
      end
      if is_dir then
        subdirs[#subdirs + 1] = { name = name, dir = full }
      end
    end
  end
  table.sort(subdirs, function(a, b)
    return a.name < b.name
  end)

  for _, item in ipairs(subdirs) do
    local skill_file = item.dir .. "/SKILL.md"
    if vim.fn.filereadable(skill_file) == 1 then
      local fm = M.parse_frontmatter(skill_file)
      local sname = (fm.name and fm.name ~= "") and fm.name or item.name
      if not seen[sname] then
        seen[sname] = true
        out[#out + 1] = {
          name = sname,
          description = fm.description,
          argument_hint = fm.argument_hint,
          path = skill_file,
          scope = scope,
          source = "skill",
          is_skill = true,
        }
      end
    end
  end
end

---@param base_dir string
---@param scope string
---@param prefix string
---@param use_colon_ns boolean
---@param out buffer_chat.CompletionEntry[]
---@param seen table<string, boolean>
---@param depth integer
local function scan_commands_dir(base_dir, scope, prefix, use_colon_ns, out, seen, depth)
  if depth > 4 or vim.fn.isdirectory(base_dir) ~= 1 then
    return
  end
  local handle = vim.uv.fs_scandir(base_dir)
  if not handle then
    return
  end
  local names = {}
  while true do
    local name, ftype = vim.uv.fs_scandir_next(handle)
    if not name then
      break
    end
    if name:sub(1, 1) ~= "." then
      names[#names + 1] = { name = name, ftype = ftype }
    end
  end
  table.sort(names, function(a, b)
    return a.name < b.name
  end)

  for _, entry in ipairs(names) do
    local full = base_dir .. "/" .. entry.name
    local ftype = entry.ftype
    if not ftype or ftype == "link" then
      if vim.fn.isdirectory(full) == 1 then
        ftype = "directory"
      elseif vim.fn.filereadable(full) == 1 then
        ftype = "file"
      end
    end
    if ftype == "directory" then
      local sub_prefix = prefix ~= "" and (prefix .. ":" .. entry.name) or entry.name
      if use_colon_ns then
        scan_commands_dir(full, scope, sub_prefix, true, out, seen, depth + 1)
      end
    elseif ftype == "file" and entry.name:sub(-3) == ".md" then
      local stem = entry.name:sub(1, -4)
      local cname = prefix ~= "" and (prefix .. ":" .. stem) or stem
      local fm = M.parse_frontmatter(full)
      if not seen[cname] then
        seen[cname] = true
        out[#out + 1] = {
          name = cname,
          description = fm.description,
          argument_hint = fm.argument_hint,
          path = full,
          scope = scope,
          source = "command",
          is_skill = false,
        }
      end
    end
  end
end

---@return integer
local function cache_ttl_ms()
  local c = config.options.completion
  return (c and c.file_cache_ttl_ms) or 10000
end

---@param adapter string
---@param cwd string
---@return buffer_chat.CompletionEntry[]
function M.discover_local_skills(adapter, cwd)
  local norm_cwd = normalize_path(cwd or vim.fn.getcwd())
  local home = vim.env.HOME or ""
  local key = adapter .. "\0" .. norm_cwd .. "\0" .. home
  local cached = local_skill_cache[key]
  if cached and (now_ms() - cached.fetched_at_ms) < cache_ttl_ms() then
    return cached.entries
  end

  local out = {}
  local seen = {}
  local ancestors = ancestor_dirs_to_repo_root(norm_cwd)

  if adapter == "agy" then
    local project_roots = { ".agents", ".agent", "_agents", "_agent" }
    for _, dir in ipairs(ancestors) do
      for _, root_name in ipairs(project_roots) do
        scan_skills_dir(dir .. "/" .. root_name .. "/skills", "workspace", out, seen)
      end
    end
    if home ~= "" then
      scan_skills_dir(home .. "/.gemini/config/skills", "user", out, seen)
      scan_skills_dir(home .. "/.agents/skills", "user", out, seen)
      scan_skills_dir(home .. "/.gemini/antigravity-cli/builtin/skills", "builtin", out, seen)
    end
  elseif adapter == "claude" then
    for _, dir in ipairs(ancestors) do
      scan_skills_dir(dir .. "/.claude/skills", "workspace", out, seen)
    end
    if home ~= "" then
      scan_skills_dir(home .. "/.claude/skills", "user", out, seen)
    end
  elseif adapter == "codex" then
    for _, dir in ipairs(ancestors) do
      scan_skills_dir(dir .. "/.agents/skills", "repo", out, seen)
    end
    if home ~= "" then
      scan_skills_dir(home .. "/.codex/skills", "user", out, seen)
      scan_skills_dir(home .. "/.agents/skills", "user", out, seen)
    end
  end

  local_skill_cache[key] = { entries = out, fetched_at_ms = now_ms() }
  return out
end

---@param adapter string
---@param cwd string
---@return buffer_chat.CompletionEntry[]
function M.discover_local_commands(adapter, cwd)
  local norm_cwd = normalize_path(cwd or vim.fn.getcwd())
  local home = vim.env.HOME or ""
  local key = adapter .. "\0" .. norm_cwd .. "\0" .. home
  local cached = local_cmd_cache[key]
  if cached and (now_ms() - cached.fetched_at_ms) < cache_ttl_ms() then
    return cached.entries
  end

  local out = {}
  local seen = {}
  if adapter == "claude" then
    local ancestors = ancestor_dirs_to_repo_root(norm_cwd)
    for _, dir in ipairs(ancestors) do
      scan_commands_dir(dir .. "/.claude/commands", "workspace", "", true, out, seen, 1)
    end
    if home ~= "" then
      scan_commands_dir(home .. "/.claude/commands", "user", "", true, out, seen, 1)
    end
  elseif adapter == "codex" then
    if home ~= "" then
      scan_commands_dir(home .. "/.codex/prompts", "user", "prompts", false, out, seen, 1)
    end
  end

  local_cmd_cache[key] = { entries = out, fetched_at_ms = now_ms() }
  return out
end

---@param cwd? string
function M.invalidate_cache(cwd)
  if not cwd then
    file_cache = {}
    local_skill_cache = {}
    local_cmd_cache = {}
    return
  end
  local norm_cwd = normalize_path(cwd)
  file_cache[norm_cwd] = nil
  for k in pairs(local_skill_cache) do
    if k:find("\0" .. norm_cwd .. "\0", 1, true) then
      local_skill_cache[k] = nil
    end
  end
  for k in pairs(local_cmd_cache) do
    if k:find("\0" .. norm_cwd .. "\0", 1, true) then
      local_cmd_cache[k] = nil
    end
  end
end

---@param session buffer_chat.Session
---@return buffer_chat.CompletionEntry[]
function M.get_command_entries(session)
  local adapter = session.adapter or session.provider_name
  local out = {}
  local seen = {}

  local function add(entry)
    if type(entry) ~= "table" or type(entry.name) ~= "string" or entry.name == "" then
      return
    end
    if seen[entry.name] then
      return
    end
    seen[entry.name] = true
    out[#out + 1] = entry
  end

  if session.group then
    -- In the log of an agent, these go to the group.
    for _, c in ipairs(M.get_builtin_commands("group")) do
      if c.name == "add" or c.name == "bots" or c.name == "cancel" or c.name == "remove" or c.name == "recall" or c.name == "channel" or c.name == "handoff" then
        add(c)
      end
    end
  end

  for _, c in ipairs(session.commands or {}) do
    add({
      name = c.name,
      display_name = c.display_name,
      description = c.description,
      argument_hint = c.argument_hint,
      path = c.path,
      scope = c.scope,
      source = c.source or "cli",
      is_skill = c.is_skill == true,
    })
  end

  if adapter == "claude" or adapter == "agy" then
    for _, s in ipairs(session.skills or {}) do
      add({
        name = s.name,
        display_name = s.display_name,
        description = s.description,
        path = s.path,
        scope = s.scope,
        source = "skill",
        is_skill = true,
      })
    end
  end

  for _, c in ipairs(M.discover_local_commands(adapter, session.cwd)) do
    add(c)
  end

  for _, c in ipairs(M.get_builtin_commands(adapter)) do
    add(c)
  end

  if adapter == "agy" or adapter == "claude" then
    for _, s in ipairs(M.discover_local_skills(adapter, session.cwd)) do
      add(s)
    end
  end

  return out
end

---@param session buffer_chat.Session
---@return buffer_chat.CompletionEntry[]
function M.get_skill_entries(session)
  local adapter = session.adapter or session.provider_name
  local out = {}
  local seen = {}

  local function add(s)
    if type(s) ~= "table" or s.enabled == false or type(s.name) ~= "string" or s.name == "" then
      return
    end
    if seen[s.name] then
      return
    end
    seen[s.name] = true
    out[#out + 1] = {
      name = s.name,
      display_name = s.display_name,
      description = s.description,
      path = s.path,
      scope = s.scope,
      source = "skill",
      is_skill = true,
    }
  end

  for _, s in ipairs(session.skills or {}) do
    add(s)
  end

  -- Only fall back to disk scan when RPC skills/list hasn't populated for Codex.
  if adapter ~= "codex" or not session.skills_loaded then
    for _, s in ipairs(M.discover_local_skills(adapter, session.cwd)) do
      add(s)
    end
  end

  return out
end

---@return string
function M.file_finder_name()
  if vim.fn.executable("fd") == 1 then
    return "fd"
  elseif vim.fn.executable("fdfind") == 1 then
    return "fdfind"
  elseif vim.fn.executable("rg") == 1 then
    return "rg"
  elseif vim.fn.executable("git") == 1 then
    return "git"
  end
  return "lua"
end

---@return table<string, boolean>
local function ignore_dir_set()
  local list = config.options.completion and config.options.completion.ignore_dirs
  if type(list) ~= "table" then
    return DEFAULT_IGNORE_DIRS
  end
  local set = {}
  for _, name in ipairs(list) do
    set[name] = true
  end
  return set
end

---@param cwd string
---@param max_files integer
---@param include_hidden boolean
---@return buffer_chat.FileEntry[], boolean
local function scan_files_lua(cwd, max_files, include_hidden)
  local ignore = ignore_dir_set()
  local out = {}
  local truncated = false
  local queue = { "" }
  local qidx = 1

  while qidx <= #queue and not truncated do
    local rel_dir = queue[qidx]
    qidx = qidx + 1
    local abs_dir = rel_dir == "" and cwd or (cwd .. "/" .. rel_dir)
    local handle = vim.uv.fs_scandir(abs_dir)
    if handle then
      while true do
        local name, ftype = vim.uv.fs_scandir_next(handle)
        if not name then
          break
        end
        if name ~= ".git" and (include_hidden or name:sub(1, 1) ~= ".") then
          local rel = rel_dir == "" and name or (rel_dir .. "/" .. name)
          local is_dir = (ftype == "directory")
          if not ftype then
            is_dir = (vim.fn.isdirectory(cwd .. "/" .. rel) == 1)
          end
          if is_dir then
            if not ignore[name] then
              if #out >= max_files then
                truncated = true
                break
              end
              out[#out + 1] = { path = rel .. "/", is_dir = true }
              queue[#queue + 1] = rel
            end
          else
            if #out >= max_files then
              truncated = true
              break
            end
            out[#out + 1] = { path = rel, is_dir = false }
          end
        end
      end
    end
  end

  return out, truncated
end

---@param raw_lines string[]
---@param max_files integer
---@param include_dirs boolean
---@return buffer_chat.FileEntry[], boolean
local function parse_file_lines(raw_lines, max_files, include_dirs)
  local out = {}
  local seen_dirs = {}
  local truncated = false

  for _, raw in ipairs(raw_lines) do
    local line = raw:gsub("\r$", ""):gsub("^%./", "")
    if line ~= "" then
      local is_dir = line:sub(-1) == "/"
      if include_dirs and not is_dir then
        local dir = line:match("^(.*)/[^/]+$")
        while dir and dir ~= "" and not seen_dirs[dir] do
          seen_dirs[dir] = true
          if #out >= max_files then
            truncated = true
            break
          end
          out[#out + 1] = { path = dir .. "/", is_dir = true }
          dir = dir:match("^(.*)/[^/]+$")
        end
        if truncated then
          break
        end
      end
      if #out >= max_files then
        truncated = true
        break
      end
      out[#out + 1] = { path = line, is_dir = is_dir }
    end
  end

  return out, truncated
end

---@param path string
---@param cwd string
---@return string?
local function relative_to(path, cwd)
  local p = normalize_path(path)
  local base = normalize_path(cwd)
  if p == "" or base == "" then
    return nil
  end
  if base == "/" then
    return p:sub(1, 1) == "/" and p:sub(2) or nil
  end
  local prefix = base .. "/"
  if p:sub(1, #prefix) == prefix then
    return p:sub(#prefix + 1)
  end
  return nil
end

---@param cwd string
---@return buffer_chat.FileEntry[]
local function open_buffer_entries(cwd)
  local entries = {}
  local seen = {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].buflisted and vim.bo[buf].buftype == "" then
      local name = vim.api.nvim_buf_get_name(buf)
      if name ~= "" then
        local rel = relative_to(name, cwd)
        if rel and rel ~= "" and not seen[rel] then
          seen[rel] = true
          entries[#entries + 1] = { path = rel, is_dir = false, open_buf = true }
        end
      end
    end
  end
  table.sort(entries, function(a, b)
    return a.path < b.path
  end)
  return entries
end

---@param cwd string
---@param query string
---@param max_files integer
---@param include_hidden boolean
---@return string[]?, boolean
local function build_file_cmd(cwd, query, max_files, include_hidden)
  local finder = M.file_finder_name()
  local is_git = (vim.fn.isdirectory(cwd .. "/.git") == 1 or vim.fn.filereadable(cwd .. "/.git") == 1)

  if finder == "fd" or finder == "fdfind" then
    local cmd = {
      finder,
      "--color",
      "never",
      "--type",
      "f",
      "--type",
      "d",
      "--max-results",
      tostring(max_files + 1),
    }
    if include_hidden then
      cmd[#cmd + 1] = "--hidden"
      cmd[#cmd + 1] = "--exclude"
      cmd[#cmd + 1] = ".git"
    end
    if query and query ~= "" then
      cmd[#cmd + 1] = "--full-path"
      cmd[#cmd + 1] = "--fixed-strings"
      cmd[#cmd + 1] = "--"
      cmd[#cmd + 1] = query
    end
    return cmd, false
  elseif finder == "rg" then
    local cmd = { "rg", "--files", "--color", "never" }
    if include_hidden then
      cmd[#cmd + 1] = "--hidden"
      cmd[#cmd + 1] = "--glob"
      cmd[#cmd + 1] = "!.git"
    end
    return cmd, true
  elseif finder == "git" and is_git then
    return { "git", "ls-files", "--cached", "--others", "--exclude-standard" }, true
  end

  return nil, false
end

---@param entry buffer_chat.CompletionEntry
---@return string?
local function format_entry_doc(entry)
  local parts = {}
  if entry.display_name and entry.display_name ~= "" and entry.display_name ~= entry.name then
    parts[#parts + 1] = "**" .. entry.display_name .. "**"
  end
  if entry.description and entry.description ~= "" then
    parts[#parts + 1] = entry.description
  end
  local meta = {}
  if entry.argument_hint and entry.argument_hint ~= "" then
    meta[#meta + 1] = "Args: `" .. entry.argument_hint .. "`"
  end
  if entry.scope and entry.scope ~= "" then
    meta[#meta + 1] = "Scope: `" .. entry.scope .. "`"
  end
  if entry.path and entry.path ~= "" then
    meta[#meta + 1] = "Path: `" .. entry.path .. "`"
  end
  if #meta > 0 then
    parts[#parts + 1] = table.concat(meta, "\n")
  end
  if #parts == 0 then
    return nil
  end
  return table.concat(parts, "\n\n")
end

---@param entries buffer_chat.CompletionEntry[]
---@param trigger buffer_chat.CompletionTrigger
---@param row0 integer
---@param col0 integer
---@return table[]
local function build_command_or_skill_items(entries, trigger, row0, col0)
  local kinds = get_kinds()
  local items = {}
  local prefix = trigger.trigger
  local is_dollar = (trigger.kind == "skill")

  for _, entry in ipairs(entries) do
    local label = prefix .. entry.name
    local needs_space = is_dollar or entry.is_skill or (entry.argument_hint ~= nil and entry.argument_hint ~= "")
    local new_text = label .. (needs_space and " " or "")
    local detail = entry.is_skill and "skill" or "command"
    if entry.scope and entry.scope ~= "" then
      detail = detail .. " · " .. entry.scope
    end
    local doc = format_entry_doc(entry)
    local item = {
      label = label,
      filterText = label,
      kind = entry.is_skill and kinds.Snippet or kinds.Keyword,
      detail = detail,
      sortText = ((not is_dollar and entry.is_skill) and "1_" or "0_") .. entry.name,
      textEdit = {
        newText = new_text,
        range = {
          start = { line = row0, character = trigger.start_col0 },
          ["end"] = { line = row0, character = col0 },
        },
      },
    }
    if entry.argument_hint and entry.argument_hint ~= "" then
      item.labelDetails = { detail = " " .. entry.argument_hint }
    end
    if doc then
      item.documentation = { kind = "markdown", value = doc }
    end
    items[#items + 1] = item
  end

  return items
end

---@param entries buffer_chat.FileEntry[]
---@param cwd string
---@param trigger buffer_chat.CompletionTrigger
---@param row0 integer
---@param col0 integer
---@return table[]
local function build_file_items(entries, cwd, trigger, row0, col0)
  local kinds = get_kinds()
  local items = {}
  local seen = {}

  local function push(e)
    if seen[e.path] then
      return
    end
    seen[e.path] = true
    local label = "@" .. e.path
    local rank = e.open_buf and "0_" or (e.is_dir and "2_" or "1_")
    items[#items + 1] = {
      label = label,
      filterText = label,
      kind = e.is_dir and kinds.Folder or kinds.File,
      detail = e.open_buf and "buffer" or (e.is_dir and "dir" or "file"),
      sortText = rank .. e.path,
      textEdit = {
        newText = label,
        range = {
          start = { line = row0, character = trigger.start_col0 },
          ["end"] = { line = row0, character = col0 },
        },
      },
    }
  end

  for _, e in ipairs(open_buffer_entries(cwd)) do
    push(e)
  end
  for _, e in ipairs(entries) do
    push(e)
  end

  return items
end

---@param group buffer_chat.Group
---@param trigger buffer_chat.CompletionTrigger
---@param row0 integer
---@param col0 integer
---@return table[]
local function build_mention_items(group, trigger, row0, col0)
  local items = {}
  local function add(name, detail, description)
    local label = "@" .. name
    items[#items + 1] = {
      label = label,
      filterText = label,
      kind = get_kinds().Reference,
      detail = detail,
      labelDetails = { description = description },
      sortText = string.format("!%04d", #items),
      score_offset = 100,
      textEdit = {
        newText = label .. " ",
        range = {
          start = { line = row0, character = trigger.start_col0 },
          ["end"] = { line = row0, character = col0 },
        },
      },
    }
  end
  local topics = group:topic_list()
  if #topics > 1 and not vim.tbl_contains(config.provider_names(), "all") then
    add("all", "every topic", "the same task for each")
  end
  for _, topic in ipairs(topics) do
    add(topic.name, topic.provider .. ", " .. topic.state, topic.title)
  end
  return items
end

---Answers of a channel for the `#r1` that the cursor is in.
---@param group buffer_chat.Group
---@param line string
---@param row0 integer
---@param col0 integer
---@return table[]? nil if there is no `#` at the cursor
local function build_ref_items(group, line, row0, col0)
  local before = line:sub(1, col0)
  local start = before:match("()#r?%d*$")
  if not start or before:match("^%s*>") or before:sub(start - 1, start - 1):match("[%w._%-@/#]") then
    return nil
  end
  local items = {}
  for i, answer in ipairs(group:answers(200)) do
    local label = "#r" .. answer.id
    items[i] = {
      label = label,
      filterText = label,
      kind = get_kinds().Reference,
      labelDetails = { description = answer.from .. ": " .. answer.title },
      documentation = { kind = "markdown", value = answer.text },
      sortText = string.format("!%04d", i),
      textEdit = {
        newText = label .. " ",
        range = {
          start = { line = row0, character = start - 1 },
          ["end"] = { line = row0, character = col0 },
        },
      },
    }
  end
  return items
end

---Providers for the `/add a,b` that the cursor is in.
---@param line string
---@param row0 integer
---@param col0 integer
---@return table[]? nil if the cursor is not in one
local function build_add_items(line, row0, col0)
  local list = line:sub(1, col0):match("^%s*/[aA][dD][dD]%s+(.*)$")
  local word = list and list:match("[^%s,]*$")
  local done = list and vim.trim(list:sub(1, #list - #word))
  if not list or (done ~= "" and done:sub(-1) ~= ",") then
    return nil
  end
  if word:find(":", 1, true) or word:find("：", 1, true) then
    -- A name that the user makes up.
    return {}
  end
  local at = vim.startswith(word, "@") and "@" or ""
  local listed = vim.split(done:gsub("@", ""), "[%s,]+", { trimempty = true })
  local names = config.provider_names()
  for _, name in ipairs(listed) do
    if not vim.tbl_contains(names, (name:gsub("：", ":"):gsub(":.*$", ""))) then
      -- In the task, such as in an `after:` list.
      return nil
    end
  end
  if #names > 1 and not vim.tbl_contains(names, "all") and #listed == 0 then
    names[#names + 1] = "all"
  end
  local items = {}
  for i, name in ipairs(names) do
    if not vim.tbl_contains(listed, name) then
      items[#items + 1] = {
        label = name,
        filterText = at .. name,
        kind = get_kinds().Reference,
        labelDetails = { description = i > #config.provider_names() and "one of each" or "new topic" },
        sortText = string.format("!%03d", i),
        textEdit = {
          newText = name,
          range = {
            start = { line = row0, character = col0 - #word },
            ["end"] = { line = row0, character = col0 },
          },
        },
      }
    end
  end
  return items
end

---Topics to cancel or remove, if the cursor is in the names after `/cancel` or `/remove`.
---@param group buffer_chat.Group
---@param line string
---@param row0 integer
---@param col0 integer
---@param around? { above: string[], below: string[] }
---@return table[]? nil if the prompt is not one of these commands
local function build_cancel_items(group, line, row0, col0, around)
  local before = line:sub(1, col0)
  local cmd, names = before:match("^%s*/(%a+)%s(.*)$")
  cmd = cmd and cmd:lower()
  if (cmd ~= "cancel" and cmd ~= "remove") or vim.trim(table.concat(around and around.above or {})) ~= "" then
    return nil
  end
  local word = names:match("[^%s,]*$")
  local at = (word == "" or vim.startswith(word, "@")) and "@" or ""
  local items = {}
  local function add(name, status, text)
    items[#items + 1] = {
      label = at .. name,
      filterText = at .. name,
      kind = get_kinds().Reference,
      labelDetails = { description = status },
      documentation = text and { kind = "plaintext", value = text } or nil,
      sortText = string.format("!%03d", #items),
      textEdit = {
        newText = at .. name,
        range = {
          start = { line = row0, character = col0 - #word },
          ["end"] = { line = row0, character = col0 },
        },
      },
    }
  end
  local open = cmd == "cancel" and group:cancellable() or group:bots()
  for _, entry in ipairs(open) do
    add(entry.name, entry.status, entry.text or entry.title)
  end
  if #open > 0 and not vim.tbl_contains(config.provider_names(), "all") then
    add("all", cmd == "cancel" and "every task" or "every agent")
  end
  return items
end

---Find the `after:a,b` that the cursor is in, by the rules that apply when the prompt is sent.
---@param line string
---@param col0 integer
---@param names? string[] of providers and topics, longest first
---@return { start_col0: integer, name_col0: integer, end_col0: integer, listed: string[], invalid: string[] }?
function M.parse_after(line, col0, names)
  local before = line:sub(1, col0)
  if before:match("^%s*>") then
    return nil
  end
  local start, list = before:match("^.*()after:([^%s:]*)$")
  if not start or before:sub(start - 1, start - 1):match("[%w._%-@/]") then
    return nil
  end
  local group = require("buffer-chat.group")
  local done, at, current = list:match("^(.-)(@?)([%w._%-#]*)$")
  local parsed = group.parse_after_list(done, names)
  if (done ~= "" and done:sub(-1) ~= ",") or parsed.len ~= #done then
    return nil
  end
  -- Replace the whole name that the cursor is in, but not a word that only happens to follow.
  local rest = line:sub(col0 + 1)
  local tail = rest:match(at == "" and current == "" and "^@?[%w._%-#]*" or "^[%w._%-#]*"):gsub("%.+$", "")
  if current == "" and #group.parse_after_list(tail, names).names == 0 then
    tail = ""
  end
  return {
    start_col0 = start - 1,
    name_col0 = col0 - #current,
    end_col0 = col0 + #tail,
    listed = parsed.names,
    invalid = parsed.invalid,
  }
end

---@param group buffer_chat.Group
---@param own? string session that the prompt goes to
---@param after { start_col0: integer, name_col0: integer, end_col0: integer, listed: string[], invalid: string[] }
---@param line string
---@param row0 integer
---@param col0 integer
---@param around? { above: string[], below: string[] } the other lines of the prompt
---@return table[]
local function build_after_items(group, own, after, line, row0, col0, around)
  if #after.invalid > 0 then
    -- The prompt would be refused.
    return {}
  end
  around = around or { above = {}, below = {} }
  local lines = vim.list_extend(vim.list_extend(vim.list_slice(around.above), { line }), around.below)
  local masked = require("buffer-chat.group").mask_code(lines)[#around.above + 1]
  if masked:sub(after.start_col0 + 1, after.start_col0 + 1) == "`" then
    -- In code, where `after:` has no meaning.
    return {}
  end
  local before = vim.list_extend(vim.list_slice(around.above), { line:sub(1, after.start_col0) })
  local items = {}
  for i, agent in ipairs(group:waitable_agents(table.concat(lines, "\n"), table.concat(before, "\n"), own)) do
    if not vim.tbl_contains(after.listed, agent.name) then
      items[#items + 1] = {
        label = agent.name,
        filterText = agent.name,
        kind = get_kinds().Reference,
        labelDetails = { description = agent.status },
        documentation = #agent.tasks > 0 and { kind = "plaintext", value = table.concat(agent.tasks, "\n") } or nil,
        sortText = string.format("!%03d", i),
        textEdit = {
          newText = agent.name,
          range = {
            start = { line = row0, character = after.name_col0 },
            ["end"] = { line = row0, character = after.end_col0 },
          },
        },
      }
    end
  end
  return items
end

---The channels for a `/channel name` that the cursor is in.
---@param group buffer_chat.Group
---@param line string
---@param row0 integer
---@param col0 integer
---@param around? { above: string[], below: string[] }
---@return table[]? nil if the cursor is not in one
local function build_channel_items(group, line, row0, col0, around)
  local start = line:sub(1, col0):match("^%s*/channel%s+()%S*$")
  if not start or vim.trim(table.concat(around and around.above or {})) ~= "" then
    return nil
  end
  local items = {}
  for i, channel in ipairs(require("buffer-chat.view").channels(group.cwd)) do
    items[i] = {
      label = channel.name,
      filterText = line:sub(start, start) == "#" and ("#" .. channel.name) or channel.name,
      kind = get_kinds().Reference,
      labelDetails = { description = channel.name == group.channel and "this channel" or channel.status },
      sortText = string.format("!%04d", i),
      textEdit = {
        newText = channel.name,
        range = {
          start = { line = row0, character = start - 1 },
          ["end"] = { line = row0, character = col0 },
        },
      },
    }
  end
  return items
end

---@param cwd string
---@param query string
---@param cb fun(entries: buffer_chat.FileEntry[], truncated: boolean)
---@return fun()?
function M.list_files_async(cwd, query, cb)
  local norm_cwd = normalize_path(cwd or vim.fn.getcwd())
  local ccfg = config.options.completion or {}
  local max_files = ccfg.max_files or 5000
  local include_hidden = ccfg.include_hidden == true
  local cached = file_cache[norm_cwd]

  if cached and (now_ms() - cached.fetched_at_ms) < cache_ttl_ms() then
    if not cached.truncated or query == "" then
      cb(cached.files, cached.truncated)
      return nil
    end
  end

  local use_query = (cached and cached.truncated and query ~= "") and query or ""
  local cmd, include_dirs = build_file_cmd(norm_cwd, use_query, max_files, include_hidden)
  if not cmd then
    local entries, truncated = scan_files_lua(norm_cwd, max_files, include_hidden)
    if use_query == "" then
      file_cache[norm_cwd] = { files = entries, truncated = truncated, fetched_at_ms = now_ms() }
    end
    cb(entries, truncated)
    return nil
  end

  local cancelled = false
  local proc = nil
  local ok, obj = pcall(vim.system, cmd, { cwd = norm_cwd, text = true }, function(res)
    if cancelled then
      return
    end
    vim.schedule(function()
      if cancelled then
        return
      end
      local entries = {}
      local truncated = false
      if res.code == 0 and type(res.stdout) == "string" then
        local lines = vim.split(res.stdout, "\n", { plain = true, trimempty = true })
        entries, truncated = parse_file_lines(lines, max_files, include_dirs)
      elseif use_query == "" then
        entries, truncated = scan_files_lua(norm_cwd, max_files, include_hidden)
      end
      if use_query == "" then
        file_cache[norm_cwd] = { files = entries, truncated = truncated, fetched_at_ms = now_ms() }
      end
      cb(entries, truncated)
    end)
  end)

  if not ok then
    local entries, truncated = scan_files_lua(norm_cwd, max_files, include_hidden)
    if use_query == "" then
      file_cache[norm_cwd] = { files = entries, truncated = truncated, fetched_at_ms = now_ms() }
    end
    cb(entries, truncated)
    return nil
  end

  proc = obj
  return function()
    cancelled = true
    if proc then
      pcall(function()
        proc:kill(15)
      end)
    end
  end
end

---@param session buffer_chat.Session
---@param line string
---@param row0 integer
---@param col0 integer
---@param callback fun(response: { is_incomplete_forward: boolean, is_incomplete_backward: boolean, items: table[] })
---@param around? { above: string[], below: string[] } the other lines of the prompt
---@return fun()?
function M.get_completions(session, line, row0, col0, callback, around)
  local group = session and (session.is_group and session or session.group)
  local channels = group and build_channel_items(group, line, row0, col0, around)
  if channels then
    callback({ is_incomplete_forward = false, is_incomplete_backward = false, items = channels })
    return nil
  end
  local add = group and build_add_items(line, row0, col0)
  if add then
    callback({ is_incomplete_forward = false, is_incomplete_backward = false, items = add })
    return nil
  end
  local cancel = group and build_cancel_items(group, line, row0, col0, around)
  if cancel then
    callback({ is_incomplete_forward = false, is_incomplete_backward = false, items = cancel })
    return nil
  end
  local after = group and M.parse_after(line, col0, require("buffer-chat.group").names_by_length(group:topic_names()))
  if after then
    callback({
      is_incomplete_forward = false,
      is_incomplete_backward = false,
      items = build_after_items(group, session.group_name, after, line, row0, col0, around),
    })
    return nil
  end
  local refs = group and build_ref_items(group, line, row0, col0)
  if refs then
    callback({ is_incomplete_forward = false, is_incomplete_backward = false, items = refs })
    return nil
  end
  local adapter = session and (session.adapter or session.provider_name) or nil
  local trigger = M.parse_trigger(line, col0, adapter)
  if not trigger then
    callback({ is_incomplete_forward = false, is_incomplete_backward = false, items = {} })
    return nil
  end

  if trigger.kind == "command" then
    local entries = M.get_command_entries(session)
    local items = build_command_or_skill_items(entries, trigger, row0, col0)
    local incomplete = (session.state == "starting")
    callback({
      is_incomplete_forward = incomplete,
      is_incomplete_backward = false,
      items = items,
    })
    return nil
  elseif trigger.kind == "skill" then
    local entries = M.get_skill_entries(session)
    local items = build_command_or_skill_items(entries, trigger, row0, col0)
    local incomplete = (adapter == "codex" and not session.skills_loaded and session.state == "starting")
    callback({
      is_incomplete_forward = incomplete,
      is_incomplete_backward = false,
      items = items,
    })
    return nil
  elseif trigger.kind == "file" then
    local cwd = session.cwd or vim.fn.getcwd()
    local done = false
    return M.list_files_async(cwd, trigger.query, function(entries, truncated)
      if done then
        return
      end
      done = true
      local items = build_file_items(entries, cwd, trigger, row0, col0)
      if session.is_group then
        vim.list_extend(items, build_mention_items(session, trigger, row0, col0))
      end
      callback({
        is_incomplete_forward = truncated,
        is_incomplete_backward = truncated,
        items = items,
      })
    end)
  end

  callback({ is_incomplete_forward = false, is_incomplete_backward = false, items = {} })
  return nil
end

return M
