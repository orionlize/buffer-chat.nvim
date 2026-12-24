---Turns the edits in a permission request into reviewable before/after changes.
local util = require("buffer-chat.util")

local M = {}

local MAX_FILE_BYTES = 2 * 1024 * 1024
local text_diff = (vim.text and vim.text.diff) or vim.diff

---@class buffer_chat.Change
---@field path string path shown to the user
---@field after? string full file after the edit; nil when it could not be computed
---@field items table[] diff items for rendering

---@param text string
---@return string
local function normalize_newlines(text)
  return (text:gsub("\r\n", "\n"))
end

---@param item table
---@param cwd? string
---@return string
local function absolute_path(item, cwd)
  local path = item.file or item.path or ""
  if path:sub(1, 1) ~= "/" and type(cwd) == "string" and cwd ~= "" then
    path = cwd .. "/" .. path
  end
  return vim.fs.normalize(path)
end

---@param path string
---@return string? text nil when the file does not exist
---@return boolean ok false when the file exists but cannot be used
local function read_file(path)
  local stat = vim.uv.fs_stat(path)
  if not stat then
    return nil, true
  end
  if stat.type ~= "file" or stat.size > MAX_FILE_BYTES then
    return nil, false
  end
  local f = io.open(path, "rb")
  if not f then
    return nil, false
  end
  local text = f:read("*a")
  f:close()
  if not text or text:find("\0", 1, true) then
    return nil, false
  end
  return normalize_newlines(text), true
end

---@param before string
---@param diff string
---@return string? after nil when the hunks do not match
local function apply_unified(before, diff)
  local src = vim.split(before, "\n", { plain = true })
  local out = {}
  local pos = 1
  local old_left, new_left = 0, 0
  local hunks = 0
  for _, line in ipairs(vim.split(normalize_newlines(diff), "\n", { plain = true })) do
    if old_left > 0 or new_left > 0 then
      local mark, text = line:sub(1, 1), line:sub(2)
      if mark == "+" then
        out[#out + 1] = text
        new_left = new_left - 1
      elseif mark == "-" or mark == " " or mark == "" then
        if src[pos] ~= text then
          return nil
        end
        pos = pos + 1
        old_left = old_left - 1
        if mark ~= "-" then
          out[#out + 1] = text
          new_left = new_left - 1
        end
      elseif mark ~= "\\" then
        return nil
      end
    else
      local start, old_count, new_count = line:match("^@@ %-(%d+),?(%d*) %+%d+,?(%d*) @@")
      if start then
        hunks = hunks + 1
        old_left = tonumber(old_count) or 1
        new_left = tonumber(new_count) or 1
        -- With no old lines, the hunk goes after the given line rather than at it.
        local first = tonumber(start) + (old_left == 0 and 1 or 0)
        if first < pos or first > #src + 1 then
          return nil
        end
        while pos < first do
          out[#out + 1] = src[pos]
          pos = pos + 1
        end
      end
    end
  end
  if hunks == 0 or old_left ~= 0 or new_left ~= 0 then
    return nil
  end
  for i = pos, #src do
    out[#out + 1] = src[i]
  end
  return table.concat(out, "\n")
end

---@param before? string
---@param item table
---@return string? after nil when the edit cannot be placed with certainty
local function apply_item(before, item)
  if type(item.diff) == "string" then
    return before and apply_unified(before, item.diff) or nil
  end
  local old = normalize_newlines(tostring(item.oldText or ""))
  local new = normalize_newlines(tostring(item.newText or ""))
  if item.whole or before == old or (old == "" and before == nil) then
    return new
  end
  if before == nil or old == "" then
    return nil
  end
  local parts = vim.split(before, old, { plain = true })
  if #parts < 2 or (#parts > 2 and not item.replace_all) then
    return nil
  end
  return table.concat(parts, new)
end

---@param items? table[] tool content; entries that are not diffs are ignored
---@param cwd? string
---@return buffer_chat.Change[]? nil when there is nothing to review
function M.build(items, cwd)
  local groups, by_file = {}, {}
  for _, item in ipairs(type(items) == "table" and items or {}) do
    if type(item) == "table" and item.type == "diff" then
      local file = absolute_path(item, cwd)
      local group = by_file[file]
      if not group then
        group = { file = file, path = tostring(item.path or "file"), items = {} }
        by_file[file] = group
        groups[#groups + 1] = group
      end
      group.items[#group.items + 1] = item
    end
  end

  local out = {}
  for _, group in ipairs(groups) do
    local change = { path = group.path, items = group.items }
    local before, readable = read_file(group.file)
    local after = before
    if readable then
      for _, item in ipairs(group.items) do
        after = apply_item(after, item)
        if after == nil then
          break
        end
      end
    end
    if readable and after then
      change.after = after
      local body = text_diff(before or "", after, { ctxlen = 3 })
      local deleted = group.items[#group.items].deleted
      change.items = {
        {
          type = "diff",
          path = group.path,
          diff = string.format(
            "--- %s\n+++ %s\n%s",
            before and group.path or "/dev/null",
            deleted and "/dev/null" or group.path,
            body ~= "" and body:gsub("\n$", "") or "(no text changes)"
          ),
        },
      }
    end
    out[#out + 1] = change
  end
  return #out > 0 and out or nil
end

---@class buffer_chat.ChangedFile
---@field path string path shown to the user
---@field file string absolute path
---@field items table[]
---@field added integer
---@field removed integer
---@field note? string "written" or "deleted", when the previous content is unknown
---@field unsaved? boolean Neovim has unsaved changes of its own in this file

---@param text string
---@return string
local function with_final_newline(text)
  return (text == "" or text:sub(-1) == "\n") and text or (text .. "\n")
end

---@param item table
---@return integer[][] indices as returned by vim.text.diff
local function item_indices(item)
  local old = with_final_newline(normalize_newlines(item.oldText or ""))
  local new = with_final_newline(normalize_newlines(item.newText or ""))
  return text_diff(old, new, { result_type = "indices", ctxlen = 0 })
end

---Walk the changed lines of a unified diff.
---@param diff string
---@param fn fun(mark: string, text: string, lnum: integer, first: boolean) lnum is in the new file
local function each_changed_line(diff, fn)
  local lnum, old_left, new_left, first = 0, 0, 0, false
  for _, line in ipairs(vim.split(normalize_newlines(diff), "\n", { plain = true })) do
    if old_left > 0 or new_left > 0 then
      local mark = line:sub(1, 1)
      if mark == "+" or mark == "-" then
        fn(mark, line:sub(2), lnum, first)
        first = false
      end
      if mark == "+" then
        new_left = new_left - 1
        lnum = lnum + 1
      elseif mark == "-" then
        old_left = old_left - 1
      elseif mark ~= "\\" then
        old_left, new_left = old_left - 1, new_left - 1
        lnum = lnum + 1
        first = true
      end
    else
      local old_count, start, new_count = line:match("^@@ %-%d+,?(%d*) %+(%d+),?(%d*) @@")
      if start then
        old_left, new_left = tonumber(old_count) or 1, tonumber(new_count) or 1
        lnum = tonumber(start) + (new_left == 0 and 1 or 0)
        first = true
      end
    end
  end
end

---Files edited by completed edit tools. Files changed by shell commands are not known here.
---@param blocks buffer_chat.Block[]
---@param first integer
---@param cwd? string
---@return buffer_chat.ChangedFile[]
function M.edited_files(blocks, first, cwd)
  local files, by_file = {}, {}
  for i = first, #blocks do
    local blk = blocks[i]
    if blk.kind == "tool_call" and blk.status == "completed" and type(blk.content) == "table" then
      for _, item in ipairs(blk.content) do
        -- Items without a file are summaries, such as the codex turn diff.
        if type(item) == "table" and item.type == "diff" and item.file then
          local path = absolute_path(item, cwd)
          local entry = by_file[path]
          if not entry then
            entry = { path = item.path, file = path, items = {}, added = 0, removed = 0 }
            by_file[path] = entry
            files[#files + 1] = entry
          end
          entry.items[#entry.items + 1] = item
          if item.whole then
            entry.note = item.deleted and "deleted" or "written"
          elseif item.diff then
            each_changed_line(item.diff, function(mark)
              local key = mark == "+" and "added" or "removed"
              entry[key] = entry[key] + 1
            end)
          else
            for _, h in ipairs(item_indices(item)) do
              entry.removed = entry.removed + h[2]
              entry.added = entry.added + h[4]
            end
          end
        end
      end
    end
  end
  return files
end

---Quickfix entries, one per changed place, located in the files as they are now.
---@param files buffer_chat.ChangedFile[]
---@return table[]
function M.quickfix_items(files)
  local out = {}
  for _, entry in ipairs(files) do
    local current = read_file(entry.file)
    local function add(lnum, text)
      out[#out + 1] = { filename = entry.file, lnum = math.max(1, lnum), text = vim.trim(text) }
    end
    for _, item in ipairs(entry.items) do
      if item.whole then
        add(1, item.deleted and "deleted" or "written")
      elseif item.diff then
        each_changed_line(item.diff, function(mark, text, lnum, first)
          if first then
            add(lnum, mark .. " " .. text)
          end
        end)
      else
        local new = normalize_newlines(item.newText or "")
        local at = current and new ~= "" and current:find(new, 1, true)
        local base = at and select(2, current:sub(1, at - 1):gsub("\n", "")) or 0
        local new_lines, old_lines = util.split_lines(new), util.split_lines(item.oldText or "")
        for _, h in ipairs(item_indices(item)) do
          local added = h[4] > 0
          add(base + h[3], (added and "+ " or "- ") .. ((added and new_lines[h[3]] or old_lines[h[1]]) or ""))
        end
      end
    end
  end
  return out
end

---Reload clean buffers of the edited files, and mark files with unsaved changes in Neovim.
---@param files buffer_chat.ChangedFile[]
function M.sync_buffers(files)
  for _, entry in ipairs(files) do
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
      if
        vim.api.nvim_buf_is_loaded(buf)
        and vim.bo[buf].buftype == ""
        and vim.fs.normalize(vim.api.nvim_buf_get_name(buf)) == entry.file
      then
        if vim.bo[buf].modified then
          entry.unsaved = true
        elseif vim.o.autoread and vim.uv.fs_stat(entry.file) then
          vim.cmd("silent! checktime " .. buf)
        end
      end
    end
  end
end

return M
