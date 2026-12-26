local changes = require("buffer-chat.changes")
local completion_blink = require("buffer-chat.completion.blink")
local config = require("buffer-chat.config")
local group_mod = require("buffer-chat.group")
local permission = require("buffer-chat.permission")
local providers = require("buffer-chat.providers")
local render = require("buffer-chat.render")
local session_mod = require("buffer-chat.session")
local util = require("buffer-chat.util")

local M = {}

local sep_ns = vim.api.nvim_create_namespace("buffer_chat_boundary")
local hl_ns = vim.api.nvim_create_namespace("buffer_chat_highlights")
local anim_ns = vim.api.nvim_create_namespace("buffer_chat_anim")
local rail_ns = vim.api.nvim_create_namespace("buffer_chat_rails")
local prompt_ns = vim.api.nvim_create_namespace("buffer_chat_prompt")

---@type table<integer, buffer_chat.View>
local views_by_buf = {}
---@type integer?
local last_buf = nil
local view_seq = 0

---@class buffer_chat.View
---@field buf integer
---@field session buffer_chat.Session|buffer_chat.Group
---@field private _group? boolean
---@field private _channel? string name of the channel that this view shows
---@field private _edit? { msg: buffer_chat.GroupMessage, draft: string } channel: the sent message that is in the prompt, and what was there before
---@field private _logs table<buffer_chat.Session, buffer_chat.View> channel: views of the agents' sessions
---@field private _saved_logs table<string, { url: string, view?: buffer_chat.View, session?: buffer_chat.Session }> channel: agents' sessions of earlier runs, by session id
---@field private _goto_output? string answer to show once the resumed session is loaded
---@field private _log_of? buffer_chat.View the channel whose agent this view shows
---@field private _provider_name string
---@field private _resolved table
---@field private _cwd? string
---@field private _auth_hint? string
---@field private _sep_mark? integer
---@field private _protected_end_row integer
---@field private _last_prompt_lines string[]
---@field private _internal_edit integer
---@field private _restore_pending boolean
---@field private _restore_snap boolean
---@field private _ranges buffer_chat.BlockRange[]
---@field private _anim_targets buffer_chat.AnimTarget[]
---@field private _titles buffer_chat.Title[]
---@field private _title_marks table<buffer_chat.Title, integer>
---@field private _hinted? buffer_chat.Title title that shows the keys for the message at the cursor
---@field private _rails table<integer, string>
---@field private _agent_groups table<string, string>
---@field private _width? integer the transcript was rendered for
---@field private _anim_frame integer
---@field private _anim_timer? uv.uv_timer_t
---@field private _anim_running boolean
---@field private _timer? uv.uv_timer_t
---@field private _dirty boolean
---@field private _closed boolean
---@field private _initial_prompt? string
---@field private _unloaded_prompt? string[] the unsent prompt, from when the buffer is unloaded until it is set up again
---@field private _relist? boolean the buffer was unloaded, and is listed again when it is shown
---@field private _unseen? boolean a turn ended while the chat was not visible
local View = {}
View.__index = View

---@param buf integer
---@return buffer_chat.View?
function M.get(buf)
  return views_by_buf[buf]
end

---@return buffer_chat.View?
function M.current_or_last()
  local cur = vim.api.nvim_get_current_buf()
  if views_by_buf[cur] then
    return views_by_buf[cur]
  end
  if last_buf and views_by_buf[last_buf] and vim.api.nvim_buf_is_valid(last_buf) then
    return views_by_buf[last_buf]
  end
  for buf, view in pairs(views_by_buf) do
    if vim.api.nvim_buf_is_valid(buf) and not view._log_of then
      return view
    end
  end
  return nil
end

---Go to a chat that needs an answer, or else to one that finished while it was not visible.
---@return boolean
function M.goto_waiting()
  local cur = vim.api.nvim_get_current_buf()
  local target, target_rank
  for buf, view in pairs(views_by_buf) do
    if buf ~= cur and not view._log_of and vim.api.nvim_buf_is_valid(buf) then
      local rank = #view.session.pending_permissions > 0 and 0 or (view._unseen and 1 or nil)
      if rank and (not target or rank < target_rank or (rank == target_rank and buf < target)) then
        target, target_rank = buf, rank
      end
    end
  end
  if not target then
    util.notify("no other chat is waiting for you", vim.log.levels.INFO)
    return false
  end
  local win = vim.fn.win_findbuf(target)[1]
  if win then
    vim.api.nvim_set_current_win(win)
  elseif not pcall(vim.api.nvim_set_current_buf, target) then
    vim.cmd("sbuffer " .. target)
  end
  return true
end

---@param provider_name string
---@param preferred_buf? integer
---@return buffer_chat.View?
function M.find_running(provider_name, preferred_buf)
  local function is_usable(view)
    return view
      and not view._closed
      and view.session
      and view.session.provider_name == provider_name
      and view.session:is_started()
      and view.session.driver
      and view.session.driver:is_running()
      and type(view.session.driver.list_sessions) == "function"
  end

  if preferred_buf and vim.api.nvim_buf_is_valid(preferred_buf) and is_usable(views_by_buf[preferred_buf]) then
    return views_by_buf[preferred_buf]
  end
  if last_buf and vim.api.nvim_buf_is_valid(last_buf) and is_usable(views_by_buf[last_buf]) then
    return views_by_buf[last_buf]
  end
  for buf, view in pairs(views_by_buf) do
    if vim.api.nvim_buf_is_valid(buf) and is_usable(view) then
      return view
    end
  end
  return nil
end

---@param buf integer
local function set_buf_options(buf)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "markdown"
  vim.bo[buf].modifiable = true
  vim.b[buf].buffer_chat = true
end

---Set up a chat buffer without showing it.
---@param buf integer
---@param buf_name string
---@param fields table initial fields of the view
---@param warm_client? table
---@return buffer_chat.View
local function attach_view(buf, buf_name, fields, warm_client)
  set_buf_options(buf)
  pcall(vim.api.nvim_buf_set_name, buf, buf_name)

  local self = setmetatable({
    buf = buf,
    session = nil,
    _sep_mark = nil,
    _protected_end_row = 4,
    _last_prompt_lines = { "" },
    _internal_edit = 0,
    _restore_pending = false,
    _restore_snap = false,
    _ranges = {},
    _anim_targets = {},
    _titles = {},
    _title_marks = {},
    _rails = {},
    _agent_groups = {},
    _anim_frame = 0,
    _anim_timer = nil,
    _anim_running = false,
    _timer = nil,
    _dirty = false,
    _closed = false,
    _logs = {},
    _saved_logs = {},
  }, View)
  for key, value in pairs(fields) do
    self[key] = value
  end

  self.session = self:_create_session(warm_client)
  views_by_buf[buf] = self

  -- Initialize empty structure before switching window in
  self:_init_buffer()
  self:_setup_keymaps()
  self:_setup_commands()
  self:_setup_autocmds()
  self:_setup_buf_guard()
  return self
end

---@param buf integer
local function show_buf(buf)
  if views_by_buf[buf] then
    views_by_buf[buf]:_restore_buffer()
  end
  vim.api.nvim_set_current_buf(buf)
  local win = vim.api.nvim_get_current_win()
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
end

---Leave room for the bar at the left in lines that wrap. Only for this buffer in the window.
local function indent_wrapped_lines()
  vim.wo[0][0].showbreak = "  "
end

---@param buf? integer buffer to use instead of a new one
---@param name string shown in the buffer name
---@param fields table initial fields of the view
---@param opts { load_session_id?: string, warm_client?: table, buf_name?: string }
---@return buffer_chat.View
local function create_view(buf, name, fields, opts)
  view_seq = view_seq + 1
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    buf = vim.api.nvim_create_buf(true, true)
  end
  local self = attach_view(buf, opts.buf_name or string.format("buffer-chat://%s/%d", name, view_seq), fields, opts.warm_client)
  last_buf = buf
  show_buf(buf)

  self:render_now()
  if self._initial_prompt then
    self:append_prompt_text(self._initial_prompt)
    self._initial_prompt = self:get_prompt_text()
  end
  self:focus_prompt(false)
  completion_blink.register()

  self.session:start(opts.load_session_id)
  return self
end

---@param opts? { provider?: string, cwd?: string, load_session_id?: string, buf?: integer, warm_client?: table, overrides?: table, initial_prompt?: string, buf_name?: string, goto_output?: string }
---@return buffer_chat.View?
function M.open(opts)
  opts = opts or {}
  render.setup_highlights()

  local function discard_warm()
    if opts.warm_client and type(opts.warm_client.discard) == "function" then
      opts.warm_client:discard()
      opts.warm_client = nil
    end
  end

  local buf = opts.buf
  if buf and views_by_buf[buf] and (views_by_buf[buf]._group or views_by_buf[buf]._log_of) then
    buf = nil
  end
  if buf and vim.api.nvim_buf_is_valid(buf) and views_by_buf[buf] then
    local existing = views_by_buf[buf]
    if existing:load_session(opts) then
      return existing
    end
    return nil
  end
  -- Never hijack special plugin/UI buffers (e.g. snacks_dashboard, help, terminal, quickfix).
  if buf and (not vim.api.nvim_buf_is_valid(buf) or vim.bo[buf].buftype ~= "") then
    buf = nil
  end

  local provider_name, provider_cfg = config.get_provider(opts.provider)
  if not provider_cfg then
    discard_warm()
    util.notify("unknown provider: " .. tostring(provider_name), vim.log.levels.ERROR)
    return nil
  end
  if opts.overrides then
    provider_cfg = vim.tbl_extend("force", provider_cfg, opts.overrides)
  end

  local resolved, resolve_err = providers.resolve(provider_name, provider_cfg)
  if not resolved then
    discard_warm()
    util.notify(resolve_err or ("failed to resolve provider: " .. tostring(provider_name)), vim.log.levels.ERROR)
    return nil
  end

  return create_view(buf, provider_name, {
    _provider_name = provider_name,
    _resolved = resolved,
    _cwd = opts.cwd or resolved.cwd,
    _auth_hint = resolved.auth_hint,
    _initial_prompt = opts.initial_prompt,
    _goto_output = opts.goto_output,
  }, opts)
end

---Open a channel of a directory, by default the main one. It keeps its messages across restarts.
---@param opts? { cwd?: string, channel?: string }
---@return buffer_chat.View? nil if the name of the channel is not valid
function M.open_channel(opts)
  local channel, err = group_mod.channel_name(opts and opts.channel)
  if not channel then
    util.notify(err or "invalid channel name", vim.log.levels.WARN)
    return nil
  end
  render.setup_highlights()
  local cwd = vim.fs.normalize(opts and opts.cwd or vim.fn.getcwd())
  for buf, view in pairs(views_by_buf) do
    if view._group and view._cwd == cwd and view._channel == channel and vim.api.nvim_buf_is_valid(buf) then
      local win = vim.fn.bufwinid(buf)
      if win ~= -1 then
        vim.api.nvim_set_current_win(win)
      else
        show_buf(buf)
      end
      return view
    end
  end
  return create_view(nil, "channel-" .. channel, { _group = true, _provider_name = "group", _cwd = cwd, _channel = channel }, {})
end

---The channels of a directory: the main one, those with messages, and those that are open.
---@param cwd? string
---@return { name: string, status: string }[] main one first
function M.channels(cwd)
  cwd = vim.fs.normalize(cwd or vim.fn.getcwd())
  local views, names = {}, { group_mod.MAIN }
  local function add(name)
    if not vim.tbl_contains(names, name) then
      names[#names + 1] = name
    end
  end
  for buf, view in pairs(views_by_buf) do
    if view._group and view._cwd == cwd and vim.api.nvim_buf_is_valid(buf) then
      views[view._channel] = view
      add(view._channel)
    end
  end
  vim.iter(group_mod.saved_channels(cwd)):each(add)
  table.sort(names, function(a, b)
    if (a == group_mod.MAIN) ~= (b == group_mod.MAIN) then
      return a == group_mod.MAIN
    end
    return a < b
  end)
  return vim.tbl_map(function(name)
    local view, status = views[name], {}
    if view then
      local running, waiting = view.session:task_counts()
      if #view.session.pending_permissions > 0 then
        status[#status + 1] = "needs your answer"
      end
      if running > 0 then
        status[#status + 1] = running .. " running"
      end
      if waiting > 0 then
        status[#status + 1] = waiting .. " waiting"
      end
      if view._unseen then
        status[#status + 1] = "new answers"
      end
    end
    return { name = name, status = table.concat(status, ", ") }
  end, names)
end

---Let the user choose a channel, or name a new one.
---@param cwd? string
function M.select_channel(cwd)
  local items = M.channels(cwd)
  items[#items + 1] = { status = "" }
  vim.ui.select(items, {
    prompt = "Channel",
    format_item = function(item)
      if not item.name then
        return "New channel..."
      end
      return "#" .. item.name .. (item.status ~= "" and (" — " .. item.status) or "")
    end,
  }, function(item)
    if item and item.name then
      M.open_channel({ cwd = cwd, channel = item.name })
    elseif item then
      vim.ui.input({ prompt = "Name of the new channel: " }, function(name)
        if name and vim.trim(name) ~= "" then
          M.open_channel({ cwd = cwd, channel = name })
        end
      end)
    end
  end)
end

---Send the prompt given to open() once the CLI is ready, unless the user edited it meanwhile.
---If the CLI never gets ready, the text stays in the prompt area.
function View:_send_initial_prompt()
  local text = self._initial_prompt
  self._initial_prompt = nil
  if not text or self:get_prompt_text() ~= text then
    return
  end
  if self.session:send_prompt(text) then
    self:clear_prompt()
    self:render_now()
    self:focus_prompt(false)
  end
end

---@param blk? buffer_chat.Block
---@return boolean
function View:_should_auto_prompt(blk)
  if not blk or blk.perm_state ~= "pending" or blk._prompting or blk._auto_prompted then
    return false
  end
  if blk.is_question then
    return config.options.auto_prompt_questions ~= false
  end
  return config.options.auto_prompt_permissions ~= false
end

function View:_maybe_auto_prompt()
  if self._closed or not self.session then
    return
  end
  if vim.api.nvim_get_current_buf() ~= self.buf then
    return
  end
  local blk = self.session.pending_permissions[1]
  if not self:_should_auto_prompt(blk) then
    return
  end
  local session = self.session
  blk._auto_prompted = true
  vim.schedule(function()
    if self._closed or self.session ~= session or blk.perm_state ~= "pending" or blk._prompting then
      return
    end
    if session.pending_permissions[1] ~= blk then
      return
    end
    if vim.api.nvim_get_current_buf() ~= self.buf then
      blk._auto_prompted = false
      return
    end
    if vim.api.nvim_get_mode().mode:sub(1, 1) == "i" then
      vim.cmd("stopinsert")
    end
    permission.respond(session, "select")
  end)
end

function View:_notify_turn_end()
  local outcome = self.session.last_outcome
  if outcome == "cancelled" or vim.fn.bufwinid(self.buf) ~= -1 then
    return
  end
  self._unseen = true
  if config.options.notify_turn_end == false then
    return
  end
  local title = self.session.title and (" (" .. self.session.title .. ")") or ""
  local what = outcome == "failed" and " failed" or " finished"
  util.notify(
    (self.session.last_speaker or self.session.provider_name) .. title .. what .. ", :BufferChatNext to open it",
    outcome == "failed" and vim.log.levels.ERROR or vim.log.levels.INFO
  )
end

-- Changes that come often and need no answer from the user, so several of them are drawn at once.
local DRAWN_LATER = { stream = true, tool_stream = true, tool = true, plan = true }

---@param reason string
function View:_on_session_change(reason)
  if reason == "commands" or reason == "skills" then
    return
  end
  if self._edit and not self.session:is_editable(self._edit.msg) then
    -- Its tasks were cancelled. Do not lose what the user has typed.
    local changed = vim.trim(self:get_prompt_text()) ~= self._edit.msg.text
    self:_end_edit(changed and self._edit.draft == "")
  end
  if DRAWN_LATER[reason] then
    self:schedule_render()
  elseif reason == "usage" then
    -- Only the winbar shows it.
    self:_update_winbar(self._anim_frame)
  elseif reason == "toggle" then
    self:render_now(nil, false, true)
  else
    self:render_now()
    if reason == "permission" then
      self:_maybe_auto_prompt()
    elseif reason == "turn_end" and not self._log_of then
      self:_notify_turn_end()
    elseif reason == "ready" then
      self:_send_initial_prompt()
      if self._goto_output then
        self:_show_output(self._goto_output)
        self._goto_output = nil
      end
    end
  end
end

---Create the buffer that shows the session of a group member.
---@param member buffer_chat.Session
---@return buffer_chat.View
function View:_create_log(member)
  if not member.log_url then
    view_seq = view_seq + 1
    member.log_url = string.format("buffer-chat://%s/%d", (member.group_name:gsub("[^%w_.\128-\255-]", "-")), view_seq)
  end
  local log = attach_view(vim.api.nvim_create_buf(false, true), member.log_url, {
    session = member,
    _provider_name = member.provider_name,
    _cwd = member.cwd,
    _log_of = self,
  })
  self._logs[member] = log
  return log
end

---Delete the buffers of all member sessions.
function View:_delete_logs()
  local logs = self._logs
  self._logs = {}
  -- Deferred: buffers cannot always be deleted while another one is being wiped out.
  vim.schedule(function()
    for _, log in pairs(logs) do
      if vim.api.nvim_buf_is_valid(log.buf) then
        pcall(vim.api.nvim_buf_delete, log.buf, { force = true })
      end
    end
  end)
end

---In a channel, the range of the task whose title or status line is at a row.
---@param row0 integer
---@return buffer_chat.BlockRange?
function View:_task_range_at(row0)
  if not self._group then
    return nil
  end
  for _, r in ipairs(self._ranges) do
    local owner = self.session.turn_of[r.block_id]
    if owner and owner.id == r.block_id and (row0 == r.anchor_row or row0 == r.title_row) then
      return r
    end
  end
  return nil
end

---In a channel, the topic of the title or status line at the cursor.
---@return string?
function View:topic_at_cursor()
  if vim.api.nvim_get_current_buf() ~= self.buf then
    return nil
  end
  local range = self:_task_range_at(vim.api.nvim_win_get_cursor(0)[1] - 1)
  return range and self.session.turn_of[range.block_id].name
end

---Put the cursor where the agent started to work on an answer.
---@param output string
function View:_show_output(output)
  if vim.api.nvim_get_current_buf() ~= self.buf then
    return
  end
  local start, found = nil, nil
  for _, blk in ipairs(self.session.blocks) do
    if blk.kind == "user" then
      start = nil
    else
      start = start or blk.id
      local text = blk.kind == "assistant" and not blk.parent_id and vim.trim(blk.text or "") or ""
      if text ~= "" and vim.startswith(output, text) then
        found = start
      end
    end
  end
  for _, r in ipairs(self._ranges) do
    if found and r.block_id == found then
      vim.api.nvim_win_set_cursor(0, { r.anchor_row + 1, 0 })
      vim.cmd("normal! zt")
      self:_sync_modifiable()
      return
    end
  end
end

---Go to the answer that the `#r12` at the cursor refers to. From a log, this opens the channel.
---@return boolean handled false if there is no `#r12` at the cursor
function View:goto_answer_at_cursor()
  local home = self._log_of or self
  if not home._group or home._closed then
    return false
  end
  local line, col = vim.api.nvim_get_current_line(), vim.api.nvim_win_get_cursor(0)[2] + 1
  local id
  for start, digits, stop in line:gmatch("()#r(%d+)()") do
    if col >= start and col < stop and not line:sub(start - 1, start - 1):match("[%w_/#]") and not line:match("^[%w_]", stop) then
      id = tonumber(digits)
    end
  end
  if not id then
    return false
  end
  -- The rows have to be those of the current text.
  home:render_now()
  for _, r in ipairs(home._ranges) do
    local task = home.session.turn_of[r.block_id]
    if task and task.id == r.block_id and task.reply_id == id then
      vim.cmd("normal! m'")
      if home ~= self then
        show_buf(home.buf)
      end
      -- The title, where the keys for the answer work.
      vim.api.nvim_win_set_cursor(0, { (r.title_row or r.anchor_row) + 1, 0 })
      vim.cmd("normal! zt")
      home:_sync_modifiable()
      return true
    end
  end
  util.notify(string.format("there is no answer #r%d", id), vim.log.levels.INFO)
  return true
end

---Open the session of a task that ran before the channel was opened. It is resumed as a chat of its own:
---the agent's session in the group is a new one.
---@param task buffer_chat.GroupTask
function View:_open_saved_log(task)
  local saved = self._saved_logs[task.session_id]
  local view = saved.view
  -- The user may have started another session in that buffer.
  if view and not view._closed and view.session == saved.session and vim.api.nvim_buf_is_valid(view.buf) then
    show_buf(view.buf)
    if view.session:is_started() then
      view:_show_output(task.output)
    else
      view._goto_output = task.output
    end
    return
  end
  view = M.open({
    provider = task.provider,
    cwd = self._cwd,
    load_session_id = task.session_id,
    buf_name = vim.fn.bufexists(saved.url) == 0 and saved.url or nil,
    goto_output = task.output,
  })
  saved.view, saved.session = view, view and view.session
end

---In a channel, put a message that an agent has not started on back in the prompt: the one at the cursor, or
---the only one there is. Its waiting tasks are on hold until it is sent or the edit is left.
function View:edit_message()
  if self._edit then
    util.notify("already editing a message; send it first, or leave it with " .. self:_leave_edit_hint(), vim.log.levels.INFO)
    return
  end
  local row0 = vim.api.nvim_win_get_cursor(0)[1] - 1
  local range = self:_task_range_at(row0)
  for _, r in ipairs(range and {} or self._ranges) do
    if row0 >= r.start_row and row0 <= r.end_row then
      range = r
    end
  end
  local msg = range and not self:is_row_in_prompt(row0) and self.session:message_of(range.block_id) or nil
  if not msg then
    local list = self.session:editable_messages()
    if #list ~= 1 then
      util.notify(#list == 0 and "no message is waiting" or "several messages are waiting; move the cursor to one", vim.log.levels.INFO)
      return
    end
    msg = list[1]
  end
  if not self.session:begin_edit(msg) then
    util.notify("no agent is waiting to start on this message; send a new one", vim.log.levels.INFO)
    return
  end
  self._edit = { msg = msg, draft = self:get_prompt_text() }
  self:_set_prompt(msg.text)
  self:render_now()
  self:focus_prompt(false)
end

---In a channel, withdraw the message or answer at the cursor.
function View:recall_at_cursor()
  local row0 = vim.api.nvim_win_get_cursor(0)[1] - 1
  local range = self:_task_range_at(row0)
  for _, r in ipairs((range or self:is_row_in_prompt(row0)) and {} or self._ranges) do
    if row0 >= r.start_row and row0 <= r.end_row then
      range = r
    end
  end
  local msg = range and self.session:recallable_at(range.block_id)
  if not msg then
    util.notify("move the cursor to one of your messages or to an answer to recall it", vim.log.levels.INFO)
    return
  end
  local ok, err = self.session:recall({ msg })
  if not ok then
    util.notify(err or "failed to recall", vim.log.levels.WARN)
  end
end

---Choose a message or answer to withdraw.
function View:select_recall()
  local session = self.session
  vim.ui.select(session:recallable(), {
    prompt = "Recall from #" .. self._channel,
    format_item = function(item)
      return item.label
    end,
  }, function(item)
    if not item or self._closed or self.session ~= session then
      return
    end
    local ok, err = session:recall({ item.msg })
    if not ok then
      util.notify(err or "failed to recall", vim.log.levels.WARN)
    end
  end)
end

---@return string
function View:_leave_edit_hint()
  local key = config.options.keymaps.cancel
  return key and (key .. " in the prompt") or "sending it unchanged"
end

---Leave the message as it was, and put back what was in the prompt before.
---@param keep_text? boolean leave the prompt as it is
function View:_end_edit(keep_text)
  local edit = self._edit
  self._edit = nil
  if not keep_text then
    self:_set_prompt(edit.draft)
  end
  self.session:end_edit(edit.msg)
end

---@param text string
function View:_set_prompt(text)
  self:clear_prompt()
  self:append_prompt_text(text)
end

---Cancel the turn. In a channel, cancel the task whose name or status line is at the cursor, or all if there is none.
---In the prompt, while a sent message is edited, leave the edit instead.
function View:cancel_at_cursor()
  if self._log_of then
    if not self.session.removed then
      self._log_of.session:cancel_topic(self.session.group_name)
    end
    return
  end
  if self._edit and self:is_cursor_in_prompt() then
    self:_end_edit()
    self:focus_prompt(false)
    return
  end
  local range = self:_task_range_at(vim.api.nvim_win_get_cursor(0)[1] - 1)
  if not range then
    self.session:cancel()
  elseif not self.session:cancel_task(self.session.turn_of[range.block_id]) then
    util.notify("this task is already over; move the cursor off its title to cancel all tasks", vim.log.levels.INFO)
  end
end

---In a channel, open the log of the agent whose name or status line is at the cursor.
---@return boolean
function View:open_log_at_cursor()
  local range = self:_task_range_at(vim.api.nvim_win_get_cursor(0)[1] - 1)
  if not range then
    return false
  end
  local task = self.session.turn_of[range.block_id]
  if not task.member then
    if task.log_url then
      self:_open_saved_log(task)
    elseif task.state == "over" and task.output then
      util.notify("no log: this answer was saved without its session", vim.log.levels.INFO)
    else
      util.notify("no log: this task has not started", vim.log.levels.INFO)
    end
    return true
  end
  local log = self._logs[task.member]
  if not log or log._closed or not vim.api.nvim_buf_is_valid(log.buf) then
    log = self:_create_log(task.member)
  end
  show_buf(log.buf)
  log:render_now()
  log:focus_prompt(false)
  if task.state == "over" and not task.first_id and task.output then
    -- The session was resumed since, so its blocks are new ones.
    log:_show_output(task.output)
  elseif task.state ~= "running" then
    for _, r in ipairs(log._ranges) do
      if r.block_id == task.first_id then
        vim.api.nvim_win_set_cursor(0, { r.anchor_row + 1, 0 })
        vim.cmd("normal! zt")
        log:_sync_modifiable()
        break
      end
    end
  end
  return true
end

---Put a mention before a message. A quote or code block has to stay at the start of its line, or the mentions
---in it would count.
---@param mention string
---@param text string
---@return string
local function with_mention(mention, text)
  local sep = (text:match("^>") or text:match("^```") or text:match("^~~~")) and "\n" or " "
  return mention .. sep .. text
end

---In a channel, reply to the topic of the title at the cursor in a small window. The prompt is not used.
---Text that is not sent is there again the next time.
function View:reply_at_cursor()
  local row0 = vim.api.nvim_win_get_cursor(0)[1] - 1
  local range = self:_task_range_at(row0)
  if not range then
    return
  end
  local session = self.session
  local name = session.turn_of[range.block_id].name
  local mention = "@" .. name
  if not session.topics[name] then
    util.notify(name .. " was removed from this channel", vim.log.levels.INFO)
    return
  end
  if group_mod.parse_mentions(mention, session:topic_names())[1] ~= name then
    util.notify("cannot continue " .. name .. ": its provider is not configured", vim.log.levels.INFO)
    return
  end
  self._reply_drafts = self._reply_drafts or setmetatable({}, { __mode = "k" })
  local drafts = self._reply_drafts[session] or {}
  self._reply_drafts[session] = drafts

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = "buffer-chat-reply"
  vim.b[buf].completion = false
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(drafts[name] or "", "\n", { plain = true }))
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "win",
    win = vim.api.nvim_get_current_win(),
    bufpos = { row0, 0 },
    row = 1,
    col = 0,
    width = math.max(20, math.min(80, vim.o.columns - 4)),
    height = 1,
    style = "minimal",
    border = "rounded",
    title = string.format(" %s · quick reply ", name),
    footer = " ↵ send · <C-j> new line · <Esc><Esc> keep ",
  })
  local color = self._agent_groups[name]
  if color then
    vim.wo[win].winhighlight = string.format("FloatBorder:%s,FloatTitle:%s,FloatFooter:BufferChatMeta", color, color)
  end
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true

  local function get_text()
    return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
  end
  local done = false
  local function close(draft)
    if done then
      return
    end
    done = true
    drafts[name] = draft and vim.trim(draft) ~= "" and draft or nil
    if vim.api.nvim_get_current_win() == win then
      vim.cmd("stopinsert")
    end
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
  end
  local function cancel()
    close(get_text())
  end
  local function send()
    local text = vim.trim(get_text())
    local ok, err = text ~= "", "message is empty"
    if ok and (self._closed or self.session ~= session) then
      ok, err = false, "this chat was cleared or closed"
    elseif ok and not session.topics[name] then
      -- The text would be a note.
      ok, err = false, name .. " was removed from this channel"
    end
    if ok then
      ok, err = session:send_prompt(with_mention(mention, text))
    end
    if not ok then
      util.notify(err or "failed to send reply", vim.log.levels.WARN)
      return
    end
    close()
    util.notify("sent to " .. name, vim.log.levels.INFO)
  end
  local function fit()
    if vim.api.nvim_win_is_valid(win) then
      local height = vim.api.nvim_win_text_height(win, {}).all
      vim.api.nvim_win_set_height(win, math.max(1, math.min(height, 10, vim.o.lines - 6)))
    end
  end

  local km = config.options.keymaps
  local function map(mode, lhs, rhs)
    if lhs then
      vim.keymap.set(mode, lhs, rhs, { buffer = buf, silent = true, nowait = true })
    end
  end
  map({ "n", "i" }, "<CR>", send)
  map("i", km.send_insert, send)
  map("i", "<C-j>", "<CR>")
  map("i", "<S-CR>", "<CR>")
  map("n", "<Esc>", cancel)
  map("n", "q", cancel)
  map({ "n", "i" }, km.cancel, cancel)
  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, { buffer = buf, callback = fit })
  vim.api.nvim_create_autocmd("WinLeave", {
    buffer = buf,
    callback = function()
      if not done then
        local text = get_text()
        -- A window cannot be closed while it is being left.
        vim.schedule(function()
          close(text)
        end)
      end
    end,
  })
  fit()
  vim.api.nvim_win_set_cursor(win, { vim.api.nvim_buf_line_count(buf), 0 })
  vim.cmd("startinsert!")
end

---In a channel, add the answer (`#r12`) of the title at the cursor to the prompt, and go on typing there.
---`<C-o>` in Normal mode goes back to the title.
function View:refer_at_cursor()
  local range = self:_task_range_at(vim.api.nvim_win_get_cursor(0)[1] - 1)
  if not range then
    return
  end
  local task = self.session.turn_of[range.block_id]
  if not task.reply_id then
    util.notify("this task has no answer to refer to", vim.log.levels.INFO)
    return
  end
  local word = "#r" .. task.reply_id
  local first = self:_get_sep_row() + 2
  local lines = vim.api.nvim_buf_get_lines(self.buf, first, -1, false)
  local last = lines[#lines] or ""
  if last:match("^%s*>") then
    -- Ids in quoted lines do not count.
    vim.list_extend(lines, { "", word .. " " })
  else
    lines[math.max(#lines, 1)] = last .. ((last == "" or last:match("%s$")) and "" or " ") .. word .. " "
  end
  vim.cmd("normal! m'")
  self:_with_modifiable(function()
    vim.api.nvim_buf_set_lines(self.buf, first, -1, false, lines)
  end)
  self:_snapshot_prompt()
  self:focus_prompt(true)
end

---@param warm_client? table
---@return buffer_chat.Session
function View:_create_session(warm_client)
  if self._log_of then
    return self.session
  end
  local session
  local callbacks = {
    cwd = self._cwd,
    channel = self._channel,
    other_channels = function()
      local out = {}
      for _, view in pairs(views_by_buf) do
        if view ~= self and view._group and view._cwd == self._cwd and not view._closed then
          out[#out + 1] = view.session
        end
      end
      return out
    end,
    auth_hint = self._auth_hint,
    warm_client = warm_client,
    on_member = function(member, old)
      local log = old and self._logs[old]
      if log and not log._closed and vim.api.nvim_buf_is_valid(log.buf) then
        self._logs[old], self._logs[member] = nil, log
        log.session = member
        log:render_now()
      else
        self:_create_log(member)
      end
    end,
    on_member_change = function(member, reason)
      local log = self._logs[member]
      if log and not log._closed then
        log:_on_session_change(reason)
      end
    end,
    saved_log_url = function(name, session_id)
      if not self._saved_logs[session_id] then
        view_seq = view_seq + 1
        self._saved_logs[session_id] = { url = string.format("buffer-chat://%s/%d", (name:gsub("[^%w_.\128-\255-]", "-")), view_seq) }
      end
      return self._saved_logs[session_id].url
    end,
    on_change = function(reason)
      if not self._closed and self.session == session then
        self:_on_session_change(reason)
      end
    end,
    on_permission = function(blk)
      if self._closed or self.session ~= session then
        return
      end
      local cur_buf = vim.api.nvim_get_current_buf()
      local cur_view = views_by_buf[cur_buf]
      if cur_view and cur_view._log_of == self and vim.tbl_contains(cur_view.session.pending_permissions, blk) then
        cur_view:_maybe_auto_prompt()
      elseif cur_buf ~= self.buf then
        local tc = blk.tool_call or {}
        local title = tostring(tc.title or tc.name or "tool action")
        local kind_label = blk.is_question and "question" or "permission"
        util.notify(kind_label .. " requested (" .. title .. ") — open chat buffer to respond", vim.log.levels.WARN)
      else
        self:_maybe_auto_prompt()
      end
    end,
  }
  session = self._group and group_mod.new(callbacks) or session_mod.new(self._provider_name, self._resolved, callbacks)
  return session
end

---Replace the active CLI session in this buffer (optionally switching provider or resuming a session).
---@param opts? { provider?: string, cwd?: string, load_session_id?: string, warm_client?: table }
---@return boolean
function View:load_session(opts)
  opts = opts or {}
  local function discard_warm()
    if opts.warm_client and type(opts.warm_client.discard) == "function" then
      opts.warm_client:discard()
      opts.warm_client = nil
    end
  end
  if self._closed or self._log_of then
    discard_warm()
    return false
  end
  self._initial_prompt = nil
  local prev_provider = self._provider_name
  local provider_name, provider_cfg = config.get_provider(opts.provider or self._provider_name)
  if not provider_cfg then
    discard_warm()
    util.notify("unknown provider: " .. tostring(provider_name), vim.log.levels.ERROR)
    return false
  end
  local resolved, resolve_err = providers.resolve(provider_name, provider_cfg)
  if not resolved then
    discard_warm()
    util.notify(resolve_err or ("failed to resolve provider: " .. tostring(provider_name)), vim.log.levels.ERROR)
    return false
  end

  if self._timer then
    pcall(function()
      self._timer:stop()
    end)
  end
  self:_stop_anim_timer(false)
  self._anim_targets = {}
  self._dirty = false
  self._restore_pending = false
  self._restore_snap = false

  self._provider_name = provider_name
  self._resolved = resolved
  self._cwd = opts.cwd or resolved.cwd
  self._auth_hint = resolved.auth_hint

  if provider_name ~= prev_provider and vim.api.nvim_buf_is_valid(self.buf) then
    view_seq = view_seq + 1
    local buf_name = string.format("buffer-chat://%s/%d", provider_name, view_seq)
    pcall(vim.api.nvim_buf_set_name, self.buf, buf_name)
  end

  local old_session = self.session
  self.session = self:_create_session(opts.warm_client)
  if old_session then
    old_session:stop()
  end

  self:render_now({ "" }, true)
  for _, win in ipairs(vim.fn.win_findbuf(self.buf)) do
    if vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_call, win, function()
        vim.fn.winrestview({ topline = 1, topfill = 0, leftcol = 0, skipcol = 0 })
      end)
    end
  end
  self.session:start(opts.load_session_id)
  return true
end

---Start a fresh CLI session and clear the chat transcript in the Neovim buffer.
---In a channel this also archives the saved messages and ends all agent sessions. The agents stay, with new sessions.
function View:clear()
  if self._closed then
    return
  end
  if self._log_of then
    util.notify("use /clear in the channel; it ends all agents' sessions", vim.log.levels.WARN)
    return
  end
  local roster = {}
  if self._group then
    self.session:close()
    local ok, archived = self.session:archive()
    -- If the messages are still there, the agents are too.
    roster = ok and self.session:roster() or {}
    if archived then
      util.notify("earlier messages are kept in " .. vim.fn.fnamemodify(archived, ":~"))
    end
    self:_delete_logs()
  end
  self._initial_prompt = nil
  self._edit = nil
  if self._timer then
    pcall(function()
      self._timer:stop()
    end)
  end
  self:_stop_anim_timer(false)
  self._anim_targets = {}
  self._dirty = false
  self._restore_pending = false
  self._restore_snap = false

  local old_session = self.session
  self.session = self:_create_session()
  if old_session then
    old_session:stop()
  end
  if self._group then
    self.session:keep_topics(roster)
  end

  self:render_now({ "" }, true)
  for _, win in ipairs(vim.fn.win_findbuf(self.buf)) do
    if vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_call, win, function()
        vim.fn.winrestview({ topline = 1, topfill = 0, leftcol = 0, skipcol = 0 })
      end)
    end
  end
  self.session:start(nil)
end

function View:_with_modifiable(fn)
  if not vim.api.nvim_buf_is_valid(self.buf) then
    return
  end
  local prev = vim.bo[self.buf].modifiable
  if not prev then
    vim.bo[self.buf].modifiable = true
  end
  self._internal_edit = self._internal_edit + 1
  local ok, err = pcall(fn)
  self._internal_edit = math.max(0, self._internal_edit - 1)
  if vim.api.nvim_buf_is_valid(self.buf) and vim.bo[self.buf].modifiable ~= prev then
    vim.bo[self.buf].modifiable = prev
  end
  if not ok then
    error(err, 0)
  end
end

function View:_snapshot_prompt()
  if not vim.api.nvim_buf_is_valid(self.buf) then
    return
  end
  local lines = vim.api.nvim_buf_get_lines(self.buf, self._protected_end_row, -1, false)
  self._last_prompt_lines = (#lines > 0) and lines or { "" }
end

---@param snap_to_prompt? boolean
function View:_schedule_restore(snap_to_prompt)
  if self._closed then
    return
  end
  if snap_to_prompt then
    self._restore_snap = true
  end
  if self._restore_pending then
    return
  end
  self._restore_pending = true
  vim.schedule(function()
    if self._closed or not self._restore_pending or not vim.api.nvim_buf_is_valid(self.buf) then
      return
    end
    local snap = self._restore_snap == true
    self._restore_snap = false
    self:render_now(self._last_prompt_lines, snap)
  end)
end

function View:_setup_buf_guard()
  vim.api.nvim_buf_attach(self.buf, false, {
    on_bytes = function(_, _, _, sr, _, _, oer)
      if self._closed or not vim.api.nvim_buf_is_valid(self.buf) then
        return true
      end
      if self._internal_edit > 0 then
        return false
      end
      if self._restore_pending then
        return false
      end
      if sr < self._protected_end_row then
        local mode = vim.api.nvim_get_mode().mode:sub(1, 1)
        local line_count = vim.api.nvim_buf_line_count(self.buf)
        local crossed_boundary = (sr + oer) >= self._protected_end_row
        local snap = crossed_boundary or (line_count <= 1) or (mode == "i")
        self:_schedule_restore(snap)
        return false
      end
      local line_count = vim.api.nvim_buf_line_count(self.buf)
      if line_count <= self._protected_end_row then
        self._last_prompt_lines = { "" }
        self:_schedule_restore(true)
        return false
      end
      self:_snapshot_prompt()
      return false
    end,
  })
end

function View:_sync_modifiable()
  if self._closed or not vim.api.nvim_buf_is_valid(self.buf) then
    return
  end
  if vim.api.nvim_get_current_buf() ~= self.buf then
    return
  end
  local want = self:is_cursor_in_prompt()
  if vim.bo[self.buf].modifiable ~= want then
    vim.bo[self.buf].modifiable = want
  end
end

function View:_init_buffer()
  local lines = {
    "# Buffer Chat · " .. self.session.provider_name,
    "",
    render.SEPARATOR,
    render.PROMPT_HEADER,
    "",
  }
  self:_with_modifiable(function()
    vim.api.nvim_buf_set_lines(self.buf, 0, -1, false, lines)
  end)
  self._sep_mark = vim.api.nvim_buf_set_extmark(self.buf, sep_ns, 2, 0, {
    right_gravity = false,
  })
  self._protected_end_row = 4
  self._last_prompt_lines = { "" }
end

---Set up the buffer again after `:bdelete`, which keeps the buffer and its autocommands, but not its text, options,
---keymaps, and commands. The session goes on meanwhile, and the unsent prompt is kept.
function View:_restore_buffer()
  local prompt = self._unloaded_prompt
  if not prompt or self._closed or not vim.api.nvim_buf_is_valid(self.buf) then
    return
  end
  self._unloaded_prompt = nil
  -- First, so that loading does not look for a file of that name.
  vim.bo[self.buf].buftype = "nofile"
  vim.fn.bufload(self.buf)
  set_buf_options(self.buf)
  self._ranges, self._titles, self._title_marks, self._rails, self._hinted = {}, {}, {}, {}, nil
  self._restore_pending, self._restore_snap = false, false
  self:_with_modifiable(function()
    self:_init_buffer()
  end)
  self:_set_prompt(table.concat(prompt, "\n"))
  self:_setup_keymaps()
  self:_setup_commands()
  self:_setup_buf_guard()
  self:render_now()
end

---@return integer
function View:_get_sep_row()
  if not vim.api.nvim_buf_is_valid(self.buf) then
    return 0
  end
  if self._sep_mark then
    local pos = vim.api.nvim_buf_get_extmark_by_id(self.buf, sep_ns, self._sep_mark, {})
    if pos and pos[1] ~= nil then
      local line = vim.api.nvim_buf_get_lines(self.buf, pos[1], pos[1] + 1, false)[1]
      if line == render.SEPARATOR then
        return pos[1]
      end
    end
  end

  -- Recover boundary if user accidentally edited/deleted the separator line
  local all = vim.api.nvim_buf_get_lines(self.buf, 0, -1, false)
  for i = #all, 1, -1 do
    if all[i] == render.SEPARATOR then
      local row = i - 1
      self._sep_mark = vim.api.nvim_buf_set_extmark(self.buf, sep_ns, row, 0, {
        id = self._sep_mark,
        right_gravity = false,
      })
      return row
    end
  end
  for i = #all, 1, -1 do
    if all[i] == render.PROMPT_HEADER then
      return i - 1
    end
  end

  local row = #all
  self:_with_modifiable(function()
    vim.api.nvim_buf_set_lines(self.buf, row, row, false, {
      render.SEPARATOR,
      render.PROMPT_HEADER,
      "",
    })
  end)
  self._sep_mark = vim.api.nvim_buf_set_extmark(self.buf, sep_ns, row, 0, {
    id = self._sep_mark,
    right_gravity = false,
  })
  return row
end

---@param close? boolean
function View:_stop_anim_timer(close)
  self._anim_running = false
  if self._anim_timer then
    local t = self._anim_timer
    pcall(function()
      t:stop()
      if close then
        t:close()
      end
    end)
    if close then
      self._anim_timer = nil
    end
  end
end

---@return integer? cells for text in the narrowest window
function View:_text_width()
  local width
  for _, win in ipairs(vim.fn.win_findbuf(self.buf)) do
    local info = vim.fn.getwininfo(win)[1]
    if info then
      width = math.min(width or math.huge, info.width - info.textoff)
    end
  end
  return width
end

---The channel that this view shows, or that the agent of this log belongs to.
---@return buffer_chat.Group?
function View:_channel_session()
  local home = self._log_of or self
  return home._group and home.session or nil
end

---The keys that work on a message.
---@param title buffer_chat.Title
---@return string[]
function View:_action_hints(title)
  local km, session = config.options.keymaps, self.session
  local out = {}
  local function add(key, label)
    if key then
      out[#out + 1] = render.key_label(key) .. " " .. label
    end
  end
  local task = session.turn_of[title.block_id]
  if task then
    if task.member or task.log_url then
      add(km.send, "log")
    end
    if session.topics[task.name] then
      add(km.mention_topic, "reply")
    end
    if task.reply_id and task.detail ~= "Recalled" then
      add(km.refer_answer, "ref")
    end
    if task.state ~= "over" then
      add(km.cancel, "cancel")
    end
  end
  local msg = session:message_of(title.block_id)
  if msg and session:is_editable(msg) and (not task or task.state == "queued") then
    add(km.edit_message, "edit")
  end
  if session:recallable_at(title.block_id) then
    add(km.recall, "recall")
  end
  return out
end

---Draw the right side of a title: when and how it went, and the keys if the cursor is on the message.
---@param title buffer_chat.Title
---@param hints? string[]
function View:_draw_title(title, hints)
  local chunks = title.meta
  if hints and #hints > 0 then
    local room = title.room - 1
    while #hints > 1 and vim.fn.strdisplaywidth(table.concat(hints, " · ")) > room do
      hints[#hints] = nil
    end
    local text = table.concat(hints, " · ")
    if vim.fn.strdisplaywidth(text) <= room then
      local both = vim.fn.strdisplaywidth(text) + 3 + render.chunks_width(chunks) <= room
      chunks = vim.list_extend({ { text, "BufferChatActionHint" } }, both and vim.list_extend({ { "   " } }, chunks) or { { " " } })
    end
  end
  if #chunks == 0 and not self._title_marks[title] then
    return
  end
  local ok, id = pcall(vim.api.nvim_buf_set_extmark, self.buf, hl_ns, title.row, 0, {
    id = self._title_marks[title],
    virt_text = #chunks > 0 and chunks or { { "" } },
    virt_text_pos = "right_align",
    hl_mode = "combine",
    priority = 230,
  })
  if ok then
    self._title_marks[title] = id
  end
end

---Show the keys for the message at the cursor in its title, and nowhere else.
function View:_update_hint()
  if self._closed or not self._group or not vim.api.nvim_buf_is_valid(self.buf) then
    return
  end
  local found
  if vim.api.nvim_get_current_buf() == self.buf then
    local row0 = vim.api.nvim_win_get_cursor(0)[1] - 1
    for _, title in ipairs(self._titles) do
      if row0 >= title.row and row0 <= title.last_row then
        found = title
      end
    end
  end
  if found ~= self._hinted then
    if self._hinted then
      self:_draw_title(self._hinted)
    end
    self._hinted = found
    if found then
      self:_draw_title(found, self:_action_hints(found))
    end
  end
end

---Draw the bars at the left of the messages.
---@param rails table<integer, string>
---@param from integer rows before this one still have the text they had
---@param rows integer
function View:_draw_rails(rails, from, rows)
  -- A long transcript has a bar on each line, and while an agent writes, only the last lines change.
  for row = 0, from - 1 do
    if rails[row] ~= self._rails[row] then
      from = row
      break
    end
  end
  self._rails = rails
  vim.api.nvim_buf_clear_namespace(self.buf, rail_ns, from, -1)
  for row = from, rows - 1 do
    if rails[row] then
      vim.api.nvim_buf_set_extmark(self.buf, rail_ns, row, 0, {
        virt_text = { { "  ", rails[row] == "BufferChatUser" and "BufferChatUserLine" or nil } },
        virt_text_pos = "inline",
        hl_mode = "combine",
        priority = 100,
      })
      vim.api.nvim_buf_set_extmark(self.buf, rail_ns, row, 0, {
        virt_text = { { "▎", rails[row] } },
        virt_text_win_col = 0,
        virt_text_repeat_linebreak = true,
        hl_mode = "combine",
        priority = 100,
      })
    end
  end
end

---@return table[] left, table[] right virtual text of the line above the prompt
function View:_composer_header()
  local km = config.options.keymaps
  local send, stop = render.key_label(km.send_insert), render.key_label(km.cancel)
  local meta = "BufferChatMeta"
  if self._edit then
    return { { "✎ Editing a sent message", "BufferChatComposerEdit" }, { " · its tasks are on hold", meta } },
      { { (send and send .. " send · " or "") .. "unchanged: " .. self:_leave_edit_hint() .. " ", meta } }
  end
  local right = { { stop and self.session:is_busy() and (stop .. " stop ") or "", meta } }
  local send_hint = send and (" · " .. send .. " send") or ""
  if self._group then
    return { { "#" .. self._channel, "BufferChatPromptHeader" }, { " · @ mention · # ref · /add bot" .. send_hint, meta } }, right
  end
  return { { "Message " .. (self.session.group_name or self.session.provider_name), "BufferChatPromptHeader" }, { send_hint, meta } }, right
end

---Mark the first line of the prompt, and highlight mentions and the like while they are typed.
function View:_decorate_prompt()
  if self._closed or not vim.api.nvim_buf_is_valid(self.buf) then
    return
  end
  vim.api.nvim_buf_clear_namespace(self.buf, prompt_ns, 0, -1)
  local first = self._protected_end_row
  local lines = vim.api.nvim_buf_get_lines(self.buf, first, -1, false)
  for i = 1, #lines do
    vim.api.nvim_buf_set_extmark(self.buf, prompt_ns, first + i - 1, 0, {
      virt_text = { { i == 1 and "› " or "  ", self._edit and "BufferChatComposerEdit" or "BufferChatPromptHeader" } },
      virt_text_pos = "inline",
      -- Typed text goes after it.
      right_gravity = false,
    })
  end
  local channel = self:_channel_session()
  if channel then
    local hls = {}
    render.add_token_hls(hls, lines, first, channel, (self._log_of or self)._agent_groups)
    for _, h in ipairs(hls) do
      pcall(vim.api.nvim_buf_set_extmark, self.buf, prompt_ns, h.row, h.col_start, {
        end_row = h.row,
        end_col = h.col_end,
        hl_group = h.hl_group,
        priority = h.priority,
      })
    end
  end
end

---@param frame? integer
function View:_update_winbar(frame)
  if not config.options.winbar then
    return
  end
  local text = render.build_winbar(self.session, frame, self._agent_groups)
  for _, win in ipairs(vim.fn.win_findbuf(self.buf)) do
    if vim.wo[win].winbar ~= text then
      vim.wo[win].winbar = text
    end
  end
end

function View:_render_animation_frame()
  if self._closed or not vim.api.nvim_buf_is_valid(self.buf) then
    return
  end
  vim.api.nvim_buf_clear_namespace(self.buf, anim_ns, 0, -1)
  if #self._anim_targets == 0 then
    return
  end
  self:_update_winbar(self._anim_frame)
  local line_count = vim.api.nvim_buf_line_count(self.buf)
  local now_ns = vim.uv.hrtime()
  local frame = self._anim_frame
  for _, t in ipairs(self._anim_targets) do
    if t.row >= 0 and t.row < line_count then
      local line = vim.api.nvim_buf_get_lines(self.buf, t.row, t.row + 1, false)[1] or ""
      local marks = render.build_animation_extmarks(t, line, frame, now_ns)
      for _, m in ipairs(marks) do
        pcall(vim.api.nvim_buf_set_extmark, self.buf, anim_ns, m.row, m.col, m.opts)
      end
    end
  end
end

function View:_sync_anim_timer()
  if self._closed or #self._anim_targets == 0 or #vim.api.nvim_list_uis() == 0 then
    self:_stop_anim_timer(false)
    return
  end
  if self._anim_running then
    return
  end
  if not self._anim_timer then
    self._anim_timer = vim.uv.new_timer()
  end
  if not self._anim_timer then
    return
  end
  self._anim_running = true
  self._anim_timer:start(render.ANIM_INTERVAL_MS, render.ANIM_INTERVAL_MS, function()
    vim.schedule(function()
      if self._closed or #self._anim_targets == 0 then
        self:_stop_anim_timer(false)
        return
      end
      self._anim_frame = self._anim_frame + 1
      self:_render_animation_frame()
    end)
  end)
end

function View:schedule_render()
  if self._closed or self._dirty then
    return
  end
  self._dirty = true
  local delay = config.options.render_throttle_ms or 32
  if not self._timer then
    self._timer = vim.uv.new_timer()
  end
  if not self._timer then
    self._dirty = false
    self:render_now()
    return
  end
  self._timer:start(delay, 0, function()
    vim.schedule(function()
      if self._closed then
        return
      end
      self._dirty = false
      self:render_now()
    end)
  end)
end

---@param override_prompt_lines? string[]
---@param snap_to_prompt? boolean
---@param preserve_cursor? boolean
function View:render_now(override_prompt_lines, snap_to_prompt, preserve_cursor)
  if self._closed or not vim.api.nvim_buf_is_valid(self.buf) then
    return
  end
  self:_restore_buffer()
  if self._timer then
    pcall(function()
      self._timer:stop()
    end)
  end
  if self._log_of and #vim.fn.win_findbuf(self.buf) == 0 then
    -- Rendered when it is shown.
    self:_stop_anim_timer(false)
    self._dirty = false
    return
  end
  self:_stop_anim_timer(false)
  self._anim_targets = {}
  self._dirty = false

  local use_prompt = override_prompt_lines or (self._restore_pending and self._last_prompt_lines)
  local sep_row
  local need_restore_header
  if use_prompt then
    sep_row = math.max(0, self._protected_end_row - 2)
    need_restore_header = true
  else
    sep_row = self:_get_sep_row()
    -- Ensure separator + prompt header remain intact
    local tail = vim.api.nvim_buf_get_lines(self.buf, sep_row, sep_row + 2, false)
    need_restore_header = (tail[1] ~= render.SEPARATOR or tail[2] ~= render.PROMPT_HEADER)
  end

  -- Before rendering: rows of tasks that a cursor is on.
  local task_rows = {}
  for _, win in ipairs(self._group and vim.fn.win_findbuf(self.buf) or {}) do
    local row0 = vim.api.nvim_win_get_cursor(win)[1] - 1
    local r = row0 < sep_row and self:_task_range_at(row0)
    if r then
      task_rows[win] = { id = r.block_id, on_title = row0 == r.title_row }
    end
  end

  self._width = self:_text_width()
  local new_lines, hls, ranges, anim_targets, decor, extra =
    render.build_transcript(self.session, { width = self._width, channel = self:_channel_session() })
  local same_rows = 0 -- lines at the start that are not replaced
  local new_sep_row = #new_lines
  local delta = new_sep_row - sep_row

  -- Snapshot window cursors & follow state
  local win_states = {}
  for _, win in ipairs(vim.fn.win_findbuf(self.buf)) do
    if vim.api.nvim_win_is_valid(win) then
      local cur = vim.api.nvim_win_get_cursor(win)
      local row0 = cur[1] - 1
      local last_vis = vim.fn.line("w$", win) - 1
      local in_prompt = row0 > sep_row
      local at_bottom = last_vis >= math.max(0, sep_row - 2)
      if self._group and row0 < sep_row - 1 then
        -- Status lines change all the time; the cursor could never get to a title if it had to follow them.
        at_bottom = false
      end
      win_states[#win_states + 1] = {
        win = win,
        row0 = row0,
        col = cur[2],
        in_prompt = in_prompt,
        at_bottom = at_bottom,
      }
    end
  end

  self:_with_modifiable(function()
    if use_prompt then
      local prompt_lines = (#use_prompt > 0) and use_prompt or { "" }
      local combined = vim.list_extend(vim.deepcopy(new_lines), { render.SEPARATOR, render.PROMPT_HEADER })
      vim.list_extend(combined, prompt_lines)
      vim.api.nvim_buf_set_lines(self.buf, 0, -1, false, combined)
    elseif need_restore_header then
      local existing_prompt = vim.api.nvim_buf_get_lines(self.buf, sep_row, -1, false)
      local start_idx = 1
      if existing_prompt[1] == render.SEPARATOR then
        start_idx = 2
      end
      if existing_prompt[start_idx] == render.PROMPT_HEADER then
        start_idx = start_idx + 1
      end
      local combined = vim.list_extend(vim.deepcopy(new_lines), { render.SEPARATOR, render.PROMPT_HEADER })
      if start_idx <= #existing_prompt then
        for i = start_idx, #existing_prompt do
          combined[#combined + 1] = existing_prompt[i]
        end
      else
        combined[#combined + 1] = ""
      end
      vim.api.nvim_buf_set_lines(self.buf, 0, -1, false, combined)
    else
      local old_lines = vim.api.nvim_buf_get_lines(self.buf, 0, sep_row, false)
      local old_len = #old_lines
      local new_len = #new_lines
      local min_len = math.min(old_len, new_len)
      local prefix = 0
      while prefix < min_len and old_lines[prefix + 1] == new_lines[prefix + 1] do
        prefix = prefix + 1
      end
      local suffix = 0
      while suffix < (min_len - prefix) and old_lines[old_len - suffix] == new_lines[new_len - suffix] do
        suffix = suffix + 1
      end
      same_rows = prefix
      local old_end = old_len - suffix
      local new_end = new_len - suffix
      if prefix < old_end or prefix < new_end then
        local slice = {}
        for i = prefix + 1, new_end do
          slice[#slice + 1] = new_lines[i]
        end
        vim.api.nvim_buf_set_lines(self.buf, prefix, old_end, false, slice)
      end
    end
  end)

  self._sep_mark = vim.api.nvim_buf_set_extmark(self.buf, sep_ns, new_sep_row, 0, {
    id = self._sep_mark,
    right_gravity = false,
  })
  self._protected_end_row = new_sep_row + 2
  self._restore_pending = false
  self._restore_snap = false
  self:_snapshot_prompt()
  self._ranges = ranges
  self._anim_targets = anim_targets or {}
  if #self._anim_targets == 0 then
    self._anim_frame = 0
  end

  self._agent_groups = extra.agent_groups
  self:_draw_rails(extra.rails, same_rows, new_sep_row)
  vim.api.nvim_buf_clear_namespace(self.buf, hl_ns, 0, -1)
  self._titles, self._title_marks, self._hinted = extra.titles, {}, nil
  for _, title in ipairs(self._titles) do
    self:_draw_title(title)
  end
  local line_count = vim.api.nvim_buf_line_count(self.buf)
  for _, h in ipairs(hls) do
    if h.row >= 0 and h.row < line_count then
      if h.behind then
        -- The background of a line_hl_group would hide the others.
        pcall(vim.api.nvim_buf_set_extmark, self.buf, hl_ns, h.row, 0, {
          end_row = h.row + 1,
          end_col = 0,
          hl_group = h.hl_group,
          hl_eol = true,
          priority = 90,
        })
      elseif h.col_start == 0 and h.col_end == -1 then
        pcall(vim.api.nvim_buf_set_extmark, self.buf, hl_ns, h.row, 0, {
          line_hl_group = h.hl_group,
        })
      else
        pcall(vim.api.nvim_buf_set_extmark, self.buf, hl_ns, h.row, h.col_start, {
          end_row = h.row,
          end_col = h.col_end,
          hl_group = h.hl_group,
          priority = h.priority or 200,
        })
      end
    end
  end
  for _, d in ipairs(decor or {}) do
    if d.row >= 0 and d.row < line_count then
      pcall(vim.api.nvim_buf_set_extmark, self.buf, hl_ns, d.row, d.col or 0, {
        virt_text = d.virt_text,
        virt_text_pos = d.virt_text_pos,
        virt_lines = d.virt_lines,
        virt_lines_above = d.virt_lines_above,
        end_col = d.end_col,
        conceal = d.conceal,
        hl_mode = d.hl_mode,
        priority = d.priority or 200,
      })
    end
  end
  if new_sep_row < line_count then
    -- As wide as any window.
    pcall(vim.api.nvim_buf_set_extmark, self.buf, hl_ns, new_sep_row, 0, {
      virt_text = { { ("─"):rep(math.max(vim.o.columns, 48)), self._edit and "BufferChatComposerEdit" or "BufferChatSeparator" } },
      virt_text_pos = "overlay",
      line_hl_group = "BufferChatSeparator",
    })
  end
  if new_sep_row + 1 < line_count then
    local left, right = self:_composer_header()
    local covered = vim.fn.strdisplaywidth(render.PROMPT_HEADER)
    left[#left + 1] = { (" "):rep(math.max(0, covered - render.chunks_width(left))) }
    pcall(vim.api.nvim_buf_set_extmark, self.buf, hl_ns, new_sep_row + 1, 0, {
      virt_text = left,
      virt_text_pos = "overlay",
      line_hl_group = "BufferChatPromptHeader",
    })
    if render.chunks_width(left) + render.chunks_width(right) < (self._width or 80) then
      pcall(vim.api.nvim_buf_set_extmark, self.buf, hl_ns, new_sep_row + 1, 0, { virt_text = right, virt_text_pos = "right_align" })
    end
  end
  self:_decorate_prompt()
  self:_update_winbar(self._anim_frame)
  self:_render_animation_frame()
  self:_sync_anim_timer()

  local total_lines = vim.api.nvim_buf_line_count(self.buf)
  local cur_win = vim.api.nvim_get_current_win()
  for _, st in ipairs(win_states) do
    if vim.api.nvim_win_is_valid(st.win) then
      if snap_to_prompt and st.win == cur_win then
        local target_row = math.min(total_lines, new_sep_row + 3)
        pcall(vim.api.nvim_win_set_cursor, st.win, { target_row, 0 })
      elseif st.in_prompt then
        local target_row = math.min(total_lines, math.max(new_sep_row + 3, st.row0 + delta + 1))
        local line_len = #(vim.api.nvim_buf_get_lines(self.buf, target_row - 1, target_row, false)[1] or "")
        pcall(vim.api.nvim_win_set_cursor, st.win, { target_row, math.min(st.col, line_len) })
      elseif task_rows[st.win] then
        for _, r in ipairs(ranges) do
          if r.block_id == task_rows[st.win].id then
            -- The status line goes away when the task is done.
            local row = (task_rows[st.win].on_title and r.title_row or r.anchor_row) + 1
            if vim.api.nvim_win_get_cursor(st.win)[1] ~= row then
              pcall(vim.api.nvim_win_set_cursor, st.win, { row, st.col })
            end
            break
          end
        end
      elseif preserve_cursor then
        local max_row = math.max(1, math.min(total_lines, new_sep_row))
        local target_row = math.min(max_row, math.max(1, st.row0 + 1))
        local line_len = #(vim.api.nvim_buf_get_lines(self.buf, target_row - 1, target_row, false)[1] or "")
        pcall(vim.api.nvim_win_set_cursor, st.win, { target_row, math.min(st.col, line_len) })
      elseif st.at_bottom and new_sep_row > 0 then
        local target_row = math.min(total_lines, math.max(1, new_sep_row))
        if st.win ~= cur_win or vim.api.nvim_get_mode().mode:sub(1, 1) ~= "v" then
          pcall(vim.api.nvim_win_set_cursor, st.win, { target_row, 0 })
        end
      end
    end
  end

  self:_sync_modifiable()
  self:_update_hint()
end

---@return string
function View:get_prompt_text()
  local sep_row = self:_get_sep_row()
  local lines = vim.api.nvim_buf_get_lines(self.buf, sep_row + 2, -1, false)
  return table.concat(lines, "\n")
end

---The prompt lines above and below a buffer row.
---@param row0 integer
---@return { above: string[], below: string[] }
function View:get_prompt_lines(row0)
  return {
    above = vim.api.nvim_buf_get_lines(self.buf, self:_get_sep_row() + 2, row0, false),
    below = vim.api.nvim_buf_get_lines(self.buf, row0 + 1, -1, false),
  }
end

function View:clear_prompt()
  local sep_row = self:_get_sep_row()
  self:_with_modifiable(function()
    vim.api.nvim_buf_set_lines(self.buf, sep_row + 2, -1, false, { "" })
  end)
  self:_snapshot_prompt()
end

---@param text string
function View:append_prompt_text(text)
  if not vim.api.nvim_buf_is_valid(self.buf) then
    return
  end
  local sep_row = self:_get_sep_row()
  local existing = vim.api.nvim_buf_get_lines(self.buf, sep_row + 2, -1, false)
  local insert_lines = util.split_lines(text)
  if #insert_lines == 0 then
    return
  end
  self:_with_modifiable(function()
    if #existing == 1 and existing[1] == "" then
      vim.api.nvim_buf_set_lines(self.buf, sep_row + 2, -1, false, insert_lines)
    else
      vim.api.nvim_buf_set_lines(self.buf, #existing + sep_row + 2, -1, false, insert_lines)
    end
  end)
  self:_snapshot_prompt()
end

---Add text that the user has not written to the prompt. If a sent message is being edited there, it is added to the
---draft that comes back afterwards.
---@param text string
function View:add_draft(text)
  local edit = self._edit
  local before = edit and edit.draft or self:get_prompt_text()
  if vim.trim(before) ~= "" then
    text = "\n" .. text
  end
  if edit then
    edit.draft = before == "" and text or (before .. "\n" .. text)
  else
    self:append_prompt_text(text)
  end
end

---@param enter_insert? boolean
function View:focus_prompt(enter_insert)
  if not vim.api.nvim_buf_is_valid(self.buf) then
    return
  end
  local sep_row = self:_get_sep_row()
  local last_row = vim.api.nvim_buf_line_count(self.buf)
  local target_row = math.max(sep_row + 3, last_row)
  if target_row > last_row then
    self:_with_modifiable(function()
      vim.api.nvim_buf_set_lines(self.buf, last_row, last_row, false, { "" })
    end)
    self:_snapshot_prompt()
    target_row = last_row + 1
  end
  local line = vim.api.nvim_buf_get_lines(self.buf, target_row - 1, target_row, false)[1] or ""
  local win = vim.fn.bufwinid(self.buf)
  if win ~= -1 and vim.api.nvim_win_is_valid(win) then
    pcall(vim.api.nvim_win_set_cursor, win, { target_row, #line })
  end
  self:_sync_modifiable()
  if enter_insert then
    vim.cmd("startinsert!")
  end
end

---@param row0? integer
---@return buffer_chat.BlockRange?
function View:_collapsible_at(row0)
  if row0 == nil then
    row0 = vim.api.nvim_win_get_cursor(0)[1] - 1
  end
  for _, r in ipairs(self._ranges) do
    if r.collapsible and row0 >= r.start_row and row0 <= r.end_row then
      return r
    end
  end
  return nil
end

---@param target "prompt"|"change"|"error"
---@param blk buffer_chat.Block
---@return boolean
local function is_jump_target(target, blk)
  if target == "prompt" then
    return blk.kind == "user"
  elseif target == "change" then
    return blk.files ~= nil or blk.changes ~= nil or (blk.kind == "tool_call" and blk.tool_kind == "edit")
  end
  return (blk.kind == "tool_call" and blk.status == "failed") or ((blk.kind == "notice" or blk.kind == "status") and blk.level == "error")
end

---@param target "prompt"|"change"|"error"
---@param dir 1|-1
function View:jump(target, dir)
  local blocks = {}
  for _, blk in ipairs(self.session.blocks) do
    blocks[blk.id] = blk
  end
  local rows = {}
  for _, r in ipairs(self._ranges) do
    if blocks[r.block_id] and is_jump_target(target, blocks[r.block_id]) then
      rows[#rows + 1] = r.anchor_row
    end
  end
  if target == "prompt" then
    rows[#rows + 1] = self:_get_sep_row() + 2
  end
  local row = vim.api.nvim_win_get_cursor(0)[1] - 1
  local left, dest = vim.v.count1, nil
  for i = dir == 1 and 1 or #rows, dir == 1 and #rows or 1, dir do
    if (rows[i] - row) * dir > 0 then
      dest = rows[i]
      left = left - 1
      if left == 0 then
        break
      end
    end
  end
  if not dest then
    util.notify(string.format("no %s %s", dir == 1 and "next" or "previous", target), vim.log.levels.INFO)
    return
  end
  vim.cmd("normal! m'")
  vim.api.nvim_win_set_cursor(0, { math.min(dest + 1, vim.api.nvim_buf_line_count(self.buf)), 0 })
end

---Put the files of a turn in the quickfix list: the turn at the cursor, or else the last one.
---@return boolean
function View:open_changed_files()
  local row = vim.api.nvim_win_get_cursor(0)[1] - 1
  local at_cursor = nil
  for _, r in ipairs(self._ranges) do
    if row >= r.start_row and row <= r.end_row then
      at_cursor = r.block_id
    end
  end
  local target = nil
  for _, blk in ipairs(self.session.blocks) do
    if blk.files then
      target = blk
      if blk.id == at_cursor then
        break
      end
    end
  end
  if not target then
    util.notify("no edited files in this chat yet", vim.log.levels.INFO)
    return false
  end
  vim.fn.setqflist({}, " ", { title = "buffer-chat: edited files", items = changes.quickfix_items(target.files) })
  vim.cmd("botright copen")
  return true
end

---Quote transcript lines in the prompt together with a comment.
---@param quoted string[]
---@param row0 integer first quoted row
function View:quote(quoted, row0)
  if row0 >= self:_get_sep_row() then
    util.notify("select text in the transcript to quote it", vim.log.levels.INFO)
    return
  end
  while #quoted > 0 and vim.trim(quoted[#quoted]) == "" do
    quoted[#quoted] = nil
  end
  if #quoted == 0 then
    util.notify("nothing to quote", vim.log.levels.INFO)
    return
  end
  -- Diff and output lines do not say where they come from.
  local source = nil
  for _, r in ipairs(self._ranges) do
    if row0 >= r.start_row and row0 <= r.end_row then
      for _, blk in ipairs(self.session.blocks) do
        if blk.id == r.block_id and row0 > r.anchor_row then
          if blk.kind == "tool_call" then
            source = blk.title
          elseif blk.kind == "permission" and not blk.is_question then
            source = blk.tool_call.title or blk.tool_call.name
          end
        end
      end
    end
  end
  local out = {}
  if source then
    out[1] = "About " .. tostring(source):gsub("%s+", " ") .. ":"
  end
  for _, line in ipairs(quoted) do
    out[#out + 1] = line == "" and ">" or ("> " .. line)
  end
  local session = self.session
  vim.ui.input({ prompt = "Comment (empty: quote only): " }, function(text)
    if text == nil or self._closed or self.session ~= session then
      return
    end
    local comment = vim.trim(text)
    if comment ~= "" then
      vim.list_extend(out, { "", comment })
    end
    if vim.trim(self:get_prompt_text()) ~= "" then
      table.insert(out, 1, "")
    end
    self:append_prompt_text(table.concat(out, "\n"))
    util.notify("added to your prompt", vim.log.levels.INFO)
  end)
end

---@return boolean
function View:toggle_block_at_cursor()
  local r = self:_collapsible_at()
  if not r then
    return false
  end
  return self.session:toggle_block(r.block_id)
end

---@return boolean
function View:open_tool_output_at_cursor()
  local r = self:_collapsible_at()
  if not r then
    util.notify("cursor is not on a tool block", vim.log.levels.INFO)
    return false
  end
  local target = nil
  for _, blk in ipairs(self.session.blocks) do
    if blk.id == r.block_id and blk.kind == "tool_call" then
      target = blk
      break
    end
  end
  if not target then
    util.notify("cursor is not on a tool block", vim.log.levels.INFO)
    return false
  end
  local lines = render.build_tool_full_output(target)
  local scratch = vim.api.nvim_create_buf(false, true)
  vim.bo[scratch].buftype = "nofile"
  vim.bo[scratch].bufhidden = "wipe"
  vim.bo[scratch].swapfile = false
  vim.bo[scratch].filetype = "markdown"
  vim.api.nvim_buf_set_lines(scratch, 0, -1, false, lines)
  vim.bo[scratch].modifiable = false
  vim.cmd("botright split")
  local win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(win, scratch)
  vim.wo[win].wrap = false
  vim.keymap.set("n", "q", function()
    if vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_close, win, true)
    end
  end, { buffer = scratch, silent = true, desc = "Close tool output preview" })
  return true
end

---@param row0 integer
---@return boolean
function View:is_row_in_prompt(row0)
  local sep_row = self:_get_sep_row()
  return row0 >= sep_row + 2
end

---@return boolean
function View:is_cursor_in_prompt()
  local row0 = vim.api.nvim_win_get_cursor(0)[1] - 1
  return self:is_row_in_prompt(row0)
end

---List the agents of a channel with what they are doing. The chosen one is mentioned in the prompt of the channel.
function View:select_bot()
  local session = self.session
  vim.ui.select(session:bots(), {
    prompt = "Agents in #" .. self._channel,
    format_item = function(bot)
      local name = bot.name:find("#", 1, true) and bot.name or string.format("%s (%s)", bot.name, bot.provider)
      return name .. " — " .. bot.status .. (bot.title ~= "" and (" — " .. bot.title) or "")
    end,
  }, function(bot)
    if not bot or self._closed or self.session ~= session then
      return
    end
    show_buf(self.buf)
    self:append_prompt_text("@" .. bot.name .. " ")
    self:focus_prompt(false)
  end)
end

---@param trimmed string
---@return boolean handled, string? err why the command was refused
function View:_handle_slash_command(trimmed)
  local cmd, rest = trimmed:match("^/(%S+)%s*(.*)$")
  if not cmd then
    return false
  end
  cmd = cmd:lower()
  if cmd == "clear" and rest == "" then
    self:clear()
    return true
  end
  if cmd == "channel" and (self._group or self._log_of) then
    local channel, err = group_mod.channel_name(rest)
    if not channel then
      return true, err
    end
    -- After submit() is done with this buffer.
    vim.schedule(function()
      if rest == "" then
        M.select_channel(self._cwd)
      else
        M.open_channel({ cwd = self._cwd, channel = channel })
      end
    end)
    return true
  end
  if cmd == "handoff" and (self._group or self._log_of) then
    local ok, err = require("buffer-chat.relay").channel_handoff(self, rest)
    return true, not ok and err or nil
  end
  if cmd == "add" and (self._group or self._log_of) then
    local group = self._group and self.session or self._log_of.session
    local ok, err = group:send_prompt(trimmed)
    return true, not ok and err or nil
  end
  if cmd == "bots" and (self._group or self._log_of) then
    local home = self._log_of or self
    if rest ~= "" then
      return true, "/bots takes no arguments"
    elseif #home.session:bots() == 0 then
      return true, "there is no agent in this channel yet; use /add to open one"
    end
    -- After submit() is done with this buffer.
    vim.schedule(function()
      if not home._closed then
        home:select_bot()
      end
    end)
    return true
  end
  if cmd == "recall" and (self._group or self._log_of) then
    local home = self._log_of or self
    if rest ~= "" then
      local ok, err = home.session:recall_named(rest)
      return true, not ok and err or nil
    elseif #home.session:recallable() == 0 then
      return true, "there is no message to recall"
    end
    -- After submit() is done with this buffer.
    vim.schedule(function()
      if not home._closed then
        home:select_recall()
      end
    end)
    return true
  end
  if (cmd == "cancel" or cmd == "remove") and (self._group or self._log_of) then
    local group = self._group and self.session or self._log_of.session
    local own = not self.session.removed and self.session.group_name or nil
    local ok, err = group[cmd .. "_named"](group, rest, own)
    return true, not ok and err or nil
  end
  local target = nil
  if cmd == "model" or cmd == "models" then
    target = "model"
  elseif cmd == "effort" then
    target = "effort"
  elseif cmd == "mode" or cmd == "permissions" then
    target = "mode"
  else
    return false
  end

  if rest ~= "" then
    local opt = self:_find_target_config_option(self:_build_config_options(), target)
    if opt then
      local needle = rest:lower()
      for _, choice in ipairs(util.flatten_select_options(opt.options)) do
        local val_l = tostring(choice.value or ""):lower()
        local name_l = tostring(choice.name or ""):lower()
        if val_l == needle or name_l == needle then
          if opt._apply then
            opt._apply(choice.value)
          else
            self.session:apply_config_option(opt.id, choice.value)
          end
          return true
        end
      end
    end
  end

  self:select_config(target)
  return true
end

function View:submit()
  local text = self:get_prompt_text()
  local trimmed = vim.trim(text)
  local edit = self._edit
  local handled, refused = false, nil
  if not edit then
    handled, refused = self:_handle_slash_command(trimmed)
  end
  if refused then
    util.notify(refused, vim.log.levels.WARN)
    return
  end
  if handled then
    if vim.api.nvim_get_mode().mode:sub(1, 1) == "i" then
      vim.cmd("stopinsert")
    end
    self:clear_prompt()
    self:focus_prompt(false)
    return
  end
  local ok, err
  if edit then
    self._edit = nil
    ok, err = self.session:edit_message(edit.msg, text)
    self._edit = not ok and edit or nil
  elseif self._log_of then
    -- Everything an agent is asked goes through the group, so that the others can see it.
    ok, err = trimmed ~= "", "message is empty"
    if self.session.removed then
      ok, err = false, self.session.group_name .. " was removed from the channel"
    end
    if ok then
      ok, err = self._log_of.session:send_prompt(with_mention(self._log_of.session:mention_of(self.session), trimmed))
    end
  elseif self.session:is_busy() then
    ok, err = self.session:steer(text)
  else
    ok, err = self.session:send_prompt(text)
  end
  if not ok then
    util.notify(err or "failed to send prompt", vim.log.levels.WARN)
    return
  end
  if vim.api.nvim_get_mode().mode:sub(1, 1) == "i" then
    vim.cmd("stopinsert")
  end
  self:_set_prompt(edit and edit.draft or "")
  self:render_now()
  self:focus_prompt(false)
end

local function format_select_item(item)
  local prefix = item._group and ("[" .. item._group .. "] ") or ""
  local desc = item.description and (" — " .. item.description) or ""
  return prefix .. tostring(item.name or item.value) .. desc
end

---@return table[]
function View:_build_config_options()
  local opts = {}
  local has_mode = false
  local has_model = false
  local mode_idx = nil

  for _, opt in ipairs(self.session.config_options or {}) do
    opts[#opts + 1] = opt
    if opt.category == "mode" or opt.id == "mode" then
      has_mode = true
      mode_idx = #opts
    elseif opt.category == "model" or opt.id == "model" then
      has_model = true
    end
  end

  if not has_mode and self.session.modes and type(self.session.modes.availableModes) == "table" and #self.session.modes.availableModes > 0 then
    local mode_choices = {}
    for _, m in ipairs(self.session.modes.availableModes) do
      mode_choices[#mode_choices + 1] = {
        value = m.id,
        name = m.name or m.id,
        description = m.description,
      }
    end
    table.insert(opts, 1, {
      id = "mode",
      name = "Mode",
      category = "mode",
      type = "select",
      currentValue = self.session.modes.currentModeId,
      options = mode_choices,
      _apply = function(value)
        self.session:apply_mode(value)
      end,
    })
    mode_idx = 1
  end

  if not has_model and self.session.models and type(self.session.models.availableModels) == "table" and #self.session.models.availableModels > 0 then
    local model_choices = {}
    for _, m in ipairs(self.session.models.availableModels) do
      model_choices[#model_choices + 1] = {
        value = m.modelId,
        name = m.name or m.modelId,
      }
    end
    local model_opt = {
      id = "model",
      name = "Model",
      category = "model",
      type = "select",
      currentValue = self.session.models.currentModelId,
      options = model_choices,
      _apply = function(value)
        self.session:apply_model(value)
      end,
    }
    if mode_idx then
      table.insert(opts, mode_idx + 1, model_opt)
    else
      table.insert(opts, 1, model_opt)
    end
  end

  return opts
end

---@param opts table[]
---@param target string
---@return table?
function View:_find_target_config_option(opts, target)
  local t = target:lower()
  if t == "effort" or t == "thought_level" then
    for _, opt in ipairs(opts) do
      if opt.category == "thought_level" or opt.id == "thought_level" or opt.id == "effort" then
        return opt
      end
    end
    -- Providers like agy encode effort variants in the model list.
    for _, opt in ipairs(opts) do
      if opt.category == "model" or opt.id == "model" then
        return opt
      end
    end
    return nil
  end
  for _, opt in ipairs(opts) do
    if opt.category == t or opt.id == t then
      return opt
    end
  end
  return nil
end

---@param opt table
function View:_pick_config_option_value(opt)
  if opt.type == "boolean" then
    if opt._apply then
      opt._apply(not opt.currentValue)
    else
      self.session:apply_config_option(opt.id, not opt.currentValue)
    end
    return
  end
  local choices = util.flatten_select_options(opt.options)
  if #choices == 0 then
    util.notify("no choices available for " .. tostring(opt.name or opt.id), vim.log.levels.INFO)
    return
  end
  vim.ui.select(choices, {
    prompt = tostring(opt.name or opt.id) .. " (current: " .. tostring((opt.currentValue ~= nil and opt.currentValue ~= "") and opt.currentValue or "default") .. ")",
    format_item = format_select_item,
  }, function(choice)
    if choice then
      if opt._apply then
        opt._apply(choice.value)
      else
        self.session:apply_config_option(opt.id, choice.value)
      end
    end
  end)
end

---@param target? string
function View:select_config(target)
  local opts = self:_build_config_options()
  if #opts == 0 then
    util.notify(
      self._group and "a channel has no options; providers use their configuration and last model"
        or "no config options exposed by provider",
      vim.log.levels.INFO
    )
    return
  end
  if target and target ~= "" then
    local matched = self:_find_target_config_option(opts, target)
    if matched then
      self:_pick_config_option_value(matched)
      return
    end
  end
  vim.ui.select(opts, {
    prompt = "Config option",
    format_item = function(item)
      local val = item.currentValue
      if val == nil or val == "" then
        val = "default"
      end
      return string.format("%s = %s", tostring(item.name or item.id), tostring(val))
    end,
  }, function(opt)
    if opt then
      self:_pick_config_option_value(opt)
    end
  end)
end

function View:_setup_keymaps()
  local km = config.options.keymaps
  local buf = self.buf
  local function map(mode, lhs, rhs, desc)
    if lhs and lhs ~= false then
      vim.keymap.set(mode, lhs, rhs, { buffer = buf, silent = true, desc = "buffer-chat: " .. desc })
    end
  end

  map("n", km.send, function()
    if self:is_cursor_in_prompt() then
      self:submit()
    elseif not self:open_log_at_cursor() and not self:toggle_block_at_cursor() then
      vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR>", true, false, true), "n", false)
    end
  end, "send prompt or toggle block")

  if self._group or self._log_of then
    map("n", "gf", function()
      if not (self._group and self:open_log_at_cursor()) and not self:goto_answer_at_cursor() then
        vim.api.nvim_feedkeys("gf", "n", false)
      end
    end, "open the agent's log, or go to the answer of a #r12")
  end
  if self._group then
    map("n", km.edit_message, function()
      self:edit_message()
    end, "edit a message that is waiting")
    map("n", km.recall, function()
      self:recall_at_cursor()
    end, "recall the message or answer at the cursor")
    -- Off the titles, the keys keep their meaning, with the count and the keys typed after them (`3@q`).
    local function map_title(lhs, method, desc)
      if lhs then
        vim.keymap.set("n", lhs, function()
          if not self:_task_range_at(vim.api.nvim_win_get_cursor(0)[1] - 1) then
            return lhs:lower():find("leader>", 1, true) and "" or lhs
          end
          return string.format("<Cmd>lua require('buffer-chat.view').get(%d):%s()<CR>", buf, method)
        end, { buffer = buf, silent = true, expr = true, desc = "buffer-chat: " .. desc })
      end
    end
    map_title(km.mention_topic, "reply_at_cursor", "reply to the topic of the title")
    map_title(km.refer_answer, "refer_at_cursor", "refer to the answer of the title")
  end

  map("i", km.send_insert, function()
    self:submit()
  end, "send prompt")

  map("n", km.focus_prompt, function()
    if self:is_cursor_in_prompt() then
      self:_sync_modifiable()
      vim.cmd("startinsert")
    else
      self:focus_prompt(true)
    end
  end, "focus prompt")

  map("n", km.toggle_block, function()
    if not self:toggle_block_at_cursor() then
      pcall(vim.cmd, "normal! za")
    end
  end, "toggle thought/tool block")

  map("n", km.cancel, function()
    self:cancel_at_cursor()
  end, "cancel turn")

  map("n", km.allow_once, function()
    permission.respond(self.session, "allow_once")
  end, "allow permission once")

  map("n", km.allow_always, function()
    permission.respond(self.session, "allow_always")
  end, "allow permission always")

  map("n", km.reject, function()
    permission.respond(self.session, "reject")
  end, "reject permission")

  map("n", km.reject_reason, function()
    permission.respond(self.session, "reject_reason")
  end, "reject permission with a reason")

  map("n", km.approve_select, function()
    permission.respond(self.session, "select")
  end, "select permission response")

  if not self._group then
    map("n", km.select_config, function()
      self:select_config()
    end, "select config option")
  end

  map("n", km.stop, function()
    self.session:stop()
  end, "stop session")

  map("n", km.handoff, function()
    require("buffer-chat.relay").handoff()
  end, "hand off to a new chat or channel")

  if not self._group and not self._log_of then
    map("n", km.review, function()
      require("buffer-chat.relay").review()
    end, "review last answer with another provider")
  end

  map("x", km.quote, function()
    local from, to, mode = vim.fn.getpos("v"), vim.fn.getpos("."), vim.api.nvim_get_mode().mode
    local quoted = vim.fn.getregion(from, to, { type = mode })
    vim.cmd("normal! \27")
    self:quote(quoted, math.min(from[2], to[2]) - 1)
  end, "quote selection with a comment")

  map("n", km.changed_files, function()
    self:open_changed_files()
  end, "list files edited in a turn")

  for _, target in ipairs({ "prompt", "change", "error" }) do
    map("n", km["next_" .. target], function()
      self:jump(target, 1)
    end, "next " .. target)
    map("n", km["prev_" .. target], function()
      self:jump(target, -1)
    end, "previous " .. target)
  end
end

function View:_setup_commands()
  vim.api.nvim_buf_create_user_command(self.buf, "BufferChatQuote", function(opts)
    self:quote(vim.api.nvim_buf_get_lines(self.buf, opts.line1 - 1, opts.line2, false), opts.line1 - 1)
  end, { range = true, desc = "Quote transcript lines in the prompt with a comment" })
  vim.api.nvim_buf_create_user_command(self.buf, "BufferChatFiles", function()
    self:open_changed_files()
  end, { desc = "List the files edited in a turn in the quickfix window" })
  require("buffer-chat.commands").register_buffer(self.buf)
end

function View:_setup_autocmds()
  local group = vim.api.nvim_create_augroup("BufferChatView_" .. tostring(self.buf), { clear = true })
  vim.api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI", "InsertEnter", "BufEnter", "WinEnter" }, {
    group = group,
    buffer = self.buf,
    callback = function(ev)
      if ev.event == "BufEnter" then
        last_buf = self.buf
        self._unseen = false
      end
      self:_sync_modifiable()
      self:_update_hint()
      if ev.event == "BufEnter" or ev.event == "WinEnter" then
        self:_maybe_auto_prompt()
      end
    end,
  })
  vim.api.nvim_create_autocmd("BufWinEnter", {
    group = group,
    buffer = self.buf,
    callback = function()
      if self._relist then
        self._relist = nil
        vim.bo[self.buf].buflisted = true
      end
      indent_wrapped_lines()
      if self._log_of then
        self:render_now()
      end
    end,
  })
  vim.api.nvim_create_autocmd({ "WinLeave", "BufLeave" }, {
    group = group,
    buffer = self.buf,
    callback = function()
      vim.schedule(function()
        self:_update_hint()
      end)
    end,
  })
  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI", "TextChangedP" }, {
    group = group,
    buffer = self.buf,
    callback = function()
      -- After a change above the prompt, everything is drawn again anyway.
      if not self._restore_pending then
        self:_decorate_prompt()
      end
    end,
  })
  vim.api.nvim_create_autocmd("WinResized", {
    group = group,
    callback = function()
      local width = self:_text_width()
      if width and width ~= self._width then
        self:schedule_render()
      end
    end,
  })
  vim.api.nvim_create_autocmd("InsertEnter", {
    group = group,
    buffer = self.buf,
    callback = function()
      completion_blink.register()
    end,
  })
  vim.api.nvim_create_autocmd("BufUnload", {
    group = group,
    buffer = self.buf,
    callback = function()
      if self._closed or self._unloaded_prompt then
        return
      end
      self._unloaded_prompt = vim.api.nvim_buf_get_lines(self.buf, self._protected_end_row, -1, false)
      self._relist = not self._log_of
      self:_stop_anim_timer(false)
      self._anim_targets = {}
      -- Deferred: the buffer cannot be loaded here, and if it is wiped out, the view is closed by then.
      vim.schedule(function()
        self:_restore_buffer()
      end)
    end,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = group,
    buffer = self.buf,
    callback = function()
      self:destroy()
    end,
  })
end

function View:destroy()
  if self._closed then
    return
  end
  self._closed = true
  views_by_buf[self.buf] = nil
  pcall(vim.api.nvim_del_augroup_by_name, "BufferChatView_" .. tostring(self.buf))
  if last_buf == self.buf then
    last_buf = nil
  end
  self:_stop_anim_timer(true)
  self._anim_targets = {}
  if self._timer then
    pcall(function()
      self._timer:stop()
      self._timer:close()
    end)
    self._timer = nil
  end
  if self._group then
    self.session:close()
    self:_delete_logs()
  elseif not self._log_of then
    self.session:stop()
  end
end

return M
