local M = {}

---@class buffer_chat.ResolvedProvider
---@field name string
---@field adapter "agy"|"claude"|"codex"|string
---@field cmd string[]
---@field env? table<string, string>
---@field cwd? string
---@field auth_hint? string
---@field provider_cfg table

local builtin_adapters = {
  agy = require("buffer-chat.providers.agy"),
  claude = require("buffer-chat.providers.claude"),
  codex = require("buffer-chat.providers.codex"),
}

---@param base string[]
---@param extra? string[]
---@return string[]
function M.append_args(base, extra)
  local cmd = vim.deepcopy(base)
  if type(extra) == "table" then
    for _, arg in ipairs(extra) do
      cmd[#cmd + 1] = tostring(arg)
    end
  end
  return cmd
end

---@param defaults? table<string, string>
---@param overrides? table<string, string>
---@return table<string, string>?
function M.merge_env(defaults, overrides)
  local env = {}
  local has_any = false
  if type(defaults) == "table" then
    for k, v in pairs(defaults) do
      env[k] = v
      has_any = true
    end
  end
  if type(overrides) == "table" then
    for k, v in pairs(overrides) do
      env[k] = v
      has_any = true
    end
  end
  return has_any and env or nil
end

---@param base_cmd string[]
---@param cfg table
---@return string[]?, string?
function M.resolve_cli_cmd(base_cmd, cfg)
  local cmd
  if type(cfg.cmd) == "table" and #cfg.cmd > 0 then
    cmd = M.append_args(cfg.cmd, cfg.args)
  else
    cmd = M.append_args(base_cmd, cfg.args)
  end
  if vim.fn.executable(cmd[1]) ~= 1 then
    return nil, string.format("executable '%s' not found in PATH", tostring(cmd[1]))
  end
  return cmd, nil
end

---@param name string
---@param bin_name string
---@param cfg table
function M.check_cli_health(name, bin_name, cfg)
  local bin = (type(cfg.cmd) == "table" and cfg.cmd[1]) or bin_name
  if vim.fn.executable(bin) == 1 then
    vim.health.ok(string.format("provider '%s': '%s' found (%s)", name, bin, vim.fn.exepath(bin)))
  else
    vim.health.warn(string.format("provider '%s': '%s' not found in PATH", name, tostring(bin)))
  end
end

---@param name string
---@param cfg table
---@return buffer_chat.ResolvedProvider?, string?
function M.resolve(name, cfg)
  if type(cfg) ~= "table" then
    return nil, "invalid provider config for: " .. tostring(name)
  end
  local adapter_name = cfg.adapter or (builtin_adapters[name] and name) or nil
  local adapter = adapter_name and builtin_adapters[adapter_name] or nil
  if not adapter then
    return nil,
      string.format(
        "provider '%s': unknown CLI adapter %s (expected \"agy\", \"claude\", or \"codex\")",
        name,
        vim.inspect(adapter_name)
      )
  end
  return adapter.resolve(name, cfg, M)
end

---@param name string
---@param cfg table
function M.check_health(name, cfg)
  local adapter_name = cfg and (cfg.adapter or (builtin_adapters[name] and name)) or nil
  local adapter = adapter_name and builtin_adapters[adapter_name] or nil
  if adapter and adapter.health then
    adapter.health(name, cfg, M)
    return
  end
  vim.health.warn(string.format("provider '%s': unknown CLI adapter %s", name, vim.inspect(adapter_name)))
end

return M
