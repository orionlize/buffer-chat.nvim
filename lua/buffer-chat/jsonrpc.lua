local transport_mod = require("buffer-chat.transport")
local util = require("buffer-chat.util")

local M = {}

---@class buffer_chat.JsonRpcOpts
---@field cmd string[]
---@field cwd? string
---@field env? table<string, string>
---@field request_timeout_ms? integer
---@field jsonrpc_version? string
---@field on_notification? fun(method: string, params: table)
---@field on_request? fun(method: string, params: table, respond: fun(result: any, err?: table))
---@field on_stderr? fun(line: string)
---@field on_exit? fun(code: integer, signal: integer)

---@class buffer_chat.JsonRpcClient
---@field private _transport buffer_chat.Transport
---@field private _next_id integer
---@field private _pending table<integer, { cb: fun(err?: table, result?: any), timer?: uv.uv_timer_t }>
---@field private _opts buffer_chat.JsonRpcOpts
local JsonRpcClient = {}
JsonRpcClient.__index = JsonRpcClient

---@param opts buffer_chat.JsonRpcOpts
---@return buffer_chat.JsonRpcClient
function M.new(opts)
  local self = setmetatable({
    _next_id = 0,
    _pending = {},
    _opts = opts,
  }, JsonRpcClient)

  self._transport = transport_mod.new({
    cmd = opts.cmd,
    cwd = opts.cwd,
    env = opts.env,
    on_line = function(line)
      self:_on_line(line)
    end,
    on_stderr = function(line)
      util.log("stderr", line)
      if self._opts.on_stderr then
        self._opts.on_stderr(line)
      end
    end,
    on_exit = function(code, signal)
      self:_fail_all_pending(string.format("CLI process exited (code=%d, signal=%d)", code, signal))
      if self._opts.on_exit then
        self._opts.on_exit(code, signal)
      end
    end,
  })

  return self
end

---@return boolean, string?
function JsonRpcClient:start()
  return self._transport:start()
end

---@return boolean
function JsonRpcClient:is_running()
  return self._transport:is_running()
end

function JsonRpcClient:stop()
  self:_fail_all_pending("CLI client stopped")
  self._transport:stop()
end

---@param handlers { on_notification?: fun(method: string, params: table), on_request?: fun(method: string, params: table, respond: fun(result: any, err?: table)), on_stderr?: fun(line: string), on_exit?: fun(code: integer, signal: integer), request_timeout_ms?: integer }
function JsonRpcClient:set_handlers(handlers)
  if type(handlers) ~= "table" then
    return
  end
  if handlers.on_notification ~= nil then
    self._opts.on_notification = handlers.on_notification or nil
  end
  if handlers.on_request ~= nil then
    self._opts.on_request = handlers.on_request or nil
  end
  if handlers.on_stderr ~= nil then
    self._opts.on_stderr = handlers.on_stderr or nil
  end
  if handlers.on_exit ~= nil then
    self._opts.on_exit = handlers.on_exit or nil
  end
  if handlers.request_timeout_ms ~= nil then
    self._opts.request_timeout_ms = handlers.request_timeout_ms
  end
end

---@param msg string
function JsonRpcClient:_fail_all_pending(msg)
  local pending = self._pending
  self._pending = {}
  for _, entry in pairs(pending) do
    if entry.timer then
      entry.timer:stop()
      entry.timer:close()
    end
    entry.cb({ code = -32000, message = msg }, nil)
  end
end

---@param payload table
---@return boolean, string?
function JsonRpcClient:_send_json(payload)
  if self._opts.jsonrpc_version and payload.jsonrpc == nil then
    payload.jsonrpc = self._opts.jsonrpc_version
  end
  util.log(">>>", payload)
  local ok, encoded = pcall(vim.json.encode, payload)
  if not ok then
    return false, "JSON encode failed: " .. tostring(encoded)
  end
  return self._transport:send(encoded)
end

---@param line string
function JsonRpcClient:_on_line(line)
  local ok, msg = pcall(vim.json.decode, line, { luanil = { object = true, array = true } })
  if not ok or type(msg) ~= "table" then
    util.log("parse_err", line)
    return
  end
  util.log("<<<", msg)

  if msg.method ~= nil and msg.id ~= nil then
    self:_handle_server_request(msg.id, msg.method, msg.params or {})
    return
  end

  if msg.method ~= nil then
    if self._opts.on_notification then
      self._opts.on_notification(msg.method, msg.params or {})
    end
    return
  end

  if msg.id ~= nil then
    local entry = self._pending[msg.id]
    if entry then
      self._pending[msg.id] = nil
      if entry.timer then
        entry.timer:stop()
        entry.timer:close()
      end
      if msg.error ~= nil then
        entry.cb(msg.error, nil)
      else
        entry.cb(nil, msg.result)
      end
    end
  end
end

---@param id integer|string
---@param method string
---@param params table
function JsonRpcClient:_handle_server_request(id, method, params)
  local replied = false
  local function respond(result, err)
    if replied then
      return
    end
    replied = true
    if err ~= nil then
      self:_send_json({ id = id, error = err })
    else
      self:_send_json({ id = id, result = result ~= nil and result or vim.empty_dict() })
    end
  end

  if self._opts.on_request then
    self._opts.on_request(method, params, respond)
  else
    respond(nil, { code = -32601, message = "Method not supported by buffer-chat: " .. tostring(method) })
  end
end

---@param method string
---@param params? table
---@param cb fun(err?: table, result?: any)
---@param timeout_ms? integer
function JsonRpcClient:request(method, params, cb, timeout_ms)
  self._next_id = self._next_id + 1
  local id = self._next_id
  local entry = { cb = cb }

  local effective_timeout = timeout_ms
  if effective_timeout == nil then
    effective_timeout = self._opts.request_timeout_ms
  end
  if effective_timeout and effective_timeout > 0 then
    local timer = vim.uv.new_timer()
    if timer then
      entry.timer = timer
      timer:start(effective_timeout, 0, function()
        vim.schedule(function()
          local cur = self._pending[id]
          if cur then
            self._pending[id] = nil
            timer:stop()
            timer:close()
            cur.cb({ code = -32001, message = "Request timed out: " .. method }, nil)
          end
        end)
      end)
    end
  end

  self._pending[id] = entry
  local ok, err = self:_send_json({
    id = id,
    method = method,
    params = params ~= nil and params or vim.empty_dict(),
  })
  if not ok then
    self._pending[id] = nil
    if entry.timer then
      entry.timer:stop()
      entry.timer:close()
    end
    cb({ code = -32000, message = err or "send failed" }, nil)
  end
end

---@param method string
---@param params? table
function JsonRpcClient:notify(method, params)
  self:_send_json({
    method = method,
    params = params ~= nil and params or vim.empty_dict(),
  })
end

return M
