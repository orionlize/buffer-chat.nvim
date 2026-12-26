local M = {}

local builtin_drivers = {
  agy = require("huddle.drivers.agy"),
  claude = require("huddle.drivers.claude"),
  codex = require("huddle.drivers.codex"),
}

---@param adapter_name string
---@return table?
function M.get(adapter_name)
  return builtin_drivers[adapter_name]
end

return M
