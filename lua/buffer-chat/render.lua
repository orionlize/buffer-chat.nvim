local config = require("buffer-chat.config")
local util = require("buffer-chat.util")

local M = {}

M.SEPARATOR = string.rep("─", 48)
M.PROMPT_HEADER = "› You"

---@class buffer_chat.Highlight
---@field row integer
---@field col_start integer
---@field col_end integer
---@field hl_group string

---@class buffer_chat.BlockRange
---@field start_row integer
---@field end_row integer
---@field block_id string
---@field collapsible boolean

---@param lines string[]
---@return string[]
local function close_open_fence(lines)
  local open_char = nil
  local open_len = 0
  for _, line in ipairs(lines) do
    local fence = line:match("^%s*([`~]+)")
    if fence and #fence >= 3 then
      local ch = fence:sub(1, 1)
      if not open_char then
        -- Only valid if fence consists solely of the same char
        if fence == string.rep(ch, #fence) then
          open_char = ch
          open_len = #fence
        end
      elseif ch == open_char and #fence >= open_len and line:match("^%s*" .. string.rep(ch, #fence) .. "%s*$") then
        open_char = nil
        open_len = 0
      end
    end
  end
  if open_char then
    lines[#lines + 1] = string.rep(open_char, open_len)
  end
  return lines
end

---@param out string[]
---@param line string
local function push_line(out, line)
  if line:find("\n", 1, true) or line:find("\r", 1, true) then
    for _, part in ipairs(util.split_lines(line)) do
      out[#out + 1] = part
    end
  else
    out[#out + 1] = line
  end
end

---@param out string[]
---@param text string
---@param guard_fence? boolean
local function push_text(out, text, guard_fence)
  local lines = util.split_lines(text or "")
  if #lines == 0 then
    lines = { "" }
  end
  if guard_fence then
    lines = close_open_fence(lines)
  end
  for _, line in ipairs(lines) do
    out[#out + 1] = line
  end
end

---@param items table[]?
---@param max_lines integer
---@param max_chars integer
---@return string[]
local function format_tool_content(items, max_lines, max_chars)
  local out = {}
  if type(items) ~= "table" then
    return out
  end
  for _, item in ipairs(items) do
    if type(item) == "table" then
      if item.type == "diff" then
        local path = item.path or "file"
        out[#out + 1] = "```diff"
        push_line(out, "--- " .. tostring(path))
        push_line(out, "+++ " .. tostring(path))
        if item.oldText and item.oldText ~= "" then
          local old_lines, trunc = util.truncate_text(tostring(item.oldText), max_lines, max_chars)
          for _, l in ipairs(old_lines) do
            push_line(out, "- " .. l)
          end
          if trunc then
            out[#out + 1] = "... (old text truncated)"
          end
        end
        if item.newText and item.newText ~= "" then
          local new_lines, trunc = util.truncate_text(tostring(item.newText), max_lines, max_chars)
          for _, l in ipairs(new_lines) do
            push_line(out, "+ " .. l)
          end
          if trunc then
            out[#out + 1] = "... (new text truncated)"
          end
        end
        out[#out + 1] = "```"
      elseif item.type == "content" and type(item.content) == "table" and item.content.type == "text" then
        local body_lines, trunc = util.truncate_text(tostring(item.content.text or ""), max_lines, max_chars)
        if #body_lines > 0 then
          out[#out + 1] = "```text"
          for _, l in ipairs(body_lines) do
            out[#out + 1] = l
          end
          if trunc then
            out[#out + 1] = "... (truncated)"
          end
          out[#out + 1] = "```"
        end
      elseif item.type == "terminal" then
        push_line(out, "terminal: " .. tostring(item.terminalId or ""))
      end
    end
  end
  return out
end

local PATH_TOOLS = {
  read_file = true,
  write_file = true,
  edit_file = true,
  multi_replace_file_content = true,
  list_dir = true,
  Read = true,
  Write = true,
  Edit = true,
  MultiEdit = true,
}

local SHELL_TOOLS = {
  run_command = true,
  command_status = true,
  Bash = true,
  PowerShell = true,
  Command = true,
}

---@param s string
---@return boolean
local function looks_like_path(s)
  return s:find("/", 1, true) ~= nil
    or s:find(":L%d+") ~= nil
    or s:match("%.[%w_]+$") ~= nil
end

---@param hls buffer_chat.Highlight[]
---@param row integer
---@param line string
---@param prefix_len integer
---@param title string
---@param tool_kind? string
---@param locations? table[]
local function add_tool_title_hl(hls, row, line, prefix_len, title, tool_kind, locations)
  if title == "" or prefix_len >= #line then
    return
  end
  local max_len = #line - prefix_len
  local shown = title:sub(1, max_len)

  if tool_kind == "execute" then
    local lead, cmd = shown:match("^(.-:%s+)(.+)$")
    if lead and cmd then
      local col_start = prefix_len + #lead
      hls[#hls + 1] = {
        row = row,
        col_start = col_start,
        col_end = col_start + #cmd,
        hl_group = "BufferChatShell",
      }
    else
      hls[#hls + 1] = {
        row = row,
        col_start = prefix_len,
        col_end = prefix_len + #shown,
        hl_group = "BufferChatShell",
      }
    end
    return
  end

  local tool_lead, arg = shown:match("^(%S+%s+)(.+)$")
  if tool_lead and arg then
    local tool_name = tool_lead:match("^(%S+)")
    local has_loc = type(locations) == "table" and #locations > 0
    if PATH_TOOLS[tool_name] or has_loc or ((tool_kind == "read" or tool_kind == "edit") and looks_like_path(arg)) then
      local col_start = prefix_len + #tool_lead
      hls[#hls + 1] = {
        row = row,
        col_start = col_start,
        col_end = col_start + #arg,
        hl_group = "BufferChatPath",
      }
    end
  end
end

---@param hls buffer_chat.Highlight[]
---@param row integer
---@param line string
local function add_files_line_hl(hls, row, line)
  local prefix = "  files: "
  if line:sub(1, #prefix) ~= prefix then
    return
  end
  local pos = #prefix + 1
  while pos <= #line do
    local comma = line:find(", ", pos, true)
    local end_pos = comma and (comma - 1) or #line
    if end_pos >= pos then
      hls[#hls + 1] = {
        row = row,
        col_start = pos - 1,
        col_end = end_pos,
        hl_group = "BufferChatPath",
      }
    end
    if not comma then
      break
    end
    pos = comma + 2
  end
end

---@param hls buffer_chat.Highlight[]
---@param row integer
---@param line string
local function add_permission_title_hl(hls, row, line)
  local lead, rest = line:match("^([^:]+:%s+)(.+)$")
  if lead and rest then
    local name = lead:match("^([^:]+)")
    if SHELL_TOOLS[name] then
      local col_start = #lead
      hls[#hls + 1] = {
        row = row,
        col_start = col_start,
        col_end = col_start + #rest,
        hl_group = "BufferChatShell",
      }
      return
    end
  end
  local tool_lead, arg = line:match("^(%S+%s+)(.+)$")
  if tool_lead and arg then
    local name = tool_lead:match("^(%S+)")
    if PATH_TOOLS[name] then
      local col_start = #tool_lead
      hls[#hls + 1] = {
        row = row,
        col_start = col_start,
        col_end = col_start + #arg,
        hl_group = "BufferChatPath",
      }
    end
  end
end

---@param status string?
---@return string
local function status_hl(status)
  if status == "completed" then
    return "BufferChatToolOk"
  elseif status == "failed" then
    return "BufferChatError"
  elseif status == "in_progress" or status == "running" then
    return "BufferChatToolRunning"
  end
  return "BufferChatMuted"
end

---@param session buffer_chat.Session
---@return string[], buffer_chat.Highlight[], buffer_chat.BlockRange[]
function M.build_transcript(session)
  local lines = {}
  local hls = {}
  local ranges = {}

  local max_lines = config.options.max_tool_output_lines
  local max_chars = config.options.max_tool_output_chars

  local header = "# Buffer Chat · " .. session.provider_name
  if session.title and session.title ~= "" then
    header = header .. " · " .. session.title
  end
  push_line(lines, header)
  hls[#hls + 1] = { row = 0, col_start = 0, col_end = -1, hl_group = "BufferChatTitle" }

  local km = config.options.keymaps
  local hints = {}
  if km.send_insert then
    hints[#hints + 1] = km.send_insert .. " send"
  end
  if km.send then
    hints[#hints + 1] = "n:" .. km.send .. " send/fold"
  end
  if km.focus_prompt then
    hints[#hints + 1] = km.focus_prompt .. " focus prompt"
  end
  if km.cancel then
    hints[#hints + 1] = km.cancel .. " cancel"
  end
  if km.select_config then
    hints[#hints + 1] = km.select_config .. " config"
  end
  local hint_line = table.concat(hints, " · ")
  if hint_line ~= "" then
    local row = #lines
    push_line(lines, hint_line)
    hls[#hls + 1] = { row = row, col_start = 0, col_end = -1, hl_group = "BufferChatMuted" }
  end
  lines[#lines + 1] = ""

  if #session.blocks == 0 then
    local row = #lines
    local msg = session.state == "starting" and "Starting CLI session..." or "Session ready. Write a message below."
    lines[#lines + 1] = msg
    hls[#hls + 1] = { row = row, col_start = 0, col_end = -1, hl_group = "BufferChatMuted" }
    lines[#lines + 1] = ""
  end

  local prev_kind = nil
  local assistant_header_shown = false
  for _, blk in ipairs(session.blocks) do
    local start_row = #lines

    if blk.kind == "user" then
      assistant_header_shown = false
      if prev_kind ~= nil then
        lines[#lines + 1] = ""
        start_row = #lines
      end
      local hdr_row = #lines
      lines[#lines + 1] = "## You"
      hls[#hls + 1] = { row = hdr_row, col_start = 0, col_end = -1, hl_group = "BufferChatRoleUser" }
      push_text(lines, blk.text or "", true)
    elseif blk.kind == "assistant" or blk.kind == "thought" or blk.kind == "tool_call" or blk.kind == "plan" then
      if not assistant_header_shown then
        assistant_header_shown = true
        if prev_kind ~= nil then
          lines[#lines + 1] = ""
          start_row = #lines
        end
        local hdr_row = #lines
        lines[#lines + 1] = "## Assistant"
        hls[#hls + 1] = { row = hdr_row, col_start = 0, col_end = -1, hl_group = "BufferChatRoleAssistant" }
      elseif prev_kind ~= blk.kind and blk.kind == "assistant" then
        lines[#lines + 1] = ""
        start_row = #lines
      end
      if blk.kind == "assistant" then
        push_text(lines, blk.text or "", true)
      elseif blk.kind == "thought" then
        local tlines = util.split_lines(blk.text or "")
        local hdr_row = #lines
        if blk.expanded then
          lines[#lines + 1] = string.format("▾ Thought (%d lines)", #tlines)
          hls[#hls + 1] = { row = hdr_row, col_start = 0, col_end = -1, hl_group = "BufferChatThought" }
          for _, l in ipairs(tlines) do
            local r = #lines
            lines[#lines + 1] = "  " .. l
            hls[#hls + 1] = { row = r, col_start = 0, col_end = -1, hl_group = "BufferChatThought" }
          end
        else
          local preview = ""
          for _, l in ipairs(tlines) do
            local trimmed = vim.trim(l)
            if trimmed ~= "" then
              preview = trimmed:sub(1, 60)
              if #trimmed > 60 then
                preview = preview .. "..."
              end
              break
            end
          end
          local summary = string.format("▸ Thought (%d lines)", #tlines)
          if preview ~= "" then
            summary = summary .. "  " .. preview
          end
          push_line(lines, summary)
          hls[#hls + 1] = { row = hdr_row, col_start = 0, col_end = -1, hl_group = "BufferChatThought" }
        end
      elseif blk.kind == "tool_call" then
        local hdr_row = #lines
        local arrow = blk.expanded and "▾" or "▸"
        local st = blk.status or "pending"
        local title = blk.title or blk.tool_call_id or "tool"
        local prefix = string.format("%s [%s] ", arrow, st)
        local line = prefix .. title
        push_line(lines, line)
        hls[#hls + 1] = { row = hdr_row, col_start = 0, col_end = -1, hl_group = status_hl(st) }
        add_tool_title_hl(hls, hdr_row, lines[hdr_row + 1] or "", #prefix, title, blk.tool_kind, blk.locations)
        if blk.expanded then
          if type(blk.locations) == "table" and #blk.locations > 0 then
            local locs = {}
            for _, loc in ipairs(blk.locations) do
              if type(loc) == "table" and loc.path then
                local s = tostring(loc.path)
                if loc.line then
                  s = s .. ":" .. tostring(loc.line)
                end
                locs[#locs + 1] = s
              end
            end
            if #locs > 0 then
              local r = #lines
              push_line(lines, "  files: " .. table.concat(locs, ", "))
              hls[#hls + 1] = { row = r, col_start = 0, col_end = -1, hl_group = "BufferChatMuted" }
              add_files_line_hl(hls, r, lines[r + 1] or "")
            end
          end
          local content_lines = format_tool_content(blk.content, max_lines, max_chars)
          if #content_lines == 0 and blk.raw_input ~= nil then
            local in_str = type(blk.raw_input) == "string" and blk.raw_input or util.pretty_json(blk.raw_input)
            local in_lines, trunc = util.truncate_text(in_str, max_lines, max_chars)
            if #in_lines > 0 then
              local r = #lines
              lines[#lines + 1] = "  input:"
              hls[#hls + 1] = { row = r, col_start = 0, col_end = -1, hl_group = "BufferChatMuted" }
              lines[#lines + 1] = "```json"
              for _, l in ipairs(in_lines) do
                lines[#lines + 1] = l
              end
              if trunc then
                lines[#lines + 1] = "... (truncated)"
              end
              lines[#lines + 1] = "```"
            end
          end
          if #content_lines > 0 then
            for _, l in ipairs(content_lines) do
              lines[#lines + 1] = l
            end
          elseif blk.raw_output ~= nil then
            local out_str = type(blk.raw_output) == "string" and blk.raw_output or util.pretty_json(blk.raw_output)
            local out_lines, trunc = util.truncate_text(out_str, max_lines, max_chars)
            if #out_lines > 0 then
              local r = #lines
              lines[#lines + 1] = "  output:"
              hls[#hls + 1] = { row = r, col_start = 0, col_end = -1, hl_group = "BufferChatMuted" }
              lines[#lines + 1] = "```text"
              for _, l in ipairs(out_lines) do
                lines[#lines + 1] = l
              end
              if trunc then
                lines[#lines + 1] = "... (truncated)"
              end
              lines[#lines + 1] = "```"
            end
          end
        end
      elseif blk.kind == "plan" then
        local hdr_row = #lines
        lines[#lines + 1] = "Plan:"
        hls[#hls + 1] = { row = hdr_row, col_start = 0, col_end = -1, hl_group = "BufferChatTitle" }
        for _, entry in ipairs(blk.entries or {}) do
          if type(entry) == "table" then
            local mark = "[ ]"
            if entry.status == "completed" then
              mark = "[x]"
            elseif entry.status == "in_progress" then
              mark = "[~]"
            end
            local r = #lines
            push_line(lines, string.format("  %s %s", mark, tostring(entry.content or "")))
            if entry.status == "completed" then
              hls[#hls + 1] = { row = r, col_start = 0, col_end = -1, hl_group = "BufferChatMuted" }
            elseif entry.status == "in_progress" then
              hls[#hls + 1] = { row = r, col_start = 0, col_end = -1, hl_group = "BufferChatToolRunning" }
            end
          end
        end
      end
    elseif blk.kind == "permission" then
      lines[#lines + 1] = ""
      start_row = #lines
      local hdr_row = #lines
      local tc = blk.tool_call or {}
      local title = tc.title or tc.name or tc.toolCallId or "Tool action"
      if blk.perm_state == "pending" then
        lines[#lines + 1] = "### Permission Required"
        hls[#hls + 1] = { row = hdr_row, col_start = 0, col_end = -1, hl_group = "BufferChatPermission" }
        local title_row = #lines
        push_line(lines, tostring(title))
        add_permission_title_hl(hls, title_row, lines[title_row + 1] or "")
        if tc.rawInput ~= nil then
          local in_str = type(tc.rawInput) == "string" and tc.rawInput or util.pretty_json(tc.rawInput)
          local in_lines, trunc = util.truncate_text(in_str, 10, 800)
          lines[#lines + 1] = "```json"
          for _, l in ipairs(in_lines) do
            lines[#lines + 1] = l
          end
          if trunc then
            lines[#lines + 1] = "... (truncated)"
          end
          lines[#lines + 1] = "```"
        end
        for idx, opt in ipairs(blk.options or {}) do
          local r = #lines
          push_line(lines, string.format("  [%d] %s (%s)", idx, tostring(opt.name or opt.optionId), tostring(opt.kind or "")))
          hls[#hls + 1] = { row = r, col_start = 0, col_end = -1, hl_group = "BufferChatPermission" }
        end
        local r = #lines
        local act_hints = {}
        if km.allow_once then
          act_hints[#act_hints + 1] = km.allow_once .. " allow"
        end
        if km.allow_always then
          act_hints[#act_hints + 1] = km.allow_always .. " always"
        end
        if km.reject then
          act_hints[#act_hints + 1] = km.reject .. " reject"
        end
        if km.approve_select then
          act_hints[#act_hints + 1] = km.approve_select .. " select"
        end
        push_line(lines, "Action: " .. table.concat(act_hints, " · "))
        hls[#hls + 1] = { row = r, col_start = 0, col_end = -1, hl_group = "BufferChatMuted" }
      else
        local marker = blk.perm_state == "resolved" and "✓" or "✗"
        push_line(lines, string.format("%s Permission: %s — %s", marker, tostring(title), tostring(blk.chosen_label or blk.perm_state)))
        local group = blk.perm_state == "resolved" and "BufferChatToolOk" or "BufferChatMuted"
        hls[#hls + 1] = { row = hdr_row, col_start = 0, col_end = -1, hl_group = group }
      end
    elseif blk.kind == "notice" then
      local r = #lines
      local prefix = blk.level == "error" and "Error: " or (blk.level == "warn" and "Warning: " or "Note: ")
      local hl = blk.level == "error" and "BufferChatError" or (blk.level == "warn" and "BufferChatPermission" or "BufferChatMuted")
      local nlines = util.split_lines(prefix .. (blk.text or ""))
      for i, l in ipairs(nlines) do
        lines[#lines + 1] = l
        hls[#hls + 1] = { row = r + i - 1, col_start = 0, col_end = -1, hl_group = hl }
      end
    end

    local end_row = math.max(start_row, #lines - 1)
    ranges[#ranges + 1] = {
      start_row = start_row,
      end_row = end_row,
      block_id = blk.id,
      collapsible = (blk.kind == "thought" or blk.kind == "tool_call"),
    }
    prev_kind = blk.kind
  end

  if #session.blocks > 0 then
    lines[#lines + 1] = ""
  end

  return lines, hls, ranges
end

---@param session buffer_chat.Session
---@return string
function M.build_winbar(session)
  local parts = { "buffer-chat", session.provider_name }
  local model = session:model_label()
  if model ~= "" then
    parts[#parts + 1] = model
  end
  local mode = session:mode_label()
  if mode ~= "" then
    parts[#parts + 1] = mode
  end
  parts[#parts + 1] = session.state
  if session.usage and type(session.usage.used) == "number" then
    local used = util.format_tokens(session.usage.used)
    local size = util.format_tokens(session.usage.size)
    if size ~= "" then
      parts[#parts + 1] = used .. "/" .. size
    else
      parts[#parts + 1] = used
    end
  end
  return " " .. util.escape_statusline(table.concat(parts, " │ ")) .. " "
end

function M.setup_highlights()
  local defs = {
    BufferChatTitle = { link = "Title" },
    BufferChatRoleUser = { link = "Function" },
    BufferChatRoleAssistant = { link = "Keyword" },
    BufferChatThought = { link = "Comment" },
    BufferChatToolOk = { link = "DiagnosticOk" },
    BufferChatToolRunning = { link = "DiagnosticInfo" },
    BufferChatShell = { link = "Special" },
    BufferChatPath = { link = "Directory" },
    BufferChatPermission = { link = "DiagnosticWarn" },
    BufferChatError = { link = "DiagnosticError" },
    BufferChatMuted = { link = "Comment" },
    BufferChatSeparator = { link = "NonText" },
    BufferChatPromptHeader = { link = "Special" },
  }
  for name, spec in pairs(defs) do
    spec.default = true
    vim.api.nvim_set_hl(0, name, spec)
  end
end

return M
