-- Image + placement registry, and drawing to the host terminal.
--
-- Two rendering strategies are available:
--
--  * unicode placeholders (kitty, ghostty): the image is transmitted once and
--    placed with `a=p,U=1`; the cells that display it are ordinary grid cells
--    holding `U+10EEEE` placeholders, rendered with extmarks. The image is then
--    part of the text: it scrolls and gets cropped by the terminal itself.
--  * direct placement (wezterm): the image is placed at a screen position with
--    `a=p` and has to be re-emitted after every scroll.
local M = {}

local kitty = require("neokitty.kitty")
local uv = vim.uv or vim.loop
local log = require("neokitty.log")

---@class neokitty.Image
---@field id integer         inner (client) image id
---@field outer integer      id used with the host terminal
---@field format string      "24" | "32" | "100"
---@field width? integer     pixel width
---@field height? integer    pixel height
---@field path? string       cached file holding the image bytes
---@field transmitted? boolean

---@class neokitty.Placement
---@field img integer        inner image id
---@field pid integer        placement id (ours)
---@field buf integer
---@field line integer       1-based buffer line of the anchor
---@field col integer        0-based cell column of the anchor
---@field width integer      width in cells
---@field height integer     height in cells
---@field zindex integer
---@field ns? integer        namespace holding the placeholder extmarks
---@field drawn? table<integer, string> per-window state (direct placements)

M.images = {} ---@type table<integer, neokitty.Image>
M.placements = {} ---@type table<integer, table<integer, neokitty.Placement>>
M.pid = 100000
M.oid = 100000

-- kitty unicode placeholder machinery (same encoding as snacks.nvim)
local PLACEHOLDER = vim.fn.nr2char(0x10EEEE)
local ns_ph = vim.api.nvim_create_namespace("neokitty.placeholders")

-- stylua: ignore
local diacritics = vim.split(
  "0305,030D,030E,0310,0312,033D,033E,033F,0346,034A,034B,034C,0350,0351,0352,0357,035B,0363,0364,0365,0366,0367,0368,0369,036A,036B,036C,036D,036E,036F,0483,0484,0485,0486,0487,0592,0593,0594,0595,0597,0598,0599,059C,059D,059E,059F,05A0,05A1,05A8,05A9,05AB,05AC,05AF,05C4,0610,0611,0612,0613,0614,0615,0616,0617,0657,0658,0659,065A,065B,065D,065E,06D6,06D7,06D8,06D9,06DA,06DB,06DC,06DF,06E0,06E1,06E2,06E4,06E7,06E8,06EB,06EC,0730,0732,0733,0735,0736,073A,073D,073F,0740,0741,0743,0745,0747,0749,074A,07EB,07EC,07ED,07EE,07EF,07F0,07F1,07F3,0816,0817,0818,0819,081B,081C,081D,081E,081F,0820,0821,0822,0823,0825,0826,0827,0829,082A,082B,082C,082D,0951,0953,0954,0F82,0F83,0F86,0F87,135D,135E,135F,17DD,193A,1A17,1A75,1A76,1A77,1A78,1A79,1A7A,1A7B,1A7C,1B6B,1B6D,1B6E,1B6F,1B70,1B71,1B72,1B73,1CD0,1CD1,1CD2,1CDA,1CDB,1CE0,1DC0,1DC1,1DC3,1DC4,1DC5,1DC6,1DC7,1DC8,1DC9,1DCB,1DCC,1DD1,1DD2,1DD3,1DD4,1DD5,1DD6,1DD7,1DD8,1DD9,1DDA,1DDB,1DDC,1DDD,1DDE,1DDF,1DE0,1DE1,1DE2,1DE3,1DE4,1DE5,1DE6,1DFE,20D0,20D1,20D4,20D5,20D6,20D7,20DB,20DC,20E1,20E7,20E9,20F0,2CEF,2CF0,2CF1,2DE0,2DE1,2DE2,2DE3,2DE4,2DE5,2DE6,2DE7,2DE8,2DE9,2DEA,2DEB,2DEC,2DED,2DEE,2DEF,2DF0,2DF1,2DF2,2DF3,2DF4,2DF5,2DF6,2DF7,2DF8,2DF9,2DFA,2DFB,2DFC,2DFD,2DFE,2DFF,A66F,A67C,A67D,A6F0,A6F1,A8E0,A8E1,A8E2,A8E3,A8E4,A8E5,A8E6,A8E7,A8E8,A8E9,A8EA,A8EB,A8EC,A8ED,A8EE,A8EF,A8F0,A8F1,AAB0,AAB2,AAB3,AAB7,AAB8,AABE,AABF,AAC1,FE20,FE21,FE22,FE23,FE24,FE25,FE26,10A0F,10A38,1D185,1D186,1D187,1D188,1D189,1D1AA,1D1AB,1D1AC,1D1AD,1D242,1D243,1D244",
  ","
)
---@type table<integer, string>
local chars = {}
setmetatable(chars, {
  __index = function(_, k)
    chars[k] = vim.fn.nr2char(tonumber(diacritics[k + 1], 16))
    return chars[k]
  end,
})

---@param row integer 0-based
---@param col integer 0-based
---@return string
local function placeholder(row, col)
  return PLACEHOLDER .. chars[row] .. chars[col]
end

local cell = nil ---@type { width: integer, height: integer }?

--- Terminal cell size in pixels (falls back to 10x20).
---@return { width: integer, height: integer }
function M.cell_size()
  if cell then
    return cell
  end
  cell = { width = 10, height = 20 }
  pcall(function()
    local ffi = require("ffi")
    ffi.cdef([[
      typedef struct { unsigned short row, col, xpixel, ypixel; } winsize_t;
      int ioctl(int, unsigned long, ...);
    ]])
    local sz = ffi.new("winsize_t")
    if ffi.C.ioctl(1, 0x5413, sz) == 0 and sz.col > 0 and sz.row > 0 and sz.xpixel > 0 then
      cell = {
        width = math.max(1, math.floor(sz.xpixel / sz.col + 0.5)),
        height = math.max(1, math.floor(sz.ypixel / sz.row + 0.5)),
      }
    end
  end)
  return cell
end

function M.reset_cell_size()
  cell = nil
end

--- Does the host terminal support kitty unicode placeholders?
---@return boolean
function M.placeholders()
  local cfg = require("neokitty").config
  if cfg.placeholders ~= nil then
    return cfg.placeholders
  end
  local prog = (vim.env.TERM_PROGRAM or ""):lower()
  return prog:find("ghostty") ~= nil or prog:find("kitty") ~= nil
end

--- Map a client-provided z-index to something usable inside Neovim.
---
--- kitty reserves values below INT32_MIN/2 for "below cells that have a
--- non-default background". Neovim always paints the background of a terminal
--- cell, so such an image would never be visible: clamp to -1 (below text,
--- above backgrounds), which is what a TUI placement wants.
---@param z? string|number
---@return integer
function M.map_z(z)
  local n = tonumber(z)
  if not n then
    return require("neokitty").config.zindex
  end
  if n < -1073741824 then
    return -1
  end
  return n
end

---@param img_id integer
---@return neokitty.Image
local function image(img_id)
  local img = M.images[img_id]
  if not img then
    img = { id = img_id, outer = M.oid, format = "100" }
    M.oid = M.oid + 1
    M.images[img_id] = img
  end
  return img
end

--- Register image bytes: they are cached on disk so that the host terminal can
--- read them directly (`t=f`), which avoids pushing megabytes through base64.
---@param img_id integer
---@param ctrl table<string,string>
---@param data string
---@return neokitty.Image? img
---@return string? err
function M.set_image(img_id, ctrl, data)
  local cfg = require("neokitty").config
  local dir = cfg.cache_dir or (vim.fn.stdpath("cache") .. "/neokitty")
  vim.fn.mkdir(dir, "p")
  local img = image(img_id)
  local sha = vim.fn.sha256(data)
  if img.sha == sha and img.path then
    -- the client re-sends the same pixels on every frame (OpenTUI does):
    -- keep the cached file and the existing transmission
    return img
  end
  img.sha = sha
  local ext = ctrl.f == "100" and ".png" or ".raw"
  local path = ("%s/%d%s"):format(dir, img.outer, ext)
  local fd, err = uv.fs_open(path, "w", 420)
  if not fd then
    return nil, "ECACHE:" .. tostring(err)
  end
  uv.fs_write(fd, data, 0)
  uv.fs_close(fd)
  img.path = path
  img.format = ctrl.f or "100"
  img.width = tonumber(ctrl.s)
  img.height = tonumber(ctrl.v)
  if (not img.width or not img.height) and img.format == "100" and #data > 24 then
    -- PNG: width/height are big-endian u32 at offsets 16 and 20
    local w = data:byte(17) * 16777216 + data:byte(18) * 65536 + data:byte(19) * 256 + data:byte(20)
    local h = data:byte(21) * 16777216 + data:byte(22) * 65536 + data:byte(23) * 256 + data:byte(24)
    if w > 0 and h > 0 then
      img.width, img.height = w, h
    end
  end
  img.transmitted = nil
  return img
end

--- Make sure the host terminal knows about this image.
---@param img neokitty.Image
function M.ensure_transmitted(img)
  if img.transmitted or not img.path then
    return
  end
  local ctrl = { f = img.format }
  if img.width then
    ctrl.s = img.width
  end
  if img.height then
    ctrl.v = img.height
  end
  kitty.transmit_file(img.outer, ctrl, img.path)
  img.transmitted = true
end

--- Size of a placement, in cells.
---@param img neokitty.Image?
---@param ctrl table<string,string>
---@return integer width
---@return integer height
function M.cells(img, ctrl)
  local cw, ch = M.cell_size().width, M.cell_size().height
  local w, h = tonumber(ctrl.c), tonumber(ctrl.r)
  if not w and img and img.width then
    w = math.max(1, math.ceil(img.width / cw))
  end
  if not h and img and img.height then
    h = math.max(1, math.ceil(img.height / ch))
  end
  return w or 1, h or 1
end

--- Add a placement anchored at a buffer position.
---@param buf integer
---@param pid integer
---@param p neokitty.Placement
function M.set_placement(buf, pid, p)
  M.placements[buf] = M.placements[buf] or {}
  M.placements[buf][pid] = p
end

-- ------------------------------------------------------------ placeholders

--- Render the placeholder grid of a placement, as extmarks over the buffer.
---@param buf integer
---@param p neokitty.Placement
---@param img neokitty.Image
local function render_placeholders(buf, p, img)
  p.ns = p.ns or vim.api.nvim_create_namespace("neokitty.img." .. p.pid)
  vim.api.nvim_buf_clear_namespace(buf, p.ns, 0, -1)
  local hl = "NeokittyImg" .. p.pid
  -- the image id and placement id are encoded in the cell colours
  vim.api.nvim_set_hl(0, hl, { fg = img.outer, sp = p.pid, nocombine = true })
  local rows = math.min(p.height, #diacritics)
  local cols = math.min(p.width, #diacritics)
  local count = vim.api.nvim_buf_line_count(buf)
  for r = 0, rows - 1 do
    local line = p.line - 1 + r
    if line >= count then
      break
    end
    local t = {}
    for c = 0, cols - 1 do
      t[#t + 1] = placeholder(r, c)
    end
    vim.api.nvim_buf_set_extmark(buf, p.ns, line, 0, {
      virt_text = { { table.concat(t), hl } },
      virt_text_pos = "overlay",
      virt_text_win_col = p.col,
      hl_mode = "combine",
    })
  end
  kitty.emit(kitty.seq({
    a = "p",
    U = 1,
    i = img.outer,
    p = p.pid,
    C = 1,
    c = cols,
    r = rows,
    q = 2,
  }))
  p.drawn = nil
  p.placeholder = true
end

-- -------------------------------------------------------- direct placement

--- Screen position of the cursor of a window (used to restore it after placing).
---@param win integer
---@return string
local function cursor_restore(win)
  local ok, pos = pcall(vim.api.nvim_win_call, win, function()
    return { vim.fn.screenrow(), vim.fn.screencol() }
  end)
  if ok and type(pos) == "table" and pos[1] and pos[1] > 0 then
    return ("\27[%d;%dH"):format(pos[1], pos[2])
  end
  return ""
end

--- Compute the visible part of a placement inside a window.
---@param p neokitty.Placement
---@param win integer
---@return table? geometry
local function geometry(p, win)
  local info = vim.fn.getwininfo(win)[1]
  if not info or info.height <= 0 or info.width <= 0 then
    return nil
  end
  local row_local = p.line - info.topline
  local col_local = p.col - info.leftcol
  if row_local < 0 or col_local < 0 then
    return nil
  end
  -- the host terminal does not crop placements to the window (ghostty ignores
  -- X/Y/w/h), so hide partially visible images instead of letting them spill
  if row_local + p.height > info.height or col_local + p.width > info.width then
    return nil
  end
  return {
    row = info.winrow + row_local,
    col = info.wincol + col_local,
    rows = p.height,
    cols = p.width,
  }
end

--- Draw placements with direct screen positioning (no placeholder support).
---@param buf integer
---@param force? boolean
local function draw_direct(buf, force)
  local pls = M.placements[buf]
  local tab = vim.api.nvim_get_current_tabpage()
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_tabpage(win) == tab then
      local restore = cursor_restore(win)
      local out = {}
      for _, p in pairs(pls) do
        if p.mode == "inline" and p.placeholder then
          goto continue
        end
        local img = M.images[p.img]
        local g = geometry(p, win)
        if g and img then
          local sig = ("%d:%d"):format(g.row, g.col)
          if force or not p.drawn or p.drawn[win] ~= sig then
            M.ensure_transmitted(img)
            out[#out + 1] = ("\27[%d;%dH"):format(g.row, g.col)
            out[#out + 1] = kitty.seq({
              a = "p",
              i = img.outer,
              p = p.pid,
              C = 1,
              c = g.cols,
              r = g.rows,
              z = p.zindex,
            })
            p.drawn = p.drawn or {}
            p.drawn[win] = sig
          end
        elseif p.drawn and p.drawn[win] then
          kitty.delete(img and img.outer or p.img)
          p.drawn[win] = nil
        end
        ::continue::
      end
      if #out > 0 then
        kitty.emit(table.concat(out) .. restore)
      end
    end
  end
end

-- ------------------------------------------------------------------- public

--- Draw every placement of a buffer.
---@param buf integer
---@param force? boolean
function M.draw(buf, force)
  local pls = M.placements[buf]
  if not pls or vim.tbl_isempty(pls) then
    return
  end
  if not vim.api.nvim_buf_is_valid(buf) or not vim.api.nvim_buf_is_loaded(buf) then
    M.placements[buf] = nil
    return
  end
  local direct = false
  for _, p in pairs(pls) do
    local img = M.images[p.img]
    if p.mode == "inline" and M.placeholders() then
      -- placeholder placements live in the buffer grid: they only need to be
      -- (re)rendered when the anchor changes, not when the window scrolls.
      if img and (force or not p.placeholder) then
        M.ensure_transmitted(img)
        render_placeholders(buf, p, img)
      end
    else
      direct = true
    end
  end
  if direct then
    draw_direct(buf, force)
  end
end

--- Remove a placement (and its image, if it was the last user).
---@param buf integer
---@param pid? integer
function M.del_placement(buf, pid)
  local pls = M.placements[buf]
  if not pls then
    return
  end
  local function del(p)
    if p.ns then
      pcall(vim.api.nvim_buf_clear_namespace, buf, p.ns, 0, -1)
      pcall(vim.api.nvim_del_namespace, p.ns)
    end
    local img = M.images[p.img]
    kitty.delete(img and img.outer or p.img)
  end
  if pid then
    local p = pls[pid]
    if p then
      del(p)
      pls[pid] = nil
    end
    return
  end
  for _, p in pairs(pls) do
    del(p)
  end
  M.placements[buf] = nil
end

--- Delete an image and every placement using it.
---@param buf integer
---@param img_id? integer
function M.del_image(buf, img_id)
  local pls = M.placements[buf] or {}
  for pid, p in pairs(pls) do
    if not img_id or p.img == img_id then
      if p.ns then
        pcall(vim.api.nvim_buf_clear_namespace, buf, p.ns, 0, -1)
        pcall(vim.api.nvim_del_namespace, p.ns)
      end
      pls[pid] = nil
    end
  end
  if img_id then
    local img = M.images[img_id]
    if img then
      kitty.delete(img.outer)
      if img.path then
        pcall(uv.fs_unlink, img.path)
      end
    end
    M.images[img_id] = nil
  end
end

--- Redraw placements of every visible terminal buffer.
---@param force? boolean
function M.draw_all(force)
  for buf in pairs(M.placements) do
    M.draw(buf, force)
  end
end

function M.setup()
  local group = vim.api.nvim_create_augroup("neokitty.render", { clear = true })
  -- direct placements (TUI-driven `a=p`) must be re-emitted after scrolls
  local timer = assert(uv.new_timer())
  local ticks = 0
  local ms = require("neokitty").config.refresh_ms
  timer:start(
    0,
    ms,
    vim.schedule_wrap(function()
      ticks = ticks + 1
      if vim.tbl_isempty(M.placements) then
        return
      end
      M.draw_all(math.floor((ticks * ms) / 1000) % 4 == 0)
    end)
  )
  vim.api.nvim_create_autocmd({ "VimResized", "WinScrolled" }, {
    group = group,
    callback = function()
      M.reset_cell_size()
      M.draw_all()
    end,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = group,
    callback = function(ev)
      M.del_placement(ev.buf)
    end,
  })
end

return M
