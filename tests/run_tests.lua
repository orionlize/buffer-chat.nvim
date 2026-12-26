---Runs the specs in tests/spec: all of them, or those named as arguments (`run_tests.lua core channel_edit`).
local dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h")
vim.opt.rtp:prepend(vim.fn.fnamemodify(dir, ":h"))
package.path = dir .. "/?.lua;" .. package.path

local files = {}
for _, name in ipairs(arg) do
  local file = string.format("%s/spec/%s_spec.lua", dir, name)
  if not vim.uv.fs_stat(file) then
    print("no such spec: " .. name)
    vim.cmd("cq 1")
  end
  files[#files + 1] = file
end
if #files == 0 then
  files = vim.fn.sort(vim.fn.globpath(dir .. "/spec", "*_spec.lua", false, true))
end
for _, file in ipairs(files) do
  dofile(file)
end

local passed, failed = require("helpers").summary()
print(string.format("\nSummary: %d passed, %d failed", passed, failed))
if failed > 0 or passed == 0 then
  vim.cmd("cq 1")
end
