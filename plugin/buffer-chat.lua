if vim.g.loaded_buffer_chat then
  return
end
vim.g.loaded_buffer_chat = true

require("buffer-chat.commands").register()
