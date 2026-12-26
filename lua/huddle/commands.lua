local config = require("huddle.config")
local drivers = require("huddle.drivers")
local providers = require("huddle.providers")
local util = require("huddle.util")
local view_mod = require("huddle.view")

local M = {}

local SPINNER_FRAMES = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }

---@type { token: integer, provider: string, started_ns: integer, stop_indicator: fun(), cancel?: fun() }?
local active_resume = nil
local resume_seq = 0

---@param warm_client? table
local function discard_warm_client(warm_client)
  if warm_client and type(warm_client.discard) == "function" then
    pcall(function()
      warm_client:discard()
    end)
  end
end

local function cancel_active_resume()
  local cur = active_resume
  if not cur then
    return
  end
  active_resume = nil
  if cur.stop_indicator then
    pcall(cur.stop_indicator)
  end
  if type(cur.cancel) == "function" then
    pcall(cur.cancel)
  end
end

---@param provider_name string
---@return fun() stop
local function start_loading_indicator(provider_name)
  util.notify("loading sessions from " .. provider_name .. "...", vim.log.levels.INFO)

  local closed = false
  local timer = nil
  local win = nil
  local buf = nil
  local frame_idx = 0
  local start_ns = vim.uv.hrtime()

  local function stop()
    if closed then
      return
    end
    closed = true
    if timer then
      local t = timer
      timer = nil
      pcall(function()
        t:stop()
        t:close()
      end)
    end
    if win and vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_close, win, true)
    end
    win = nil
    if buf and vim.api.nvim_buf_is_valid(buf) then
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end
    buf = nil
  end

  if #vim.api.nvim_list_uis() > 0 then
    timer = vim.uv.new_timer()
    if timer then
      timer:start(120, 120, function()
        vim.schedule(function()
          if closed then
            return
          end
          frame_idx = (frame_idx % #SPINNER_FRAMES) + 1
          local elapsed = (vim.uv.hrtime() - start_ns) / 1e9
          local text
          if elapsed >= 0.4 then
            text = string.format(" %s Loading %s sessions... (%.1fs) ", SPINNER_FRAMES[frame_idx], provider_name, elapsed)
          else
            text = string.format(" %s Loading %s sessions... ", SPINNER_FRAMES[frame_idx], provider_name)
          end
          local width = math.min(math.max(vim.fn.strdisplaywidth(text), 12), math.max(12, vim.o.columns - 4))
          local col = math.max(0, vim.o.columns - width - 2)

          if not buf or not vim.api.nvim_buf_is_valid(buf) then
            buf = vim.api.nvim_create_buf(false, true)
            vim.bo[buf].bufhidden = "wipe"
            vim.bo[buf].swapfile = false
          end
          pcall(vim.api.nvim_buf_set_lines, buf, 0, -1, false, { text })

          local win_cfg = {
            relative = "editor",
            row = 1,
            col = col,
            width = width,
            height = 1,
            style = "minimal",
            border = "rounded",
            focusable = false,
            noautocmd = true,
            zindex = 200,
          }
          if win and vim.api.nvim_win_is_valid(win) then
            pcall(vim.api.nvim_win_set_config, win, win_cfg)
          else
            local ok, opened = pcall(vim.api.nvim_open_win, buf, false, win_cfg)
            if ok and opened then
              win = opened
            end
          end
        end)
      end)
    end
  end

  return stop
end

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
---@param warm_client? table
local function open_resumed(provider_name, cwd, session_id, target_buf, warm_client)
  local opts = {
    provider = provider_name,
    cwd = cwd,
    load_session_id = session_id,
    warm_client = warm_client,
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
    cancel_active_resume()
    open_resumed(name, cwd, session_id, target_buf)
    return
  end

  if active_resume then
    if active_resume.provider == name then
      local elapsed = (vim.uv.hrtime() - active_resume.started_ns) / 1e9
      util.notify(string.format("still loading sessions from %s (%.1fs)...", name, elapsed), vim.log.levels.INFO)
      return
    end
    cancel_active_resume()
  end

  local driver_mod = drivers.get(resolved.adapter)
  local live_view = view_mod.find_running(name, target_buf)
  if not live_view and (not driver_mod or type(driver_mod.list_sessions) ~= "function") then
    util.notify("provider '" .. name .. "' does not support session listing", vim.log.levels.WARN)
    return
  end

  resume_seq = resume_seq + 1
  local token = resume_seq
  local stop_indicator = start_loading_indicator(name)
  active_resume = {
    token = token,
    provider = name,
    started_ns = vim.uv.hrtime(),
    stop_indicator = stop_indicator,
    cancel = nil,
  }

  local function on_sessions(list_err, sessions, meta)
    local warm_client = type(meta) == "table" and meta.warm_client or nil
    if not active_resume or active_resume.token ~= token then
      discard_warm_client(warm_client)
      return
    end
    active_resume = nil
    stop_indicator()

    if list_err then
      discard_warm_client(warm_client)
      util.notify(tostring(list_err.message or list_err), vim.log.levels.WARN)
      return
    end
    if type(sessions) ~= "table" or #sessions == 0 then
      discard_warm_client(warm_client)
      util.notify("no saved sessions found for " .. cwd, vim.log.levels.INFO)
      return
    end

    local ok_sel, sel_err = pcall(vim.ui.select, sessions, {
      prompt = "Resume " .. name .. " session",
      format_item = function(item)
        local title = item.title or item.session_id or "session"
        local updated = item.updated_at and (" (" .. tostring(item.updated_at) .. ")") or ""
        return tostring(title) .. updated
      end,
    }, function(choice)
      if choice and choice.session_id then
        local target_cwd = choice.cwd or cwd
        local pass_warm = nil
        if warm_client then
          if warm_client.cwd == target_cwd then
            pass_warm = warm_client
          else
            discard_warm_client(warm_client)
          end
          warm_client = nil
        end
        open_resumed(name, target_cwd, choice.session_id, target_buf, pass_warm)
      elseif warm_client then
        discard_warm_client(warm_client)
        warm_client = nil
      end
    end)
    if not ok_sel then
      discard_warm_client(warm_client)
      util.notify("failed to open session picker: " .. tostring(sel_err), vim.log.levels.ERROR)
    end
  end

  local function start_cold_list()
    if not driver_mod or type(driver_mod.list_sessions) ~= "function" then
      on_sessions({ message = "provider '" .. name .. "' does not support session listing" }, nil)
      return
    end
    local cancel_fn = driver_mod.list_sessions(resolved, cwd, on_sessions, { keep_client = true })
    if active_resume and active_resume.token == token and type(cancel_fn) == "function" then
      active_resume.cancel = cancel_fn
    end
  end

  if live_view then
    live_view.session.driver:list_sessions(cwd, function(live_err, sessions)
      if not active_resume or active_resume.token ~= token then
        return
      end
      if live_err and not live_view.session.driver:is_running() then
        start_cold_list()
        return
      end
      on_sessions(live_err, sessions)
    end)
  else
    start_cold_list()
  end
end

---@param provider_name? string
---@param session_id? string
local function resume_session(provider_name, session_id)
  local target_buf = vim.api.nvim_get_current_buf()
  local cur_view = view_mod.get(target_buf)
  if cur_view and (cur_view.session.is_group or cur_view.session.group) then
    -- Never replace a channel, or the log of one of its agents, with a resumed session.
    cur_view, target_buf = nil, nil
  end

  if session_id and session_id ~= "" then
    if provider_name and provider_name ~= "" then
      resume_with_provider(provider_name, session_id, target_buf)
    elseif cur_view then
      resume_with_provider(cur_view.session.provider_name, session_id, target_buf)
    else
      resume_with_provider(nil, session_id, target_buf)
    end
    return
  end

  if active_resume then
    local requested = (provider_name and provider_name ~= "") and provider_name or (cur_view and cur_view.session.provider_name or nil)
    if not requested or requested == active_resume.provider then
      local elapsed = (vim.uv.hrtime() - active_resume.started_ns) / 1e9
      util.notify(string.format("still loading sessions from %s (%.1fs)...", active_resume.provider, elapsed), vim.log.levels.INFO)
      return
    end
    cancel_active_resume()
  end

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
    util.notify("no active huddle buffer", vim.log.levels.WARN)
    return
  end
  local path = vim.api.nvim_buf_get_name(0)
  if path == "" or vim.bo.buftype ~= "" then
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

---@return string? working directory of the current chat, if the cursor is in one
local function chat_cwd()
  local view = view_mod.get(vim.api.nvim_get_current_buf())
  return view and view.session.cwd or nil
end

---Every other first argument is the name of a channel.
---@type table<string, { run: fun(args: string[], opts: table), complete?: fun(lead: string): string[] }>
local SUBCOMMANDS = {
  chat = {
    run = function(args)
      view_mod.open({ provider = args[1] })
    end,
    complete = complete_providers,
  },
  resume = {
    run = function(args)
      resume_session(args[1], args[2])
    end,
    complete = complete_providers,
  },
  next = {
    run = function()
      view_mod.goto_waiting()
    end,
  },
  ref = {
    run = function(_, opts)
      insert_ref(opts)
    end,
  },
  log = {
    run = function()
      local path = config.options.log_file
      if not path or path == "" then
        util.notify("debug logging is disabled (set config.log_file in setup())", vim.log.levels.INFO)
        return
      end
      vim.cmd.edit(vim.fn.fnameescape(path))
    end,
  },
}

---@param lead string
---@param cmdline string
---@param pos integer
---@return string[]
local function complete(lead, cmdline, pos)
  local before = cmdline:sub(1, pos):match("%a+%s+(.*)$") or ""
  local args = vim.split(before:sub(1, #before - #lead), "%s+", { trimempty = true })
  if #args == 1 then
    local sub = SUBCOMMANDS[args[1]]
    return sub and sub.complete and sub.complete(lead) or {}
  elseif #args > 1 then
    return {}
  end
  local names = vim.tbl_keys(SUBCOMMANDS)
  table.sort(names)
  for _, channel in ipairs(view_mod.channels(chat_cwd())) do
    if not SUBCOMMANDS[channel.name] then
      names[#names + 1] = channel.name
    end
  end
  return vim.tbl_filter(function(name)
    return vim.startswith(name, lead)
  end, names)
end

function M.register()
  vim.api.nvim_create_user_command("Huddle", function(opts)
    local sub = SUBCOMMANDS[opts.fargs[1]]
    if sub then
      sub.run(vim.list_slice(opts.fargs, 2), opts)
    elseif #opts.fargs == 0 then
      view_mod.select_channel(chat_cwd())
    else
      view_mod.open_channel({ cwd = chat_cwd(), channel = opts.args })
    end
  end, {
    nargs = "*",
    range = true,
    complete = complete,
    desc = "Open or choose a channel (:Huddle [channel]), or run chat, resume, next, ref, or log",
  })
end

M.resume = resume_session

return M
