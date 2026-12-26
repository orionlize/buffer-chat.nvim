if vim.g.loaded_huddle then
  return
end
vim.g.loaded_huddle = true

require("huddle.commands").register()
