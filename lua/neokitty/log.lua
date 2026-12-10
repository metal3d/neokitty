-- Minimal logger for neokitty.
local M = {}

local ns = vim.api.nvim_create_namespace("neokitty.log")

---@param msg string
function M.debug(msg)
  if not require("neokitty").config.debug then
    return
  end
  local path = vim.env.NEOKITTY_LOG
  if path == "-" then
    io.stderr:write("[neokitty] " .. msg .. "\n")
    return
  end
  if path then
    local fd = (vim.uv or vim.loop).fs_open(path, "a", 420)
    if fd then
      (vim.uv or vim.loop).fs_write(fd, ("%s\n"):format(msg), -1)
      (vim.uv or vim.loop).fs_close(fd)
    end
  end
end

---@return integer
function M.ns()
  return ns
end

return M
