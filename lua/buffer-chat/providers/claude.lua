local M = {}

local BIN = "claude"
local DEFAULT_AUTH_HINT = "run `claude` to sign in, or set `ANTHROPIC_API_KEY`."

---@param name string
---@param cfg table
---@param helpers table
---@return buffer_chat.ResolvedProvider?, string?
function M.resolve(name, cfg, helpers)
  local base_cmd = {
    BIN,
    "-p",
    "--input-format",
    "stream-json",
    "--output-format",
    "stream-json",
    "--verbose",
    "--include-partial-messages",
    "--replay-user-messages",
    "--permission-prompt-tool",
    "stdio",
  }
  local cmd, err = helpers.resolve_cli_cmd(base_cmd, cfg)
  if not cmd then
    return nil, string.format("provider '%s': %s", name, err)
  end

  return {
    name = name,
    adapter = "claude",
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
