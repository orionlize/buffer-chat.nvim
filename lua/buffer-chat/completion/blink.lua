local completion = require("buffer-chat.completion")
local config = require("buffer-chat.config")

local Source = {}
Source.__index = Source

local SOURCE_ID = "buffer_chat"

---@param opts? table
---@return table
function Source.new(opts)
  return setmetatable({
    opts = opts or {},
  }, Source)
end

---@return boolean
function Source:enabled()
  local ccfg = config.options.completion
  if not ccfg or ccfg.enabled == false then
    return false
  end
  local buf = vim.api.nvim_get_current_buf()
  local v = require("buffer-chat.view").get(buf)
  if not v then
    return false
  end
  return v:is_cursor_in_prompt()
end

---@return string[]
function Source:get_trigger_characters()
  local chars = { "/", "@", "$" }
  local v = require("buffer-chat.view").get(vim.api.nvim_get_current_buf())
  if v and (v.session.is_group or v.session.group) then
    -- For `after:a,b` and `#r1`.
    vim.list_extend(chars, { ":", ",", "#" })
  end
  return chars
end

---@param ctx table
---@param callback fun(response: table)
---@return fun()?
function Source:get_completions(ctx, callback)
  local ccfg = config.options.completion
  if not ccfg or ccfg.enabled == false then
    callback({ is_incomplete_forward = false, is_incomplete_backward = false, items = {} })
    return nil
  end
  local buf = (ctx and ctx.bufnr) or vim.api.nvim_get_current_buf()
  local v = require("buffer-chat.view").get(buf)
  if not v then
    callback({ is_incomplete_forward = false, is_incomplete_backward = false, items = {} })
    return nil
  end
  local cursor = (ctx and ctx.cursor) or vim.api.nvim_win_get_cursor(0)
  local row0 = cursor[1] - 1
  local col0 = cursor[2]
  if not v:is_row_in_prompt(row0) then
    callback({ is_incomplete_forward = false, is_incomplete_backward = false, items = {} })
    return nil
  end
  local line = (ctx and ctx.line) or vim.api.nvim_buf_get_lines(buf, row0, row0 + 1, false)[1] or ""
  return completion.get_completions(v.session, line, row0, col0, callback, v:get_prompt_lines(row0))
end

---Register buffer-chat as a blink.cmp source for markdown chat buffers when blink.cmp is loaded.
---@return boolean
function Source.register()
  local ccfg = config.options.completion
  if not ccfg or ccfg.enabled == false or ccfg.blink == false then
    return false
  end
  local blink = package.loaded["blink.cmp"]
  if not blink or type(blink.add_source_provider) ~= "function" then
    return false
  end
  local ok = pcall(blink.add_source_provider, SOURCE_ID, {
    name = "BufferChat",
    module = "buffer-chat.completion.blink",
    min_keyword_length = 0,
    score_offset = 100,
  })
  if not ok then
    return false
  end
  if type(blink.add_filetype_source) == "function" then
    pcall(blink.add_filetype_source, "markdown", SOURCE_ID)
  end
  return true
end

return Source
