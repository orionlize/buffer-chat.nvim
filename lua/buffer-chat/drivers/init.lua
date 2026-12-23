local M = {}

local builtin_drivers = {
  agy = require("buffer-chat.drivers.agy"),
  claude = require("buffer-chat.drivers.claude"),
  codex = require("buffer-chat.drivers.codex"),
}

---@param adapter_name string
---@return table?
function M.get(adapter_name)
  return builtin_drivers[adapter_name]
end

return M
