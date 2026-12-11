-- Kitty graphics protocol: encoding, parsing and emission to the outer terminal.
local M = {}

local uv = vim.uv or vim.loop

--- Build a kitty graphics APC sequence.
---@param ctrl table<string, string|number>
---@param payload? string
---@return string
function M.seq(ctrl, payload)
  local keys = vim.tbl_keys(ctrl)
  table.sort(keys)
  local parts = {}
  for _, k in ipairs(keys) do
    parts[#parts + 1] = k .. "=" .. tostring(ctrl[k])
  end
  local s = "\27_G" .. table.concat(parts, ",")
  if payload and payload ~= "" then
    s = s .. ";" .. payload
  end
  return s .. "\27\\"
end

--- Parse a kitty graphics APC as delivered by |TermRequest|.
---@param sequence string  -- starts with "\27_"
---@return table<string, string> ctrl
---@return string? payload
function M.parse(sequence)
  local body = sequence:gsub("^\27_", ""):gsub("^G", "")
  local ctrl, payload = body:match("^([^;]*);?(.*)$")
  local ret = {}
  for kv in ctrl:gmatch("[^,]+") do
    local k, v = kv:match("^([^=]+)=(.*)$")
    if k then
      ret[k] = v
    else
      ret[kv] = true
    end
  end
  if payload == "" then
    payload = nil
  end
  return ret, payload
end

--- Write raw bytes to the host terminal.
---@param data string
function M.emit(data)
  if vim.api.nvim_ui_send then
    vim.api.nvim_ui_send(data)
  else
    io.stdout:write(data)
    io.stdout:flush()
  end
end

--- True when the host terminal is known to speak the kitty graphics protocol.
function M.supported()
  if not vim.env.TERM_PROGRAM then
    return true
  end
  local prog = vim.env.TERM_PROGRAM:lower()
  return prog:find("ghostty") ~= nil
    or prog:find("kitty") ~= nil
    or prog:find("wezterm") ~= nil
    or prog:find("iterm") ~= nil
end

--- Transmit image data to the terminal, in chunks of `chunk` base64 characters.
---@param id integer
---@param ctrl table<string, string|number> extra control keys (f, s, v, ...)
---@param data string raw image bytes
function M.transmit(id, ctrl, data)
  local b64 = vim.base64.encode(data)
  local chunk = 4096
  local pos = 1
  local len = #b64
  local out = {}
  local first = true
  while pos <= len do
    local part = b64:sub(pos, pos + chunk - 1)
    pos = pos + #part
    local more = pos <= len
    local c
    if first then
      c = { a = "t", i = id, q = 2, m = more and 1 or 0 }
      for k, v in pairs(ctrl) do
        c[k] = v
      end
      first = false
    else
      -- kitty: follow-up chunks carry only `m` (and optionally `q`)
      c = { m = more and 1 or 0, q = 2 }
    end
    out[#out + 1] = M.seq(c, part)
  end
  if len == 0 then
    out[#out + 1] = M.seq({ a = "t", i = id, q = 2, m = 0 })
  end
  M.emit(table.concat(out))
end

--- Transmit *and display* inline data at a screen cell, in one write.
---
--- Used for shared-memory frames when the terminal is on another machine: the
--- terminal cannot open our `/dev/shm`, so the bytes travel in the sequence.
---@param id integer
---@param ctrl table<string, string|number> extra control keys (f, s, v, ...)
---@param data string raw image bytes
---@param row integer 1-based screen row
---@param col integer 1-based screen column
---@param opts { width: integer, height: integer }
---@return string
function M.display(id, ctrl, data, row, col, opts)
  local b64 = vim.base64.encode(data)
  local chunk = 4096
  local pos = 1
  local len = #b64
  local out = { ("\27[%d;%dH"):format(row, col) }
  local first = true
  while pos <= len do
    local part = b64:sub(pos, pos + chunk - 1)
    pos = pos + #part
    local more = pos <= len
    local c
    if first then
      c = { a = "T", i = id, q = 2, m = more and 1 or 0, C = 1 }
      for k, v in pairs(ctrl) do
        c[k] = v
      end
      if opts then
        c.c = opts.width
        c.r = opts.height
      end
      first = false
    else
      c = { m = more and 1 or 0, q = 2 }
    end
    out[#out + 1] = M.seq(c, part)
  end
  return table.concat(out)
end

--- Transmit an image living in a POSIX shared memory object (the terminal
--- reads it directly, like `t=f` but zero-copy).
---@param id integer
---@param ctrl table<string, string|number> extra control keys
---@param name string shared memory object name (without /dev/shm/)
function M.transmit_shm(id, ctrl, name)
  local c = { a = "t", t = "s", i = id, q = 2 }
  for k, v in pairs(ctrl) do
    c[k] = v
  end
  M.emit(M.seq(c, vim.base64.encode(name)))
end

--- Transmit an image from a file path (the terminal reads it directly).
---@param id integer
---@param ctrl table<string, string|number> extra control keys
---@param path string
function M.transmit_file(id, ctrl, path)
  local c = { a = "t", i = id, q = 2, t = "f" }
  for k, v in pairs(ctrl) do
    c[k] = v
  end
  M.emit(M.seq(c, vim.base64.encode(path)))
end

--- Place an already transmitted image at the top-left corner of a cell.
---@param img_id integer
---@param placement_id integer
---@param row integer 1-based screen row
---@param col integer 1-based screen column
---@param opts {width: integer, height: integer, zindex?: integer}
function M.place(img_id, placement_id, row, col, opts)
  local seq = M.seq({
    a = "p",
    i = img_id,
    p = placement_id,
    C = 1,
    c = opts.width,
    r = opts.height,
    z = opts.zindex or 0,
  })
  M.emit(("\27[%d;%dH"):format(row, col) .. seq)
end

--- Delete all placements of an image, or the image itself.
---@param img_id integer
---@param placement_id? integer
---@param img_id integer
---@param keep_data? boolean delete the placement but keep the pixels (lowercase
---  `i`), which is what a TUI does before moving an image again
function M.delete(img_id, keep_data)
  -- NOTE: `d=p` (delete by placement id) is not honoured by every terminal
  -- (ghostty ignores it); we keep one placement per image so the image id is
  -- enough. Uppercase `I` also frees the pixels: lowercase `i` only drops the
  -- placement, and a video would grow the terminal's memory frame after frame.
  M.emit(M.seq({ a = "d", d = keep_data and "i" or "I", i = img_id, q = 2 }))
end

--- Delete every image known to the terminal.
function M.delete_all()
  M.emit(M.seq({ a = "d", d = "A", q = 2 }))
end

--- Reply to a client (the program running inside the terminal buffer).
---@param chan integer
---@param id? string
---@param status string
function M.reply(chan, id, status)
  local ctrl = {}
  if id then
    ctrl.i = id
  end
  local s = "\27_G"
  local parts = {}
  for k, v in pairs(ctrl) do
    parts[#parts + 1] = k .. "=" .. v
  end
  if #parts > 0 then
    s = s .. table.concat(parts, ",")
  end
  s = s .. ";" .. status .. "\27\\"
  pcall(vim.api.nvim_chan_send, chan, s)
end

--- Convert a kitty payload to raw bytes, reading files when needed.
---@param ctrl table<string,string>
---@param payload? string
---@return string? data
---@return string? err
function M.payload(ctrl, payload)
  if not payload then
    return nil, "ENODATA"
  end
  local fmt = tonumber(ctrl.t or "d")
  if ctrl.t == "f" or ctrl.t == "t" or fmt == nil and false then
    local path = vim.base64.decode(payload)
    local fd = uv.fs_open(path, "r", 438)
    if not fd then
      return nil, "ENOENT"
    end
    local stat = uv.fs_fstat(fd)
    local data = uv.fs_read(fd, stat.size, 0)
    uv.fs_close(fd)
    if ctrl.t == "t" then
      uv.fs_unlink(path)
    end
    return data
  end
  local ok, data = pcall(vim.base64.decode, payload)
  if not ok then
    return nil, "EBADT"
  end
  return data
end

return M
