-- `:Neokitty` subcommands.
local M = {}

local function out(msg)
  vim.api.nvim_echo({ { msg } }, true, {})
end

---@param args vim.api.keyset.user_command
function M.run(args)
  local sub = args.fargs[1] or "health"
  local nk = require("neokitty")
  local render = require("neokitty.render")

  if sub == "term" then
    local rest = vim.list_slice(args.fargs, 2)
    local cmd = #rest > 0 and rest or nil
    nk.terminal(cmd, { split = "botright split" })
    return
  end

  if sub == "shim" then
    local path = nk.shim_path()
    out("neokitty: shim = " .. tostring(path or "(not found)"))
    return
  end

  if sub == "install" or sub == "download" then
    require("neokitty.install").download(function(ok)
      if not ok then
        out("neokitty: shim download failed")
      end
    end)
    return
  end

  if sub == "shell" then
    local shell = require("neokitty.shell")
    local arg = args.fargs[2]
    if arg == "on" or arg == "enable" then
      out(shell.enable() and "neokitty: shell override enabled" or "neokitty: cannot enable the shell override")
    elseif arg == "off" or arg == "disable" then
      shell.disable()
      out("neokitty: shell override disabled, shell = " .. vim.o.shell)
    else
      out(("neokitty: shell override %s (shell = %s, wrapper = %s)"):format(
        shell.enabled() and "on" or "off",
        vim.o.shell,
        shell.wrapper_path()
      ))
    end
    return
  end

  if sub == "uninstall" then
    local removed = require("neokitty.install").uninstall()
    if #removed == 0 then
      out("neokitty: nothing to remove")
    else
      out("neokitty: removed " .. table.concat(removed, ", "))
    end
    out("neokitty: shell = " .. vim.o.shell .. " — remove the plugin with your plugin manager")
    return
  end

  if sub == "clear" then
    render.del_placement(vim.api.nvim_get_current_buf())
    out("neokitty: placements cleared")
    return
  end

  if sub == "debug" then
    local images = vim.tbl_count(render.images)
    local placements = 0
    for _, pls in pairs(render.placements) do
      placements = placements + vim.tbl_count(pls)
    end
    out(("neokitty: host=%s term=%s shim=%s transfer=%s placeholders=%s images=%d placements=%d cell=%dx%d"):format(
      vim.env.TERM_PROGRAM or "?",
      vim.env.TERM or "?",
      tostring(nk.shim_path()),
      render.remote() and "inline" or "file",
      render.placeholders() and "yes" or "no",
      images,
      placements,
      render.cell_size().width,
      render.cell_size().height
    ))
    return
  end

  -- health
  local lines = {
    "# neokitty",
    "",
    ("- host terminal: `%s` (%s)"):format(vim.env.TERM_PROGRAM or "?", vim.env.TERM or "?"),
    ("- kitty graphics protocol: %s"):format(require("neokitty.kitty").supported() and "yes" or "no"),
    ("- ssh: %s"):format(vim.env.SSH_CONNECTION or vim.env.SSH_TTY or vim.env.SSH_CLIENT or "no"),
    ("- transfer: %s"):format(render.remote() and "inline (terminal on another host)" or "file"),
    ("- placeholders: %s"):format(render.placeholders() and "yes" or "no (direct placement)"),
    ("- shim: `%s`"):format(nk.shim_path() or "not found"),
    ("- cell size: %d x %d px"):format(render.cell_size().width, render.cell_size().height),
    ("- images: %d"):format(vim.tbl_count(render.images)),
    "",
  }
  vim.api.nvim_echo(vim.tbl_map(function(l)
    return { l .. "\n" }
  end, lines), false, {})
end

return M
