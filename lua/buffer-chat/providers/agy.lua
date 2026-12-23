local M = {}

local BIN = "agy"
local DEFAULT_AUTH_HINT = "run `agy login` to authenticate."

---@param name string
---@param cfg table
---@param helpers table
---@return buffer_chat.ResolvedProvider?, string?
function M.resolve(name, cfg, helpers)
  local base_cmd = { BIN, "--input-format", "stream-json", "--output-format", "stream-json" }
  local cmd, err = helpers.resolve_cli_cmd(base_cmd, cfg)
  if not cmd then
    return nil, string.format("provider '%s': %s", name, err)
  end

  if not (type(cfg.cmd) == "table" and #cfg.cmd > 0) then
    if cfg.sandbox == true then
      cmd[#cmd + 1] = "--sandbox"
    end
    if cfg.dangerously_skip_permissions == true then
      cmd[#cmd + 1] = "--dangerously-skip-permissions"
    end
    if type(cfg.agent) == "string" and cfg.agent ~= "" then
      cmd[#cmd + 1] = "--agent"
      cmd[#cmd + 1] = cfg.agent
    end
    local mode = cfg.mode or cfg.initial_mode
    if type(mode) == "string" and mode ~= "" then
      cmd[#cmd + 1] = "--mode"
      cmd[#cmd + 1] = mode
    end
    if type(cfg.model) == "string" and cfg.model ~= "" then
      cmd[#cmd + 1] = "--model"
      cmd[#cmd + 1] = cfg.model
    end
    if type(cfg.effort) == "string" and cfg.effort ~= "" then
      cmd[#cmd + 1] = "--effort"
      cmd[#cmd + 1] = cfg.effort
    end
    if type(cfg.add_dirs) == "table" then
      for _, dir in ipairs(cfg.add_dirs) do
        if type(dir) == "string" and dir ~= "" then
          cmd[#cmd + 1] = "--add-dir"
          cmd[#cmd + 1] = dir
        end
      end
    end
  end

  return {
    name = name,
    adapter = "agy",
    cmd = cmd,
    env = helpers.merge_env(nil, cfg.env),
    cwd = cfg.cwd,
    auth_hint = cfg.auth_hint or DEFAULT_AUTH_HINT,
    provider_cfg = cfg,
  }, nil
end

---@param name string
---@param cfg table
---@param helpers table
function M.health(name, cfg, helpers)
  helpers.check_cli_health(name, BIN, cfg)
end

return M
