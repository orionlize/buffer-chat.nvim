local config = require("buffer-chat.config")

local M = {}

local SENSITIVE_KEYS = {
  authorization = true,
  token = true,
  apikey = true,
  api_key = true,
  secret = true,
  password = true,
  csrf = true,
}

local EMPTY_DICT_MT = getmetatable(vim.empty_dict())

---@param val any
---@return boolean
function M.has_cap(val)
  return val ~= nil and val ~= false and val ~= vim.NIL
end

---@param tbl table?
---@param camel string
---@param snake string
---@return any
function M.get_field(tbl, camel, snake)
  if type(tbl) ~= "table" then
    return nil
  end
  if tbl[camel] ~= nil then
    return tbl[camel]
  end
  return tbl[snake]
end

---@param text string
---@return string[]
function M.split_lines(text)
  if not text or text == "" then
    return {}
  end
  local normalized = text:gsub("\r\n", "\n"):gsub("\r", "\n")
  local lines = vim.split(normalized, "\n", { plain = true })
  return lines
end

---@param text string
---@param max_lines integer
---@param max_chars integer
---@return string[], boolean
function M.truncate_text(text, max_lines, max_chars)
  local truncated = false
  local body = text or ""
  if max_chars and max_chars > 0 and #body > max_chars then
    body = body:sub(1, max_chars)
    truncated = true
  end
  local lines = M.split_lines(body)
  if max_lines and max_lines > 0 and #lines > max_lines then
    local kept = {}
    for i = 1, max_lines do
      kept[i] = lines[i]
    end
    lines = kept
    truncated = true
  end
  return lines, truncated
end

---@param val any
---@param depth? integer
---@return any
local function redact(val, depth)
  depth = depth or 0
  if depth > 6 or type(val) ~= "table" then
    return val
  end
  if next(val) == nil then
    if getmetatable(val) == EMPTY_DICT_MT then
      return vim.empty_dict()
    end
    return {}
  end
  local out = {}
  for k, v in pairs(val) do
    local lk = type(k) == "string" and k:lower() or ""
    local is_secret = false
    for sk in pairs(SENSITIVE_KEYS) do
      if lk:find(sk, 1, true) then
        is_secret = true
        break
      end
    end
    if is_secret and type(v) == "string" then
      out[k] = "[REDACTED]"
    else
      out[k] = redact(v, depth + 1)
    end
  end
  return out
end

---@param direction string
---@param payload any
function M.log(direction, payload)
  local path = config.options.log_file
  if not path or path == "" then
    return
  end
  local ok, encoded = pcall(function()
    if type(payload) == "string" then
      return payload
    end
    return vim.json.encode(redact(payload))
  end)
  if not ok then
    encoded = tostring(payload)
  end
  local dir = vim.fn.fnamemodify(path, ":h")
  if dir and dir ~= "" and vim.fn.isdirectory(dir) == 0 then
    pcall(vim.fn.mkdir, dir, "p")
  end
  local f = io.open(path, "a")
  if not f then
    return
  end
  f:write(string.format("%s [%s] %s\n", os.date("!%Y-%m-%dT%H:%M:%SZ"), direction, encoded))
  f:close()
end

---@param s string
---@return string
function M.escape_statusline(s)
  return (s or ""):gsub("%%", "%%%%"):gsub("[\r\n]+", " ")
end

---@param n? integer
---@return string
function M.format_tokens(n)
  if type(n) ~= "number" or n < 0 then
    return ""
  end
  if n >= 1000000 then
    return string.format("%.1fM", n / 1000000)
  end
  if n >= 1000 then
    return string.format("%.1fk", n / 1000)
  end
  return tostring(math.floor(n))
end

---@param msg string
---@param level? integer
function M.notify(msg, level)
  vim.schedule(function()
    vim.notify("buffer-chat: " .. msg, level or vim.log.levels.INFO)
  end)
end

---@param obj any
---@return string
function M.pretty_json(obj)
  local ok, encoded = pcall(vim.json.encode, obj)
  if not ok then
    return tostring(obj)
  end
  return encoded
end

---@param options? table[]
---@return table[]
function M.flatten_select_options(options)
  local flat = {}
  if type(options) ~= "table" then
    return flat
  end
  for _, item in ipairs(options) do
    if type(item) == "table" then
      if type(item.options) == "table" then
        local group_label = item.name or item.group
        for _, child in ipairs(item.options) do
          if type(child) == "table" then
            local copy = vim.deepcopy(child)
            if group_label and not copy._group then
              copy._group = tostring(group_label)
            end
            flat[#flat + 1] = copy
          end
        end
      else
        flat[#flat + 1] = item
      end
    end
  end
  return flat
end

return M
