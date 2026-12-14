-- Headless tests for the protocol parsing / encoding layer.
local kitty = require("neokitty.kitty")

local failures = 0

local function eq(got, want, what)
  if not vim.deep_equal(got, want) then
    failures = failures + 1
    io.stderr:write(("FAIL %s\n  got:  %s\n  want: %s\n"):format(
      what,
      vim.inspect(got),
      vim.inspect(want)
    ))
  end
end

-- parse a plain transmission
local ctrl, payload = kitty.parse("\27_Ga=T,f=100,i=42,c=10,r=5;QUJD")
eq(ctrl, { a = "T", f = "100", i = "42", c = "10", r = "5" }, "parse control")
eq(payload, "QUJD", "parse payload")

-- parse a chunk continuation (no control data)
ctrl, payload = kitty.parse("\27_Gm=1;QUJD")
eq(ctrl, { m = "1" }, "parse chunk continuation")
eq(payload, "QUJD", "parse chunk payload")

-- parse a query
ctrl = kitty.parse("\27_Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA")
eq(ctrl.a, "q", "parse query action")
eq(ctrl.t, "d", "parse query transmission")

-- encode keeps every control key
local seq = kitty.seq({ a = "p", i = 1, p = 2, C = 1 }, nil)
eq(seq, "\27_GC=1,a=p,i=1,p=2\27\\", "encode placement")

-- OSC 0/2 title: the tab name must stay a terminal URL. A bare title would be
-- resolved by nvim_buf_set_name() as <cwd>/<title>, and file-oriented plugins
-- (snacks explorer) then try to watch that phantom directory.
local term = require("neokitty.term")
eq(term.title_name(21, "OpenCode"), "term://21/OpenCode", "title is a terminal URL")
eq(
  term.title_name(21, "user@host:~/src/demo"),
  "term://21/user@host:~/src/demo",
  "shell title is a terminal URL"
)
eq(term.title_name(21, "OpenCode"):sub(1, 7), "term://", "title is never a bare path")
eq(vim.fn.fnamemodify(term.title_name(21, "OpenCode"), ":t"), "OpenCode", "tab shows the title")
eq(
  vim.fn.fnamemodify(term.title_name(21, "user@host:~/src/demo"), ":t"),
  "demo",
  "tab shows the title tail"
)
eq(term.title_name(21, "OpenCode") ~= term.title_name(22, "OpenCode"), true, "two terminals, one title")

-- payload decoding from a file
local path = vim.fn.tempname()
vim.fn.writefile({ "hello" }, path)
local data, err = kitty.payload({ t = "f" }, vim.base64.encode(path))
eq(data, "hello\n", "read file payload")
eq(err, nil, "no error for file payload")

-- shared memory images (mpv) and z-index mapping
local render = require("neokitty.render")
local shm = render.set_shm_image(9, { t = "s", f = "24", s = "337", v = "600" }, "mpv-kitty-0x1")
eq(shm.shm, "mpv-kitty-0x1", "shm image name")
eq(shm.format, "24", "shm image format")
eq({ shm.width, shm.height }, { 337, 600 }, "shm image size")
render.forget(9)
eq(render.images[9], nil, "shm image forgotten")
eq(render.map_z("-1073741823"), -1073741823, "z-index below text kept")
eq(render.map_z("-2000000000"), -1, "z-index below backgrounds clamped")
eq(render.map_z("-1"), -1, "negative z-index kept")

-- transmission strategy: files locally, inline data when the terminal is on
-- the other side of an ssh connection
local function capture_emit(fn)
  local out = {}
  local orig = kitty.emit
  kitty.emit = function(d)
    out[#out + 1] = d
  end
  local ok, err = pcall(fn)
  kitty.emit = orig
  if not ok then
    error(err)
  end
  return table.concat(out)
end

local nk = require("neokitty")
local ssh_vars = { "SSH_CONNECTION", "SSH_TTY", "SSH_CLIENT" }
local saved = { ssh = {}, transfer = nk.config.transfer }
for _, name in ipairs(ssh_vars) do
  saved.ssh[name] = vim.env[name]
  vim.env[name] = nil
end
nk.config.transfer = "auto"
eq(render.remote(), false, "local terminal: file transfer")
vim.env.SSH_CONNECTION = "10.0.0.1 1234 10.0.0.2 22"
eq(render.remote(), true, "ssh terminal: inline transfer")
nk.config.transfer = "file"
eq(render.remote(), false, "transfer=file forces files")
nk.config.transfer = "inline"
eq(render.remote(), true, "transfer=inline forces inline")

local file_img = render.set_image(41, { f = "24", s = "2", v = "1" }, "\1\2\3\4\5\6")
nk.config.transfer = "file"
local file_out = capture_emit(function()
  render.ensure_transmitted(file_img)
end)
if not file_out:find("t=f", 1, true) then
  failures = failures + 1
  io.stderr:write(("FAIL file transmission, got: %s\n"):format(vim.inspect(file_out)))
end
render.forget(41)

-- big enough for two chunks (4096 base64 chars each)
local big = string.rep("\1\2\3", 1600)
local inline_img = render.set_image(42, { f = "24", s = "80", v = "20" }, big)
nk.config.transfer = "inline"
local inline_out = capture_emit(function()
  render.ensure_transmitted(inline_img)
end)
if inline_out:find("t=f", 1, true) or not inline_out:find("m=0", 1, true) then
  failures = failures + 1
  io.stderr:write(("FAIL inline transmission, got: %s\n"):format(vim.inspect(inline_out)))
end
-- the chunks must reassemble to the original data, the first one carrying the
-- control keys and the following ones only `m` (and q)
local chunks = {}
for seq in inline_out:gmatch("\27_G([^\27]*)\27\\") do
  local payload = seq:match(";(.*)$") or ""
  chunks[#chunks + 1] = payload
  local i = #chunks
  if i == 1 then
    if not seq:find("a=t", 1, true) or not seq:find("i=" .. tostring(inline_img.outer), 1, true) then
      failures = failures + 1
      io.stderr:write(("FAIL first inline chunk lost its control keys: %s\n"):format(seq))
    end
  elseif seq:find("a=", 1, true) or seq:find("i=", 1, true) then
    failures = failures + 1
    io.stderr:write(("FAIL follow-up inline chunk carries control keys: %s\n"):format(seq))
  end
end
if #chunks < 2 then
  failures = failures + 1
  io.stderr:write("FAIL inline transmission used a single chunk\n")
end
if vim.base64.decode(table.concat(chunks)) ~= big then
  failures = failures + 1
  io.stderr:write("FAIL inline payload does not round-trip\n")
end
render.forget(42)
nk.config.transfer = saved.transfer
for _, name in ipairs(ssh_vars) do
  vim.env[name] = saved.ssh[name]
end

-- placeholder detection: ghostty/kitty by TERM_PROGRAM, and over ssh where
-- TERM_PROGRAM is not forwarded
local saved_env = {
  prog = vim.env.TERM_PROGRAM,
  term = vim.env.TERM,
  ssh = saved.ssh,
}
for _, name in ipairs(ssh_vars) do
  vim.env[name] = nil
end
local saved_cfg = nk.config.placeholders
nk.config.placeholders = nil
vim.env.SSH_CONNECTION = nil
vim.env.TERM = "xterm-256color"
vim.env.TERM_PROGRAM = "ghostty"
eq(render.placeholders(), true, "ghostty uses placeholders")
vim.env.TERM_PROGRAM = "wezterm"
eq(render.placeholders(), false, "wezterm uses direct placement")
vim.env.TERM_PROGRAM = nil
vim.env.SSH_CONNECTION = "10.0.0.1 1234 10.0.0.2 22"
eq(render.placeholders(), true, "ssh assumes placeholders")
vim.env.SSH_CONNECTION = nil
eq(render.placeholders(), false, "plain xterm does not")
vim.env.TERM = "xterm-ghostty"
eq(render.placeholders(), true, "TERM=xterm-ghostty is enough")
nk.config.placeholders = saved_cfg
vim.env.TERM_PROGRAM = saved_env.prog
vim.env.TERM = saved_env.term
for _, name in ipairs(ssh_vars) do
  vim.env[name] = saved_env.ssh[name]
end

-- release asset naming / data dir
local install = require("neokitty.install")
eq(install.asset(), ("neokitty-shim_%s_%s"):format(
  (vim.uv or vim.loop).os_uname().sysname == "Darwin" and "darwin" or "linux",
  (vim.uv or vim.loop).os_uname().machine:match("^aarch64$") and "arm64" or "amd64"
), "release asset name")
eq(install.bin_path(), vim.fn.stdpath("data") .. "/neokitty/bin/neokitty-shim", "shim data path")

if failures > 0 then
  io.stderr:write(("%d failure(s)\n"):format(failures))
  vim.cmd("cquit 1")
end
print("neokitty: all tests passed")
