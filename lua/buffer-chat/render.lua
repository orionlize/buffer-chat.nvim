local config = require("buffer-chat.config")
local util = require("buffer-chat.util")

local M = {}

M.SEPARATOR = string.rep("─", 48)
M.PROMPT_HEADER = "› You"
M.SPINNER_FRAMES = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }
M.TOOL_BAR_FRAMES = { "▪▫▫", "▫▪▫", "▫▫▪", "▫▪▫" }
M.ANIM_INTERVAL_MS = 90
local SHIMMER_STOPS = 5
local AGENT_COLORS = 6
local hl_autocmd_registered = false

---@class buffer_chat.Highlight
---@field row integer
---@field col_start integer
---@field col_end integer
---@field hl_group string
---@field priority? integer
---@field behind? boolean for a whole line: other highlights in it can have their own background

---@class buffer_chat.BlockRange
---@field start_row integer
---@field end_row integer
---@field block_id string
---@field collapsible boolean
---@field anchor_row integer row to jump to
---@field title_row? integer row of the title, if the block starts a message

---@class buffer_chat.AnimTarget
---@field row integer
---@field kind "thinking"|"thought"|"tool"
---@field col_start integer
---@field col_end integer
---@field spinner_col? integer
---@field started_ns? integer

---@class buffer_chat.Decoration
---@field row integer
---@field col integer
---@field virt_text? table[]
---@field virt_text_pos? string
---@field virt_lines? table[][]
---@field virt_lines_above? boolean
---@field end_col? integer
---@field conceal? string
---@field hl_mode? string
---@field priority? integer

---The title of a message. What is right-aligned in it depends on the cursor, so the view draws it.
---@class buffer_chat.Title
---@field row integer
---@field last_row integer the hints are shown while the cursor is on `row` to `last_row`
---@field block_id string
---@field meta table[] virtual text
---@field room integer cells to the right of the name

---@class buffer_chat.TranscriptOpts
---@field width? integer width of the text in the window
---@field channel? buffer_chat.Group the channel that a log belongs to

---@class buffer_chat.TranscriptExtra
---@field titles buffer_chat.Title[]
---@field rails table<integer, string> highlight group of the bar at the left, by row
---@field agent_groups table<string, string> highlight group of each agent

---@param status? string
---@return boolean
local function is_running_status(status)
  return status == "in_progress" or status == "running" or status == "pending"
end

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

---@param lines string[]
---@return string
local function fence_for(lines)
  local max_run = 2
  for _, line in ipairs(lines or {}) do
    local pos = 1
    while true do
      local s, e = line:find("`+", pos)
      if not s then
        break
      end
      local run = e - s + 1
      if run > max_run then
        max_run = run
      end
      pos = e + 1
    end
  end
  return string.rep("`", max_run + 1)
end

---@param out string[]
---@param lang string
---@param body_lines string[]
---@param trunc? boolean
---@param omitted? integer
local function push_fenced(out, lang, body_lines, trunc, omitted)
  local all = {}
  for _, l in ipairs(body_lines) do
    all[#all + 1] = l
  end
  if trunc then
    if omitted and omitted > 0 then
      all[#all + 1] = string.format("... (%d more lines truncated)", omitted)
    else
      all[#all + 1] = "... (truncated)"
    end
  end
  local fence = fence_for(all)
  out[#out + 1] = fence .. lang
  for _, l in ipairs(all) do
    push_line(out, l)
  end
  out[#out + 1] = fence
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
        local body = {}
        local trunc_any = false
        local omitted_total = 0
        if type(item.diff) == "string" and item.diff ~= "" then
          local diff_lines, trunc, omitted = util.truncate_text(item.diff, max_lines, max_chars)
          if not (diff_lines[1] and (diff_lines[1]:match("^%-%-%- ") or diff_lines[1]:match("^diff %-%-git"))) then
            body[#body + 1] = "--- " .. tostring(path)
            body[#body + 1] = "+++ " .. tostring(path)
          end
          for _, l in ipairs(diff_lines) do
            body[#body + 1] = l
          end
          trunc_any = trunc
          omitted_total = omitted or 0
        else
          body[#body + 1] = "--- " .. tostring(path)
          body[#body + 1] = "+++ " .. tostring(path)
          if item.oldText and item.oldText ~= "" then
            local old_lines, trunc, omitted = util.truncate_text(tostring(item.oldText), max_lines, max_chars)
            for _, l in ipairs(old_lines) do
              body[#body + 1] = "-" .. l
            end
            if trunc then
              trunc_any = true
              omitted_total = omitted_total + (omitted or 0)
            end
          end
          if item.newText and item.newText ~= "" then
            local new_lines, trunc, omitted = util.truncate_text(tostring(item.newText), max_lines, max_chars)
            for _, l in ipairs(new_lines) do
              body[#body + 1] = "+" .. l
            end
            if trunc then
              trunc_any = true
              omitted_total = omitted_total + (omitted or 0)
            end
          end
        end
        push_fenced(out, "diff", body, trunc_any, omitted_total)
      elseif item.type == "content" and type(item.content) == "table" then
        local ctype = item.content.type
        if ctype == "text" then
          local body_lines, trunc, omitted = util.truncate_text(tostring(item.content.text or ""), max_lines, max_chars)
          if #body_lines > 0 then
            push_fenced(out, "text", body_lines, trunc, omitted)
          end
        elseif ctype == "image" or ctype == "audio" then
          local mime = item.content.mimeType or item.content.mime_type or item.content.media_type or ctype
          push_line(out, string.format("[%s: %s]", ctype, tostring(mime)))
        elseif ctype == "resource" or ctype == "resource_link" then
          local uri = (type(item.content.resource) == "table" and item.content.resource.uri)
            or item.content.uri
            or item.content.name
            or "resource"
          push_line(out, string.format("[resource: %s]", tostring(uri)))
        end
      elseif item.type == "terminal" then
        push_line(out, "terminal: " .. tostring(item.terminalId or ""))
      end
    end
  end
  return out
end

---@param blk buffer_chat.Block
---@return integer
local function tool_output_line_count(blk)
  local count = 0
  if type(blk.content) == "table" then
    for _, item in ipairs(blk.content) do
      if type(item) == "table" then
        if item.type == "diff" then
          if type(item.diff) == "string" and item.diff ~= "" then
            count = count + #util.split_lines(item.diff)
          else
            if item.oldText and item.oldText ~= "" then
              count = count + #util.split_lines(tostring(item.oldText))
            end
            if item.newText and item.newText ~= "" then
              count = count + #util.split_lines(tostring(item.newText))
            end
          end
        elseif item.type == "content" and type(item.content) == "table" and item.content.type == "text" then
          count = count + #util.split_lines(tostring(item.content.text or ""))
        end
      end
    end
  end
  if blk.raw_output ~= nil and blk.raw_output ~= "" then
    local out_str = type(blk.raw_output) == "string" and blk.raw_output or util.pretty_json(blk.raw_output)
    count = count + #util.split_lines(out_str)
  end
  return count
end

---@param blk buffer_chat.Block
---@return string[]
function M.build_tool_full_output(blk)
  local out = {}
  local title = blk.title or blk.tool_call_id or "tool"
  local status = blk.status or "pending"
  local hdr = string.format("# [%s] %s", status, title)
  if type(blk.exit_code) == "number" and blk.exit_code ~= 0 then
    hdr = hdr .. string.format(" (exit %d)", blk.exit_code)
  end
  push_line(out, hdr)
  out[#out + 1] = ""
  if blk.raw_input ~= nil then
    local in_str = type(blk.raw_input) == "string" and util.strip_ansi(blk.raw_input) or util.pretty_json(blk.raw_input)
    local in_lines = util.split_lines(in_str)
    if #in_lines > 0 then
      out[#out + 1] = "## Input"
      push_fenced(out, type(blk.raw_input) == "string" and "text" or "json", in_lines)
      out[#out + 1] = ""
    end
  end
  local content_lines = format_tool_content(blk.content, 0, 0)
  if #content_lines > 0 then
    out[#out + 1] = "## Content"
    for _, l in ipairs(content_lines) do
      out[#out + 1] = l
    end
    out[#out + 1] = ""
  end
  if blk.raw_output ~= nil and blk.raw_output ~= "" then
    local out_str = type(blk.raw_output) == "string" and util.strip_ansi(blk.raw_output) or util.pretty_json(blk.raw_output)
    local out_lines = util.split_lines(out_str)
    if #out_lines > 0 then
      out[#out + 1] = "## Output"
      push_fenced(out, type(blk.raw_output) == "string" and "text" or "json", out_lines)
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
        priority = 210,
      }
    else
      hls[#hls + 1] = {
        row = row,
        col_start = prefix_len,
        col_end = prefix_len + #shown,
        hl_group = "BufferChatShell",
        priority = 210,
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
        priority = 210,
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

---The avatar of a speaker, three cells wide like the "## " below it.
---@param provider? string nil for the user
---@return string
local function avatar(provider)
  local icons = config.options.avatars
  local cfg = provider and config.options.providers[provider]
  local icon = icons[provider or "user"] or (cfg and cfg.adapter and icons[cfg.adapter]) or icons.agent
  return vim.fn.strdisplaywidth(icon) > 1 and icon .. " " or " " .. icon .. " "
end

---@param key string|false|nil
---@return string? short form of a key for hints
function M.key_label(key)
  if not key then
    return nil
  end
  local leader = vim.g.maplocalleader or "\\"
  key = key:gsub("<[lL]ocal[lL]eader>", (leader == " " and "<Space>" or leader):gsub("%%", "%%%%") .. "")
  return key:lower() == "<cr>" and "↵" or key
end

---@param time integer
---@return string
local function clock(time)
  local format = "%H:%M"
  if os.date("%Y", time) ~= os.date("%Y") then
    format = "%Y-%m-%d %H:%M"
  elseif os.date("%j", time) ~= os.date("%j") then
    format = "%m-%d %H:%M"
  end
  return os.date(format, time) --[[@as string]]
end

---@param chunks table[]
---@return integer
function M.chunks_width(chunks)
  local width = 0
  for _, chunk in ipairs(chunks) do
    width = width + vim.fn.strdisplaywidth(chunk[1])
  end
  return width
end

---Join parts with dots. While they do not fit, those with the highest `drop` are left out.
---@param parts { [1]: string, [2]?: string, drop?: integer }[] text, highlight group
---@param room integer
---@return table[] virtual text
local function join_meta(parts, room)
  while true do
    local chunks, worst = {}, nil
    for i, part in ipairs(parts) do
      if i > 1 then
        chunks[#chunks + 1] = { " · ", "BufferChatMeta" }
      end
      chunks[#chunks + 1] = { part[1], part[2] or "BufferChatMeta" }
      if part.drop and (not worst or part.drop > parts[worst].drop) then
        worst = i
      end
    end
    if #chunks > 0 then
      chunks[#chunks + 1] = { " " }
    end
    if not worst or M.chunks_width(chunks) <= room then
      return chunks
    end
    table.remove(parts, worst)
  end
end

local TOKEN_GROUPS = { ref = "BufferChatRef", dep = "BufferChatDep", command = "BufferChatCmd" }

---Highlight mentions, references to answers, `after:`, and commands in the text of a message.
---@param hls buffer_chat.Highlight[]
---@param lines string[]
---@param first_row integer
---@param channel buffer_chat.Group
---@param agent_groups table<string, string>
function M.add_token_hls(hls, lines, first_row, channel, agent_groups)
  local names = vim.tbl_keys(channel.topics or {})
  table.sort(names)
  for _, token in ipairs(require("buffer-chat.group").tokens(lines, names)) do
    local group = TOKEN_GROUPS[token.kind]
    if token.name == "all" then
      group = "BufferChatMentionAll"
    elseif token.kind == "mention" then
      group = agent_groups[token.name] and (agent_groups[token.name] .. "Mention") or "BufferChatMention"
    end
    hls[#hls + 1] = { row = first_row + token.line - 1, col_start = token.col_start, col_end = token.col_end, hl_group = group, priority = 205 }
  end
end

local STATUS_ICONS = {
  queued = { "◷ ", "BufferChatPermission" },
  blocked = { "⊘ ", "BufferChatError" },
  failed = { "✖ ", "BufferChatError" },
  dropped = { "✖ ", "BufferChatError" },
  cancelled = { "— ", "BufferChatMuted" },
  stopped = { "— ", "BufferChatMuted" },
}

local TOOL_ICONS = {
  completed = { "✓ ", "BufferChatToolOk" },
  failed = { "✖ ", "BufferChatError" },
}

---The help in an empty channel: a card with three lines.
---@param session buffer_chat.Group
---@return string[] lines, string title
local function channel_card(session)
  local km = config.options.keymaps
  local function keys(list)
    local out = {}
    for _, item in ipairs(list) do
      if item[1] then
        out[#out + 1] = M.key_label(item[1]) .. " " .. item[2]
      end
    end
    return table.concat(out, " · ")
  end
  -- No brackets: Markdown hides them, and the frame would not fit.
  local provider = config.provider_names()[1] or "claude"
  local card = {
    string.format("/add %s add an agent · /add %s:name · /add all · @name call it · #r1 refer", provider, provider),
    "after:name wait for it · /bots · /channel · /handoff · without a mention: a note",
    "On a title: " .. keys({
      { km.send, "log" },
      { km.mention_topic, "reply" },
      { km.refer_answer, "refer" },
      { km.edit_message, "edit" },
      { km.recall, "recall" },
    }),
  }
  return card, "#" .. (session.channel or "channel")
end

---@param session buffer_chat.Session
---@param opts? buffer_chat.TranscriptOpts
---@return string[], buffer_chat.Highlight[], buffer_chat.BlockRange[], buffer_chat.AnimTarget[], buffer_chat.Decoration[], buffer_chat.TranscriptExtra
function M.build_transcript(session, opts)
  local width = opts and opts.width or 80
  local channel = session.is_group and session or opts and opts.channel or nil
  local lines = {}
  local hls = {}
  local ranges = {}
  local anim_targets = {}
  local decor = {}
  local titles, rails, texts = {}, {}, {}

  local max_lines = config.options.max_tool_output_lines
  local max_chars = config.options.max_tool_output_chars
  local session_active = (session.state == "thinking" or session.state == "streaming")

  local last_user_idx = 0
  for i = #session.blocks, 1, -1 do
    if session.blocks[i].kind == "user" and not session.blocks[i].steer then
      last_user_idx = i
      break
    end
  end
  local tail_idx = #session.blocks
  while tail_idx > 0 and session.blocks[tail_idx].steer == "waiting" do
    tail_idx = tail_idx - 1
  end
  local has_running_tool = false
  if session_active then
    for i = last_user_idx + 1, #session.blocks do
      local blk = session.blocks[i]
      if blk.kind == "tool_call" and is_running_status(blk.status) then
        has_running_tool = true
        break
      end
    end
  end

  local header = "# Buffer Chat · " .. (session.is_group and "channel" or session.provider_name)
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
  -- A channel has its hints above the prompt.
  local hint_line = session.is_group and "" or table.concat(hints, " · ")
  if hint_line ~= "" then
    local row = #lines
    push_line(lines, hint_line)
    hls[#hls + 1] = { row = row, col_start = 0, col_end = -1, hl_group = "BufferChatMuted" }
  end
  lines[#lines + 1] = ""

  if #session.blocks == 0 and session.is_group then
    local card, title = channel_card(session)
    local inner = 0
    for _, l in ipairs(card) do
      inner = math.max(inner, vim.fn.strdisplaywidth(l))
    end
    local first = #lines
    -- Lines that wrap would break the frame.
    local framed = inner + 4 <= width
    for _, l in ipairs(card) do
      local row = #lines
      lines[row + 1] = l
      hls[#hls + 1] = { row = row, col_start = 0, col_end = -1, hl_group = "BufferChatMuted" }
      texts[#texts + 1] = { row = row, lines = { l } }
      if framed then
        local pad = (" "):rep(inner - vim.fn.strdisplaywidth(l))
        decor[#decor + 1] = { row = row, col = 0, virt_text = { { "│ ", "BufferChatSeparator" } }, virt_text_pos = "inline" }
        decor[#decor + 1] = { row = row, col = #l, virt_text = { { pad .. " │", "BufferChatSeparator" } }, virt_text_pos = "inline" }
      end
    end
    if framed then
      local rest = ("─"):rep(inner - 1 - vim.fn.strdisplaywidth(title))
      decor[#decor + 1] = {
        row = first,
        col = 0,
        virt_lines = { { { "╭─ ", "BufferChatSeparator" }, { title, "BufferChatTitle" }, { " " .. rest .. "╮", "BufferChatSeparator" } } },
        virt_lines_above = true,
      }
      decor[#decor + 1] = { row = #lines - 1, col = 0, virt_lines = { { { "╰" .. ("─"):rep(inner + 2) .. "╯", "BufferChatSeparator" } } } }
    end
    lines[#lines + 1] = ""
  elseif #session.blocks == 0 then
    local row = #lines
    local msg = session.state == "starting" and "Starting CLI session..." or "Session ready. Write a message below."
    lines[#lines + 1] = msg
    hls[#hls + 1] = { row = row, col_start = 0, col_end = -1, hl_group = "BufferChatMuted" }
    lines[#lines + 1] = ""
  end

  local prev_kind = nil
  local assistant_header_shown = false
  local prev_turn = nil

  -- The background goes over the whole line, the color only over the text, so that the log link can have its own.
  -- The avatar is drawn over "## ". The buffer keeps the Markdown heading, so searching and copying still work.
  ---@param provider? string nil for the user
  ---@param name? string name of the agent; the provider is shown after it if it does not say it
  ---@return integer width of the avatar and the text
  local function title_hl(row, text, group, provider, name)
    local width_used = 6 + vim.fn.strdisplaywidth(text) - 3
    hls[#hls + 1] = { row = row, col_start = 0, col_end = -1, hl_group = group .. "Line" }
    hls[#hls + 1] = { row = row, col_start = 0, col_end = #text, hl_group = group, priority = 200 }
    decor[#decor + 1] = { row = row, col = 0, virt_text = { { avatar(provider), group .. "Avatar" } }, virt_text_pos = "overlay", priority = 210 }
    decor[#decor + 1] = { row = row, col = 3, virt_text = { { " " } }, virt_text_pos = "inline", hl_mode = "combine" }
    if name and provider and name ~= provider and not vim.startswith(name, provider .. "#") then
      decor[#decor + 1] = {
        row = row,
        col = 3 + #name,
        virt_text = { { " (" .. provider .. ")", group } },
        virt_text_pos = "inline",
        hl_mode = "combine",
      }
      width_used = width_used + #provider + 3
    end
    return width_used
  end
  -- Draw over a part of a line. The text stays in the buffer. `conceal` is for windows where it wraps.
  local function replace_text(row, from, to, chunks)
    local covered = #chunks > 0 and M.chunks_width(chunks) or 0
    chunks[#chunks + 1] = { (" "):rep(math.max(0, vim.fn.strdisplaywidth(lines[row + 1]:sub(from + 1, to)) - covered)) }
    decor[#decor + 1] = { row = row, col = from, virt_text = chunks, virt_text_pos = "overlay", hl_mode = "combine", priority = 220 }
    if covered == 0 then
      decor[#decor + 1] = { row = row, col = from, end_col = to, conceal = "" }
    end
  end
  -- Agents get their colors in the order they appear, so that the first few never share one.
  local agent_groups, agent_count = {}, 0
  local function agent_group(name)
    if not agent_groups[name] then
      agent_groups[name] = "BufferChatAgent" .. (agent_count % AGENT_COLORS + 1)
      agent_count = agent_count + 1
    end
    return agent_groups[name]
  end

  local prev_owner = nil
  for blk_idx, blk in ipairs(session.blocks) do
    local first_row = #lines
    local title_row = nil
    -- In a group, every task of an agent starts with the agent's name.
    local turn = session.turn_of and session.turn_of[blk.id] or nil
    local speaker = turn and turn.name or "Assistant"
    local assistant_header = "## " .. speaker
    local topic = turn and session.topics and session.topics[turn.name]
    local provider = topic and topic.provider or turn and turn.provider or not turn and session.provider_name or "agent"
    if turn and turn ~= prev_turn then
      if prev_kind ~= nil then
        lines[#lines + 1] = ""
      end
      local link = blk.link and string.format("[log](%s)", blk.link) or nil
      local header = assistant_header .. (turn.reply_id and (" · #r" .. turn.reply_id) or "") .. (link and (" · " .. link) or "")
      title_row = #lines
      lines[#lines + 1] = header
      local used = title_hl(title_row, assistant_header, agent_group(speaker), provider, turn.provider and speaker)
      if #header > #assistant_header then
        replace_text(title_row, #assistant_header, #header, {})
      end
      local parts = {}
      if turn.reply_id then
        parts[#parts + 1] = { "#r" .. turn.reply_id }
      end
      if blk.status == "running" then
        parts[#parts + 1] = { "live", "BufferChatThinking", drop = 1 }
      elseif blk.hidden and turn.took then
        parts[#parts + 1] = { turn.took, drop = 2 }
      end
      if blk.hidden and blk.files then
        parts[#parts + 1] = { string.format("%d file%s", #blk.files, #blk.files == 1 and "" or "s"), drop = 1 }
      end
      if turn.ended_at then
        parts[#parts + 1] = { clock(turn.ended_at), drop = 3 }
      end
      if link then
        parts[#parts + 1] = { "log ↗", "BufferChatPath" }
      end
      local room = width - used - 1
      titles[#titles + 1] = {
        row = title_row,
        last_row = blk.hidden and title_row or title_row + 1,
        block_id = blk.id,
        meta = join_meta(parts, room),
        room = room,
      }
      assistant_header_shown = true
      prev_kind = "user"
    end
    prev_turn = turn
    local start_row = #lines
    local anchor_row = nil

    if blk.kind == "user" then
      assistant_header_shown = false
      if prev_kind ~= nil then
        lines[#lines + 1] = ""
        start_row = #lines
      end
      local hdr_row = #lines
      local steer_label = ({
        waiting = " (mid-turn, waiting)",
        applied = " (mid-turn)",
        dropped = " (mid-turn, not applied)",
      })[blk.steer]
      title_row = hdr_row
      lines[#lines + 1] = "## You" .. (steer_label or "") .. (blk.recalled and " (recalled)" or blk.edited and " (edited)" or "")
      local used = title_hl(hdr_row, lines[hdr_row + 1], blk.recalled and "BufferChatRecalled" or "BufferChatUser")
      local mark = blk.recalled and " · recalled" or blk.edited and " · edited"
      if mark then
        local to = #lines[hdr_row + 1]
        replace_text(hdr_row, to - #mark + 1, to, { { mark, "BufferChatMeta" } })
      end
      local parts = {}
      if blk.to and not blk.recalled then
        if #blk.to > 0 then
          local route = {}
          for i = 1, math.min(3, #blk.to) do
            local name = blk.to[i]
            route[#route + 1] = { i == 1 and "  → " or ", ", "BufferChatMeta" }
            route[#route + 1] = { name, agent_group(name) }
          end
          if #blk.to > 3 then
            route[#route + 1] = { " +" .. #blk.to - 3, "BufferChatMeta" }
          end
          decor[#decor + 1] = { row = hdr_row, col = #"## You", virt_text = route, virt_text_pos = "inline", hl_mode = "combine" }
          used = used + M.chunks_width(route)
        else
          parts[#parts + 1] = { "note", drop = 1 }
        end
      end
      if blk.time then
        parts[#parts + 1] = { clock(blk.time), drop = 2 }
      end
      if not blk.recalled then
        push_text(lines, blk.text or "", true)
        texts[#texts + 1] = { row = hdr_row + 1, lines = vim.list_slice(lines, hdr_row + 2) }
      end
      local room = width - used - 1
      titles[#titles + 1] = { row = hdr_row, last_row = #lines - 1, block_id = blk.id, meta = join_meta(parts, room), room = room }
      for row = hdr_row + 1, #lines - 1 do
        hls[#hls + 1] = { row = row, col_start = 0, col_end = -1, hl_group = "BufferChatUserLine", behind = true }
      end
    elseif blk.kind == "assistant" or blk.kind == "thought" or blk.kind == "tool_call" or blk.kind == "plan" then
      if not assistant_header_shown then
        assistant_header_shown = true
        if prev_kind ~= nil then
          lines[#lines + 1] = ""
          start_row = #lines
        end
        local hdr_row = #lines
        title_row = hdr_row
        lines[#lines + 1] = assistant_header
        title_hl(hdr_row, assistant_header, agent_group(speaker), provider, speaker)
      elseif prev_kind ~= blk.kind and prev_kind ~= "user" then
        lines[#lines + 1] = ""
        start_row = #lines
      end
      if blk.kind == "assistant" then
        local row = #lines
        push_text(lines, blk.text or "", true)
        if not blk.parent_id then
          texts[#texts + 1] = { row = row, lines = vim.list_slice(lines, row + 1) }
        end
      elseif blk.kind == "thought" then
        local tlines = util.split_lines(blk.text or "")
        local hdr_row = #lines
        local is_active_thought = (blk_idx == tail_idx) and (session.state == "thinking")
        local arrow = blk.expanded and "▾" or "▸"
        local prefix = arrow .. " "
        local label = string.format("Thought (%d lines)", #tlines)
        local label_hl = is_active_thought and "BufferChatThinking" or "BufferChatThoughtHeader"
        if blk.expanded then
          lines[#lines + 1] = prefix .. label
          local shown = lines[hdr_row + 1] or ""
          hls[#hls + 1] = { row = hdr_row, col_start = 0, col_end = math.min(#shown, #arrow), hl_group = "BufferChatMuted", priority = 200 }
          hls[#hls + 1] = { row = hdr_row, col_start = math.min(#shown, #prefix), col_end = math.min(#shown, #prefix + #label), hl_group = label_hl, priority = 200 }
          if is_active_thought then
            anim_targets[#anim_targets + 1] = {
              row = hdr_row,
              kind = "thought",
              col_start = #prefix,
              col_end = #prefix + #label,
              started_ns = session._thinking_started_ns,
            }
          end
          for _, l in ipairs(tlines) do
            local r = #lines
            lines[#lines + 1] = "  " .. l
            hls[#hls + 1] = { row = r, col_start = 0, col_end = -1, hl_group = "BufferChatThought" }
            if not blk.parent_id then
              decor[#decor + 1] = {
                row = r,
                col = 0,
                virt_text = { { "│", "BufferChatThoughtBorder" } },
                virt_text_pos = "overlay",
                priority = 200,
              }
            end
          end
        else
          local preview = ""
          for _, l in ipairs(tlines) do
            local trimmed = vim.trim(l)
            if trimmed ~= "" then
              local cut, was_cut = util.truncate_chars(trimmed, 60)
              preview = was_cut and (cut .. "...") or cut
              break
            end
          end
          local summary = prefix .. label
          if preview ~= "" then
            summary = summary .. "  " .. preview
          end
          push_line(lines, summary)
          local shown = lines[hdr_row + 1] or ""
          hls[#hls + 1] = { row = hdr_row, col_start = 0, col_end = math.min(#shown, #arrow), hl_group = "BufferChatMuted", priority = 200 }
          hls[#hls + 1] = { row = hdr_row, col_start = math.min(#shown, #prefix), col_end = math.min(#shown, #prefix + #label), hl_group = label_hl, priority = 200 }
          if preview ~= "" and #shown > #prefix + #label then
            hls[#hls + 1] = { row = hdr_row, col_start = #prefix + #label, col_end = #shown, hl_group = "BufferChatThought", priority = 200 }
          end
          if is_active_thought then
            anim_targets[#anim_targets + 1] = {
              row = hdr_row,
              kind = "thought",
              col_start = #prefix,
              col_end = #prefix + #label,
              started_ns = session._thinking_started_ns,
            }
          end
        end
      elseif blk.kind == "tool_call" then
        local hdr_row = #lines
        anchor_row = hdr_row
        local arrow = blk.expanded and "▾" or "▸"
        local st = blk.status or "pending"
        local is_active_tool = session_active and (blk_idx > last_user_idx) and is_running_status(st)
        local title = blk.title or blk.tool_call_id or "tool"
        local suffix_parts = {}
        local exit_part = nil
        if type(blk.exit_code) == "number" and blk.exit_code ~= 0 then
          exit_part = string.format("exit %d", blk.exit_code)
          suffix_parts[#suffix_parts + 1] = exit_part
        end
        if not blk.expanded then
          local lc = tool_output_line_count(blk)
          if lc > 0 then
            suffix_parts[#suffix_parts + 1] = string.format("%d lines", lc)
          end
        end
        local suffix = #suffix_parts > 0 and (" (" .. table.concat(suffix_parts, ", ") .. ")") or ""
        local badge = "[" .. st .. "]"
        local badge_start = #arrow + 1
        local badge_end = badge_start + #badge
        local prefix = arrow .. " " .. badge .. " "
        local line = prefix .. title .. suffix
        push_line(lines, line)
        local shown_hdr = lines[hdr_row + 1] or ""
        hls[#hls + 1] = { row = hdr_row, col_start = 0, col_end = math.min(#shown_hdr, #arrow), hl_group = "BufferChatMuted", priority = 200 }
        hls[#hls + 1] = { row = hdr_row, col_start = math.min(#shown_hdr, badge_start), col_end = math.min(#shown_hdr, badge_end), hl_group = status_hl(st), priority = 200 }
        add_tool_title_hl(hls, hdr_row, shown_hdr, #prefix, title, blk.tool_kind, blk.locations)
        local suffix_start = #prefix + #title
        if #suffix > 0 and #shown_hdr > suffix_start then
          local suffix_end = math.min(#shown_hdr, suffix_start + #suffix)
          hls[#hls + 1] = { row = hdr_row, col_start = suffix_start, col_end = suffix_end, hl_group = "BufferChatMuted", priority = 200 }
          if exit_part then
            local s_pos, e_pos = shown_hdr:find(exit_part, suffix_start + 1, true)
            if s_pos and e_pos and e_pos <= suffix_end then
              hls[#hls + 1] = { row = hdr_row, col_start = s_pos - 1, col_end = e_pos, hl_group = "BufferChatError", priority = 210 }
            end
          end
        end
        if TOOL_ICONS[st] then
          decor[#decor + 1] = { row = hdr_row, col = badge_start, virt_text = { TOOL_ICONS[st] }, virt_text_pos = "inline" }
        end
        if is_active_tool then
          anim_targets[#anim_targets + 1] = {
            row = hdr_row,
            kind = "tool",
            spinner_col = badge_start,
            col_start = badge_start,
            col_end = badge_end,
            started_ns = blk.started_ns,
          }
        elseif type(blk.started_ns) == "number" and type(blk.ended_ns) == "number" and blk.ended_ns > blk.started_ns then
          local dur = (blk.ended_ns - blk.started_ns) / 1e9
          if dur >= 0.1 then
            decor[#decor + 1] = {
              row = hdr_row,
              col = 0,
              virt_text = { { string.format("  %.1fs", dur), "BufferChatMuted" } },
              virt_text_pos = "eol",
              priority = 200,
            }
          end
        end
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
            local in_lines, trunc, omitted = util.truncate_text(in_str, max_lines, max_chars)
            if #in_lines > 0 then
              local r = #lines
              lines[#lines + 1] = "  input:"
              hls[#hls + 1] = { row = r, col_start = 0, col_end = -1, hl_group = "BufferChatMuted" }
              push_fenced(lines, "json", in_lines, trunc, omitted)
            end
          end
          if #content_lines > 0 then
            for _, l in ipairs(content_lines) do
              lines[#lines + 1] = l
            end
          end
          if blk.raw_output ~= nil and blk.raw_output ~= "" then
            local out_str = type(blk.raw_output) == "string" and blk.raw_output or util.pretty_json(blk.raw_output)
            local out_lines, trunc, omitted = util.truncate_text(out_str, max_lines, max_chars)
            if #out_lines > 0 then
              local r = #lines
              lines[#lines + 1] = "  output:"
              hls[#hls + 1] = { row = r, col_start = 0, col_end = -1, hl_group = "BufferChatMuted" }
              local lang = type(blk.raw_output) == "string" and "text" or "json"
              push_fenced(lines, lang, out_lines, trunc, omitted)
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
      if blk.is_question then
        if blk.perm_state == "pending" then
          lines[#lines + 1] = "### Question"
          hls[#hls + 1] = { row = hdr_row, col_start = 0, col_end = -1, hl_group = "BufferChatPermission" }
          for qi, q in ipairs(blk.questions or {}) do
            local qr = #lines
            local qprefix = #blk.questions > 1 and (tostring(qi) .. ". ") or ""
            local msuffix = q.is_multi_select and " (multi-select)" or ""
            push_line(lines, qprefix .. tostring(q.question or q.header or "Question") .. msuffix)
            hls[#hls + 1] = { row = qr, col_start = 0, col_end = -1, hl_group = "BufferChatTitle" }
            for oi, opt in ipairs(q.options or {}) do
              local r = #lines
              local desc = (type(opt.description) == "string" and opt.description ~= "") and (" — " .. opt.description) or ""
              push_line(lines, string.format("  [%d] %s%s", oi, tostring(opt.label or opt.name or (opt.value ~= nil and opt.value or "")), desc))
              hls[#hls + 1] = { row = r, col_start = 0, col_end = -1, hl_group = "BufferChatPermission" }
            end
          end
          local r = #lines
          local act_hints = {}
          if km.approve_select then
            act_hints[#act_hints + 1] = km.approve_select .. " answer"
          end
          if km.reject then
            act_hints[#act_hints + 1] = km.reject .. " cancel"
          end
          if #act_hints > 0 then
            push_line(lines, "Action: " .. table.concat(act_hints, " · "))
            hls[#hls + 1] = { row = r, col_start = 0, col_end = -1, hl_group = "BufferChatMuted" }
          end
        else
          local marker = blk.perm_state == "resolved" and "✓" or "✗"
          push_line(lines, string.format("%s Question: %s — %s", marker, tostring(title), tostring(blk.chosen_label or blk.perm_state)))
          local group = blk.perm_state == "resolved" and "BufferChatToolOk" or "BufferChatMuted"
          hls[#hls + 1] = { row = hdr_row, col_start = 0, col_end = -1, hl_group = group }
        end
      elseif blk.perm_state == "pending" then
        lines[#lines + 1] = "### Permission Required"
        hls[#hls + 1] = { row = hdr_row, col_start = 0, col_end = -1, hl_group = "BufferChatPermission" }
        local title_row = #lines
        push_line(lines, tostring(title))
        add_permission_title_hl(hls, title_row, lines[title_row + 1] or "")
        if blk.changes then
          local raw = type(tc.rawInput) == "table" and tc.rawInput or {}
          if type(raw.grantRoot) == "string" and raw.grantRoot ~= "" then
            push_line(lines, "Also allows writes under: " .. raw.grantRoot)
          end
          for _, change in ipairs(blk.changes) do
            for _, l in
              ipairs(
                format_tool_content(
                  change.items,
                  config.options.max_tool_output_lines,
                  config.options.max_tool_output_chars
                )
              )
            do
              push_line(lines, l)
            end
          end
        elseif tc.rawInput ~= nil then
          local in_str = type(tc.rawInput) == "string" and tc.rawInput or util.pretty_json(tc.rawInput)
          local in_lines, trunc, omitted = util.truncate_text(in_str, 10, 800)
          push_fenced(lines, type(tc.rawInput) == "string" and "text" or "json", in_lines, trunc, omitted)
        end
        local opts_list = blk.options or {}
        local has_allow_once = false
        local has_allow_always = false
        for idx, opt in ipairs(opts_list) do
          if opt.kind == "allow_once" then
            has_allow_once = true
          elseif opt.kind == "allow_always" then
            has_allow_always = true
          end
          local r = #lines
          push_line(lines, string.format("  [%d] %s (%s)", idx, tostring(opt.name or opt.optionId), tostring(opt.kind or "")))
          hls[#hls + 1] = { row = r, col_start = 0, col_end = -1, hl_group = "BufferChatPermission" }
        end
        local r = #lines
        local act_hints = {}
        if km.allow_once and (has_allow_once or #opts_list == 0) then
          act_hints[#act_hints + 1] = km.allow_once .. " allow"
        end
        if km.allow_always and (has_allow_always or #opts_list == 0) then
          act_hints[#act_hints + 1] = km.allow_always .. " always"
        end
        if km.reject then
          act_hints[#act_hints + 1] = km.reject .. " reject"
        end
        if km.reject_reason then
          act_hints[#act_hints + 1] = km.reject_reason .. " reject with reason"
        end
        if km.approve_select then
          act_hints[#act_hints + 1] = km.approve_select .. " select"
        end
        if #act_hints > 0 then
          push_line(lines, "Action: " .. table.concat(act_hints, " · "))
          hls[#hls + 1] = { row = r, col_start = 0, col_end = -1, hl_group = "BufferChatMuted" }
        end
      else
        local marker = blk.perm_state == "resolved" and "✓" or "✗"
        push_line(lines, string.format("%s Permission: %s — %s", marker, tostring(title), tostring(blk.chosen_label or blk.perm_state)))
        local group = blk.perm_state == "resolved" and "BufferChatToolOk" or "BufferChatMuted"
        hls[#hls + 1] = { row = hdr_row, col_start = 0, col_end = -1, hl_group = group }
      end
      if blk.perm_state == "pending" then
        local line = ("─"):rep(math.max(8, math.min(width, 80) - 4))
        for row = start_row, #lines - 1 do
          decor[#decor + 1] = { row = row, col = 0, virt_text = { { "│ ", "BufferChatCardBorder" } }, virt_text_pos = "inline", priority = 150 }
        end
        local rail = { "▎ ", agent_group(speaker) }
        decor[#decor + 1] = { row = start_row, col = 0, virt_lines = { { rail, { "╭" .. line, "BufferChatCardBorder" } } }, virt_lines_above = true }
        decor[#decor + 1] = { row = #lines - 1, col = 0, virt_lines = { { rail, { "╰" .. line, "BufferChatCardBorder" } } } }
      end
    elseif blk.kind == "changes" then
      lines[#lines + 1] = ""
      start_row = #lines
      local hint = km.changed_files and (" · " .. km.changed_files .. " list") or ""
      push_line(lines, string.format("Edited %d file%s%s", #blk.files, #blk.files == 1 and "" or "s", hint))
      hls[#hls + 1] = { row = start_row, col_start = 0, col_end = -1, hl_group = "BufferChatMuted" }
      for _, file in ipairs(blk.files) do
        local row = #lines
        local counts = file.note or string.format("+%d -%d", file.added, file.removed)
        local unsaved = file.unsaved and "  (this file has unsaved changes in Neovim)" or ""
        push_line(lines, "  " .. file.path .. "  " .. counts .. unsaved)
        hls[#hls + 1] = { row = row, col_start = 2, col_end = 2 + #file.path, hl_group = "BufferChatPath" }
        if unsaved ~= "" then
          hls[#hls + 1] = { row = row, col_start = #lines[row + 1] - #unsaved, col_end = #lines[row + 1], hl_group = "BufferChatError" }
        end
      end
    elseif blk.kind == "status" and not blk.hidden then
      lines[#lines + 1] = blk.text
      if blk.text and not blk.active then
        texts[#texts + 1] = { row = start_row, lines = { blk.text } }
      end
      if STATUS_ICONS[blk.status] then
        decor[#decor + 1] = { row = start_row, col = 0, virt_text = { STATUS_ICONS[blk.status] }, virt_text_pos = "inline", priority = 150 }
      end
      local hl = blk.level == "error" and "BufferChatError" or (blk.active and "BufferChatThinking" or "BufferChatMuted")
      hls[#hls + 1] = { row = start_row, col_start = 0, col_end = #blk.text, hl_group = hl }
      if blk.active then
        anim_targets[#anim_targets + 1] = {
          row = start_row,
          kind = "thinking",
          col_start = 0,
          col_end = #blk.text,
          spinner_col = 0,
          started_ns = blk.started_ns,
        }
      end
    elseif blk.kind == "notice" then
      local r = #lines
      if blk.tag == "compaction" then
        local text = tostring(blk.text or "Context compacted")
        lines[#lines + 1] = "─── " .. text .. " ───"
        hls[#hls + 1] = { row = r, col_start = 0, col_end = -1, hl_group = "BufferChatMuted" }
      else
        local prefix = blk.level == "error" and "Error: " or (blk.level == "warn" and "Warning: " or "Note: ")
        local hl = blk.level == "error" and "BufferChatError" or (blk.level == "warn" and "BufferChatPermission" or "BufferChatMuted")
        local nlines = util.split_lines(prefix .. util.strip_ansi(blk.text or ""))
        for i, l in ipairs(nlines) do
          lines[#lines + 1] = l
          hls[#hls + 1] = { row = r + i - 1, col_start = 0, col_end = -1, hl_group = hl }
        end
      end
    end

    if blk.parent_id and (blk.kind == "assistant" or blk.kind == "thought" or blk.kind == "tool_call") then
      local sub_prefix = "  │ "
      for row_idx = start_row + 1, #lines do
        local line = lines[row_idx]
        if line ~= assistant_header and line ~= "" then
          lines[row_idx] = sub_prefix .. line
          for hi = #hls, 1, -1 do
            local h = hls[hi]
            if h.row == row_idx - 1 then
              if h.col_end and h.col_end >= 0 then
                h.col_start = h.col_start + #sub_prefix
                h.col_end = h.col_end + #sub_prefix
              end
            elseif h.row < row_idx - 1 then
              break
            end
          end
          for di = #decor, 1, -1 do
            local d = decor[di]
            if d.row == row_idx - 1 and d.col > 0 then
              d.col = d.col + #sub_prefix
            elseif d.row < row_idx - 1 then
              break
            end
          end
          for ai = #anim_targets, 1, -1 do
            local t = anim_targets[ai]
            if t.row == row_idx - 1 then
              t.col_start = t.col_start + #sub_prefix
              t.col_end = t.col_end + #sub_prefix
              if t.spinner_col then
                t.spinner_col = t.spinner_col + #sub_prefix
              end
            elseif t.row < row_idx - 1 then
              break
            end
          end
        end
      end
    end

    local owner, rail = nil, nil
    if blk.kind == "user" then
      owner, rail = blk, blk.recalled and "BufferChatRecalled" or "BufferChatUser"
    elseif turn or (blk.kind ~= "notice" and blk.kind ~= "status") then
      owner, rail = turn or "assistant", agent_group(speaker)
    end
    for row = first_row, #lines - 1 do
      -- The empty line between two messages belongs to neither.
      if rail and not (row == first_row and lines[row + 1] == "" and owner ~= prev_owner) then
        rails[row] = rail
      end
    end
    prev_owner = owner

    if blk.kind == "status" and blk.hidden then
      start_row = title_row or start_row - 1
      anchor_row = start_row
    end
    local end_row = blk.hidden and start_row or math.max(start_row, #lines - 1)
    ranges[#ranges + 1] = {
      start_row = start_row,
      end_row = end_row,
      block_id = blk.id,
      collapsible = (blk.kind == "thought" or blk.kind == "tool_call"),
      anchor_row = anchor_row or start_row,
      title_row = title_row,
    }
    if not blk.hidden then
      prev_kind = blk.kind
    end
  end

  local show_thinking = (session.state == "thinking") and (not has_running_tool or prev_kind == "thought")
  if show_thinking then
    lines[#lines + 1] = ""
    local r = #lines
    lines[#lines + 1] = "Thinking..."
    rails[r] = agent_group("Assistant")
    if prev_owner == "assistant" then
      rails[r - 1] = rails[r]
    end
    hls[#hls + 1] = { row = r, col_start = 0, col_end = -1, hl_group = "BufferChatThinking" }
    anim_targets[#anim_targets + 1] = {
      row = r,
      kind = "thinking",
      col_start = 0,
      col_end = #"Thinking...",
      spinner_col = 0,
      started_ns = session._thinking_started_ns,
    }
  end

  if #session.blocks > 0 then
    lines[#lines + 1] = ""
  end

  if channel then
    -- After the loop, since a message can mention an agent that appears later.
    for _, text in ipairs(texts) do
      M.add_token_hls(hls, text.lines, text.row, channel, agent_groups)
    end
  end

  return lines, hls, ranges, anim_targets, decor, { titles = titles, rails = rails, agent_groups = agent_groups }
end

---@param text string
---@param group string
---@return string
local function winbar_item(text, group)
  return "%#" .. group .. "#" .. util.escape_statusline(text)
end

---@param frame? integer
---@return string
local function spinner_at(frame)
  return M.SPINNER_FRAMES[((frame or 0) % #M.SPINNER_FRAMES) + 1]
end

local AGENT_DOTS = {
  permission = { "▲", "BufferChatPermission" },
  waiting = { "◷", "BufferChatPermission" },
  blocked = { "⊘", "BufferChatError" },
  idle = { "●" },
  stopped = { "○", "BufferChatMuted" },
}
local MAX_WINBAR_AGENTS = 4

---@param group buffer_chat.Group
---@param frame? integer
---@param agent_groups table<string, string>
---@return string
local function channel_winbar(group, frame, agent_groups)
  local info = group:channel_info()
  -- Agents that are doing something are never left out for idle ones.
  local shown, left = {}, MAX_WINBAR_AGENTS
  for _, want_busy in ipairs({ true, false }) do
    for i, agent in ipairs(info.agents) do
      local busy = agent.status ~= "idle" and agent.status ~= "stopped"
      if left > 0 and busy == want_busy then
        shown[i], left = true, left - 1
      end
    end
  end
  local out = { winbar_item(" # " .. group.channel .. " ", "BufferChatUserAvatar"), winbar_item(" ", "BufferChatMeta") }
  for i, agent in ipairs(info.agents) do
    if shown[i] then
      local color = agent_groups[agent.name] or "BufferChatMeta"
      local dot = AGENT_DOTS[agent.status] or { spinner_at(frame), "BufferChatThinking" }
      out[#out + 1] = winbar_item(" " .. dot[1] .. " ", dot[2] or color)
      out[#out + 1] = winbar_item(agent.name .. " ", agent.status == "stopped" and "BufferChatMuted" or color)
    end
  end
  if #info.agents > MAX_WINBAR_AGENTS then
    out[#out + 1] = winbar_item(" +" .. #info.agents - MAX_WINBAR_AGENTS, "BufferChatMeta")
  end
  local right = {}
  if info.others > 0 then
    right[#right + 1] = "+" .. info.others .. "ch"
  end
  if info.running > 0 then
    right[#right + 1] = info.running .. " running"
  end
  out[#out + 1] = "%<%=" .. winbar_item(table.concat(right, " · ") .. " ", "BufferChatMeta")
  return table.concat(out)
end

---@param session buffer_chat.Session|buffer_chat.Group
---@param frame? integer of the animation
---@param agent_groups? table<string, string>
---@return string
function M.build_winbar(session, frame, agent_groups)
  if session.is_group then
    return channel_winbar(session, frame, agent_groups or {})
  end
  local title = winbar_item(avatar(session.provider_name), "BufferChatAgent1Avatar")
    .. winbar_item(" " .. (session.group_name or session.provider_name) .. "  ", "BufferChatAgent1")
  local options = {}
  for _, label in ipairs({ session:model_label(), session:mode_label() }) do
    if label ~= "" then
      options[#options + 1] = label
    end
  end
  local right = {}
  if session.usage and type(session.usage.used) == "number" then
    local used = util.format_tokens(session.usage.used)
    local size = util.format_tokens(session.usage.size)
    right[#right + 1] = size ~= "" and (used .. "/" .. size) or used
  end
  if session.usage and type(session.usage.cost) == "number" and session.usage.cost > 0 then
    right[#right + 1] = string.format(session.usage.cost >= 0.01 and "$%.2f" or "$%.4f", session.usage.cost)
  end
  local dot, group = "●", "BufferChatToolOk"
  if session.state == "permission" then
    dot, group = "▲", "BufferChatPermission"
  elseif session.state == "error" then
    dot, group = "✖", "BufferChatError"
  elseif session.state == "stopped" then
    dot, group = "○", "BufferChatMuted"
  elseif session.state ~= "idle" then
    dot, group = spinner_at(frame), "BufferChatThinking"
  end
  return title
    .. winbar_item(table.concat(options, " · "), "BufferChatMeta")
    .. "%<%="
    .. winbar_item(table.concat(right, " · ") .. "  ", "BufferChatMeta")
    .. winbar_item(dot .. " " .. session.state .. " ", group)
end

---@param c1 integer
---@param c2 integer
---@param t number
---@return integer
local function blend_rgb(c1, c2, t)
  local r1, g1, b1 = math.floor(c1 / 0x10000) % 256, math.floor(c1 / 0x100) % 256, c1 % 256
  local r2, g2, b2 = math.floor(c2 / 0x10000) % 256, math.floor(c2 / 0x100) % 256, c2 % 256
  local r = math.floor(r1 + (r2 - r1) * t + 0.5)
  local g = math.floor(g1 + (g2 - g1) * t + 0.5)
  local b = math.floor(b1 + (b2 - b1) * t + 0.5)
  return r * 0x10000 + g * 0x100 + b
end

---@param name string
---@return integer?
local function resolve_hl_fg(name)
  local ok, hl = pcall(vim.api.nvim_get_hl, 0, { name = name, link = false })
  if ok and type(hl) == "table" and type(hl.fg) == "number" then
    return hl.fg
  end
  return nil
end

---@param prefix string
---@param dim_fg? integer
---@param mid_fg? integer
---@param peak_fg? integer
---@param fallback_links string[]
local function set_shimmer_ramp(prefix, dim_fg, mid_fg, peak_fg, fallback_links)
  if vim.o.termguicolors and dim_fg and mid_fg and peak_fg then
    local stops = {
      dim_fg,
      blend_rgb(dim_fg, mid_fg, 0.5),
      mid_fg,
      blend_rgb(mid_fg, peak_fg, 0.55),
      peak_fg,
    }
    for i = 1, SHIMMER_STOPS do
      vim.api.nvim_set_hl(0, prefix .. tostring(i), { fg = stops[i] })
    end
  else
    for i = 1, SHIMMER_STOPS do
      vim.api.nvim_set_hl(0, prefix .. tostring(i), { link = fallback_links[i] or fallback_links[#fallback_links] })
    end
  end
end

---@param prefix string
---@param char_idx integer
---@param char_count integer
---@param frame integer
---@return string
local function shimmer_group(prefix, char_idx, char_count, frame)
  local period = char_count + 6
  local center = (frame % period) - 2
  local dist = math.abs(char_idx - center)
  local idx
  if dist < 0.9 then
    idx = SHIMMER_STOPS
  elseif dist < 1.9 then
    idx = SHIMMER_STOPS - 1
  elseif dist < 2.9 then
    idx = SHIMMER_STOPS - 2
  elseif dist < 3.9 then
    idx = SHIMMER_STOPS - 3
  else
    idx = 1
  end
  return prefix .. tostring(idx)
end

---@param target buffer_chat.AnimTarget
---@param line string
---@param frame integer
---@param now_ns integer
---@return { row: integer, col: integer, opts: table }[]
function M.build_animation_extmarks(target, line, frame, now_ns)
  local marks = {}
  local line_len = #line
  if line_len == 0 then
    return marks
  end

  local spinner = M.SPINNER_FRAMES[(frame % #M.SPINNER_FRAMES) + 1]
  local is_tool = (target.kind == "tool")
  local ramp_prefix = is_tool and "BufferChatToolShimmer" or "BufferChatThinkingShimmer"
  local spinner_hl = is_tool and "BufferChatToolSpinner" or (ramp_prefix .. tostring(SHIMMER_STOPS))

  if target.spinner_col ~= nil and target.spinner_col >= 0 and target.spinner_col <= line_len then
    marks[#marks + 1] = {
      row = target.row,
      col = target.spinner_col,
      opts = {
        virt_text = { { spinner .. " ", spinner_hl } },
        virt_text_pos = "inline",
        priority = 260,
      },
    }
  end

  local col_start = math.max(0, target.col_start or 0)
  local col_end = math.min(line_len, target.col_end or line_len)
  if col_end > col_start then
    local slice = line:sub(col_start + 1, col_end)
    local char_spans = {}
    local i = 1
    while i <= #slice do
      local b = slice:byte(i)
      local char_len = 1
      if b >= 0xF0 then
        char_len = 4
      elseif b >= 0xE0 then
        char_len = 3
      elseif b >= 0xC0 then
        char_len = 2
      end
      local next_i = math.min(#slice + 1, i + char_len)
      char_spans[#char_spans + 1] = { col_start + i - 1, col_start + next_i - 1 }
      i = next_i
    end
    local count = #char_spans
    for ci, span in ipairs(char_spans) do
      marks[#marks + 1] = {
        row = target.row,
        col = span[1],
        opts = {
          end_row = target.row,
          end_col = span[2],
          hl_group = shimmer_group(ramp_prefix, ci - 1, count, frame),
          priority = 250,
        },
      }
    end
  end

  local virt_eol = {}
  if type(target.started_ns) == "number" and now_ns > target.started_ns then
    local elapsed = (now_ns - target.started_ns) / 1e9
    if elapsed >= 0.3 then
      virt_eol[#virt_eol + 1] = { string.format("  %.1fs", elapsed), "BufferChatMuted" }
    end
  end
  if is_tool then
    local bar = M.TOOL_BAR_FRAMES[(math.floor(frame / 2) % #M.TOOL_BAR_FRAMES) + 1]
    local bar_hl = ramp_prefix .. tostring(((frame % 2 == 0) and SHIMMER_STOPS or (SHIMMER_STOPS - 1)))
    virt_eol[#virt_eol + 1] = { "  " .. bar, bar_hl }
  end
  if #virt_eol > 0 then
    marks[#marks + 1] = {
      row = target.row,
      col = 0,
      opts = {
        virt_text = virt_eol,
        virt_text_pos = "eol",
        priority = 250,
      },
    }
  end

  return marks
end

---Whether two colors are too close to tell apart at a glance.
---@param c1 integer
---@param c2 integer
---@return boolean
local function similar_rgb(c1, c2)
  local diff = 0
  for _, unit in ipairs({ 0x10000, 0x100, 1 }) do
    diff = diff + math.abs(math.floor(c1 / unit) % 256 - math.floor(c2 / unit) % 256)
  end
  return diff < 72
end

---@param c integer
---@return number
local function luminance(c)
  local sum = 0
  for i, weight in ipairs({ 0.2126, 0.7152, 0.0722 }) do
    local v = math.floor(c / 0x100 ^ (3 - i)) % 256 / 255
    sum = sum + weight * (v <= 0.04045 and v / 12.92 or ((v + 0.055) / 1.055) ^ 2.4)
  end
  return sum
end

---Move a color towards the text color until it is easy to read on the background.
---@param fg integer
---@param bg integer
---@param text_fg integer
---@return integer
local function readable_rgb(fg, bg, text_fg)
  local function contrast(color)
    local a, b = luminance(color), luminance(bg)
    return (math.max(a, b) + 0.05) / (math.min(a, b) + 0.05)
  end
  -- If the text itself has little contrast, asking for more would make all colors the same.
  local enough = math.min(6, contrast(text_fg) * 0.7)
  for step = 0, 10 do
    local color = blend_rgb(fg, text_fg, step / 10)
    if contrast(color) >= enough then
      return color
    end
  end
  return text_fg
end

---Define the groups of the user and the agents from colors of the color scheme: `<name>` for the title text, and
---`<name>Line` for the background of the line.
local function set_speaker_highlights()
  local normal = vim.api.nvim_get_hl(0, { name = "Normal", link = false })
  -- Without a background (transparent), assume the usual one.
  local bg = normal.bg or (vim.o.background == "light" and 0xffffff or 0x000000)

  local text_fg = normal.fg or (vim.o.background == "light" and 0x000000 or 0xffffff)

  -- Text with a light background, for what is interactive in a channel.
  local function chip(name, fg, tint, bold)
    vim.api.nvim_set_hl(0, name, {
      fg = fg,
      bg = fg and blend_rgb(bg, fg, tint) or nil,
      bold = bold,
      underline = fg == nil,
      cterm = { bold = bold, underline = true },
      default = true,
    })
  end

  local function define(name, source, tint)
    local hl = vim.api.nvim_get_hl(0, { name = source, link = false })
    local fg = hl.fg and readable_rgb(hl.fg, bg, text_fg) or nil
    vim.api.nvim_set_hl(0, name, { fg = fg, ctermfg = hl.ctermfg, bold = true, cterm = { bold = true }, default = true })
    -- From the group itself, which the user may have defined.
    local title = vim.api.nvim_get_hl(0, { name = name, link = false })
    vim.api.nvim_set_hl(0, name .. "Avatar", {
      fg = title.fg and bg or nil,
      bg = title.fg,
      ctermfg = title.ctermfg,
      bold = true,
      reverse = title.fg == nil,
      cterm = { bold = true, reverse = true },
      default = true,
    })
    chip(name .. "Mention", title.fg, 0.16, true)
    vim.api.nvim_set_hl(0, name .. "Line", { bg = fg and blend_rgb(bg, fg, tint) or nil, default = true })
  end

  for name, source in pairs({ BufferChatRef = "Directory", BufferChatDep = "DiagnosticWarn", BufferChatCmd = "Keyword" }) do
    local fg = resolve_hl_fg(source)
    chip(name, fg and readable_rgb(fg, bg, text_fg), 0.12, false)
  end
  chip("BufferChatMention", text_fg, 0.12, true)
  local everyone = resolve_hl_fg("Special")
  chip("BufferChatMentionAll", everyone and readable_rgb(everyone, bg, text_fg), 0.16, true)

  define("BufferChatUser", "BufferChatRoleUser", 0.08)
  define("BufferChatRecalled", "Comment", 0)

  local used = { resolve_hl_fg("BufferChatRoleUser") }
  local distinct, rest = {}, {}
  for _, source in ipairs({
    "BufferChatRoleAssistant",
    "String",
    "Constant",
    "Type",
    "Special",
    "DiagnosticWarn",
    "DiagnosticOk",
    "DiagnosticHint",
    "DiagnosticError",
  }) do
    local fg = resolve_hl_fg(source)
    local taken = fg == nil
    for _, other in ipairs(used) do
      taken = taken or similar_rgb(fg, other)
    end
    if taken then
      rest[#rest + 1] = source
    else
      used[#used + 1] = fg
      distinct[#distinct + 1] = source
    end
  end
  vim.list_extend(distinct, rest)
  for i = 1, AGENT_COLORS do
    define("BufferChatAgent" .. i, distinct[i], 0.06)
  end
end

function M.setup_highlights()
  local defs = {
    BufferChatTitle = { link = "Title" },
    BufferChatRoleUser = { link = "Function" },
    BufferChatRoleAssistant = { link = "Keyword" },
    BufferChatThought = { link = "Comment" },
    BufferChatThoughtHeader = { link = "SpecialComment" },
    BufferChatThoughtBorder = { link = "NonText" },
    BufferChatThinking = { link = "DiagnosticInfo" },
    BufferChatToolOk = { link = "DiagnosticOk" },
    BufferChatToolRunning = { link = "DiagnosticInfo" },
    BufferChatToolSpinner = { link = "Special" },
    BufferChatShell = { link = "Special" },
    BufferChatPath = { link = "Directory" },
    BufferChatPermission = { link = "DiagnosticWarn" },
    BufferChatError = { link = "DiagnosticError" },
    BufferChatMuted = { link = "Comment" },
    BufferChatMeta = { link = "Comment" },
    BufferChatActionHint = { link = "Comment" },
    BufferChatCardBorder = { link = "DiagnosticWarn" },
    BufferChatComposerEdit = { link = "DiagnosticWarn" },
    BufferChatSeparator = { link = "NonText" },
    BufferChatPromptHeader = { link = "BufferChatUser" },
  }
  for name, spec in pairs(defs) do
    spec.default = true
    vim.api.nvim_set_hl(0, name, spec)
  end
  set_speaker_highlights()

  local muted_fg = resolve_hl_fg("BufferChatMuted") or resolve_hl_fg("Comment")
  local think_fg = resolve_hl_fg("BufferChatThinking") or resolve_hl_fg("DiagnosticInfo")
  local tool_fg = resolve_hl_fg("BufferChatToolRunning") or resolve_hl_fg("DiagnosticInfo")
  local accent_fg = resolve_hl_fg("BufferChatToolSpinner") or resolve_hl_fg("Special")
  local normal_fg = resolve_hl_fg("Normal")

  local think_peak = (accent_fg and normal_fg) and blend_rgb(accent_fg, normal_fg, 0.35) or (accent_fg or normal_fg)
  local tool_peak = (tool_fg and normal_fg) and blend_rgb(tool_fg, normal_fg, 0.5) or (accent_fg or normal_fg)

  set_shimmer_ramp(
    "BufferChatThinkingShimmer",
    muted_fg,
    think_fg,
    think_peak,
    { "Comment", "Comment", "DiagnosticInfo", "Special", "Title" }
  )
  set_shimmer_ramp(
    "BufferChatToolShimmer",
    muted_fg or tool_fg,
    tool_fg,
    tool_peak,
    { "Comment", "DiagnosticInfo", "DiagnosticInfo", "Function", "Special" }
  )

  if not hl_autocmd_registered then
    hl_autocmd_registered = true
    local group = vim.api.nvim_create_augroup("BufferChatHighlights", { clear = true })
    vim.api.nvim_create_autocmd("ColorScheme", {
      group = group,
      callback = function()
        M.setup_highlights()
      end,
    })
  end
end

return M
