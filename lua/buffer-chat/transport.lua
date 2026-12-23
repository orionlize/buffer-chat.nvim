local util = require("buffer-chat.util")

local M = {}

---@class buffer_chat.TransportOpts
---@field cmd string[]
---@field cwd? string
---@field env? table<string, string>
---@field on_line fun(line: string)
---@field on_stderr? fun(line: string)
---@field on_exit? fun(code: integer, signal: integer)

---@class buffer_chat.Transport
---@field private _proc? vim.SystemObj
---@field private _stdout_buf string
---@field private _stderr_buf string
---@field private _closed boolean
---@field private _exited boolean
---@field private _kill_timer? uv.uv_timer_t
---@field private _opts buffer_chat.TransportOpts
local Transport = {}
Transport.__index = Transport

---@type table<buffer_chat.Transport, boolean>
local live_transports = {}

local cleanup_registered = false
local function ensure_cleanup_autocmd()
  if cleanup_registered then
    return
  end
  cleanup_registered = true
  local group = vim.api.nvim_create_augroup("BufferChatTransportCleanup", { clear = true })
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = group,
    callback = function()
      for t in pairs(live_transports) do
        t:kill_now()
      end
    end,
  })
end

---@param self buffer_chat.Transport
---@param buf_key "_stdout_buf"|"_stderr_buf"
---@param data? string
---@param handler? fun(line: string)
local function feed_buffer(self, buf_key, data, handler)
  if not data or data == "" then
    return
  end
  self[buf_key] = self[buf_key] .. data
  local lines = {}
  while true do
    local nl = self[buf_key]:find("\n", 1, true)
    if not nl then
      break
    end
    local line = self[buf_key]:sub(1, nl - 1)
    self[buf_key] = self[buf_key]:sub(nl + 1)
    if line:sub(-1) == "\r" then
      line = line:sub(1, -2)
    end
    if line ~= "" then
      lines[#lines + 1] = line
    end
  end
  if #lines > 0 and handler then
    vim.schedule(function()
      if self._closed then
        return
      end
      for _, line in ipairs(lines) do
        handler(line)
      end
    end)
  end
end

---@param opts buffer_chat.TransportOpts
---@return buffer_chat.Transport
function M.new(opts)
  ensure_cleanup_autocmd()
  local self = setmetatable({
    _proc = nil,
    _stdout_buf = "",
    _stderr_buf = "",
    _closed = false,
    _exited = false,
    _opts = opts,
  }, Transport)
  return self
end

---@return boolean, string?
function Transport:start()
  if self._proc then
    return true
  end
  if not self._opts.cmd or #self._opts.cmd == 0 then
    return false, "provider command is empty"
  end

  local sys_opts = {
    stdin = true,
    cwd = self._opts.cwd,
    env = self._opts.env,
    text = false,
    stdout = function(err, data)
      if err then
        util.log("stdout_err", tostring(err))
        return
      end
      feed_buffer(self, "_stdout_buf", data, self._opts.on_line)
    end,
    stderr = function(err, data)
      if err then
        util.log("stderr_err", tostring(err))
        return
      end
      feed_buffer(self, "_stderr_buf", data, self._opts.on_stderr)
    end,
  }

  local ok, proc = pcall(vim.system, self._opts.cmd, sys_opts, function(res)
    self._exited = true
    live_transports[self] = nil
    if self._kill_timer then
      pcall(function()
        self._kill_timer:stop()
        self._kill_timer:close()
      end)
      self._kill_timer = nil
    end
    vim.schedule(function()
      if self._stdout_buf ~= "" and not self._closed then
        local tail = self._stdout_buf
        self._stdout_buf = ""
        if tail:sub(-1) == "\r" then
          tail = tail:sub(1, -2)
        end
        if tail ~= "" then
          self._opts.on_line(tail)
        end
      end
      if self._stderr_buf ~= "" and not self._closed and self._opts.on_stderr then
        local tail = self._stderr_buf
        self._stderr_buf = ""
        if tail:sub(-1) == "\r" then
          tail = tail:sub(1, -2)
        end
        if tail ~= "" then
          self._opts.on_stderr(tail)
        end
      end
      if self._opts.on_exit then
        self._opts.on_exit(res.code or 0, res.signal or 0)
      end
    end)
  end)

  if not ok then
    return false, tostring(proc)
  end

  self._proc = proc
  live_transports[self] = true
  return true
end

---@param line string
---@return boolean, string?
function Transport:send(line)
  if self._closed or self._exited or not self._proc then
    return false, "transport is not running"
  end
  local ok, err = pcall(function()
    self._proc:write(line .. "\n")
  end)
  if not ok then
    return false, tostring(err)
  end
  return true
end

---@return boolean
function Transport:is_running()
  return self._proc ~= nil and not self._closed and not self._exited
end

---@param sig integer
---@return boolean
function Transport:signal(sig)
  if self._closed or self._exited or not self._proc then
    return false
  end
  local ok = pcall(function()
    self._proc:kill(sig)
  end)
  return ok
end

function Transport:kill_now()
  self._closed = true
  live_transports[self] = nil
  if self._proc and not self._exited then
    pcall(function()
      self._proc:write(nil)
    end)
    pcall(function()
      self._proc:kill(15)
    end)
  end
end

function Transport:stop()
  if self._closed then
    return
  end
  self._closed = true
  live_transports[self] = nil
  local proc = self._proc
  if not proc or self._exited then
    return
  end
  pcall(function()
    proc:write(nil)
  end)
  pcall(function()
    proc:kill(15)
  end)
  local timer = vim.uv.new_timer()
  if timer then
    self._kill_timer = timer
    timer:start(1500, 0, function()
      self._kill_timer = nil
      pcall(function()
        timer:stop()
        timer:close()
      end)
      if not self._exited then
        vim.schedule(function()
          pcall(function()
            proc:kill(9)
          end)
        end)
      end
    end)
  end
end

return M
