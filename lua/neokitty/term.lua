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
---@field auto_frame? table  last `a=T` frame sent without an image id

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
---@param forced? integer reuse this placement id instead of a new one
---@return integer
local function placement_id(buf, s, ctrl, line, col, forced)
  local key
  if ctrl.p then
    key = "p:" .. ctrl.p
  elseif ctrl.i and not ctrl._auto then
    key = "i:" .. ctrl.i
  else
    key = ("a:%d:%d"):format(line, col)
  end
  local pid = s.pids[key]
  if not pid and forced then
    pid = forced
    s.pids[key] = pid
  end
  if not pid then
    s.counter = s.counter + 1
    pid = render.pid + buf * 100 + s.counter
    s.pids[key] = pid
  end
  return pid
end

--- How long a burst of auto-id frames may pause before it counts as finished
--- (slow GIFs can have one frame every couple of seconds).
local AUTO_GAP_MS = 3000

--- Drop an animated burst: its placement, its current image and the terminal
--- pixels it painted. The repaint matters: the terminal keeps showing the last
--- frame until the cells under it are painted again, and a shell that runs the
--- next command writes on those cells.
---@param buf integer
---@param frame table
local function clean_auto(buf, frame)
  -- every placement the animation ever created (a drifting anchor can leave a
  -- first frame behind) must go, otherwise the refresh timer re-emits it and
  -- the image comes back seconds later
  local pids = frame.pids or { [frame.pid] = frame.img }
  log.debug(("animation done pids=%d frames=%d"):format(vim.tbl_count(pids), frame.count or 0))
  for pid, img in pairs(pids) do
    render.del_placement(buf, pid)
    if img then
      render.forget(img)
    end
  end
  vim.schedule(function()
    if vim.api.nvim_buf_is_valid(buf) then
      pcall(vim.cmd, "redraw!")
    end
  end)
end

--- Forget an animation once no new frame arrived for a while (viu exits, the
--- user interrupts it). A single frame is left alone: that is a still image.
---@param buf integer
---@param s neokitty.BufState
---@param gen integer
local function watch_auto(buf, s, gen)
  vim.defer_fn(function()
    local frame = s.auto_frame
    if not frame or frame.gen ~= gen then
      return
    end
    s.auto_frame = nil
    if frame.count >= 2 then
      clean_auto(buf, frame)
    end
  end, AUTO_GAP_MS)
end

---@param buf integer
---@param ctrl table<string,string>
---@param img_id integer
---@param cursor {[1]:integer,[2]:integer}
---@param mode "inline"|"direct"|"auto"
local function place(buf, ctrl, img_id, cursor, mode)
  local img = render.images[img_id]
  local width, height = render.cells(img, ctrl)
  local line, col = cursor[1], cursor[2]
  if not line or line <= 0 then
    return
  end
  local s = state(buf)
  local now = (vim.uv or vim.loop).now()
  -- Animated GIFs (viu) resend a complete image per frame, without an image id.
  -- Treat a burst of such frames as one animation: keep one placement, pinned
  -- to the anchor of the first frames (viu rewinds the cursor between frames,
  -- and the reported cursor can still drift when the image reaches an edge),
  -- and clean everything up once the burst goes quiet.
  local frame = ctrl._auto and s.auto_frame or nil
  local burst = frame
    and now - frame.at < AUTO_GAP_MS
    and frame.width == width
    and frame.height == height
    -- a drifting anchor (the grid can move a little around an image that
    -- reaches an edge) must not split one animation into several placements
    and math.abs(line - frame.line) <= 3
  if frame and not burst and frame.count >= 2 then
    -- the previous animation is over: drop it, the shell has moved on
    clean_auto(buf, frame)
    s.auto_frame = nil
    frame = nil
  end
  if mode == "auto" then
    -- Still image or animation: placeholders scroll and crop like the text,
    -- while a direct placement disappears as soon as the image is not entirely
    -- inside the window (viu often draws near the bottom). The animation gets
    -- a fresh image id per frame, so the cells are repainted.
    mode = "inline"
  end
  local pid
  if burst then
    -- Keep the anchor of the first frame. viu rewinds the cursor between
    -- frames, but Neovim's grid cursor can drift by a cell or a line around
    -- images that reach an edge; following it would move the animation.
    line, col = frame.line, frame.col
    pid = placement_id(buf, s, ctrl, line, col, frame.pid)
  else
    pid = placement_id(buf, s, ctrl, line, col)
  end
  local prev = render.placements[buf] and render.placements[buf][pid]
  -- Video (mpv) sends a new image at the same anchor on every frame. Keep the
  -- terminal image id and replace its data, then re-place it: no delete is
  -- emitted, so the terminal never paints a frame with the image missing (that
  -- was the flicker), and memory stays flat. Animated GIFs are handled above:
  -- they get a new image id per frame, because re-transmitting under the same
  -- id does not repaint the placement on every terminal.
  if prev and prev.img ~= img_id and mode == "direct" and not ctrl._auto then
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
  if mode == "inline" then
    -- The shim advances the cursor *after* this request, and when the image
    -- does not fit below the cursor that advance scrolls the buffer and
    -- creates the missing lines. Re-render once they exist, otherwise only the
    -- first row of placeholders is painted until the periodic forced redraw.
    vim.defer_fn(function()
      if vim.api.nvim_buf_is_valid(buf) then
        render.draw(buf, true)
      end
    end, 80)
  end
  if prev and prev.img ~= img_id then
    render.forget(prev.img)
  end
  log.debug(("place img=%d pid=%d %s at %d,%d (%dx%d) images=%d"):format(
    img_id, pid, mode, line, col, width, height, vim.tbl_count(render.images)
  ))
  if ctrl._auto then
    local pids = (frame and burst and frame.pids) or {}
    pids[pid] = img_id
    local count = (frame and burst and frame.count or 0) + 1
    local gen = (frame and burst and frame.gen or 0) + 1
    s.auto_frame = {
      pid = pid,
      img = img_id,
      line = line,
      col = col,
      width = width,
      height = height,
      at = now,
      count = count,
      gen = gen,
      pids = pids,
    }
    watch_auto(buf, s, gen)
  end
end

--- Buffer name that shows a program's OSC title in the tab.
---
--- The name stays a `term://` URL: `nvim_buf_set_name()` resolves a bare name
--- against the current directory, so renaming to `OpenCode` actually names the
--- buffer `<cwd>/OpenCode`. File-oriented plugins then see a phantom file and
--- may try to watch or read it (snacks explorer watches it and reports ENOENT).
---
--- The buffer number keeps the name unique (two programs may share a title) and
--- the title comes last so tablines that show the tail (`bufferline`) display
--- exactly the title.
---@param bufnr integer
---@param title string
---@return string
function M.title_name(bufnr, title)
  return ("term://%d/%s"):format(bufnr, title)
end

---@param buf integer
---@param chan integer
---@param data vim.event.termrequest.data
local function on_sequence(buf, chan, data)
  local cfg = require("neokitty").config
  local s = state(buf)

  -- OSC 0/2 set the terminal title. Use it as the buffer name: the tab would
  -- otherwise show the shim command (`neokitty-shim`) instead of the program
  -- name (`OpenCode`, …). The shim forwards the sequence; Neovim only stores
  -- it in b:term_title and never renames the terminal buffer.
  local title = data.sequence:match("^\27%]0;(.*)") or data.sequence:match("^\27%]2;(.*)")
  if title then
    title = title:gsub("\7$", ""):gsub("\27\\$", "")
    if title ~= "" and cfg.term_title then
      local name = M.title_name(buf, title)
      if name ~= vim.api.nvim_buf_get_name(buf) then
        pcall(vim.api.nvim_buf_set_name, buf, name)
      end
    end
    return
  end

  local ctrl, payload = kitty.parse(data.sequence)
  local action = ctrl.a


  if ctrl.x == "nkclear" then
    -- the program cleared the screen (clear(1), alt-screen switch): kitty
    -- requires the images to go with it
    log.debug("clear from the program")
    s.auto_frame = nil
    s.pending = nil -- a chunked upload in flight is aborted by the clear
    render.clear(buf)
    return
  end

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
      -- C=1: the client owns the layout (mpv draws frame by frame) and the
      -- placement is direct. Frames without an image id (viuer/viu) are
      -- decided in place(): a still image uses placeholders (it scrolls and is
      -- cropped natively), a burst of frames is an animation and is placed
      -- directly, pinned so the frames replace each other.
      local mode = "inline"
      if ctrl.C == "1" then
        mode = "direct"
      elseif ctrl._auto then
        mode = "auto"
      end
      place(buf, ctrl, img_id, data.cursor, mode)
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
        -- lowercase: drop the placements, keep the pixels for a later place
        render.del_image(buf, img_id, true)
      end
      return
    end
    if what == "i" or what == "I" then
      local img_id = tonumber(ctrl.i)
      if not img_id then
        return
      end
      if ctrl.p then
        -- remove that placement only; the client usually re-places the image
        -- right away (a TUI redraw). The placement ids are stored under
        -- "p:<placement>", the same key a=p uses.
        local key = "p:" .. ctrl.p
        local pid = s.pids[key]
        log.debug(("delete d=%s i=%s p=%s pid=%s"):format(what, ctrl.i, ctrl.p, tostring(pid)))
        if pid then
          render.del_placement(buf, pid, what == "i")
          s.pids[key] = nil
        end
        if what == "I" then
          render.forget(img_id)
        end
      else
        render.del_image(buf, img_id, what == "i")
      end
      return
    end
    if what == "p" then
      local key = "p:" .. tostring(ctrl.p or "")
      local pid = s.pids[key]
      if pid then
        -- lowercase: placement only, the pixels stay
        render.del_placement(buf, pid, true)
        s.pids[key] = nil
      end
      return
    end
    if what == "c" or what == "C" then
      -- delete the images intersecting the cursor cell (kitty d=c / d=C)
      local line, col = data.cursor[1], data.cursor[2]
      local hit = {}
      for pid, p in pairs(render.placements[buf] or {}) do
        if
          line >= p.line
          and line <= p.line + p.height - 1
          and col >= p.col
          and col <= p.col + p.width - 1
        then
          hit[#hit + 1] = pid
        end
      end
      for _, pid in ipairs(hit) do
        local p = render.placements[buf][pid]
        local img = p and p.img
        log.debug(("delete d=%s at %d,%d: pid=%d"):format(what, line, col, pid))
        render.del_placement(buf, pid, what == "c")
        if what == "C" and img then
          render.forget(img)
        end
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
