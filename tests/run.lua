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
