-- neokitty: kitty graphics protocol support for Neovim terminal buffers
local M = {}

M.defaults = {
  -- Draw images above text (kitty z-index) so terminal backgrounds can't hide them.
  zindex = 1,
  -- Use kitty unicode placeholders (ghostty, kitty). They anchor the image to
  -- the grid, so it scrolls and is cropped natively. `nil` = autodetect.
  placeholders = nil, ---@type boolean?
  -- Milliseconds between two placement refreshes. Images are anchored to screen
  -- cells by the host terminal; they are re-emitted after scrolls and redraws.
  refresh_ms = 250,
  -- Rename a terminal buffer after the title its program sets (OSC 0/2), so a
  -- shim-wrapped terminal shows `OpenCode` rather than `neokitty-shim`. The name
  -- stays a `term://…` URL, never a bare path.
  term_title = true,
  -- Answer kitty capability queries ourselves. Disabled automatically when the
  -- pty shim (`neokitty-shim`) is in use, since the shim already answers them.
  answer_queries = true,
  -- How images reach the host terminal. "file" lets the terminal read our cache
  -- file (`t=f`), which only works when the terminal and Neovim run on the same
  -- machine; "inline" sends the bytes in the escape sequence itself (`t=d`),
  -- which is slower but the only option over ssh; "auto" picks inline when an
  -- ssh session is detected.
  transfer = "auto", ---@type "auto"|"file"|"inline"
  -- Where downloaded images are cached before being handed to the terminal.
  cache_dir = nil, ---@type string?
  -- Where the shim is installed (default: the plugin dir when it is managed by
  -- a plugin manager, stdpath("data")/neokitty/bin otherwise).
  bin_dir = nil, ---@type string?
  -- Path of the `neokitty-shim` helper (default: $PATH, ~/.local/bin, then
  -- `stdpath("data")/neokitty/bin`, where it is downloaded).
  shim = nil, ---@type string?
  -- Download the shim from the GitHub release when it cannot be found.
  auto_download = true,
  -- Route *every* terminal that runs the default shell through the shim, by
  -- pointing 'shell' at a small wrapper (`:terminal`, snacks, toggleterm, …).
  -- Explicit commands (`:terminal viu img.png`, `shell -c …`) are untouched.
  override_all_terminals = false,
  -- Use the shim when spawning terminals from |:Neokitty term|.
  use_shim = true,
  debug = false,
}

M.config = vim.deepcopy(M.defaults)

M._setup_done = false

---@param opts? table
function M.setup(opts)
  M.config = vim.tbl_deep_extend("force", M.defaults, opts or {}, vim.g.neokitty or {})
  if vim.env.NEOKITTY_SHIM == "1" then
    M.config.answer_queries = false
  end
  if M._setup_done then
    return
  end
  vim.api.nvim_create_augroup("neokitty", { clear = true })
  require("neokitty.render").setup()
  require("neokitty.term").setup()
  M._setup_done = true
  if M.config.use_shim and M.config.auto_download then
    vim.schedule(function()
      require("neokitty.install").ensure()
    end)
  end
  if M.config.use_shim and M.config.override_all_terminals then
    vim.schedule(function()
      -- with auto_download the shim may still be downloading: the installer
      -- enables the override once it is in place (see install.after_install)
      local install = require("neokitty.install")
      if install.present() or not M.config.auto_download then
        require("neokitty.shell").enable()
      end
    end)
  end
end

function M.lazy_setup()
  vim.api.nvim_create_user_command("Neokitty", function(args)
    require("neokitty.cli").run(args)
  end, {
    nargs = "*",
    complete = function()
      return { "term", "shim", "health", "clear", "debug" }
    end,
    desc = "neokitty: kitty graphics in terminal buffers",
  })
  -- attach on demand, so that plain `:terminal` also works once the plugin is
  -- loaded (a `:Neokitty term` is not mandatory)
  vim.api.nvim_create_autocmd("TermOpen", {
    group = vim.api.nvim_create_augroup("neokitty.lazy", { clear = true }),
    callback = function()
      if not M._setup_done then
        M.setup()
      end
    end,
  })
end

--- Environment inherited by programs spawned in a neokitty terminal.
---@return table<string,string>
function M.term_env()
  local env = {
    -- hint for programs that sniff env instead of querying the terminal
    KITTY_WINDOW_ID = vim.env.KITTY_WINDOW_ID or "1",
    NEOKITTY = "1",
  }
  if M.config.use_shim then
    env.NEOKITTY_SHIM = "1"
  end
  return env
end

--- Path of the shim helper.
---@return string? path
function M.shim_path()
  if M.config.shim then
    return M.config.shim
  end
  local found = vim.fn.exepath("neokitty-shim")
  if found ~= "" then
    return found
  end
  for _, candidate in ipairs({
    vim.fn.expand("~/.local/bin/neokitty-shim"),
    require("neokitty.install").bin_path(),
  }) do
    if vim.fn.executable(candidate) == 1 then
      return candidate
    end
  end
  return nil
end

--- Open a terminal that speaks kitty graphics.
---@param cmd? string[]|string
---@param opts? table
---@return integer buf
---@return integer chan
function M.terminal(cmd, opts)
  opts = opts or {}
  if not M._setup_done then
    M.setup()
  end
  if type(cmd) == "string" then
    cmd = { vim.o.shell, "-c", cmd }
  end
  local is_default_shell = cmd == nil or (type(cmd) == "table" and #cmd == 1 and cmd[1] == vim.o.shell)
  cmd = cmd or { vim.o.shell }

  local env = M.term_env()
  for k, v in pairs(opts.env or {}) do
    env[k] = v
  end

  local shim = M.config.use_shim and M.shim_path() or nil
  -- `override_all_terminals` already points 'shell' at the shim wrapper: do not
  -- stack a second pty proxy around it (that would answer twice and advance the
  -- cursor twice).
  if shim and is_default_shell and require("neokitty.shell").enabled() then
    shim = nil
  end
  if shim then
    local cell = require("neokitty.render").cell_size()
    cmd = vim.list_extend(
      { shim, "--cell", ("%dx%d"):format(cell.width, cell.height), "--" },
      cmd
    )
    env.NEOKITTY_SHIM = "1"
  end

  local split = opts.split == nil and "botright split" or (opts.split or false)
  if split then
    vim.cmd(split)
  end
  local win = vim.api.nvim_get_current_win()
  -- Use `termopen()` with a dedicated scratch buffer: `jobstart(term=true)`
  -- reuses the current buffer when it is empty, which makes the terminal show
  -- up in every window displaying that buffer.
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_win_set_buf(win, buf)
  vim.fn.termopen(cmd, { env = env, cwd = opts.cwd, on_exit = opts.on_exit })
  local chan = vim.bo[buf].channel
  if not chan or chan <= 0 then
    error("neokitty: failed to start terminal: " .. vim.inspect(cmd))
  end
  vim.bo[buf].bufhidden = "hide"
  if split then
    vim.cmd("startinsert")
  end
  return buf, chan
end

return M
