local completion = require("buffer-chat.completion")
local config = require("buffer-chat.config")
local providers = require("buffer-chat.providers")

local M = {}

function M.check()
  vim.health.start("buffer-chat")

  if vim.fn.has("nvim-0.13") == 1 then
    vim.health.ok("Neovim " .. tostring(vim.version()))
  else
    vim.health.warn("Tested against Neovim 0.13+; current version is " .. tostring(vim.version()))
  end

  for _, name in ipairs(config.provider_names()) do
    local p = config.options.providers[name]
    providers.check_health(name, p)
  end

  local ccfg = config.options.completion
  if ccfg and ccfg.enabled ~= false then
    vim.health.info("completion file finder: " .. completion.file_finder_name())
    if package.loaded["blink.cmp"] then
      vim.health.ok("blink.cmp loaded (source module: buffer-chat.completion.blink)")
    else
      vim.health.info("blink.cmp not currently loaded (auto-registers on load or configure module `buffer-chat.completion.blink`)")
    end
  end

  if config.options.log_file and config.options.log_file ~= "" then
    vim.health.info("debug log file: " .. config.options.log_file)
  end
end

return M
