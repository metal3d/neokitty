-- TermRequest handling: translate kitty graphics sequences emitted by programs
-- running inside a terminal buffer into placements in the host terminal.
local M = {}

local kitty = require("neokitty.kitty")
local render = require("neokitty.render")
local log = require("neokitty.log")

---@class neokitty.BufState
---@field pending? { ctrl: table<string,string>, parts: string[] }
---@field pids table<string, integer>  inner placement id -> our placement id
---@field counter integer

M.bufs = {} ---@type table<integer, neokitty.BufState>

---@param buf integer
---@return neokitty.BufState
local function state(buf)
  local s = M.bufs[buf]
  if not s then
    s = { pids = {}, counter = 0 }
    M.bufs[buf] = s
  end
  return s
end

--- Identifier of a placement.
---
--- When the client names it (`p=`), that name is the identity. When it does not
--- (mpv sends a new image on every frame, without ids), the anchor cell is: a
--- new frame at the same spot replaces the previous one instead of piling up
--- images in the terminal.
---@param buf integer
---@param s neokitty.BufState
---@param ctrl table<string,string>
---@param line integer
---@param col integer
---@return integer
local function placement_id(buf, s, ctrl, line, col)
  local key
  if ctrl.p then
    key = "p:" .. ctrl.p
  elseif ctrl.i and not ctrl._auto then
    key = "i:" .. ctrl.i
  else
    key = ("a:%d:%d"):format(line, col)
  end
  local pid = s.pids[key]
  if not pid then
    s.counter = s.counter + 1
    pid = render.pid + buf * 100 + s.counter
    s.pids[key] = pid
  end
  return pid
end

---@param buf integer
---@param ctrl table<string,string>
---@param img_id integer
---@param cursor {[1]:integer,[2]:integer}
---@param mode "inline"|"direct"
local function place(buf, ctrl, img_id, cursor, mode)
  local img = render.images[img_id]
  local width, height = render.cells(img, ctrl)
  local line, col = cursor[1], cursor[2]
  if not line or line <= 0 then
    return
  end
  local s = state(buf)
  local pid = placement_id(buf, s, ctrl, line, col)
  local prev = render.placements[buf] and render.placements[buf][pid]
  -- Video (mpv) sends a new image at the same anchor on every frame. Keep the
  -- terminal image id and replace its data, then re-place it: no delete is
  -- emitted, so the terminal never paints a frame with the image missing (that
  -- was the flicker), and memory stays flat.
  if prev and mode == "direct" and prev.img ~= img_id then
    local old = render.images[prev.img]
    local new = render.images[img_id]
    if old and new and old.width == new.width and old.height == new.height then
      new.outer = old.outer
      prev.img = img_id
      render.forget(old.id)
      render.ensure_transmitted(new)
      log.debug(("update img=%d pid=%d (outer=%d)"):format(img_id, pid, new.outer))
    end
  end

  local prefix = ""
  if prev and prev.img ~= img_id then
    local old = render.images[prev.img]
    prefix = kitty.seq({ a = "d", d = "i", i = old and old.outer or prev.img, q = 2 })
  end

  local placement = {
    img = img_id,
    pid = pid,
    buf = buf,
    line = line,
    col = col,
    width = width,
    height = height,
    zindex = render.map_z(ctrl.z),
    mode = mode,
  }
  -- Video frames: forward the client's own transmit+display, at its cell. The
  -- terminal assigns the image id and covers the previous frame; nothing is
  -- deleted or re-placed, which is what keeps the picture stable.
  if mode == "direct" and img and img.shm then
    placement.raw = true
    placement.shm = img.shm
    placement.frame_outer = img.outer
    placement.frames = prev and prev.frames
    render.set_placement(buf, pid, placement)
    if render.forward_frame(buf, placement, ctrl, img.shm) then
      render.forget(img_id)
      if prev and prev.img ~= img_id then
        render.forget(prev.img)
      end
      log.debug(("frame at %d,%d %sx%s"):format(line, col, tostring(ctrl.s), tostring(ctrl.v)))
      return
    end
    render.placements[buf][pid] = nil
  end

  render.set_placement(buf, pid, placement)
  render.draw(buf, true, prefix)
  if prev and prev.img ~= img_id then
    render.forget(prev.img)
  end
  log.debug(("place img=%d pid=%d at %d,%d (%dx%d) images=%d"):format(
    img_id, pid, line, col, width, height, vim.tbl_count(render.images)
  ))
end

---@param buf integer
---@param chan integer
---@param data vim.event.termrequest.data
local function on_sequence(buf, chan, data)
  local ctrl, payload = kitty.parse(data.sequence)
  local action = ctrl.a
  local s = state(buf)
  local cfg = require("neokitty").config

  -- chunked transmission: only the first chunk carries the control data.
  -- Shared memory payloads (`t=s`, mpv) are complete despite mpv setting m=1.
  if ctrl.m == "1" and ctrl.t ~= "s" then
    if action then
      s.pending = { ctrl = ctrl, parts = { payload or "" } }
    elseif s.pending then
      s.pending.parts[#s.pending.parts + 1] = payload or ""
    end
    return
  end
  if ctrl.m == "0" and s.pending and not action and ctrl.t ~= "s" then
    s.pending.parts[#s.pending.parts + 1] = payload or ""
    ctrl = vim.tbl_extend("force", s.pending.ctrl, ctrl)
    payload = table.concat(s.pending.parts)
    action = ctrl.a
    s.pending = nil
  end

  if action == "q" then
    if cfg.answer_queries then
      kitty.reply(chan, ctrl.i, "OK")
    end
    return
  end

  if action == "t" or action == "T" then
    -- the client is allowed to omit the image id, in which case the terminal
    -- must pick one (viuer does this for one-shot `a=T` displays)
    local img_id = tonumber(ctrl.i)
    if not img_id then
      s.counter = s.counter + 1
      img_id = s.counter
      ctrl.i = tostring(img_id)
      ctrl._auto = true
    end
    if ctrl.t == "s" then
      -- shared memory object: the host terminal reads it directly
      local name = vim.base64.decode(payload or "")
      render.set_shm_image(img_id, ctrl, name)
    else
      local bytes, err = kitty.payload(ctrl, payload)
      if not bytes then
        log.debug("image payload error: " .. tostring(err))
        kitty.reply(chan, ctrl.i, (err or "ENODATA") .. ":failed to read image data")
        return
      end
      if ctrl.f == nil then
        ctrl.f = "100"
      end
      local img, serr = render.set_image(img_id, ctrl, bytes)
      if not img then
        kitty.reply(chan, ctrl.i, (serr or "ECACHE") .. ":cannot cache image")
        return
      end
    end
    if action == "T" and ctrl.U ~= "1" then
      -- C=1: the client owns the layout (mpv draws frame by frame), so place
      -- directly; otherwise this is an inline display and placeholders are
      -- better (they scroll and crop natively).
      place(buf, ctrl, img_id, data.cursor, ctrl.C == "1" and "direct" or "inline")
    end
    -- Stay quiet on success: several clients (viuer, chafa, ...) do not
    -- drain the reply and print it as garbage. Errors are reported instead.
    return
  end

  if action == "p" then
    local img_id = tonumber(ctrl.i)
    if not img_id then
      return
    end
    if ctrl.U == "1" then
      -- unicode placeholder placement: the client is responsible for drawing
      -- the grid of placeholders, which a terminal buffer cannot do.
      log.debug("ignoring unicode placeholder placement")
      return
    end
    place(buf, ctrl, img_id, data.cursor, "direct")
    return
  end

  if action == "d" then
    if ctrl.d == nil and ctrl.i == nil then
      render.clear(buf)
      kitty.emit(kitty.seq({ a = "d" }))
      return
    end
    local what = ctrl.d or "a"
    if what == "A" then
      for img_id, img in pairs(render.images) do
        kitty.delete(img.outer)
        if img.path then
          pcall((vim.uv or vim.loop).fs_unlink, img.path)
        end
        render.images[img_id] = nil
      end
      render.del_placement(buf)
      return
    end
    if what == "a" then
      local img_id = tonumber(ctrl.i)
      if img_id then
        render.del_image(buf, img_id)
      end
      return
    end
    if what == "i" or what == "I" then
      local img_id = tonumber(ctrl.i)
      if not img_id then
        return
      end
      if ctrl.p then
        -- remove the placement only; the image data is kept (the client usually
        -- re-places it right away, e.g. on every TUI frame)
        local key = ("%s:%s"):format(ctrl.i, ctrl.p)
        local pid = s.pids[key]
        if pid then
          render.del_placement(buf, pid)
          s.pids[key] = nil
        end
      else
        render.del_image(buf, img_id)
      end
      return
    end
    if what == "p" then
      local key = ("%s:%s"):format(ctrl.i or "", ctrl.p or "")
      local pid = s.pids[key]
      if pid then
        render.del_placement(buf, pid)
        s.pids[key] = nil
      end
      return
    end
    return
  end

  if action == "f" or action == "a" then
    -- Animation frames (`a=f`) and controls (`a=a`): the terminal plays them,
    -- we only have to translate the image id we assigned for this client image.
    -- Frames follow the root transmission, which already registered the image.
    if ctrl.i then
      local img = render.images[tonumber(ctrl.i)]
      if not img then
        log.debug(("ignoring %s for unknown image %s"):format(action, ctrl.i))
        return
      end
      -- frames can arrive before the image is displayed: make sure the root
      -- transmission reaches the terminal first, otherwise the frame is lost
      render.ensure_transmitted(img)
      log.debug(("forward %s i=%s r=%s s=%s"):format(action, tostring(ctrl.i), tostring(ctrl.r), tostring(ctrl.s)))
      ctrl.i = tostring(img.outer)
    end
    kitty.emit(kitty.seq(ctrl, payload))
    return
  end
end

function M.setup()
  local group = vim.api.nvim_create_augroup("neokitty.term", { clear = true })
  vim.api.nvim_create_autocmd("TermRequest", {
    group = group,
    callback = function(ev)
      if vim.bo[ev.buf].buftype ~= "terminal" then
        return
      end
      local chan = vim.bo[ev.buf].channel
      local ok, err = pcall(on_sequence, ev.buf, chan, ev.data)
      if not ok then
        log.debug("TermRequest error: " .. tostring(err))
      end
    end,
  })
  vim.api.nvim_create_autocmd("TermClose", {
    group = group,
    callback = function(ev)
      render.del_placement(ev.buf)
      M.bufs[ev.buf] = nil
    end,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = group,
    callback = function(ev)
      M.bufs[ev.buf] = nil
    end,
  })
end

return M
