local M = {}

local cache = nil

---@return string?
local function state_path()
  local ok, dir = pcall(vim.fn.stdpath, "state")
  if not ok or type(dir) ~= "string" or dir == "" then
    return nil
  end
  return dir .. "/buffer-chat/state.json"
end

---@return table
local function load_state()
  if cache ~= nil then
    return cache
  end
  cache = { last_models = {} }
  local path = state_path()
  if not path then
    return cache
  end
  local ok_read, lines = pcall(vim.fn.readfile, path)
  if not ok_read or type(lines) ~= "table" or #lines == 0 then
    return cache
  end
  local ok_decode, data = pcall(vim.json.decode, table.concat(lines, "\n"))
  if ok_decode and type(data) == "table" then
    if type(data.last_models) ~= "table" then
      data.last_models = {}
    end
    cache = data
  end
  return cache
end

---@param data table
local function save_state(data)
  local path = state_path()
  if not path then
    return
  end
  local dir = vim.fn.fnamemodify(path, ":h")
  if dir and dir ~= "" and vim.fn.isdirectory(dir) == 0 then
    pcall(vim.fn.mkdir, dir, "p")
  end
  local ok_enc, encoded = pcall(vim.json.encode, data)
  if not ok_enc or type(encoded) ~= "string" then
    return
  end
  pcall(vim.fn.writefile, { encoded }, path)
end

---@param provider_name string
---@return string?
function M.get_last_model(provider_name)
  if type(provider_name) ~= "string" or provider_name == "" then
    return nil
  end
  local data = load_state()
  local val = data.last_models and data.last_models[provider_name]
  if type(val) == "string" and val ~= "" then
    return val
  end
  return nil
end

---@param provider_name string
---@param model_id string
function M.set_last_model(provider_name, model_id)
  if type(provider_name) ~= "string" or provider_name == "" then
    return
  end
  if type(model_id) ~= "string" or model_id == "" then
    return
  end
  local data = load_state()
  data.last_models = data.last_models or {}
  data.last_models[provider_name] = model_id
  save_state(data)
end

function M._reset_cache()
  cache = nil
end

return M
