-- Fetch the `neokitty-shim` helper from the GitHub releases.
--
-- The shim is a pty proxy: it answers the terminal capability queries OpenTUI,
-- viuer, chafa… send, and it advances the cursor over `a=T` images. Neovim
-- cannot do either from Lua, hence a small native binary.
--
-- Where it lives:
--   - plugin managers install plugins under stdpath("data")/lazy or
--     stdpath("data")/site/pack: the binary then goes to <plugin>/bin, so
--     `:Lazy clean` (or removing the plugin) takes it away with the plugin;
--   - otherwise (a `dir = …` checkout in development, a read-only plugin
--     directory) it falls back to stdpath("data")/neokitty/bin.
local M = {}

local uv = vim.uv or vim.loop

M.repo = "metal3d/neokitty"
M.binary = "neokitty-shim"
M._tried = false

---@return string
local function plugin_root()
  return vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":h:h:h")
end

--- Is the plugin directory managed by a plugin manager (and writable)?
---@param root string
---@return boolean
local function managed(root)
  local abs = vim.fn.fnamemodify(root, ":p"):gsub("/$", "")
  for _, base in ipairs({
    vim.fn.stdpath("data") .. "/lazy/",
    vim.fn.stdpath("data") .. "/site/pack/",
  }) do
    if vim.startswith(abs .. "/", vim.fn.fnamemodify(base, ":p")) then
      return vim.fn.filewritable(root) >= 1
    end
  end
  return false
end

--- Directory holding the binary.
---@return string
function M.bin_dir()
  local cfg = require("neokitty").config
  if cfg.bin_dir then
    return cfg.bin_dir
  end
  local root = plugin_root()
  if managed(root) then
    return vim.fn.fnamemodify(root .. "/bin", ":p"):gsub("/$", "")
  end
  return vim.fn.fnamemodify(vim.fn.stdpath("data") .. "/neokitty/bin", ":p"):gsub("/$", "")
end

---@return string
function M.bin_path()
  return M.bin_dir() .. "/" .. M.binary
end

--- Is the shim already available where we put it?
---@return boolean
function M.present()
  return vim.fn.executable(M.bin_path()) == 1
end

--- Release asset name for this platform (`neokitty-shim_linux_amd64`, …).
---@return string? asset
function M.asset()
  local uname = uv.os_uname()
  local sys = uname.sysname
  local os = sys == "Darwin" and "darwin" or (sys == "Linux" and "linux" or nil)
  if not os then
    return nil
  end
  local arch = uname.machine
  if arch == "x86_64" or arch == "amd64" then
    arch = "amd64"
  elseif arch == "aarch64" or arch == "arm64" then
    arch = "arm64"
  else
    return nil
  end
  return ("%s_%s_%s"):format(M.binary, os, arch)
end

--- Tag of the checked-out plugin, when it is installed from a tagged release.
---@return string? tag
local function plugin_tag()
  local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":h:h:h")
  if vim.fn.isdirectory(root .. "/.git") == 0 then
    return nil
  end
  local out = vim.fn.system({ "git", "-C", root, "describe", "--tags", "--exact-match" })
  if vim.v.shell_error ~= 0 then
    return nil
  end
  local tag = vim.trim(out)
  return tag:match("^v%d") and tag or nil
end

--- Download URL, pinned to the plugin tag when there is one.
---@return string? url
function M.url()
  local asset = M.asset()
  if not asset then
    return nil
  end
  local tag = plugin_tag()
  if tag then
    return ("https://github.com/%s/releases/download/%s/%s"):format(M.repo, tag, asset)
  end
  return ("https://github.com/%s/releases/latest/download/%s"):format(M.repo, asset)
end

--- Turn on the shell override once the shim is available.
local function after_install()
  local nk = require("neokitty")
  if nk.config.use_shim and nk.config.override_all_terminals then
    local shell = require("neokitty.shell")
    if not shell.enabled() then
      shell.enable()
    end
  end
end

---@return string?
local function downloader()
  for _, cmd in ipairs({ "curl", "wget" }) do
    if vim.fn.executable(cmd) == 1 then
      return cmd
    end
  end
  return nil
end

--- Download (or refresh) the shim into `bin_dir()`.
---@param cb? fun(ok: boolean, err?: string)
function M.download(cb)
  local url = M.url()
  if not url then
    local err = "no prebuilt binary for this platform"
    vim.notify("[neokitty] " .. err, vim.log.levels.WARN)
    return cb and cb(false, err) or nil
  end
  local tool = downloader()
  if not tool then
    local err = "curl or wget is required to download neokitty-shim"
    vim.notify("[neokitty] " .. err, vim.log.levels.WARN)
    return cb and cb(false, err) or nil
  end

  local dir = M.bin_dir()
  vim.fn.mkdir(dir, "p")
  local tmp = dir .. "/" .. M.binary .. ".download"
  local cmd = tool == "curl"
      and { "curl", "-fsSL", "--retry", "2", "-o", tmp, url }
    or { "wget", "-q", "-O", tmp, url }

  vim.notify("[neokitty] downloading neokitty-shim…", vim.log.levels.INFO)
  vim.system(cmd, { text = true, timeout = 120000 }, vim.schedule_wrap(function(res)
    local function fail(err)
      pcall(uv.fs_unlink, tmp)
      local msg = tostring(err)
      local level = vim.log.levels.ERROR
      if msg:find("404", 1, true) then
        -- the repository has no release (yet), or no asset for this platform
        msg = "no release asset for this platform (yet): see " .. url
        level = vim.log.levels.WARN
      end
      vim.notify("[neokitty] " .. msg, level)
      if cb then
        cb(false, msg)
      end
    end
    if res.code ~= 0 then
      return fail((res.stderr or ""):gsub("%s+$", ""))
    end
    if vim.fn.filereadable(tmp) == 0 or vim.fn.getfsize(tmp) == 0 then
      return fail("empty download")
    end
    vim.fn.setfperm(tmp, "rwxr-xr-x")
    if not uv.fs_rename(tmp, M.bin_path()) then
      return fail("cannot move the binary in place")
    end
    if not M.present() then
      return fail("downloaded file is not executable")
    end
    vim.notify("[neokitty] neokitty-shim installed in " .. M.bin_path(), vim.log.levels.INFO)
    after_install()
    if cb then
      cb(true)
    end
  end))
end

--- Remove everything neokitty installed: the shell override, the shim and the
--- image cache. The plugin itself is removed by the plugin manager (`:Lazy`
--- → Clean, `:packdel`…).
---@return string[] removed directories
function M.uninstall()
  require("neokitty.shell").disable()

  local data = require("neokitty.shell").wrapper_dir()
  local cache = vim.fn.stdpath("cache") .. "/neokitty"
  local bin = M.bin_dir()

  -- a symlink dropped in ~/.local/bin by a manual `make install`
  local link = vim.fn.expand("~/.local/bin/" .. M.binary)
  local target = uv.fs_readlink(link)
  if target and vim.startswith(vim.fn.fnamemodify(target, ":p"), vim.fn.fnamemodify(data, ":p")) then
    pcall(uv.fs_unlink, link)
  end

  -- `bin` usually lives inside the wrapper directory: report the outermost one
  local dirs = { bin, data, cache, vim.fn.stdpath("data") .. "/neokitty" }
  local outer = {}
  for _, dir in ipairs(dirs) do
    local nested = false
    for _, other in ipairs(dirs) do
      if other ~= dir and vim.startswith(dir .. "/", other .. "/") then
        nested = true
      end
    end
    if not nested and not vim.tbl_contains(outer, dir) then
      outer[#outer + 1] = dir
    end
  end

  local removed = {}
  for _, dir in ipairs(outer) do
    if vim.fn.isdirectory(dir) == 1 then
      vim.fn.delete(dir, "rf")
      removed[#removed + 1] = dir
    end
  end
  return removed
end

--- Move artifacts left by an older version (shim and wrapper were both in
--- `stdpath("data")/neokitty/bin`) to their current location.
---@return string? message what was done, nil when there was nothing to do
function M.migrate()
  local legacy = vim.fn.fnamemodify(vim.fn.stdpath("data") .. "/neokitty/bin", ":p"):gsub("/$", "")
  local target_dir = M.bin_dir()
  local message ---@type string?

  -- wrappers from the previous layouts (`<data>/neokitty/shell`, and the very
  -- first one in `<data>/neokitty/bin/shell`) are regenerated on start
  local current_wrapper = vim.fn.fnamemodify(require("neokitty.shell").wrapper_path(), ":p")
  for _, old in ipairs({ legacy .. "/shell", vim.fn.stdpath("data") .. "/neokitty/shell" }) do
    if vim.fn.fnamemodify(old, ":p") ~= current_wrapper then
      pcall(uv.fs_unlink, old)
    end
  end

  if legacy == target_dir then
    return message
  end

  local old_shim = legacy .. "/" .. M.binary
  if vim.fn.filereadable(old_shim) == 1 then
    if vim.fn.filereadable(M.bin_path()) == 1 then
      -- already re-downloaded at the new place: drop the duplicate
      pcall(uv.fs_unlink, old_shim)
      message = ("removed a duplicate neokitty-shim from %s"):format(legacy)
    else
      vim.fn.mkdir(target_dir, "p")
      if not uv.fs_rename(old_shim, M.bin_path()) then
        -- cross-device or permission problem: leave it, `ensure` will download
        vim.notify(
          "[neokitty] could not move " .. old_shim .. " to " .. M.bin_path(),
          vim.log.levels.WARN
        )
        return nil
      end
      message = ("moved neokitty-shim to %s"):format(M.bin_path())
    end
  end

  -- remove the legacy directory when it is now empty
  pcall(uv.fs_rmdir, legacy)
  return message
end

--- Download the shim when it cannot be found anywhere (once per session).
---@param opts? {force?: boolean}
function M.ensure(opts)
  opts = opts or {}
  if not opts.force then
    local migrated = M.migrate()
    if migrated then
      vim.notify(("[neokitty] %s"):format(migrated), vim.log.levels.INFO)
    end
  end
  if M.present() and not opts.force then
    after_install()
    return
  end
  local nk = require("neokitty")
  if nk.shim_path() and not opts.force then
    return
  end
  if M._tried and not opts.force then
    return
  end
  M._tried = true
  M.download()
end

return M
