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
---@field shm? string        POSIX shared memory object holding the image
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
  if prog ~= "" then
    return prog:find("ghostty") ~= nil or prog:find("kitty") ~= nil
  end
  -- TERM_PROGRAM is usually not forwarded over ssh, so the terminal is on the
  -- other side. Direct placements vanish as soon as the image is not entirely
  -- visible (they cannot be cropped), which is much worse than the risk of
  -- placeholders on a non-kitty terminal: Neokitty is only useful in front of
  -- a kitty-capable one anyway.
  if (vim.env.SSH_CONNECTION or vim.env.SSH_TTY or vim.env.SSH_CLIENT) ~= nil then
    return true
  end
  -- Some users override TERM=xterm-ghostty without TERM_PROGRAM.
  local term = (vim.env.TERM or ""):lower()
  return term:find("ghostty", 1, true) ~= nil or term:find("kitty", 1, true) ~= nil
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

--- Register an image stored in a shared memory object (`t=s`, used by mpv).
--- The terminal reads it directly, nothing is copied through Lua.
---@param img_id integer
---@param ctrl table<string,string>
---@param name string
---@return neokitty.Image
function M.set_shm_image(img_id, ctrl, name)
  local img = image(img_id)
  img.shm = name
  img.format = ctrl.f or "24"
  img.width = tonumber(ctrl.s)
  img.height = tonumber(ctrl.v)
  img.transmitted = nil
  return img
end

--- True when the host terminal lives on another machine.
---
--- The terminal reads `t=f`/`t=s` payloads itself, on its own side of the
--- connection: over ssh the paths and shared memory objects do not exist there.
--- Inline transmission (`t=d`) is the only thing that works.
---@return boolean
function M.remote()
  local cfg = require("neokitty").config
  if cfg.transfer == "inline" then
    return true
  end
  if cfg.transfer == "file" then
    return false
  end
  return (vim.env.SSH_CONNECTION or vim.env.SSH_TTY or vim.env.SSH_CLIENT) ~= nil
end

---@param path string
---@return string? data
local function read_file(path)
  local fd = uv.fs_open(path, "r", 438)
  if not fd then
    return nil
  end
  local stat = uv.fs_fstat(fd)
  if not stat or stat.size <= 0 then
    uv.fs_close(fd)
    return nil
  end
  local data = uv.fs_read(fd, stat.size, 0)
  uv.fs_close(fd)
  if not data or #data ~= stat.size then
    return nil
  end
  return data
end

--- Make sure the host terminal knows about this image.
---@param img neokitty.Image
function M.ensure_transmitted(img)
  if img.transmitted then
    return
  end
  local ctrl = { f = img.format }
  if img.width then
    ctrl.s = img.width
  end
  if img.height then
    ctrl.v = img.height
  end
  if img.shm then
    local data = M.remote() and read_file("/dev/shm/" .. img.shm) or nil
    if data then
      log.debug(("transmit id=%d via inline (shm copy, %d bytes)"):format(img.outer, #data))
      kitty.transmit(img.outer, ctrl, data)
    else
      log.debug(("transmit id=%d via shm %s"):format(img.outer, img.shm))
      kitty.transmit_shm(img.outer, ctrl, img.shm)
    end
    img.transmitted = true
    return
  end
  if not img.path then
    return
  end
  local data = M.remote() and read_file(img.path) or nil
  if data then
    log.debug(("transmit id=%d via inline (%d bytes)"):format(img.outer, #data))
    kitty.transmit(img.outer, ctrl, data)
  else
    log.debug(("transmit id=%d via file %s"):format(img.outer, img.path))
    kitty.transmit_file(img.outer, ctrl, img.path)
  end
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
---@param prefix? string raw sequences emitted in the same write
local function render_placeholders(buf, p, img, prefix)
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
  kitty.emit((prefix or "") .. kitty.seq({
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
--- Screen cell (1-based) of a buffer position, or nil when not visible.
---@param win integer
---@param line integer
---@param col integer
---@return integer? row
---@return integer? col
function M.screen_pos(win, line, col)
  local info = vim.fn.getwininfo(win)[1]
  if not info or info.height <= 0 or info.width <= 0 then
    return nil
  end
  local row_local = line - info.topline
  local col_local = col - info.leftcol
  if row_local < 0 or col_local < 0 or row_local >= info.height or col_local >= info.width then
    return nil
  end
  return info.winrow + row_local, info.wincol + col_local
end

--- Rectangles of the floating windows in the current tab (1-based cells).
local function float_rects()
  local out = {}
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    local cfg = vim.api.nvim_win_get_config(win)
    if cfg.relative and cfg.relative ~= "" then
      local pos = vim.api.nvim_win_get_position(win) -- 0-based
      out[#out + 1] = {
        win = win,
        row = pos[1] + 1,
        col = pos[2] + 1,
        height = vim.api.nvim_win_get_height(win),
        width = vim.api.nvim_win_get_width(win),
      }
    end
  end
  return out
end

---@type fun(p: neokitty.Placement, win: integer): table?
local geometry

--- True when the placement cannot be shown: its buffer is not displayed in the
--- current tab, or a floating window (image preview, hover, …) covers it.
--- The images are drawn above the text, so a float cannot hide them by itself.
---@param buf integer
---@param p neokitty.Placement
---@return boolean
local function covered(buf, p)
  local win
  for _, w in ipairs(vim.fn.win_findbuf(buf)) do
    if
      vim.api.nvim_win_is_valid(w)
      and vim.api.nvim_win_get_tabpage(w) == vim.api.nvim_get_current_tabpage()
    then
      win = w
      break
    end
  end
  if not win then
    return true
  end
  local row, col
  if p.mode == "inline" then
    row, col = M.screen_pos(win, p.line, p.col)
  else
    local g = geometry(p, win)
    if not g then
      return true
    end
    row, col = g.row, g.col
  end
  if not row or not col then
    return true
  end
  local bottom, right = row + p.height - 1, col + p.width - 1
  for _, f in ipairs(float_rects()) do
    -- an image displayed *inside* a float is not covered by it
    if
      f.win ~= win
      and row <= f.row + f.height - 1
      and bottom >= f.row
      and col <= f.col + f.width - 1
      and right >= f.col
    then
      return true
    end
  end
  return false
end

--- Delete every image intersecting the placement's cell.
---
--- `d=P` is a cell-scoped delete: it removes the frames stacked at that spot
--- (including the ones the sliding window could not match) without touching
--- the images placed elsewhere in the editor.
---@param buf integer
---@param p neokitty.Placement
---@return boolean sent
function M.delete_cell(buf, p)
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    if vim.api.nvim_win_is_valid(win) then
      local row, col = M.screen_pos(win, p.line, p.col)
      if row and col then
        kitty.emit(kitty.seq({ a = "d", d = "P", x = col - 1, y = row - 1, q = 2 }))
        return true
      end
    end
  end
  return false
end

--- Force a repaint of the editor grid.
---
--- Deleting a video frame removes its placement, but the terminal may keep the
--- last painted pixels until the cells are painted again. Neovim only redraws
--- damaged cells, and the video area did not change, hence `:redraw!` (once, when
--- the video stops).
local function redraw_soon()
  vim.schedule(function()
    pcall(vim.cmd, "redraw!")
  end)
end

function geometry(p, win)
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

--- Forward a frame exactly like the client sent it, at the client's cell.
---
--- Video clients (mpv) transmit+display in one go, without an image id, on
--- every frame: the terminal assigns one and, as with mpv in a plain terminal,
--- the newest frame covers the previous one. Re-placing or deleting here would
--- open a window where the cell has no image (visible flicker).
--- Frames kept alive behind the newest one before being deleted.
---
--- Deleting the previous frame immediately leaves the cell empty while the
--- terminal decodes the new one (visible flicker); keeping a few generations of
--- margin makes the deletion safe and bounds the memory. The window shrinks for
--- big frames so the terminal never holds more than ~96 MB of them.
local FRAME_WINDOW = 6
local FRAME_BYTES_BUDGET = 96 * 1024 * 1024

---@param ctrl table<string,string>
---@return integer
local function frame_window(ctrl)
  local w = tonumber(ctrl.s) or 0
  local h = tonumber(ctrl.v) or 0
  local bpp = ctrl.f == "32" and 4 or 3
  local bytes = w * h * bpp
  if bytes <= 0 then
    return FRAME_WINDOW
  end
  return math.max(3, math.min(FRAME_WINDOW, math.floor(FRAME_BYTES_BUDGET / bytes)))
end

---@param buf integer
---@param p neokitty.Placement
---@param ctrl table<string,string>
---@param name string shared memory object name
---@return boolean forwarded
function M.forward_frame(buf, p, ctrl, name)
  if not p.frame_outer then
    return false
  end
  p.frames = p.frames or {}
  table.insert(p.frames, p.frame_outer)
  local kill = ""
  if #p.frames > frame_window(ctrl) then
    local oldest = table.remove(p.frames, 1)
    kill = kitty.seq({ a = "d", d = "i", i = oldest, q = 2 })
  end
  local tab = vim.api.nvim_get_current_tabpage()
  local forwarded = false
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_tabpage(win) == tab then
      local g = geometry(p, win)
      if g then
        local restore = cursor_restore(win)
        local data = M.remote() and read_file("/dev/shm/" .. name) or nil
        local seq
        if data then
          -- the terminal cannot open our shared memory: send the bytes inline
          seq = kitty.display(p.frame_outer, {
            f = ctrl.f or "24",
            s = ctrl.s,
            v = ctrl.v,
          }, data, g.row, g.col, { width = g.cols, height = g.rows })
        else
          local c = {
            a = "T",
            t = "s",
            f = ctrl.f or "24",
            s = ctrl.s,
            v = ctrl.v,
            i = p.frame_outer,
            C = 1,
            q = 2,
            m = 1,
            c = g.cols,
            r = g.rows,
          }
          seq = ("\27[%d;%dH"):format(g.row, g.col)
            .. kitty.seq(c, vim.base64.encode(name))
        end
        kitty.emit(seq .. kill .. restore)
        require("neokitty.log").debug(("frame id=%d alive=%d kill=%s"):format(
          p.frame_outer,
          #p.frames,
          kill == "" and "-" or (kill:match("_G([^;]*)") or "?")
        ))
        forwarded = true
      end
    end
  end
  return forwarded
end

--- Draw placements with direct screen positioning (no placeholder support).
---@param buf integer
---@param force? boolean
---@param prefix? string raw sequences emitted in the same write
local function draw_direct(buf, force, prefix)
  local pls = M.placements[buf]
  local tab = vim.api.nvim_get_current_tabpage()
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_tabpage(win) == tab then
      local restore = cursor_restore(win)
      local out = {}
      for _, p in pairs(pls) do
        if p.hidden then
          -- covered by a float: keep it out of the screen
        elseif (p.mode == "inline" and p.placeholder) or p.raw then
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
        kitty.emit((prefix or "") .. table.concat(out) .. restore)
      end
    end
  end
end

-- ------------------------------------------------------------------- public

--- Draw every placement of a buffer.
---@param buf integer
---@param force? boolean
---@param prefix? string raw sequences emitted in the same write
function M.draw(buf, force, prefix)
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
    if covered(buf, p) then
      if not p.hidden then
        p.hidden = true
        if p.ns then
          pcall(vim.api.nvim_buf_clear_namespace, buf, p.ns, 0, -1)
        end
        p.placeholder = nil
        if img then
          kitty.delete(img.outer)
          img.transmitted = nil
        end
      end
    elseif p.hidden then
      p.hidden = nil
      if img then
        img.transmitted = nil
      end
    end
    if not p.hidden and p.ns and (p.mode == "direct" or not M.placeholders()) then
      -- the placement changed rendering mode: drop the placeholder cells
      pcall(vim.api.nvim_buf_clear_namespace, buf, p.ns, 0, -1)
      pcall(vim.api.nvim_del_namespace, p.ns)
      p.ns = nil
      p.placeholder = nil
    end
    if p.hidden then
      -- covered by a float or not displayed: nothing to draw
    elseif p.mode == "inline" and M.placeholders() then
      -- placeholder placements live in the buffer grid: they only need to be
      -- (re)rendered when the anchor changes, not when the window scrolls.
      if img and (force or not p.placeholder) then
        M.ensure_transmitted(img)
        render_placeholders(buf, p, img, prefix)
        -- The image is virtual text: Neovim does not scroll for it, so an
        -- image anchored near the bottom stays mostly below the visible area.
        -- Put the window cursor on its last row: Neovim then scrolls like a
        -- terminal making room for the image.
        for _, win in ipairs(vim.fn.win_findbuf(buf)) do
          if vim.api.nvim_win_is_valid(win) then
            local info = vim.fn.getwininfo(win)[1]
            local last = p.line + p.height - 1
            if info and last > info.topline + info.height - 1 then
              pcall(vim.api.nvim_win_set_cursor, win, { last, 0 })
            end
          end
        end
        prefix = nil
      end
    else
      direct = true
    end
  end
  if direct then
    draw_direct(buf, force, prefix)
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
    if p.raw and p.frames and #p.frames > 0 then
      for _, id in ipairs(p.frames) do
        kitty.delete(id)
      end
      require("neokitty.log").debug(("raw delete %d frame(s)"):format(#p.frames))
      p.frames = {}
      redraw_soon()
    end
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

--- Drop an image from the local registry without telling the terminal (the
--- caller batches `a=d` with the next placement to avoid a blank frame).
---@param img_id integer
function M.forget(img_id)
  local img = M.images[img_id]
  if not img then
    return
  end
  if img.path then
    pcall(uv.fs_unlink, img.path)
  end
  M.images[img_id] = nil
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

--- Drop every placement and image of a buffer (`a=d` without argument, which
--- mpv sends when it starts or stops).
---@param buf integer
function M.clear(buf)
  local pls = M.placements[buf] or {}
  for _, p in pairs(pls) do
    if p.raw and p.frames and #p.frames > 0 then
      for _, id in ipairs(p.frames) do
        kitty.delete(id)
      end
      M.delete_cell(buf, p)
      require("neokitty.log").debug(("raw clear %d frame(s)"):format(#p.frames))
      p.frames = {}
      redraw_soon()
    end
    if p.ns then
      pcall(vim.api.nvim_buf_clear_namespace, buf, p.ns, 0, -1)
      pcall(vim.api.nvim_del_namespace, p.ns)
    end
    local img = M.images[p.img]
    if img then
      kitty.delete(img.outer)
      if img.path then
        pcall(uv.fs_unlink, img.path)
      end
      M.images[p.img] = nil
    end
  end
  M.placements[buf] = nil
end

--- Drop the video frames whose shared memory object is gone.
---
--- mpv does not reliably send its final `a=d` (only one is seen, at start), so
--- the frames would stay on screen after playback. The player unlinks its
--- shared memory object when it stops: that is the signal we watch.
function M.reap()
  local gone = {}
  for buf, pls in pairs(M.placements) do
    for pid, p in pairs(pls) do
      if p.raw and p.shm and vim.fn.filereadable("/dev/shm/" .. p.shm) == 0 then
        gone[#gone + 1] = { buf = buf, pid = pid, p = p }
      end
    end
  end
  for _, item in ipairs(gone) do
    M.del_placement(item.buf, item.pid)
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
      M.reap()
      M.draw_all(math.floor((ticks * ms) / 1000) % 4 == 0)
    end)
  )
  vim.api.nvim_create_autocmd("WinScrolled", {
    group = group,
    callback = function()
      M.draw_all()
    end,
  })
  vim.api.nvim_create_autocmd({ "VimResized", "WinResized" }, {
    group = group,
    callback = function()
      M.reset_cell_size()
      -- keep the images: re-emit them at the new geometry, then repaint so the
      -- host terminal drops any pixel left from the old layout
      M.draw_all(true)
      pcall(vim.cmd, "redraw!")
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
